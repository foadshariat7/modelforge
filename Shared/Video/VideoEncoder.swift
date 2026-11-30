import Accelerate
import AVFoundation
import CoreVideo
import Foundation

/// A job's cancel request: set once, never cleared, readable from any thread
/// (the encoder runs detached). Each job gets its own, so a later stage can't reset it.
nonisolated final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    init() {}

    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// Encodes raw 8-bit RGB frames (as the engine writes them) into an MP4 with
/// the Mac's hardware H.264/HEVC encoder.
nonisolated enum VideoEncoder {
    enum EncodeError: LocalizedError {
        case badInput(String)
        case writer(String)

        var errorDescription: String? {
            switch self {
            case .badInput(let detail): return "The generated frames couldn\u{2019}t be read (\(detail))."
            case .writer(let detail): return "The video file couldn\u{2019}t be written (\(detail))."
            }
        }
    }

    struct Input: Sendable {
        var framesFile: URL
        var width: Int
        var height: Int
        var frames: Int
        var fps: Double
        /// A soundtrack to add (LTX-2 generates one), as WAV.
        var audioFile: URL? = nil
    }

    /// Writes `output` (replacing it) and returns it. Runs off the main thread.
    /// When `cancellation` is set, stops between frames, deletes the partial output
    /// and throws `CancellationError`.
    static func encode(_ input: Input, codec: VideoCodec, to output: URL, comment: String? = nil,
                       cancellation: CancellationFlag? = nil) async throws -> URL {
        do {
            return try await encodeChecked(input, codec: codec, to: output, comment: comment, cancellation: cancellation)
        } catch {
            if error is CancellationError || cancellation?.isSet == true {
                try? FileManager.default.removeItem(at: output)
                throw CancellationError()
            }
            throw error
        }
    }

    private static func encodeChecked(_ input: Input, codec: VideoCodec, to output: URL, comment: String?,
                                      cancellation: CancellationFlag?) async throws -> URL {
        let check = { if cancellation?.isSet == true { throw CancellationError() } }
        try check()
        guard let audio = input.audioFile else {
            return try await Task.detached(priority: .userInitiated) {
                try encodeSync(input, codec: codec, to: output, comment: comment, cancellation: cancellation)
            }.value
        }
        // Video first, then the soundtrack muxed in (the video isn't re-encoded).
        let silent = output.deletingLastPathComponent().appendingPathComponent(".\(output.deletingPathExtension().lastPathComponent)-video.mp4")
        let aac = output.deletingLastPathComponent().appendingPathComponent(".\(output.deletingPathExtension().lastPathComponent)-audio.m4a")
        defer {
            try? FileManager.default.removeItem(at: silent)
            try? FileManager.default.removeItem(at: aac)
        }
        _ = try await Task.detached(priority: .userInitiated) {
            try encodeSync(input, codec: codec, to: silent, comment: comment, cancellation: cancellation)
        }.value
        try check()
        try await Task.detached(priority: .userInitiated) { try convertToAAC(audio, to: aac) }.value
        try check()
        try await mux(video: silent, audio: aac, to: output, comment: comment)
        try check()
        return output
    }

    /// WAV → AAC (M4A) with Core Audio.
    static func convertToAAC(_ wav: URL, to output: URL) throws {
        try? FileManager.default.removeItem(at: output)
        // The encoder flushes when the file is closed; an autorelease pool can otherwise keep it
        // open past this function (measured: a 557-byte, zero-length M4A).
        try autoreleasepool {
            let source = try AVAudioFile(forReading: wav)
            let format = source.processingFormat
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                // A quality target, not a fixed bitrate: valid AAC bitrates depend on the sample rate
                // (192 kbit/s is refused at 16 kHz; LTX-2 vocoders output 16, 24 or 48 kHz).
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
            let destination = try AVAudioFile(forWriting: output, settings: settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536) else { throw EncodeError.writer("audio buffer") }
            while source.framePosition < source.length {
                try source.read(into: buffer)
                if buffer.frameLength == 0 { break }
                try destination.write(from: buffer)
            }
            if #available(macOS 15, *) { destination.close() }
        }
    }

    /// Combines a video-only MP4 and an AAC track into one MP4 (passthrough: nothing is re-encoded).
    static func mux(video: URL, audio: URL, to output: URL, comment: String?) async throws {
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first,
              let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first else {
            throw EncodeError.writer("missing a track to combine")
        }
        let videoDuration = try await videoAsset.load(.duration)
        let audioDuration = try await audioAsset.load(.duration)
        let composition = AVMutableComposition()
        guard let compositionVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let compositionAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw EncodeError.writer("couldn\u{2019}t build the composition")
        }
        try compositionVideo.insertTimeRange(CMTimeRange(start: .zero, duration: videoDuration), of: videoTrack, at: .zero)
        // The soundtrack is as long as the clip; trim any rounding overhang.
        try compositionAudio.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(audioDuration, videoDuration)), of: audioTrack, at: .zero)
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw EncodeError.writer("export unavailable")
        }
        session.metadata = try await videoAsset.load(.metadata)
        try? FileManager.default.removeItem(at: output)
        if #available(macOS 15, *) {
            try await session.export(to: output, as: .mp4)
        } else {
            session.outputURL = output
            session.outputFileType = .mp4
            await session.export()
            if let error = session.error { throw EncodeError.writer(error.localizedDescription) }
        }
    }

    static func encodeSync(_ input: Input, codec: VideoCodec, to output: URL, comment: String?,
                           cancellation: CancellationFlag? = nil) throws -> URL {
        let frameBytes = input.width * input.height * 3
        guard input.width > 0, input.height > 0, input.frames > 0, input.fps > 0 else {
            throw EncodeError.badInput("\(input.width)\u{00D7}\(input.height), \(input.frames) frames")
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: input.framesFile.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size >= frameBytes * input.frames else {
            throw EncodeError.badInput("expected \(frameBytes * input.frames) bytes, found \(size)")
        }
        let handle = try FileHandle(forReadingFrom: input.framesFile)
        defer { try? handle.close() }

        try? FileManager.default.removeItem(at: output)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        } catch {
            throw EncodeError.writer(error.localizedDescription)
        }
        let pixels = Double(input.width * input.height)
        let bitsPerPixel = codec == .hevc ? 0.25 : 0.4
        let settings: [String: Any] = [
            AVVideoCodecKey: codec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: input.width,
            AVVideoHeightKey: input.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(pixels * input.fps * bitsPerPixel),
                AVVideoExpectedSourceFrameRateKey: input.fps,
                AVVideoMaxKeyFrameIntervalKey: max(1, Int(input.fps.rounded()) * 2),
            ],
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        videoInput.expectsMediaDataInRealTime = false
        if codec == .hevc { videoInput.mediaTimeScale = CMTimeScale(input.fps * 1000) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: input.width,
            kCVPixelBufferHeightKey as String: input.height,
        ])
        guard writer.canAdd(videoInput) else { throw EncodeError.writer("can\u{2019}t add the video track") }
        writer.add(videoInput)
        if let comment {
            let item = AVMutableMetadataItem()
            // MP4 keeps iTunes-style tags (QuickTime "mdta" keys are dropped).
            item.identifier = .iTunesMetadataUserComment
            item.value = comment as NSString
            let software = AVMutableMetadataItem()
            software.identifier = .iTunesMetadataEncodingTool
            software.value = "ModelForge" as NSString
            writer.metadata = [item, software]
        }
        guard writer.startWriting() else { throw EncodeError.writer(writer.error?.localizedDescription ?? "start failed") }
        writer.startSession(atSourceTime: .zero)

        // Each frame lasts 1000 units at a timescale of fps × 1000 (exact for fractional rates too).
        let timescale = CMTimeScale((input.fps * 1000).rounded())
        for index in 0..<input.frames {
            if cancellation?.isSet == true {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: output)
                throw CancellationError()
            }
            guard let data = try handle.read(upToCount: frameBytes), data.count == frameBytes else {
                writer.cancelWriting()
                throw EncodeError.badInput("frame \(index) is incomplete")
            }
            guard let pool = adaptor.pixelBufferPool else {
                writer.cancelWriting()
                throw EncodeError.writer(writer.error?.localizedDescription ?? "no pixel buffer pool")
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { writer.cancelWriting(); throw EncodeError.writer("couldn\u{2019}t allocate a frame") }
            try fill(buffer, rgb: data, width: input.width, height: input.height)
            while !videoInput.isReadyForMoreMediaData {
                if writer.status == .failed { throw EncodeError.writer(writer.error?.localizedDescription ?? "failed") }
                usleep(2_000)
            }
            if !adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index) * 1000, timescale: timescale)) {
                let message = writer.error?.localizedDescription ?? "append failed"
                writer.cancelWriting()
                throw EncodeError.writer(message)
            }
        }
        videoInput.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw EncodeError.writer(writer.error?.localizedDescription ?? "didn\u{2019}t finish") }
        return output
    }

    /// RGB888 → BGRA8888 with vImage (fast even in debug builds).
    private static func fill(_ buffer: CVPixelBuffer, rgb: Data, width: Int, height: Int) throws {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw EncodeError.writer("frame buffer unavailable") }
        var destination = vImage_Buffer(data: base, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                        rowBytes: CVPixelBufferGetBytesPerRow(buffer))
        let status = rgb.withUnsafeBytes { raw -> vImage_Error in
            var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: raw.baseAddress!), height: vImagePixelCount(height),
                                       width: vImagePixelCount(width), rowBytes: width * 3)
            return vImageConvert_RGB888toBGRA8888(&source, nil, 255, &destination, false, vImage_Flags(kvImageNoFlags))
        }
        guard status == kvImageNoError else { throw EncodeError.writer("pixel conversion failed (\(status))") }
    }
}
