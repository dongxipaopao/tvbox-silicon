import Foundation

/// The music section of a subscription backup: liked songs, albums, playlists and artists, My
/// Playlists (imported ones with their source), LX sources and music extensions.
///
/// Secrets boundary: a third-party script can embed credentials, and an origin address can carry
/// them in a query, so neither the script text nor any address outside a short public-host allowlist ever enters the file. A
/// source or extension restores as metadata only, always off, and the restore screen names what
/// arrived; nothing from a backup runs or downloads until the listener turns it on, and turning one
/// on re-fetches its script from its address the way the app already does. Sources built into the
/// app (bundled or built-in ids) restore with the app's own copy of their script, never the file's.
public struct MusicBackup: Codable, Equatable, Sendable {
    /// An LX subscription source as metadata: who it is and where it came from, never its script.
    public struct LXItem: Codable, Equatable, Sendable {
        public var id: String
        public var info: LXSourceInfo
        /// The plain address it can be re-fetched from; nil when its address carried anything beyond
        /// a path (query, fragment, credentials), which a restore reports as needs-re-adding.
        public var origin: URL?
        public var enabled: Bool
        public var added: Date
        public init(id: String, info: LXSourceInfo, origin: URL?, enabled: Bool, added: Date) {
            self.id = id; self.info = info; self.origin = origin; self.enabled = enabled; self.added = added
        }
    }

    /// A music extension as metadata, under the same rules as an LXItem.
    public struct ExtensionItem: Codable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var summary: String
        public var version: String
        public var author: String
        public var origin: URL?
        public var enabled: Bool
        public var added: Date
        public init(id: String, name: String, summary: String, version: String, author: String,
                    origin: URL?, enabled: Bool, added: Date) {
            self.id = id; self.name = name; self.summary = summary; self.version = version; self.author = author
            self.origin = origin; self.enabled = enabled; self.added = added
        }
    }

    public var likedSongs: [MusicTrack] = []
    public var likedCollections: [MusicCollection] = []
    public var likedArtists: [FavoriteArtist] = []
    /// My Playlists, newest first; imported ones carry their source.
    public var playlists: [MusicPlaylist] = []
    public var lxSources: [LXItem] = []
    public var extensions: [ExtensionItem] = []

    public init() {}

    public var isEmpty: Bool {
        likedSongs.isEmpty && likedCollections.isEmpty && likedArtists.isEmpty
            && playlists.isEmpty && lxSources.isEmpty && extensions.isEmpty
    }

    /// The address a script may be re-fetched from. Only a plain https URL on a host that is
    /// clearly a public code host is kept: a path, a port or a private host can carry credentials
    /// or private information just as a query can, so anything else travels as metadata alone and
    /// the restore says to add the source again.
    static let publicOriginHosts: Set<String> = [
        "raw.githubusercontent.com", "github.com", "gitee.com",
        "cdn.jsdelivr.net", "fastly.jsdelivr.net", "testingcf.jsdelivr.net",
    ]
    public static func sanitizedOrigin(_ url: URL?) -> URL? {
        guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https",
              let host = parts.host?.lowercased(),
              publicOriginHosts.contains(host) || host.hasSuffix(".github.io"),
              parts.port == nil, parts.query == nil, parts.fragment == nil,
              parts.user == nil, parts.password == nil,
              !parts.path.contains("@"), !parts.path.contains(":") else { return nil }
        return url
    }

    /// The music the device holds, as one backup section. Metadata only for scripts' owners.
    @MainActor public static func capture(favorites: Favorites, playlists: MusicPlaylists,
                                          lx: LXSourceLibrary, extensions: MusicExtensionLibrary) -> MusicBackup {
        var music = MusicBackup()
        music.likedSongs = favorites.musicTracks
        music.likedCollections = favorites.musicCollections
        music.likedArtists = favorites.favoriteArtists
        music.playlists = playlists.playlists
        music.lxSources = lx.sources.map {
            LXItem(id: $0.id, info: $0.info, origin: sanitizedOrigin($0.origin), enabled: $0.enabled, added: $0.added)
        }
        music.extensions = extensions.extensions.map {
            ExtensionItem(id: $0.id, name: $0.name, summary: $0.summary, version: $0.version, author: $0.author,
                          origin: sanitizedOrigin($0.origin), enabled: $0.enabled, added: $0.added)
        }
        return music
    }

    // MARK: - Merge (pure, tested)

    /// Liked songs: the device's list keeps its order; songs the backup has and the device does not
    /// join at the old end, in the backup's order. Nothing is removed.
    public static func mergedLikedSongs(current: [MusicTrack], backup: [MusicTrack]) -> [MusicTrack] {
        var seen = Set(current.map(\.id))
        return current + backup.reversed().filter { seen.insert($0.id).inserted }.reversed()
    }

    /// Liked albums and playlists, by collection id.
    public static func mergedCollections(current: [MusicCollection], backup: [MusicCollection]) -> [MusicCollection] {
        var seen = Set(current.map(\.id))
        return current + backup.reversed().filter { seen.insert($0.id).inserted }.reversed()
    }

    /// Liked artists, by name.
    public static func mergedArtists(current: [FavoriteArtist], backup: [FavoriteArtist]) -> [FavoriteArtist] {
        var seen = Set(current.map(\.name))
        return current + backup.reversed().filter { seen.insert($0.name).inserted }.reversed()
    }

    /// My Playlists, given the device's current list: a playlist already here keeps the local copy
    /// untouched (by id, or an imported one by its source), the rest join at the old end in the
    /// backup's order. Returns the merged list and how many joined.
    public static func mergedPlaylists(current: [MusicPlaylist], backup: [MusicPlaylist]) -> (list: [MusicPlaylist], added: Int) {
        var ids = Set(current.map(\.id))
        var sources = Set(current.compactMap { $0.source?.id })
        var joined: [MusicPlaylist] = []
        for list in backup where !ids.contains(list.id) && !(list.source.map { sources.contains($0.id) } ?? false) {
            ids.insert(list.id)
            if let source = list.source { sources.insert(source.id) }
            joined.append(list)
        }
        return (current + joined, joined.count)
    }
}
