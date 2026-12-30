import Foundation
import SwiftUI
import Vision

@main
struct BodyCheck {
    @MainActor
    static func main() throws {
        checkPreview()
        var config = Array("config/config.yaml".utf8CString)
        var enabled: Int32 = 0
        precondition(PostureInit(&config, &enabled) > 0)
        let paths = CommandLine.arguments.dropFirst()
        precondition(paths.count == 8)
        try checkBackgroundPerson(paths.first!)
        let frames = try paths.map { path in
            let url = URL(fileURLWithPath: path)
            let source = CGImageSourceCreateWithURL(url as CFURL, nil)!
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
            return try detectPose(size: CGSize(width: image.width, height: image.height)) {
                VNImageRequestHandler(cgImage: image)
            }
        }
        let gestures = frames.dropFirst(4).map { $0.frame.hand }
        print("OK、单指、剪刀、握拳识别结果", gestures)
        precondition(gestures == [2, 1, 1, 1])
        let front = frames[0], side = frames[1], group = frames[2], oblique = frames[3]
        precondition(PostureObserve(front.frame).view == 1 && front.points.count >= 3)
        let leftEarRegion = CGRect(x: 120, y: 150, width: 30, height: 60)
        let rightEarRegion = CGRect(x: 230, y: 150, width: 30, height: 60)
        guard front.points.contains(where: leftEarRegion.contains),
              front.points.contains(where: rightEarRegion.contains) else {
            fatalError("正面样图的两侧耳朵应分别有关键点，实际点位为 \(front.points)")
        }
        precondition(PostureObserve(side.frame).view == 2 && side.points.count >= 4)
        precondition(PostureObserve(group.frame).state == 9)
        precondition(PostureObserve(oblique.frame).state == 7)
        print("正面、侧面、多人和斜侧面样图通过")
        // 用直立侧面作为参考，检查实际前倾照片能否通过完整判断链路。
        PostureRestore(Calibration(frontPitch: 0, width: 0.24, y: 0.31, sideHead: 0,
                                   sideTorso: 0, sideNeck: 0, hasFront: 1, hasSide: 1,
                                   closeX: 0, closeWidth: 0, closeYaw: 0, closePitch: 0))
        precondition(PostureObserve(side.frame).state == 5)
        print("前倾样图通过")
        var raised = side.frame
        raised.hand = frames[4].frame.hand
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while PostureObserve(raised).state != 10 {
            precondition(ProcessInfo.processInfo.systemUptime < deadline)
            Thread.sleep(forTimeInterval: 0.2)
        }
        precondition(PostureObserve(raised).state == 10)
        var lowered = side.frame
        lowered.hand = 0
        precondition(PostureObserve(lowered).state == 4)
        print("OK 手势触发、等待放手和自动采样通过")
        let start = ProcessInfo.processInfo.systemUptime
        while PostureObserve(lowered).saved == 0 {
            precondition(ProcessInfo.processInfo.systemUptime - start < 6)
            Thread.sleep(forTimeInterval: 0.2)
        }
        let saved = PostureStandard()
        precondition(saved.hasFront == 1 && saved.hasSide == 1)
        precondition(PostureInit(&config, &enabled) > 0)
        precondition(PostureObserve(side.frame).state == 8)
        PostureRestore(saved)
        precondition(PostureObserve(side.frame).state == 1 && PostureObserve(front.frame).state == 1)
        print("保留正面标准、侧面校准和重新加载通过")
    }

    private static func checkBackgroundPerson(_ path: String) throws {
        let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)!
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        let w = image.width, h = image.height
        let canvas = CGContext(data: nil, width: w * 2, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for scale in [0.5, 1.0] {
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: Double(w)*scale, height: Double(h)*scale))
            canvas.draw(image, in: CGRect(x: w, y: 0, width: w, height: h))
            let composite = canvas.makeImage()!
            let handler = VNImageRequestHandler(cgImage: composite)
            let faces = VNDetectFaceRectanglesRequest()
            try handler.perform([faces])
            precondition(faces.results?.count == 2)
            let pose = try detectPose(size: CGSize(width: w * 2, height: h)) {
                VNImageRequestHandler(cgImage: composite)
            }
            if scale == 0.5 {
                precondition(pose.frame.multiple == 0 && pose.frame.faceX > 0.5 && pose.frame.nose.x > Double(w))
            } else {
                precondition(pose.frame.multiple == 1)
            }
        }
    }

    @MainActor
    private static func checkPreview() {
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let source = CGContext(data: nil, width: 80, height: 40, bitsPerComponent: 8,
                               bytesPerRow: 0, space: colorSpace, bitmapInfo: bitmapInfo)!
        source.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        source.fill(CGRect(x: 0, y: 20, width: 40, height: 20))
        source.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        source.fill(CGRect(x: 40, y: 0, width: 40, height: 20))
        let image = source.makeImage()!
        func render(points: [CGPoint]) -> CGImage {
            let pose = Observation(points: points, image: image)
            return ImageRenderer(content: CameraPreview(pose: pose).frame(width: 160, height: 120)).cgImage!
        }
        func pixel(in rendered: CGImage, x: Int, y: Int) -> (red: UInt8, green: UInt8, blue: UInt8) {
            let sample = rendered.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))!
            let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                    bytesPerRow: 4, space: colorSpace, bitmapInfo: bitmapInfo)!
            context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let channels = context.data!.assumingMemoryBound(to: UInt8.self)
            return (channels[0], channels[1], channels[2])
        }
        let bare = render(points: [])
        precondition(pixel(in: bare, x: 32, y: 36).red > 240)
        precondition(pixel(in: bare, x: 128, y: 84).blue > 240)
        let marked = render(points: [CGPoint(x: 16, y: 8), CGPoint(x: 64, y: 32)])
        precondition(pixel(in: marked, x: 32, y: 36).green > 120)
        precondition(pixel(in: marked, x: 128, y: 84).green > 120)
        print("宽幅预览居中，关键点与原图位置对齐")
    }
}
