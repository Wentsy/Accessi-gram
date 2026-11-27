import AVFoundation

enum BotVideo {
    static let limit: Int64 = 19_000_000

    static func isBot(chatID: Int64, query: (String, [String: Any]) async throws -> [String: Any]) async throws -> Bool {
        let chat = try await query("getChat", ["chat_id": chatID])
        guard let type = chat["type"] as? [String: Any],
              type["@type"] as? String == "chatTypePrivate", let userID = type["user_id"] else { return false }
        let user = try await query("getUser", ["user_id": userID])
        return (user["type"] as? [String: Any])?["@type"] as? String == "userTypeBot"
    }

    static func message(path: String, caption: [String: Any], duration: Int = 0,
                        spoiler: Bool = false, captionAbove: Bool = false) -> [String: Any] {
        let video: [String: Any] = [
            "@type": "inputVideo", "video": ["@type": "inputFileLocal", "path": path],
            "duration": duration, "width": 0, "height": 0, "supports_streaming": true,
            "start_timestamp": 0, "added_sticker_file_ids": [] as [Int]
        ]
        return ["@type": "inputMessageVideo", "video": video, "caption": caption,
                "has_spoiler": spoiler, "show_caption_above_media": captionAbove]
    }

    static func size(_ url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as! NSNumber).int64Value
    }

    static func prepare(_ source: URL) async throws -> URL {
        if source.pathExtension.lowercased() == "mp4", try size(source) <= limit { return source }
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration).seconds
        if duration.isFinite, duration > 0, try size(source) > limit,
           let output = try? await encode(source: asset, duration: duration) {
            return output
        }
        for preset in [AVAssetExportPreset1280x720, AVAssetExportPreset640x480, AVAssetExportPresetLowQuality] {
            guard let export = AVAssetExportSession(asset: asset, presetName: preset),
                  export.supportedFileTypes.contains(.mp4) else { continue }
            let output = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
            export.outputURL = output
            export.outputFileType = .mp4
            export.shouldOptimizeForNetworkUse = true
            export.fileLengthLimit = limit - 250_000
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                export.exportAsynchronously { done.resume() }
            }
            if export.status == .completed, let bytes = try? size(output), bytes > 0, bytes <= limit,
               let length = try? await AVURLAsset(url: output).load(.duration),
               length.seconds + 0.1 >= duration { return output }
            try? FileManager.default.removeItem(at: output)
        }
        throw NSError(domain: "BotVideo", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "無法將完整影片壓到 19 MB 以內，請縮短影片後再傳送。"
        ])
    }
    private static func encode(source: AVAsset, duration: Double) async throws -> URL {
        let failure = NSError(domain: "BotVideo", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "影片編碼失敗"
        ])
        guard let track = try await source.loadTracks(withMediaType: .video).first else { throw failure }
        let audio = try await source.loadTracks(withMediaType: .audio).first
        let bitBudget = Double(limit) * 8 * 0.92 / duration
        let audioRate = min(96_000, max(32_000, Int(bitBudget * 0.15)))
        let videoRate = Int(bitBudget) - (audio == nil ? 0 : audioRate)
        guard videoRate >= 40_000 else { throw failure }

        let transform = try await track.load(.preferredTransform)
        let naturalSize = try await track.load(.naturalSize)
        let bounds = CGRect(origin: .zero, size: naturalSize).applying(transform).standardized
        let longest: CGFloat = videoRate >= 800_000 ? 1280 : (videoRate >= 280_000 ? 854 : 480)
        let scale = min(1, longest / max(bounds.width, bounds.height))
        let width = max(2, Int(bounds.width * scale) / 2 * 2)
        let height = max(2, Int(bounds.height * scale) / 2 * 2)
        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: width, height: height)
        let fps = try await track.load(.nominalFrameRate)
        composition.frameDuration = CMTime(value: 1, timescale: Int32(max(1, min(fps > 0 ? fps.rounded() : 24, videoRate < 280_000 ? 15 : 30))))
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(transform.concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
            .concatenating(CGAffineTransform(scaleX: CGFloat(width) / bounds.width, y: CGFloat(height) / bounds.height)), at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: try await source.load(.duration))
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: url) } }
        let reader = try AVAssetReader(asset: source)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let videoOut = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        videoOut.videoComposition = composition
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: videoRate]
        ])
        var streams: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(videoOut, videoIn)]
        if let audio {
            let audioOut = AVAssetReaderTrackOutput(track: audio, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 1,
                AVSampleRateKey: 44_100, AVEncoderBitRateKey: audioRate
            ])
            streams.append((audioOut, audioIn))
        }
        for (output, input) in streams {
            guard reader.canAdd(output), writer.canAdd(input) else { throw failure }
            output.alwaysCopiesSampleData = false
            reader.add(output)
            writer.add(input)
        }
        guard writer.startWriting(), reader.startReading() else { throw failure }
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        writer.startSession(atSourceTime: .zero)
        while !streams.isEmpty {
            guard writer.status == .writing, reader.status != .failed else { throw failure }
            var advanced = false
            for index in streams.indices.reversed() {
                let (output, input) = streams[index]
                guard input.isReadyForMoreMediaData else { continue }
                if let sample = output.copyNextSampleBuffer() {
                    guard input.append(sample) else { throw failure }
                } else {
                    input.markAsFinished()
                    streams.remove(at: index)
                }
                advanced = true
            }
            if !advanced { try await Task.sleep(nanoseconds: 3_000_000) }
        }
        await writer.finishWriting()
        guard reader.status == .completed, writer.status == .completed, try size(url) <= limit else { throw failure }
        let actual = try await AVURLAsset(url: url).load(.duration)
        guard actual.seconds + 0.1 >= duration else { throw failure }
        keep = true
        return url
    }

}
