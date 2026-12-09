import Foundation

/// One song a listener wants imported: the name, and the artist when the source said who sang it.
public struct MusicImportSong: Hashable, Sendable {
    public var title: String
    public var artist: String?
    public init(title: String, artist: String? = nil) { self.title = title; self.artist = artist }
    /// What the music sources are searched with.
    public var query: String { [title, artist].compactMap { $0 }.joined(separator: " ") }
    /// What the check page shows for the wanted song.
    public var line: String { artist.map { "\(title) - \($0)" } ?? title }
}

/// A song wanted and the recording found for it, nil when no source had it.
public struct MusicImportMatch: Identifiable, Hashable, Sendable {
    public var song: MusicImportSong
    public var track: MusicTrack?
    public var id: String { song.line + "#" + (track?.id ?? "-") }
}

/// The streaming services a playlist link can come from.
public enum MusicImportPlatform: String, CaseIterable, Sendable {
    case netease, qq, kugou, kuwo, migu, qishui, appleMusic, spotify, youtubeMusic

    /// The service a link belongs to, by its host. Nil for a host that is none of them.
    public static func platform(of url: URL) -> MusicImportPlatform? {
        guard let host = url.host()?.lowercased() else { return nil }
        func on(_ domains: String...) -> Bool { domains.contains { host == $0 || host.hasSuffix("." + $0) } }
        if on("music.163.com", "163cn.tv") { return .netease }
        if on("y.qq.com") { return .qq }
        if on("kugou.com") { return .kugou }
        if on("kuwo.cn") { return .kuwo }
        if on("migu.cn") { return .migu }
        if on("qishui.com", "douyin.com", "qishui.douyin.com") { return .qishui }
        if on("music.apple.com") { return .appleMusic }
        if on("spotify.com", "spotify.link") { return .spotify }
        if on("music.youtube.com") { return .youtubeMusic }
        return nil
    }

    /// The service the pasted text links to, taking the first link in it.
    public static func platform(in text: String) -> MusicImportPlatform? {
        MusicSharedLink.url(in: text).flatMap { platform(of: $0) }
    }
}

/// Reading a pasted song list and matching its songs to the music sources.
public enum MusicPlaylistImport {
    /// Songs from pasted lines. Each line is `title - artist` (a hyphen, en or em dash, or a slash
    /// with spaces around it), `title` alone, or `title` then `artist` after a tab. Numbering such as
    /// "1." or "01 " in front, blank lines and repeated songs are dropped.
    public static func songs(inList text: String) -> [MusicImportSong] {
        var seen = Set<String>()
        var songs: [MusicImportSong] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            line = line.replacingOccurrences(of: #"^\s*\d{1,4}\s*[.、)）]\s*|^\s*0\d\s+(?=\S)"#, with: "", options: .regularExpression)
            guard !line.isEmpty else { continue }
            let song = split(line)
            guard !song.title.isEmpty else { continue }
            let key = MusicMatching.normalize(song.title) + "|" + MusicMatching.normalize(song.artist ?? "")
            if seen.insert(key).inserted { songs.append(song) }
        }
        return songs
    }

    private static func split(_ line: String) -> MusicImportSong {
        if let tab = line.firstIndex(of: "\t") {
            let title = line[..<tab].trimmingCharacters(in: .whitespaces)
            let artist = line[line.index(after: tab)...].trimmingCharacters(in: .whitespaces)
            return MusicImportSong(title: title, artist: artist.isEmpty ? nil : artist)
        }
        for divider in [" - ", " – ", " — ", " / ", "-", "–", "—"] {
            guard let range = line.range(of: divider) else { continue }
            let title = line[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            let artist = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !title.isEmpty, !artist.isEmpty else { continue }
            return MusicImportSong(title: title, artist: artist)
        }
        return MusicImportSong(title: line)
    }

    /// The recording to take for a wanted song among a search's results, nil when none is a fair
    /// answer: the title must be the song's (a version the listener did not name loses to the original).
    public static func best(for song: MusicImportSong, in results: [MusicTrack]) -> MusicTrack? {
        let ranked = MusicMatching.rank(results, query: song.query)
        guard let top = ranked.first else { return nil }
        return MusicMatching.score(top, query: song.query) >= 60 ? top : nil
    }

    /// Looks each song up and pairs it with the best result, in the list's order. `search` runs one
    /// query over the enabled sources. `progress` gets the number done so far.
    public static func match(_ songs: [MusicImportSong],
                             search: @Sendable (String) async -> [MusicTrack],
                             progress: @Sendable (Int) async -> Void = { _ in }) async -> [MusicImportMatch] {
        var matches: [MusicImportMatch] = []
        for (index, song) in songs.enumerated() {
            if Task.isCancelled { break }
            var found = best(for: song, in: await search(song.query))
            // A title with the artist glued on can miss: the title alone, judged against the artist's name.
            if found == nil, song.artist != nil {
                let loose = await search(song.title)
                found = best(for: song, in: loose.filter { track in
                    let wanted = MusicMatching.normalize(song.artist ?? "")
                    return track.artists.contains { MusicMatching.normalize($0).contains(wanted) || wanted.contains(MusicMatching.normalize($0)) }
                })
            }
            matches.append(MusicImportMatch(song: song, track: found))
            await progress(index + 1)
        }
        return matches
    }

    /// One query over every catalog at once, the way a music search does, the answers merged. A catalog
    /// that fails or is slow adds nothing.
    public static func searchSources(_ query: String, catalogs: [any MusicCatalogSource] = MusicSearchModel.defaultCatalogs()) async -> [MusicTrack] {
        var lists: [Int: [MusicTrack]] = [:]
        await withTaskGroup(of: (Int, [MusicTrack]).self) { group in
            for (index, catalog) in catalogs.enumerated() {
                group.addTask { (index, (try? await catalog.search(query, page: 1)) ?? []) }
            }
            for await (index, tracks) in group { lists[index] = tracks }
        }
        return MusicMatching.merge(catalogs.indices.map { lists[$0] ?? [] })
    }

    /// Whether the pasted text holds a web link, so it is read as a playlist link rather than a song list.
    public static func containsLink(_ text: String) -> Bool { MusicSharedLink.url(in: text) != nil }

    /// Why a link could not be read, for the page to say.
    public enum LinkError: Error, Sendable { case invalidLink }
}
