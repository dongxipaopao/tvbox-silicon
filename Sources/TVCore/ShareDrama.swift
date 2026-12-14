import Foundation

/// Only group files with a plausible title: a marked filename or a descriptive folder.
/// Numeric folders, quality labels and generic wrappers are not show names.
enum ShareDrama {
    private static let marker = try! NSRegularExpression(pattern: #"^(.*?)(?:第\s*[0-9０-９]+\s*[集话話]|(?<![a-z0-9])(?:s[0-9]+[ ._-]*e|episode[ ._-]*|ep[ ._-]*|e)[0-9]+(?![a-z0-9]))"#, options: .caseInsensitive)
    private static let generic = try! NSRegularExpression(pattern: #"^(?:[0-9]+|[0-9]+[kp]|s[0-9]+|season\s*[0-9]+|第?[0-9一二三四五六七八九十]+季|全集|合集|短剧合集|短劇合集|视频|影片|正片|完结|资源|默认|未分类)$"#, options: .caseInsensitive)
    private static let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "._-—–·:：[]【】《》()（）"))

    static func title(filename: String, folders: [String]) -> String? {
        let stem = (filename as NSString).deletingPathExtension
        if let m = marker.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
           let prefix = Range(m.range(at: 1), in: stem), let title = validatedTitle(String(stem[prefix])) { return title }
        return folders.reversed().compactMap(validatedTitle).first
    }

    static func validatedTitle(_ input: String) -> String? {
        let title = input.trimmingCharacters(in: edges).precomposedStringWithCanonicalMapping
        guard !title.isEmpty, title.count <= 100, title.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let normalized = title.folding(options: .widthInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        guard generic.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) == nil else { return nil }
        return title
    }

    // File IDs and share credentials stay in the existing address; display metadata is separate.
    static let metadataKey = "xiplayer_share_drama_titles"

    static func add(_ title: String?, for address: String, to fields: inout [String: JSONValue]) {
        guard let title else { return }
        var metadata = fields[metadataKey]?.object ?? [:]
        metadata[address] = .string(title)
        fields[metadataKey] = .object(metadata)
    }
}

/// Keeps the original file addresses and display order. Files without a reliable title stay available under Other.
public struct EpisodeDramaGroup: Identifiable, Sendable {
    public let title: String?
    public let episodes: [Episode]
    public var id: String { title.map { "drama:" + $0 } ?? "other" }
    public var label: String { title ?? L10n.text("Other videos") }

    public static func groups(in episodes: [Episode]) -> [Self] {
        var named: [String: [Episode]] = [:]
        var other: [Episode] = []
        for episode in episodes {
            if let title = episode.dramaTitle { named[title, default: []].append(episode) }
            else { other.append(episode) }
        }
        guard named.count > 1 else { return [] }
        let groups = named.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            .map { Self(title: $0, episodes: ShareEpisodeOrder.sorted(named[$0] ?? [], name: \.name, id: \.address)) }
        return other.isEmpty ? groups : groups + [Self(title: nil, episodes: other)]
    }
}
