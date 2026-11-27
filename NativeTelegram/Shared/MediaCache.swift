import Foundation

enum MediaCache {
    static func configure(sizeMiB: Int, send: (String, [String: Any]) -> Void) {
        for (name, value) in [("storage_max_files_size", sizeMiB * 1024),
                              ("storage_max_time_from_last_access", 7 * 86400)] {
            send("setOption", ["name": name, "value": ["@type": "optionValueInteger", "value": value]])
        }
        send("setOption", ["name": "use_storage_optimizer",
                           "value": ["@type": "optionValueBoolean", "value": true]])
    }

    static func prune(_ directory: URL, matching: (URL) -> Bool) {
        let key = URLResourceKey.contentModificationDateKey
        let cutoff = Date().addingTimeInterval(-7 * 86400)
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [key], options: [.skipsHiddenFiles])) ?? []
        for url in entries where matching(url) {
            if let date = try? url.resourceValues(forKeys: [key]).contentModificationDate, date < cutoff {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
