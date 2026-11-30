import AVFoundation
import SwiftUI

/// Amplitude peaks for drawing waveforms, read with AVFoundation (WAV, FLAC
/// and MP3 all decode natively on macOS) and cached.
nonisolated final class WaveformCache: @unchecked Sendable {
    static let shared = WaveformCache()
    private let cache = NSCache<NSString, NSArray>()

    func cached(_ url: URL) -> [Float]? { cache.object(forKey: url.path as NSString) as? [Float] }

    func peaks(for url: URL, buckets: Int = 300) async -> [Float] {
        if let hit = cached(url) { return hit }
        let peaks = await Task.detached(priority: .userInitiated) { Self.read(url, buckets: buckets) }.value
        cache.setObject(peaks as NSArray, forKey: url.path as NSString)
        return peaks
    }

    static func read(_ url: URL, buckets: Int) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil,
              let channels = buffer.floatChannelData else { return [] }
        let frames = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        var peaks = [Float](repeating: 0, count: buckets)
        let perBucket = max(1, frames / buckets)
        for bucket in 0..<buckets {
            let start = bucket * perBucket
            let end = min(frames, start + perBucket)
            guard start < end else { break }
            var peak: Float = 0
            for channel in 0..<channelCount {
                let samples = channels[channel]
                for index in start..<end { peak = max(peak, abs(samples[index])) }
            }
            peaks[bucket] = min(1, peak)
        }
        return peaks
    }
}

/// A clip's waveform with play/pause and click-to-seek.
struct WaveformPlayerView: View {
    let url: URL?
    var compact = false
    @State private var peaks: [Float] = []
    @State private var fileDuration: TimeInterval = 0
    private var player: AudioPlayer { .shared }

    var body: some View {
        HStack(spacing: compact ? 8 : 12) {
            Button {
                if let url { player.toggle(url) }
            } label: {
                Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(compact ? .title2 : .system(size: 36))
                    .foregroundStyle(.tint)
            }
            .buttonStyle(.plain)
            .disabled(url == nil)
            .accessibilityLabel(isPlaying ? "Pause" : "Play")

            GeometryReader { proxy in
                let progress = player.isCurrent(url) ? player.progress : 0
                WaveformShape(peaks: peaks)
                    .fill(.secondary.opacity(0.35))
                    .overlay(alignment: .leading) {
                        WaveformShape(peaks: peaks)
                            .fill(Color.accentColor)
                            .mask(alignment: .leading) {
                                Rectangle().frame(width: proxy.size.width * progress)
                            }
                    }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                        guard let url else { return }
                        let fraction = value.location.x / max(proxy.size.width, 1)
                        if player.isCurrent(url) { player.seek(to: fraction) } else {
                            player.play(url)
                            player.seek(to: fraction)
                        }
                    })
            }
            .frame(height: compact ? 28 : 64)
            .accessibilityElement()
            .accessibilityLabel("Waveform")
            .accessibilityValue(player.isCurrent(url) ? "\(Int(player.progress * 100)) percent played" : "")

            if !compact {
                Text(timeLabel).monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 80, alignment: .trailing)
            }
        }
        .task(id: url) {
            guard let url else { peaks = []; fileDuration = 0; return }
            peaks = WaveformCache.shared.cached(url) ?? []
            if peaks.isEmpty { peaks = await WaveformCache.shared.peaks(for: url) }
            if let file = try? AVAudioFile(forReading: url) { fileDuration = Double(file.length) / file.fileFormat.sampleRate }
        }
    }

    private var isPlaying: Bool { player.isCurrent(url) && player.isPlaying }

    private var timeLabel: String {
        let format: (TimeInterval) -> String = { String(format: "%d:%02d", Int($0) / 60, Int($0) % 60) }
        if player.isCurrent(url) { return "\(format(player.currentTime)) / \(format(player.duration))" }
        return fileDuration > 0 ? format(fileDuration) : ""
    }
}

/// Mirrored bars, one per peak.
struct WaveformShape: Shape {
    var peaks: [Float]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !peaks.isEmpty else {
            path.addRect(CGRect(x: 0, y: rect.midY - 0.5, width: rect.width, height: 1))
            return path
        }
        let step = rect.width / CGFloat(peaks.count)
        let barWidth = max(1, step * 0.7)
        for (index, peak) in peaks.enumerated() {
            let height = max(1, CGFloat(peak) * rect.height)
            path.addRoundedRect(in: CGRect(x: CGFloat(index) * step, y: rect.midY - height / 2, width: barWidth, height: height),
                                cornerSize: CGSize(width: barWidth / 2, height: barWidth / 2))
        }
        return path
    }
}
