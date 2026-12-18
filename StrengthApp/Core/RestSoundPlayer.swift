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

    /// The chime is not under test, and activating an audio session inside a simulator test host can
    /// wedge the audio HAL, which then blocks the host before the next test's RPC. The test host is
    /// also where XCTest is loaded into the app process, so this is reliable for app-hosted tests.
    private static let isRunningTests = NSClassFromString("XCTestCase") != nil

    func playCompletion() {
        guard !Self.isRunningTests else { return }
        Task { await play() }
    }

    private func play() async {
        guard await prepareEngine() else {
            AudioServicesPlayAlertSound(1005)
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            return
        }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
              let buffer = chime(format: format) else {
            await deactivateSession()
            AudioServicesPlayAlertSound(1005)
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            return
        }
        schedule(buffer)
        // Let other audio return to full volume once the short chime has finished.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await self?.deactivateSession()
        }
    }

    /// Scheduling is non-blocking. The async overload waits for the buffer to be consumed, which
    /// cannot happen before playback starts, so the synchronous call is the correct one here.
    private func schedule(_ buffer: AVAudioPCMBuffer) {
        player.stop()
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
        try? player.playAudio()
    }

    /// The asynchronous activation API: the synchronous setActive call blocks the caller, and the
    /// runtime warns when it is used on the main thread.
    private func deactivateSession() async {
        _ = try? await AVAudioSession.sharedInstance().deactivate(
            options: [.notifyOthersOnDeactivation]
        )
    }

    private func prepareEngine() async -> Bool {
        var activated = false
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playback,
                mode: .default,
                options: [.duckOthers, .mixWithOthers]
            )
            _ = try await session.activate(options: [])
            activated = true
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
            // The chime is the only output; keep it at full scale so a noisy gym does not hide it.
            engine.mainMixerNode.outputVolume = 1
            player.volume = 1
            if !engine.isRunning {
                try engine.start()
            }
            return true
        } catch {
            // Do not leave the session active when the engine could not start.
            if activated { await deactivateSession() }
            return false
        }
    }

    /// A two-note rising chime with a soft attack and decay: audible without being harsh.
    private func chime(format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let duration = 1.2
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
            let sample = sin(2 * .pi * frequency * t) * 0.5 * attack * decay
            channel[frame] = Float(sample)
        }
        return buffer
    }
}
