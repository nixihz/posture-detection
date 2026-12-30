import Vision
import os

struct Observation {
    var frame = BodyFrame()
    var points: [CGPoint] = []
    var image: CGImage?
#if CAMERA_BENCHMARK
    var timing: LiveFrameTiming?
#endif
}

private func dominant<T>(_ candidates: [T], area: (T) -> CGFloat) -> T? {
    let ranked = candidates.map { ($0, area($0)) }.sorted { $0.1 > $1.1 }
    guard let first = ranked.first, first.1 > 0,
          ranked.count == 1 || first.1 >= ranked[1].1 * 1.6 else { return nil }
    return first.0
}

struct PoseRequests {
    let bodies = VNDetectHumanBodyPoseRequest()
    let faces = VNDetectFaceRectanglesRequest()
    let hands = VNDetectHumanHandPoseRequest()

    var all: [VNRequest] { [bodies, faces, hands] }

    func observation(size: CGSize) throws -> Observation {
        try makeObservation(people: bodies.results ?? [], heads: faces.results ?? [],
                            hands: hands.results ?? [], size: size)
    }

    func performConcurrently(makeHandler: () -> VNImageRequestHandler) throws {
        let tasks = all.map { PoseTask(handler: makeHandler(), request: $0) }
        let failure = OSAllocatedUnfairLock(initialState: Optional<Error>.none)
        DispatchQueue.concurrentPerform(iterations: tasks.count) { index in
            do { try tasks[index].perform() }
            catch { failure.withLock { $0 = $0 ?? error } }
        }
        if let error = failure.withLock({ $0 }) { throw error }
    }
}

// 每项请求独占处理器，只读同一帧，汇总结果前等待所有请求结束。
private struct PoseTask: @unchecked Sendable {
    let handler: VNImageRequestHandler
    let request: VNRequest

    func perform() throws {
        try autoreleasepool { try handler.perform([request]) }
    }
}

func detectPose(size: CGSize, makeHandler: () -> VNImageRequestHandler) throws -> Observation {
    let requests = PoseRequests()
    try requests.performConcurrently(makeHandler: makeHandler)
    return try requests.observation(size: size)
}

private func makeObservation(people: [VNHumanBodyPoseObservation], heads: [VNFaceObservation],
                             hands: [VNHumanHandPoseObservation], size: CGSize) throws -> Observation {
    var result = Observation()
    var face = heads.first
    var person = people.first
    if people.count > 1 || heads.count > 1 {
        // 多人时无法确认手势属于谁，不让旁人触发校准。
        result.frame.hand = hands.isEmpty ? 0 : 1
        if !heads.isEmpty {
            guard let main = dominant(heads, area: { $0.boundingBox.width * $0.boundingBox.height }) else {
                result.frame.multiple = 1
                return result
            }
            face = main
            let box = main.boundingBox.insetBy(dx: -main.boundingBox.width * 0.25, dy: -main.boundingBox.height * 0.25)
            let matches = try people.filter {
                let nose = try $0.recognizedPoint(.nose)
                return nose.confidence >= 0.45 && box.contains(nose.location)
            }
            // 近景可能只有脸，不能把背景人物的肩髋接到主脸上。
            person = matches.count == 1 ? matches.first : nil
        } else {
            // 侧面看不到脸框时，用颈到髋的像素距离估计人体大小。
            let poses = try people.map { try $0.recognizedPoints(.all) }
            guard let index = dominant(Array(poses.indices), area: { i in
                guard let neck = poses[i][.neck], let root = poses[i][.root],
                      neck.confidence >= 0.45, root.confidence >= 0.45 else { return 0 }
                let dx = (neck.x - root.x) * size.width, dy = (neck.y - root.y) * size.height
                return dx*dx + dy*dy
            }) else {
                result.frame.multiple = 1
                return result
            }
            person = people[index]
        }
    } else {
        result.frame.hand = try classifyHands(hands, size: size)
    }
    if let face {
        result.frame.width = face.boundingBox.width
        result.frame.y = 1 - face.boundingBox.midY
        if let pitch = face.pitch, let yaw = face.yaw {
            result.frame.faceX = face.boundingBox.midX
            result.frame.yaw = yaw.doubleValue
            result.frame.frontal = abs(yaw.doubleValue) < 0.60 ? 1 : 0
            result.frame.pitch = pitch.doubleValue * 180 / .pi
            result.points = [CGPoint(x: face.boundingBox.midX * size.width, y: result.frame.y * size.height)]
        }
    }
    guard let person else { return result }
    let joints = try person.recognizedPoints(.all)
    func point(_ name: VNHumanBodyPoseObservation.JointName) -> CGPoint? {
        guard let p = joints[name], p.confidence >= 0.45, p.x > 0, p.x < 1, p.y > 0, p.y < 1 else { return nil }
        // 先还原像素比例，避免宽屏上的水平位移被低估。
        return CGPoint(x: p.x * size.width, y: (1-p.y) * size.height)
    }
    func midpoint(_ l: CGPoint?, _ r: CGPoint?) -> CGPoint? {
        guard let l, let r else { return l ?? r }
        return CGPoint(x: (l.x+r.x)/2, y: (l.y+r.y)/2)
    }
    func joint(_ p: CGPoint?) -> PostureJoint {
        guard let p else { return PostureJoint() }
        return PostureJoint(x: p.x, y: p.y)
    }
    let nose = point(.nose)
    let left = point(.leftShoulder), right = point(.rightShoulder)
    let shoulder = midpoint(left, right)
    let leftHip = point(.leftHip), rightHip = point(.rightHip)
    let hip = midpoint(leftHip, rightHip)
    let ears = [point(.leftEar), point(.rightEar)].compactMap { $0 }
    let ear = ears.max { a, b in abs(a.x - (nose?.x ?? 0)) < abs(b.x - (nose?.x ?? 0)) }
    result.frame.nose = joint(nose)
    result.frame.ear = joint(ear)
    result.frame.shoulder = joint(shoulder)
    result.frame.hip = joint(hip)
    result.frame.span = -1
    if let left, let right { result.frame.span = hypot(left.x - right.x, left.y - right.y) }
    if let leftHip, let rightHip {
        result.frame.hipSpan = hypot(leftHip.x - rightHip.x, leftHip.y - rightHip.y)
    }
    result.points = [nose, left, right, leftHip, rightHip].compactMap { $0 } + ears
    if let face, let nose {
        let box = face.boundingBox.insetBy(dx: -face.boundingBox.width * 0.25, dy: -face.boundingBox.height * 0.25)
        if !box.contains(CGPoint(x: nose.x/size.width, y: 1-nose.y/size.height)) {
            // 单张脸与单个人体的位置不一致时，无法确认两者是否属于同一人。
            result.frame.frontal = 0
            result.frame.faceX = 0
            result.frame.nose = PostureJoint()
            result.points = []
        }
    }
    return result
}

func classifyHands(_ hands: [VNHumanHandPoseObservation], size: CGSize) throws -> Int32 {
    guard !hands.isEmpty else { return 0 }
    guard hands.count == 1 else { return 1 }
    let points = try hands[0].recognizedPoints(.all)
    typealias Joint = VNHumanHandPoseObservation.JointName
    func point(_ name: Joint) -> CGPoint? {
        guard let p = points[name], p.confidence >= 0.45 else { return nil }
        return CGPoint(x: p.x * size.width, y: p.y * size.height)
    }
    func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x-b.x, a.y-b.y) }
    guard let wrist = point(.wrist), let palm = point(.middleMCP),
          let thumb = point(.thumbTip), let index = point(.indexTip) else { return 1 }
    // 用掌长归一化，避免手靠近镜头时改变识别阈值。
    let scale = distance(wrist, palm)
    guard scale >= 20, distance(thumb, index) <= scale * 0.25 else { return 1 }
    // 指尖接触时，握拳也可能满足距离条件。
    func extended(_ tip: Joint, _ base: Joint) -> Bool {
        guard let end = point(tip), let root = point(base) else { return false }
        return distance(end, wrist) > distance(root, wrist) + scale * 0.5
    }
    let fingers = [extended(.middleTip, .middleMCP), extended(.ringTip, .ringMCP),
                   extended(.littleTip, .littleMCP)]
    return fingers.filter { $0 }.count >= 2 ? 2 : 1
}
