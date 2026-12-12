import Foundation

extension NeteaseMusicCatalog: MusicCollectionSource {
    /// NetEase's own search: albums and playlists, which GD Studio's API does not search. Not
    /// counted against GD's budget.
    public func searchCollections(_ query: String, kind: MusicCollection.Kind, page: Int) async throws -> [MusicCollection] {
        let url = MusicHTTP.url("https://music.163.com/api/search/get/web", [
            ("s", query), ("type", kind == .album ? "10" : "1000"), ("limit", String(Self.pageSize)), ("offset", String((page - 1) * Self.pageSize)),
        ])
        return Self.parseCollections(try await neteaseJSON(url), kind: kind)
    }

    public func tracks(of collection: MusicCollection) async throws -> [MusicTrack] {
        switch collection.kind {
        case .album:
            let json = try await neteaseJSON(URL(string: "https://music.163.com/api/v1/album/\(collection.collectionID)")!)
            return (json["songs"]?.array ?? json[path: "album", "songs"]?.array ?? []).compactMap(Self.track)
        case .playlist:
            return try await fullPlaylist(id: collection.collectionID).tracks
        }
    }

    /// The playlist endpoint lists the complete public order as IDs, but expands only some songs.
    /// Hydrate the remaining metadata in bounded serial batches, never a preview-sized prefix.
    func fullPlaylist(id: String) async throws -> (collection: MusicCollection, tracks: [MusicTrack]) {
        let json = try await neteaseJSON(MusicHTTP.url("https://music.163.com/api/v6/playlist/detail", [("id", id), ("n", "1")]))
        guard let payload = json["playlist"], let parsed = Self.playlist(payload) else {
            throw MusicProviderError.invalidResponse("NetEase playlist missing")
        }
        var collection = parsed
        let initial = (payload["tracks"]?.array ?? []).compactMap(Self.track)
        let reported = payload["trackCount"]?.int
        let rawIDs: [String]
        if let explicitIDs = payload["trackIds"]?.array?.compactMap({ $0["id"]?.string }), !explicitIDs.isEmpty {
            // trackIds is the playlist's own order. The trackCount counter lags the owner's edits by a
            // few, so it never gates the import; only a list under half the reported size is a broken
            // (preview or truncated) response. Every accepted mismatch stays visible instead of
            // passing as the full list: reportedTrackCount keeps the source's number next to the
            // saved one, and small lists are never rescued by a tolerance window.
            if let reported, explicitIDs.count < reported / 2 {
                throw MusicProviderError.invalidResponse("NetEase playlist ID list incomplete")
            }
            rawIDs = explicitIDs
        } else {
            // Without trackIds the hydrated rows are only a preview: accept them as the list only
            // when they are the whole list, never as a guess at it.
            let initialIDs = initial.compactMap { $0.ids[.netease] }
            guard let reported, initialIDs.count == reported else {
                throw MusicProviderError.invalidResponse("NetEase playlist ID list incomplete")
            }
            rawIDs = initialIDs
        }
        var seen = Set<String>()
        let order = rawIDs.filter { !$0.isEmpty && seen.insert($0).inserted }
        var byID: [String: MusicTrack] = [:]
        for track in initial { if let id = track.ids[.netease] { byID[id] = track } }
        let missing = order.filter { byID[$0] == nil }
        for start in stride(from: 0, to: missing.count, by: 200) {
            try Task.checkCancellation()
            let ids = missing[start..<min(missing.count, start + 200)]
            let url = MusicHTTP.url("https://music.163.com/api/song/detail/", [("ids", "[" + ids.joined(separator: ",") + "]")])
            let details = try await neteaseJSON(url)
            for track in (details["songs"]?.array ?? []).compactMap(Self.track) {
                if let id = track.ids[.netease] { byID[id] = track }
            }
        }
        // IDs the source no longer expands (songs deleted or locked at the source) drop out of the
        // saved copy instead of failing the whole import; the saved count is what was actually kept.
        let tracks = order.compactMap { byID[$0] }
        collection.trackCount = tracks.count
        // The source's own number is kept beside the saved one whenever they disagree, so no display
        // presents a partial copy as complete.
        if let reported, reported != tracks.count {
            collection.reportedTrackCount = reported
        } else if reported == nil, order.count != tracks.count {
            collection.reportedTrackCount = order.count
        }
        return (collection, tracks)
    }

    func neteaseJSON(_ url: URL) async throws -> JSONValue {
        let request = MusicHTTP.request(url, timeout: Self.timeout, headers: ["Referer": "https://music.163.com/"])
        let json = try await MusicHTTP.json(transport, request, timeout: Self.timeout)
        if let code = json["code"]?.int, code != 200 { throw MusicProviderError.invalidResponse("NetEase code \(code)") }
        return json
    }

    static func parseCollections(_ json: JSONValue, kind: MusicCollection.Kind) -> [MusicCollection] {
        switch kind {
        case .album: (json[path: "result", "albums"]?.array ?? []).compactMap(album)
        case .playlist: (json[path: "result", "playlists"]?.array ?? []).compactMap(playlist)
        }
    }

    /// An album as search results and new releases list it.
    static func album(_ album: JSONValue) -> MusicCollection? {
        guard let id = album["id"]?.string, let name = album["name"]?.string else { return nil }
        let year = album["publishTime"]?.double.map { Date(timeIntervalSince1970: $0 / 1000).formatted(.dateTime.year()) }
        return MusicCollection(kind: .album, platform: .netease, collectionID: id, title: name,
                               subtitle: album[path: "artist", "name"]?.string,
                               artwork: album["picUrl"]?.string.flatMap { URL(string: $0 + "?param=300y300") },
                               trackCount: album["size"]?.int, year: year)
    }

    /// A playlist as search results, charts and recommendations list it (recommendations name the cover `picUrl`).
    static func playlist(_ list: JSONValue) -> MusicCollection? {
        guard let id = list["id"]?.string, let name = list["name"]?.string else { return nil }
        // Cover URLs carry watermark parameters; the plain image is enough.
        let cover = (list["coverImgUrl"]?.string ?? list["picUrl"]?.string).map { $0.components(separatedBy: "?")[0] + "?param=300y300" }
        return MusicCollection(kind: .playlist, platform: .netease, collectionID: id, title: name,
                               subtitle: list[path: "creator", "nickname"]?.string, artwork: cover.flatMap(URL.init(string:)),
                               trackCount: list["trackCount"]?.int)
    }
}
