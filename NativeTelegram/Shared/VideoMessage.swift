import Foundation

// Common TDLib video payload for the app and share extension.
enum VideoMessage {
    static func content(path: String, caption: [String: Any], duration: Int = 0,
                        spoiler: Bool = false, captionAbove: Bool = false) -> [String: Any] {
        let video: [String: Any] = [
            "@type": "inputVideo", "video": ["@type": "inputFileLocal", "path": path],
            "duration": duration, "width": 0, "height": 0, "supports_streaming": true,
            "start_timestamp": 0, "added_sticker_file_ids": [] as [Int]
        ]
        return ["@type": "inputMessageVideo", "video": video, "caption": caption,
                "has_spoiler": spoiler, "show_caption_above_media": captionAbove]
    }
}
