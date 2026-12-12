import Foundation

/// The music section of a subscription backup: liked songs, albums, playlists and artists, My
/// Playlists (imported ones with their source), LX sources and music extensions.
///
/// Secrets boundary: a third-party script can embed credentials, and an origin address can carry
/// them in a query, so neither the script text nor any address outside the app's own reviewed built-in origins ever enters the file. A
/// source or extension restores as metadata only, always off, and the restore screen reports what
/// arrived. Restore does not write script files, fetch scripts, or start a source.
public struct MusicBackup: Codable, Equatable, Sendable {
    /// An LX subscription source as metadata: who it is and where it came from, never its script.
    public struct LXItem: Codable, Equatable, Sendable {
        public var id: String
        public var info: LXSourceInfo
        /// An exact app-reviewed origin, or nil; restored without an address if omitted.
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
    public var omittedMusicItems: Int?

    public init() {}

    public var isEmpty: Bool {
        likedSongs.isEmpty && likedCollections.isEmpty && likedArtists.isEmpty
            && playlists.isEmpty && lxSources.isEmpty && extensions.isEmpty && (omittedMusicItems ?? 0) == 0
    }

    /// A source address may travel only when it is one the app itself ships and has reviewed: the
    /// built-in sources' origins, matched exactly. A public host does not make a path public - a
    /// private repo path or a path token is still private - so every user-entered address restores
    /// as metadata alone and the restore says to add the source again.
    static let reviewedPublicOrigins: Set<String> = Set(LXBuiltInSource.all.compactMap { $0.origin?.absoluteString })
    public static func sanitizedOrigin(_ url: URL?) -> URL? {
        guard let url, reviewedPublicOrigins.contains(url.absoluteString) else { return nil }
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
        return music.portable()
    }

    // Never serialize a source model (which can contain play addresses, share links, credentials
    // and runtime text). Project at export AND again after decoding someone else's backup.
    public func portable() -> MusicBackup {
        var result = MusicBackup()
        // Preserve the warning when a sanitized file is read back without counting omissions twice.
        var omitted = min(max(omittedMusicItems ?? 0, 0), 1_000_000)
        func portableTrack(_ track: MusicTrack) -> MusicTrack? {
            guard track.source == nil else { omitted += 1; return nil }
            let ids = track.ids.filter { $0.key != .ext && Self.isCatalogID($0.value) }
            guard !ids.isEmpty else { omitted += 1; return nil }
            var sanitized = track
            sanitized.ids = ids
            // Preserve the primary ID for normal multi-catalog tracks. Never keep an arbitrary ID.
            if !ids.contains(where: { track.id == $0.key.rawValue + ":" + $0.value }) {
                guard let platform = MusicPlatform.allCases.first(where: { ids[$0] != nil }), let key = ids[platform] else { return nil }
                sanitized.id = platform.rawValue + ":" + key
            }
            sanitized.artwork = nil
            sanitized.evidence = []
            return sanitized
        }
        func portableCollection(_ collection: MusicCollection) -> MusicCollection? {
            let knownChart = collection.platform == .qq && collection.kind == .playlist &&
                collection.collectionID.hasPrefix(QQMusicCatalog.chartPrefix) &&
                UInt64(collection.collectionID.dropFirst(QQMusicCatalog.chartPrefix.count)) != nil
            guard collection.platform != .ext, Self.isCatalogID(collection.collectionID) || knownChart else {
                omitted += 1
                return nil
            }
            var sanitized = collection
            sanitized.artwork = nil // also removes private share URLs carried in a cover field
            return sanitized
        }
        result.likedSongs = likedSongs.compactMap(portableTrack)
        result.likedCollections = likedCollections.compactMap(portableCollection)
        result.likedArtists = likedArtists.map { FavoriteArtist(name: $0.name) }
        result.playlists = playlists.compactMap { item in
            guard UUID(uuidString: item.id) != nil else { omitted += 1; return nil }
            var sanitized = item
            sanitized.tracks = item.tracks.compactMap(portableTrack)
            sanitized.source = item.source.flatMap(portableCollection)
            sanitized.removedFromSource = item.removedFromSource.filter(Self.isCatalogTrackID)
            return sanitized
        }
        result.lxSources = lxSources.compactMap { item in
            let builtin = LXBuiltInSource.all.first { $0.id == item.id }
            let bundled = item.id == LXSourceLibrary.bundledID
            guard builtin != nil || bundled || UUID(uuidString: item.id) != nil else { omitted += 1; return nil }
            // Script header fields are external strings and may embed private URLs or keys.
            let name = builtin?.name ?? (bundled ? "独家音源" : "LX Music")
            return LXItem(id: item.id, info: LXSourceInfo(name: name), origin: Self.sanitizedOrigin(item.origin),
                          enabled: false, added: item.added)
        }
        result.extensions = extensions.compactMap { item in
            guard UUID(uuidString: item.id) != nil else { omitted += 1; return nil }
            return ExtensionItem(id: item.id, name: "Music Extension", summary: "", version: "", author: "",
                                 origin: Self.sanitizedOrigin(item.origin), enabled: false, added: item.added)
        }
        result.omittedMusicItems = omitted > 0 ? min(omitted, 1_000_000) : nil
        return result
    }

    private static func isCatalogID(_ value: String) -> Bool {
        let bytes = value.utf8
        return (1...128).contains(bytes.count) && bytes.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func isCatalogTrackID(_ value: String) -> Bool {
        let parts = value.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let platform = MusicPlatform(rawValue: String(parts[0])), platform != .ext else { return false }
        return isCatalogID(String(parts[1]))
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
