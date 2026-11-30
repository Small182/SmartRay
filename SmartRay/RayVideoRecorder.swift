import AVFoundation
import UIKit
import CoreVideo

@MainActor final class RayVideoRecorder {
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var started = Date()
    private var url: URL?
    private var lastTime = CMTime.invalid
    private var failure: Error?
    func begin() {
        writer = nil; input = nil; adaptor = nil; url = nil; failure = nil
        started = Date(); lastTime = .invalid
    }
    func append(_ image: UIImage) {
        guard failure == nil, let cg = image.cgImage else { return }
        do {
            if writer == nil {
                let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let output = folder.appendingPathComponent(UUID().uuidString + ".mp4")
                let w = try AVAssetWriter(outputURL: output, fileType: .mp4)
                let width = cg.width & ~1, height = cg.height & ~1
                guard width > 0, height > 0 else { return }
                let i = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
                i.expectsMediaDataInRealTime = true
                let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height, kCVPixelBufferCGImageCompatibilityKey as String: true, kCVPixelBufferCGBitmapContextCompatibilityKey as String: true])
                guard w.canAdd(i) else { throw RayGemini.failure("Не вдалося створити відеодоріжку.") }
                w.add(i)
                guard w.startWriting() else { throw w.error ?? RayGemini.failure("Помилка запису.") }
                w.startSession(atSourceTime: .zero)
                writer = w; input = i; adaptor = a; url = output
                started = Date()
            }
            guard let input, input.isReadyForMoreMediaData, let adaptor, let pool = adaptor.pixelBufferPool else { return }
            var pixel: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess, let pixel else { return }
            CVPixelBufferLockBaseAddress(pixel, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel), bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixel), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) {
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: CGFloat(CVPixelBufferGetWidth(pixel)), height: CGFloat(CVPixelBufferGetHeight(pixel))))
            }
            CVPixelBufferUnlockBaseAddress(pixel, [])
            let time = CMTime(seconds: max(0, Date().timeIntervalSince(started)), preferredTimescale: 600)
            if lastTime.isValid && CMTimeCompare(time, lastTime) <= 0 { return }
            if adaptor.append(pixel, withPresentationTime: time) { lastTime = time }
        } catch { failure = error }
    }
    func finish() async throws -> URL {
        if let failure { throw failure }
        guard let writer, let input, let url else { throw RayGemini.failure("Немає кадрів для запису.") }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? RayGemini.failure("Не вдалося завершити відео.") }
        return url
    }
}
