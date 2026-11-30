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
    private var audioRecorder: AVAudioRecorder?
    private var audioURL: URL?
    private var audioStarted: Date?
    private(set) var audioMerged = false
    func begin() {
        stopAudio(); audioURL = nil; audioStarted = nil; audioMerged = false
        writer = nil; input = nil; adaptor = nil; url = nil; failure = nil
        started = Date(); lastTime = .invalid
    }
    func startAudio() throws {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .videoRecording, options: [.allowBluetooth, .mixWithOthers])
            try session.setActive(true)
            guard let port = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) else { throw RayGemini.failure("Немає Bluetooth-мікрофона.") }
            try session.setPreferredInput(port)
            guard session.currentRoute.inputs.contains(where: { $0.portType == .bluetoothHFP }) else { throw RayGemini.failure("Bluetooth-мікрофон не активний.") }
            let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
            let recorder = try AVAudioRecorder(url: output, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
            ])
            guard recorder.record() else { throw RayGemini.failure("Не вдалося почати аудіозапис.") }
            audioRecorder = recorder; audioURL = output; audioStarted = Date()
        } catch {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw error
        }
    }
    func stopAudio() {
        guard let audioRecorder else { return }
        audioRecorder.stop(); self.audioRecorder = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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
        guard let audioURL, let audioStarted else { return url }
        defer { try? FileManager.default.removeItem(at: audioURL) }
        do {
            let video = AVURLAsset(url: url)
            let audio = AVURLAsset(url: audioURL)
            let vd = try await video.load(.duration)
            let ad = try await audio.load(.duration)
            guard let v = try await video.loadTracks(withMediaType: .video).first,
                  let a = try await audio.loadTracks(withMediaType: .audio).first else { return url }
            let composition = AVMutableComposition()
            guard let vt = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let at = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { return url }
            try vt.insertTimeRange(CMTimeRange(start: .zero, duration: vd), of: v, at: .zero)
            vt.preferredTransform = try await v.load(.preferredTransform)
            let delta = audioStarted.timeIntervalSince(started)
            let lead = CMTime(seconds: max(0, delta), preferredTimescale: 600)
            let trim = CMTime(seconds: max(0, -delta), preferredTimescale: 600)
            let duration = CMTimeMinimum(CMTimeSubtract(ad, trim), CMTimeSubtract(vd, lead))
            guard duration.seconds > 0 else { return url }
            try at.insertTimeRange(CMTimeRange(start: trim, duration: duration), of: a, at: lead)
            let output = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".mp4")
            guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else { return url }
            exporter.outputURL = output; exporter.outputFileType = .mp4
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                exporter.exportAsynchronously { c.resume() }
            }
            guard exporter.status == .completed else { try? FileManager.default.removeItem(at: output); return url }
            try? FileManager.default.removeItem(at: url)
            audioMerged = true
            return output
        } catch { return url }
    }
}
