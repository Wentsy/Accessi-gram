import Foundation
#if canImport(UIKit)
import UIKit
#endif

// Keep the script boundaries consistent with Accessibilibili's stable release.
enum VoiceOverLanguageLabel {
    private static let han = try! NSRegularExpression(pattern: #"[\u3400-\u9fff]"#)
    private static let scripts = try! NSRegularExpression(pattern:
        #"([\u3041-\u3096\u3099-\u309f\u30a1-\u30fa\u30fc-\u30ff\uff66-\uff9f]+)"# +
        #"|([\u1100-\u11ff\u3131-\u318e\uac00-\ud7a3]+)"# +
        #"|([А-Яа-яЁё]+)|([\u0e01-\u0e3a\u0e40-\u0e4e]+)|([\u0386-\u03ce\u1f00-\u1fff]+)"#
    )
    private static let prefix = try! NSRegularExpression(
        pattern: #"(?:^|[\s，。：、（「【_-])([\u3400-\u9fff]{1,2})$"#
    )
    private static let boundary = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "，。：、）」】!?！？_-"))
    private static let languages = ["ja-JP", "ko-KR", "ru-RU", "th-TH", "el-GR"]

    static func ranges(in text: String) -> [(range: NSRange, language: String)] {
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        guard han.firstMatch(in: text, range: whole) != nil else { return [] }
        let matches = scripts.matches(in: text, range: whole)
        guard !matches.isEmpty else { return [] }
        var result: [(NSRange, String)] = []
        var cursor = 0
        for match in matches {
            guard let index = languages.indices.first(where: {
                match.range(at: $0 + 1).location != NSNotFound
            }) else { continue }
            var start = match.range.location
            let end = NSMaxRange(match.range)
            let delimited = end == ns.length ||
                UnicodeScalar(ns.character(at: end)).map { boundary.contains($0) } == true
            if index == 0 && start > cursor && delimited {
                let leftStart = max(0, start - 3)
                let left = ns.substring(with: NSRange(location: leftStart, length: start - leftStart))
                let leftRange = NSRange(location: 0, length: (left as NSString).length)
                if let prefixMatch = prefix.firstMatch(in: left, range: leftRange) {
                    start = max(cursor, start - prefixMatch.range(at: 1).length)
                }
            }
            if start > cursor {
                result.append((NSRange(location: cursor, length: start - cursor), "zh-TW"))
            }
            result.append((NSRange(location: start, length: end - start), languages[index]))
            cursor = end
        }
        if cursor < ns.length {
            result.append((NSRange(location: cursor, length: ns.length - cursor), "zh-TW"))
        }
        return result
    }

    #if canImport(UIKit)
    static func attributed(_ text: String) -> NSAttributedString {
        let label = NSMutableAttributedString(string: text)
        for span in ranges(in: text) {
            label.addAttribute(.accessibilitySpeechLanguage, value: span.language as NSString, range: span.range)
        }
        return label
    }
    #endif
}
