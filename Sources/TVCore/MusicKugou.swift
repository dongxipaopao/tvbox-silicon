import Foundation

/// Kugou's mobile search, as its own apps ask it. GD Studio's API, which answers NetEase searches
/// here, lists no Kugou source (its docs, 2026-12-03), and Kugou's signed app endpoints need a
/// device signature, so the anonymous search its mobile CDN answers is the one this catalog asks.
/// A Kugou song's ID is its hash, which the LX Music sources' kg channels look up.
public struct KugouMusicCatalog: MusicCatalogSource {
    public let platform = MusicPlatform.kugou
    let transport: MusicTransport
    static let pageSize = 20
    static let timeout: TimeInterval = 6
    public init(transport: MusicTransport = URLSessionMusicTransport()) { self.transport = transport }

    public func search(_ query: String, page: Int) async throws -> [MusicTrack] {
        let url = MusicHTTP.url("https://mobilecdn.kugou.com/api/v3/search/song", [
            ("format", "json"), ("keyword", query), ("page", String(page)),
            ("pagesize", String(Self.pageSize)), ("showtype", "1"),
        ])
        return try Self.parse(try await MusicHTTP.json(transport, MusicHTTP.request(url, timeout: Self.timeout), timeout: Self.timeout))
    }

    static func parse(_ json: JSONValue) throws -> [MusicTrack] {
        guard json["status"]?.int == 1 else {
            throw MusicProviderError.invalidResponse("Kugou search status \(json["status"]?.string ?? "-")")
        }
        return (json[path: "data", "info"]?.array ?? []).compactMap(track)
    }

    static func track(_ song: JSONValue) -> MusicTrack? {
        guard let hash = song["hash"]?.string, !hash.isEmpty else { return nil }
        var title = song["songname"]?.string.map(MusicText.plain) ?? ""
        var artists = song["singername"]?.string.map(splitArtists) ?? []
        // Older answers name the song only in "filename", as "artist - title".
        if title.isEmpty, let filename = song["filename"]?.string.map(MusicText.plain), !filename.isEmpty {
            let parts = filename.components(separatedBy: " - ")
            if parts.count > 1 {
                if artists.isEmpty { artists = splitArtists(parts[0]) }
                title = parts.dropFirst().joined(separator: " - ")
            } else { title = filename }
        }
        guard !title.isEmpty else { return nil }
        return MusicTrack(platform: .kugou, songID: hash, title: title, artists: artists,
                          album: song["album_name"]?.string.map(MusicText.plain), duration: song["duration"]?.double)
    }

    /// "周杰伦、费玉清": Kugou joins a song's artists with "、".
    private static func splitArtists(_ text: String) -> [String] {
        MusicText.plain(text).components(separatedBy: "、").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}
