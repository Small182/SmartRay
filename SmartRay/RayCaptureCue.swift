import AVFoundation
import AudioToolbox
import Foundation

@MainActor
final class RayCaptureCue {
    enum Kind { case photo, videoStart, videoStop }
    private var player: AVAudioPlayer?

    func play(_ kind: Kind) {
        let frequencies: [Double]
        let fallback: SystemSoundID
        switch kind {
        case .photo: frequencies = [1600, 880]; fallback = 1108
        case .videoStart: frequencies = [660, 1046]; fallback = 1117
        case .videoStop: frequencies = [1046, 660]; fallback = 1118
        }
        let rate = 24000
        let count = 2160
        var pcm = Data()
        for frequency in frequencies {
            for i in 0..<count {
                let t = Double(i) / Double(rate)
                let envelope = min(1.0, min(Double(i) / 180, Double(count - i) / 400))
                var sample = Int16(sin(2 * Double.pi * frequency * t) * envelope * 10000).littleEndian
                withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
            }
        }
        var wav = Data()
        func tag(_ value: String) { wav.append(contentsOf: value.utf8) }
        func u32(_ value: UInt32) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) }
        }
        func u16(_ value: UInt16) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) }
        }
        tag("RIFF"); u32(UInt32(36 + pcm.count)); tag("WAVE")
        tag("fmt "); u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        tag("data"); u32(UInt32(pcm.count)); wav.append(pcm)
        do {
            let audio = AVAudioSession.sharedInstance()
            if audio.category != .playAndRecord {
                try audio.setCategory(.playback, options: [.mixWithOthers])
            }
            try audio.setActive(true)
            let output = try AVAudioPlayer(data: wav)
            player = output
            if !output.play() { AudioServicesPlaySystemSound(fallback) }
        } catch { AudioServicesPlaySystemSound(fallback) }
    }
}
