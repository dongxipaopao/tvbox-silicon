import Foundation

/// Sort expanded share videos before any display cap, without changing file IDs or folder traversal.
enum ShareEpisodeOrder {
    private struct Episode: Comparable {
        let season: Int
        let number: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.season, lhs.number) < (rhs.season, rhs.number)
        }
    }

    private static let seasonEpisode = try! NSRegularExpression(pattern: #"(?<![a-z0-9])s([0-9]+)[\s._-]*e([0-9]+)(?![a-z0-9])"#)
    private static let chineseEpisode = try! NSRegularExpression(pattern: #"第\s*([0-9]+)\s*[集话話]"#)
    private static let latinEpisode = try! NSRegularExpression(pattern: #"(?<![a-z0-9])(?:episode|ep|e)[\s._-]*([0-9]+)(?![a-z0-9])"#)
    private static let bareNumber = try! NSRegularExpression(pattern: #"^\s*([0-9]+)\s*$"#)
    private static let standaloneNumber = try! NSRegularExpression(pattern: #"(?<![a-z0-9])([0-9]+)(?![a-z0-9])"#)

    private static func episode(in filename: String) -> Episode? {
        let stem = (filename as NSString).deletingPathExtension
            .folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let range = NSRange(stem.startIndex..., in: stem)
        func number(_ result: NSTextCheckingResult, group: Int = 1) -> Int? {
            Range(result.range(at: group), in: stem).flatMap { Int(stem[$0]) }
        }
        if let match = seasonEpisode.firstMatch(in: stem, range: range),
           let season = number(match), let index = number(match, group: 2) {
            return Episode(season: season, number: index)
        }
        for pattern in [chineseEpisode, latinEpisode, bareNumber] {
            if let match = pattern.firstMatch(in: stem, range: range), let index = number(match) {
                return Episode(season: 1, number: index)
            }
        }
        // A numeric filename is unambiguous. In a title, accept a single plausible number,
        // ignoring common resolution/year labels rather than treating them as episodes.
        let candidates = standaloneNumber.matches(in: stem, range: range)
            .compactMap { number($0) }
            .filter { !(1900...2099).contains($0) && ![360, 480, 540, 576, 720, 1080, 1440, 2160, 4320].contains($0) }
        guard candidates.count == 1, let index = candidates.first else { return nil }
        return Episode(season: 1, number: index)
    }

    static func sorted<T>(_ files: [T], name: (T) -> String, id: (T) -> String) -> [T] {
        files.enumerated().map { index, file in
            let title = name(file)
            return (index: index, file: file, name: title, id: id(file), episode: episode(in: title))
        }.sorted { lhs, rhs in
            switch (lhs.episode, rhs.episode) {
            case let (a?, b?) where a != b: return a < b
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
            if !lhs.name.utf8.elementsEqual(rhs.name.utf8) { return lhs.name.utf8.lexicographicallyPrecedes(rhs.name.utf8) }
            if !lhs.id.utf8.elementsEqual(rhs.id.utf8) { return lhs.id.utf8.lexicographicallyPrecedes(rhs.id.utf8) }
            return lhs.index < rhs.index
        }.map(\.file)
    }
}
