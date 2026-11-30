import AudioToolbox
import AVFoundation
import Foundation

/// The audible end-of-rest alert.
///
/// The gym is loud and the phone's Ring/Silent switch is often silent, so a system sound is easy
/// to miss. This plays a short generated chime through an audio session that keeps playing in
/// silent mode, ducks other audio rather than stopping it, and falls back to the system alert
/// sound if the engine cannot start.
@MainActor
final class RestSoundPlayer {
    static let shared = RestSoundPlayer()

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var isAttached = false
    private var isConnected = false

    private init() {}

    func playCompletion() {
        guard prepareEngine() else {
            AudioServicesPlayAlertSound(1005)
            return
        }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
              let buffer = chime(format: format) else {
            AudioServicesPlayAlertSound(1005)
            return
        }
        player.stop()
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
        try? player.playAudio()
        // Let other audio return to full volume once the short chime has finished.
        Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            try? AVAudioSession.sharedInstance().setActive(
                false,
                options: .notifyOthersOnDeactivation
            )
        }
    }

    private func prepareEngine() -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playback,
                mode: .default,
                options: [.duckOthers, .mixWithOthers]
            )
            try session.setActive(true)
            if !isAttached {
                engine.attach(player)
                isAttached = true
            }
            if !isConnected {
                guard let format = AVAudioFormat(
                    standardFormatWithSampleRate: 44_100,
                    channels: 1
                ) else { return false }
                try engine.connectNode(player, to: engine.mainMixerNode, format: format)
                isConnected = true
            }
            if !engine.isRunning {
                try engine.start()
            }
            return true
        } catch {
            return false
        }
    }

    /// A two-note rising chime with a soft attack and decay: audible without being harsh.
    private func chime(format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let duration = 0.9
        let frameCount = AVAudioFrameCount(format.sampleRate * duration)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channel = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = frameCount
        let split = 0.32
        for frame in 0..<Int(frameCount) {
            let t = Double(frame) / format.sampleRate
            let frequency = t < split ? 880.0 : 1_318.5
            let attack = min(1, t / 0.01)
            let sinceTone = t < split ? t : t - split
            let decay = exp(-sinceTone * 4.5)
            let sample = sin(2 * .pi * frequency * t) * 0.32 * attack * decay
            channel[frame] = Float(sample)
        }
        return buffer
    }
}
