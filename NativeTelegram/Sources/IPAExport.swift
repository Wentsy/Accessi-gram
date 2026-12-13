import Foundation

enum IPAExport {
    static func filename(original: String, source: URL) -> String? {
        let name = (original as NSString).lastPathComponent
        guard (name as NSString).pathExtension.lowercased() == "ipa" ||
              source.pathExtension.lowercased() == "ipa" else { return nil }
        let stem = (name as NSString).deletingPathExtension
            .components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        return (stem.isEmpty || stem.utf8.count > 240 ? "Attachment" : stem) + ".ipa"
    }

    // Keep the file available after the share sheet closes. The receiving
    // app may only read it when it becomes active.
    static func prepare(source: URL, name: String) throws -> URL {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("IPAExports", isDirectory: true)
        MediaCache.prune(root) { UUID(uuidString: $0.lastPathComponent) != nil }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(name, isDirectory: false)
        do {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
            let info = try source.resourceValues(forKeys: keys)
            guard info.isRegularFile == true, (info.fileSize ?? 0) > 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try manager.copyItem(at: source, to: target)
            guard try target.resourceValues(forKeys: keys).fileSize == info.fileSize else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return target
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }
}
