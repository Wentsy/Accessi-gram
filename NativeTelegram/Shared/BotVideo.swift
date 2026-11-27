import AVFoundation

enum BotVideo {
    static let limit: Int64 = 30_000_000

    static func isBot(chatID: Int64, query: (String, [String: Any]) async throws -> [String: Any]) async throws -> Bool {
        let chat = try await query("getChat", ["chat_id": chatID])
        guard let type = chat["type"] as? [String: Any],
              type["@type"] as? String == "chatTypePrivate", let userID = type["user_id"] else { return false }
        let user = try await query("getUser", ["user_id": userID])
        return (user["type"] as? [String: Any])?["@type"] as? String == "userTypeBot"
    }

    static func size(_ url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as! NSNumber).int64Value
    }

    static func prepare(_ source: URL) async throws -> URL {
        if source.pathExtension.lowercased() == "mp4", try size(source) <= limit { return source }
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration).seconds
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
            NSLocalizedDescriptionKey: "無法將完整影片壓到 30 MB 以內，請縮短影片後再傳送。"
        ])
    }
}
