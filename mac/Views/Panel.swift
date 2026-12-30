import SwiftUI
import UserNotifications
#if CAMERA_BENCHMARK
import AVFoundation
#endif

struct Panel: View {
    @ObservedObject var monitor: Monitor
    @State private var preview = false
    @AppStorage("mirrorPreview") private var mirrorPreview = true

    private var tint: Color {
        switch monitor.state {
        case .near, .low, .leaning, .slouch, .denied, .invalidConfig: .orange
        case .normal: .teal
        case .releaseHand, .calibrating, .connecting, .needsCalibration: .blue
        default: .secondary
        }
    }

    private var symbol: String {
        switch monitor.state {
        case .denied, .waiting, .reconnecting: "camera.fill"
        case .paused: "pause.fill"
        case .releaseHand: "hand.raised"
        case .calibrating: "scope"
        case .absent: "person.crop.circle.dashed"
        case .normal: "checkmark"
        default: "figure.seated.side"
        }
    }

    var body: some View {
        VStack(spacing: 18) {
            if preview, monitor.camera != nil {
                CameraPreview(pose: monitor.previewPose)
                    .frame(width: 328, height: 246)
                    .scaleEffect(x: mirrorPreview ? -1 : 1, y: 1)
                    .clipShape(RoundedRectangle(cornerRadius: 15))
            } else {
                Image(systemName: symbol)
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: 74, height: 74)
                    .background(tint.opacity(0.12), in: Circle())
            }
            VStack(spacing: 7) {
                Text(monitor.state.title).font(.title.bold())
                Text(monitor.detail).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(height: 36)
                VStack(spacing: 7) {
                    ProgressView(value: Double(min(monitor.elapsed, monitor.delay)), total: Double(max(1, monitor.delay)))
                        .tint(tint)
                    Text("持续 \(monitor.elapsed) 秒 · 满 \(monitor.delay) 秒提醒")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                .opacity(monitor.state.warning && monitor.hasReminders ? 1 : 0)
                .accessibilityHidden(!monitor.state.warning || !monitor.hasReminders)
            }
            if monitor.state == .denied {
                Button("打开相机设置") {
                    openSettings("com.apple.preference.security?Privacy_Camera")
                }.buttonStyle(.borderedProminent)
            } else if monitor.camera != nil || monitor.state == .paused {
                HStack(spacing: 12) {
                    if monitor.camera != nil {
                        Button(monitor.calibrating ? "取消校准" : "坐直并校准") { monitor.calibrate() }
                            .buttonStyle(.borderedProminent)
                            .disabled([.connecting, .reconnecting].contains(monitor.state))
                    }
                    Button(monitor.state == .paused ? "恢复检测" : "暂停检测") { monitor.toggle() }
                }.controlSize(.large)
            } else if monitor.state == .waiting || monitor.state == .connecting {
                ProgressView().controlSize(.small)
            }
            if monitor.camera != nil && !monitor.calibrating {
                Text("在脸旁比出 OK 手势约 1 秒，也能开始校准。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            VStack(spacing: 14) {
                HStack {
                    Toggle(isOn: $preview) { Label("相机预览", systemImage: "video") }
                        .disabled(monitor.camera == nil)
                    Spacer()
                    Toggle("镜像预览", isOn: $mirrorPreview)
                }
                .toggleStyle(.switch)
                HStack {
                    Label("坐姿标准", systemImage: "scope")
                    Spacer()
                    Text(monitor.viewName + (monitor.view == 0 ? "" : monitor.calibrated ? " · 已校准" : " · 未校准")).foregroundStyle(.secondary)
                }
                DelayRow(monitor: monitor).disabled(monitor.delay == 0)
                NotificationRow(reminders: monitor.reminders, enabled: monitor.notificationsEnabled)
                HStack {
                    Label("提醒特效", systemImage: "sparkles")
                    Spacer()
                    Picker("提醒特效", selection: $monitor.effect) {
                        ForEach(ScreenEffect.allCases, id: \.self) { effect in
                            Text(effect.title).tag(effect)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                    Button("预览") { monitor.previewEffect() }
                        .disabled(monitor.effect == .none)
                }
            }
            Text("画面仅在本机分析，不保存照片或视频。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24).frame(width: 376)
        .onChange(of: preview) { _, enabled in monitor.preview = enabled }
        .onDisappear { monitor.preview = false }
        .onAppear { monitor.preview = preview }
#if CAMERA_BENCHMARK
        .task {
            print("status\t\(AVCaptureDevice.authorizationStatus(for: .video).rawValue)")
            fflush(stdout)
            do {
                let readyBy = ContinuousClock.now + .seconds(20)
                while monitor.camera == nil || monitor.state == .connecting || monitor.state == .reconnecting {
                    if monitor.state == .denied || ContinuousClock.now >= readyBy {
                        print("camera_not_ready")
                        fflush(stdout)
                        NSApp.terminate(nil)
                        return
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                for index in 0..<10 {
                    preview = !index.isMultiple(of: 2)
                    monitor.preview = preview
                    try await Task.sleep(for: .seconds(index == 0 ? 2 : 1))
                    LiveCameraTiming.shared.start(round: index + 1, preview: preview)
                    try await Task.sleep(for: .seconds(5))
                    LiveCameraTiming.shared.finish()
                }
                print("done")
                fflush(stdout)
                NSApp.terminate(nil)
            } catch {
                LiveCameraTiming.shared.finish()
            }
        }
#endif
    }
}

private func openSettings(_ pane: String) {
    if let url = URL(string: "x-apple.systempreferences:" + pane) { NSWorkspace.shared.open(url) }
}

private struct DelayRow: View {
    @ObservedObject var monitor: Monitor
    @State private var input = ""
    @State private var mouseMonitor: Any?
    @State private var committedOnClick = false
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack {
                Label("提醒延迟", systemImage: "timer")
                Spacer()
                TextField("提醒延迟", text: $input)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 70)
                    .focused($editing)
                    .onSubmit { editing = false }
                Text("秒")
                Stepper("提醒延迟", value: Binding(get: { monitor.delay }, set: monitor.setDelay),
                        in: Monitor.delayRange)
                    .labelsHidden()
            }
            if editing && !Monitor.delayRange.contains(Int(input) ?? 0) {
                Text("请输入 1 到 \(Monitor.delayRange.upperBound) 之间的整数")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .onAppear {
            input = String(monitor.delay)
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown, handler: endEditingOnOutsideClick)
        }
        .onDisappear {
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
            mouseMonitor = nil
        }
        .onChange(of: monitor.delay) { _, seconds in input = String(seconds) }
        .onChange(of: editing) { _, focused in
            if !focused {
                if !committedOnClick { commit(input) }
                committedOnClick = false
                input = String(monitor.delay)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            editing = false
        }
    }

    private func commit(_ draft: String) {
        if let seconds = Int(draft) { monitor.setDelay(seconds) }
    }

    private func endEditingOnOutsideClick(_ event: NSEvent) -> NSEvent? {
        if editing,
           let window = event.window,
           let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
           let field = editor.delegate as? NSTextField,
           !field.bounds.contains(field.convert(event.locationInWindow, from: nil)) {
            let draft = editor.string
            committedOnClick = true
            if window.makeFirstResponder(nil) {
                commit(draft)
            } else {
                committedOnClick = false
            }
        }
        return event
    }
}

private struct NotificationRow: View {
    @ObservedObject var reminders: Reminders
    let enabled: Bool
    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack {
                Label("系统通知", systemImage: "bell")
                Spacer()
                if !enabled { Text("已关闭").foregroundStyle(.secondary) }
                else if reminders.status == .denied {
                    Button("打开通知设置") { openSettings("com.apple.preference.notifications") }
                } else {
                    Button("测试通知") {
                        Task { await reminders.send("坐姿助手可以发送提醒了。", test: true) }
                    }
                }
            }
            if !reminders.feedback.isEmpty { Text(reminders.feedback).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
