import AVFoundation
import Observation

/// One app-wide player, so starting a clip stops the previous one.
@Observable
final class AudioPlayer {
    static let shared = AudioPlayer()

    private(set) var currentURL: URL?
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var errorMessage: String?

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var ticker: Task<Void, Never>?

    func isCurrent(_ url: URL?) -> Bool { url != nil && url == currentURL }

    /// Plays `url`, or toggles pause if it's already the current clip.
    func toggle(_ url: URL) {
        if isCurrent(url), let player {
            if player.isPlaying { pause() } else { resume() }
            return
        }
        play(url)
    }

    func play(_ url: URL, from time: TimeInterval = 0) {
        stop()
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.currentTime = time
            player.prepareToPlay()
            player.play()
            self.player = player
            currentURL = url
            duration = player.duration
            isPlaying = true
            errorMessage = nil
            startTicker()
        } catch {
            errorMessage = "Couldn\u{2019}t play this file: \(error.localizedDescription)"
        }
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func resume() {
        player?.play()
        isPlaying = player != nil
        startTicker()
    }

    func seek(to fraction: Double) {
        guard let player else { return }
        player.currentTime = max(0, min(1, fraction)) * player.duration
        currentTime = player.currentTime
    }

    func stop() {
        player?.stop()
        player = nil
        ticker?.cancel()
        isPlaying = false
        currentTime = 0
        currentURL = nil
    }

    var progress: Double { duration > 0 ? currentTime / duration : 0 }

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled, let self, let player = self.player {
                self.currentTime = player.currentTime
                if !player.isPlaying {
                    self.isPlaying = false
                    if player.currentTime == 0 || player.currentTime >= player.duration - 0.05 { self.currentTime = 0 }
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}
