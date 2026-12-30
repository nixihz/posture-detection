import AVFoundation
import SwiftUI

@MainActor
final class Monitor: ObservableObject {
    enum State: Equatable {
        case waiting, denied, connecting, reconnecting, paused, absent, normal, near, low, calibrating, invalidConfig, leaning, slouch, uncertain, needsCalibration, multiple, releaseHand, forwardRisk

        var title: String {
            switch self {
            case .waiting: "等待相机授权"
            case .denied: "需要相机权限"
            case .connecting: "正在连接相机"
            case .reconnecting: "正在重连相机"
            case .paused: "检测已暂停"
            case .absent: "未检测到人"
            case .normal: "坐姿正常"
            case .near: "距离过近"
            case .low: "低头"
            case .leaning: "身体前倾"
            case .slouch: "含胸风险"
            case .forwardRisk: "疑似前伸"
            case .uncertain: "关键点不足"
            case .needsCalibration: "请先校准"
            case .multiple: "多人入镜"
            case .releaseHand: "请放下手"
            case .calibrating: "正在校准"
            case .invalidConfig: "配置文件无效"
            }
        }

        var warning: Bool { self == .near || self == .low || self == .leaning || self == .slouch || self == .forwardRisk }
    }

    @Published private(set) var state = State.waiting
    @Published private(set) var elapsed = 0
    @Published private(set) var view: Int32 = 0
    @Published private(set) var previewPose: Observation?
    var preview = false {
        didSet {
            camera?.setPreviewEnabled(preview)
            if !preview { previewPose = nil }
        }
    }
    private var standard = Calibration()
    var calibrated: Bool {
        switch view {
        case 1: standard.hasFront != 0
        case 2: standard.hasSide != 0
        case 3: standard.closeWidth > 0
        default: false
        }
    }
    var viewName: String {
        switch view {
        case 1: "正面"
        case 2: "侧面"
        case 3: "斜侧近景"
        default: "待识别"
        }
    }
    @Published private(set) var calibrating = false
    @Published private(set) var camera: Camera?
    let reminders = Reminders()
    private let effects = ScreenEffects()
    private let gestureToast = ScreenEffects()
    private var gestureCalibrating = false
    @Published var effect = ScreenEffect(rawValue: UserDefaults.standard.string(forKey: "screenEffect") ?? "") ?? .glow {
        didSet {
            UserDefaults.standard.set(effect.rawValue, forKey: "screenEffect")
            if effects.persistentEffect != nil && effect.persistent {
                effects.show(effect, title: state.title, detail: detail)
            } else {
                effects.dismiss()
            }
        }
    }
    var hasReminders: Bool { notificationsEnabled || effect != .none }
    static let delayRange = 1...Int(PostureMaxDelay)
    @Published private(set) var delay: Int
    let notificationsEnabled: Bool
    private var generation = 0
    private var started = false
    private var asking = false

    init() {
        let values = UserDefaults.standard
        var path = Array((Bundle.main.path(forResource: "config", ofType: "yaml") ?? "").utf8CString)
        var enabled: Int32 = 0
        delay = Int(PostureInit(&path, &enabled))
        notificationsEnabled = enabled == 1
        guard delay > 0 else { state = .invalidConfig; return }
        let savedDelay = values.integer(forKey: "reminderDelay")
        if Self.delayRange.contains(savedDelay) {
            delay = savedDelay
            PostureSetDelay(Int32(delay))
        }
        // 旧版仅记录人脸位置，无法还原头部角度。
        if let v = values.array(forKey: "poseCalibrationV2") as? [Double],
           v.count == 8, v.allSatisfy({ $0.isFinite }) {
            standard = Calibration(frontPitch: v[0], width: v[1], y: v[2], sideHead: v[3],
                                   sideTorso: v[4], sideNeck: v[5], hasFront: v[6] == 1 ? 1 : 0,
                                   hasSide: v[7] == 1 ? 1 : 0,
                                   closeX: 0, closeWidth: 0, closeYaw: 0, closePitch: 0)
        }
        if let v = values.array(forKey: "closeCalibration") as? [Double],
           v.count == 4, v.allSatisfy({ $0.isFinite }) {
            standard.closeX = v[0]
            standard.closeWidth = v[1]
            standard.closeYaw = v[2]
            standard.closePitch = v[3]
        }
        PostureRestore(standard)
    }

    func setDelay(_ seconds: Int) {
        guard delay > 0, Self.delayRange.contains(seconds), seconds != delay else { return }
        PostureSetDelay(Int32(seconds))
        delay = seconds
        UserDefaults.standard.set(seconds, forKey: "reminderDelay")
    }

    func start() {
        guard !started, delay > 0 else { return }
        started = true
        logger.info("坐姿助手已启动")
        ensureAccess()
    }

    func becameActive() {
        guard started else { return }
        Task { await reminders.refresh() }
        if state != .paused { ensureAccess() }
    }

    private func ensureAccess() {
        guard !asking else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            guard camera == nil else { return }
            state = .connecting
            let current = generation
            let feed = Camera { [weak self] pose in
                DispatchQueue.main.async {
                    guard let self, self.generation == current else { return }
                    self.observe(pose)
                }
            }
            camera = feed
            feed.setPreviewEnabled(preview)
            feed.start()
#if !CAMERA_BENCHMARK
            if notificationsEnabled { Task { await reminders.refresh(request: true) } }
#endif
        case .notDetermined:
            asking = true
            state = .waiting
            logger.info("正在请求相机权限")
            AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.asking = false
                    self.ensureAccess()
                }
            }
        default:
            stop()
            state = .denied
            logger.info("相机权限未开启")
        }
    }

    private func stop() {
        effects.dismiss()
        gestureToast.dismiss()
        gestureCalibrating = false
        generation += 1
        camera?.stop()
        camera = nil
        previewPose = nil
        view = 0
        PostureReset()
        calibrating = false
        elapsed = 0
    }

    func toggle() {
        if state == .paused { ensureAccess() }
        else if camera != nil {
            stop()
            state = .paused
            logger.info("已暂停并释放相机")
        }
    }

    func calibrate() {
        guard camera != nil else { return }
        effects.dismiss()
        gestureToast.dismiss()
        gestureCalibrating = false
        calibrating.toggle()
        elapsed = 0
        if calibrating { PostureCalibrate() }
        else { PostureReset(); state = .uncertain }
    }

    private func observe(_ pose: Observation?) {
#if CAMERA_BENCHMARK
        let started = LiveCameraTiming.now()
#endif
        guard let pose else {
            if state != .reconnecting {
                effects.dismiss()
                gestureToast.dismiss()
                gestureCalibrating = false
                state = .reconnecting
                previewPose = nil
                view = 0
                PostureReset()
                calibrating = false
                elapsed = 0
                logger.warning("相机断流，等待重连")
            }
            return
        }
        if state == .connecting || state == .reconnecting { logger.info("已收到相机画面") }
        if preview { previewPose = pose.image == nil ? nil : pose }
#if CAMERA_BENCHMARK
        let goStart = LiveCameraTiming.now()
#endif
        let result = PostureObserve(pose.frame)
#if CAMERA_BENCHMARK
        let goElapsed = LiveCameraTiming.now() - goStart
        defer {
            if let timing = pose.timing {
                LiveCameraTiming.shared.published(timing, at: started, go: goElapsed, end: LiveCameraTiming.now())
            }
        }
#endif
        if view != result.view { view = result.view }
        if result.saved != 0 {
            standard = PostureStandard()
#if !CAMERA_BENCHMARK
            let c = standard
            UserDefaults.standard.set([c.closeX, c.closeWidth, c.closeYaw, c.closePitch], forKey: "closeCalibration")
            UserDefaults.standard.set([c.frontPitch, c.width, c.y, c.sideHead, c.sideTorso, c.sideNeck,
                                       Double(c.hasFront), Double(c.hasSide)], forKey: "poseCalibrationV2")
#endif
            calibrating = false
        }
        let next: State
        switch result.state {
        case 1: next = .normal
        case 2: next = .near
        case 3: next = .low
        case 4: next = .calibrating
        case 5: next = .leaning
        case 6: next = .slouch
        case 7: next = .uncertain
        case 8: next = .needsCalibration
        case 9: next = .multiple
        case 10: next = .releaseHand
        case 11: next = .forwardRisk
        default: next = .absent
        }
        let sampling = next == .releaseHand || next == .calibrating
        if (sampling || result.view != 0) && calibrating != sampling { calibrating = sampling }
        let previous = state
        if next != state {
            if state.warning && (!next.warning || effects.persistentEffect == nil) {
                effects.dismiss()
            }
            state = next
        }
        let elapsedChanged = elapsed != Int(result.elapsed)
        if elapsedChanged { elapsed = Int(result.elapsed) }
        if next == .releaseHand && previous != .releaseHand {
            gestureCalibrating = true
            gestureToast.show(.message, title: "已识别 OK 手势", detail: "请放下手，准备校准。", symbol: "hand.raised")
        } else if gestureCalibrating {
            if result.saved != 0 {
                gestureToast.show(.message, title: "校准完成", detail: "已保存\(viewName)机位的坐姿标准。", symbol: "checkmark.circle")
                gestureCalibrating = false
            } else if next == .calibrating && (previous != .calibrating || elapsedChanged) {
                gestureToast.show(.message, title: "正在校准", detail: "请保持自然坐直",
                                  symbol: "scope", keepVisible: true, countdown: calibrationRemaining)
            } else if next != .calibrating && next != .releaseHand {
                gestureToast.dismiss()
                if result.view != 0 {
                    gestureToast.show(.message, title: "校准已取消", detail: "请重新比出 OK 手势。", symbol: "info.circle")
                    gestureCalibrating = false
                }
            }
        }
#if !CAMERA_BENCHMARK
        if result.alert != 0 {
            effects.show(effect, title: next.title, detail: detail)
            if notificationsEnabled {
                let text = next.title + "。 " + detail
                Task { await reminders.send(text) }
            }
        }
#endif
    }

    func previewEffect() {
        effects.show(effect, title: "坐姿提醒", detail: "请抬头坐直，放松肩颈。", preview: true)
    }

    private var calibrationRemaining: Int { max(1, 3 - elapsed) }

    var detail: String {
        switch state {
        case .waiting: "请在系统弹窗中允许访问相机。"
        case .denied: "请在「隐私与安全性」中允许坐姿助手使用相机。"
        case .connecting: "请正对屏幕，保持面部可见。"
        case .reconnecting: "请检查相机连接，应用会自动重试。"
        case .paused: "相机已关闭，恢复检测后重新计时。"
        case .absent: calibrating ? "请回到画面中，重新保持坐直 3 秒。" : "已暂停提醒，回到画面后自动恢复。"
        case .normal where view == 3: "头部角度和位置均在个人范围内。"
        case .normal: view == 1 ? "低头角度和距离均在个人范围内。" : "头部和躯干角度均在个人范围内。"
        case .needsCalibration: "请保持自然坐直，校准当前机位。"
        case .uncertain where view == 3: "请看向校准时的方向，或重新校准。"
        case .uncertain: "请让相机看清面部，或从侧面拍到头、肩和髋。"
        case .multiple: "暂时分不清监测对象，请稍微靠近相机。"
        case .leaning: "上身前倾较多，试着靠回椅背。"
        case .slouch: "头颈相对躯干前伸，试着放松肩膀、收下巴。"
        case .forwardRisk: "头部比校准时更靠前，试着坐直、收下巴。"
        case .near: "试着向后坐一点，保持舒适的阅读距离。"
        case .low: "试着抬头坐直，放松肩颈。"
        case .releaseHand: "手移出画面后，坐直 3 秒即可完成校准。"
        case .calibrating: "保持坐直，还需 \(calibrationRemaining) 秒。"
        case .invalidConfig: "请检查 config/config.yaml 并重新构建。"
        }
    }
}
