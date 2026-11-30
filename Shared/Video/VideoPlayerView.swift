import AVFoundation
import AVKit
import SwiftUI

/// Plays a generated clip in a loop with the system's inline controls.
struct VideoPlayerView: NSViewRepresentable {
    let url: URL
    var autoplay = true

    final class Coordinator {
        var url: URL?
        var player: AVQueuePlayer?
        var looper: AVPlayerLooper?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = true
        view.setAccessibilityLabel("Generated video")
        load(url, into: view, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if context.coordinator.url != url { load(url, into: view, coordinator: context.coordinator) }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        coordinator.player?.pause()
        coordinator.looper?.disableLooping()
        view.player = nil
    }

    private func load(_ url: URL, into view: AVPlayerView, coordinator: Coordinator) {
        coordinator.player?.pause()
        coordinator.looper?.disableLooping()
        let player = AVQueuePlayer()
        player.isMuted = true
        coordinator.looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        coordinator.player = player
        coordinator.url = url
        view.player = player
        if autoplay { player.play() }
    }
}
