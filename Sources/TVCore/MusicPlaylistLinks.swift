import Foundation

/// A playlist read from a share link: its name and the songs in it.
public struct MusicImportedList: Sendable {
    public var name: String
    public var songs: [MusicImportSong]
}

/// Reads a playlist's songs from a streaming service's share link, anonymously (no sign-in, no cookies of the
/// listener's). Any failure reads as an invalid link: the services change their pages without notice.
public enum MusicPlaylistLinks {
    static let limit = MusicCollections.trackLimit

    public static func read(_ text: String) async throws -> MusicImportedList {
        guard var url = MusicSharedLink.url(in: text), let platform = MusicImportPlatform.platform(of: url) else {
            throw MusicPlaylistImport.LinkError.invalidLink
        }
        do {
            let list: MusicImportedList?
            switch platform {
            case .netease: list = try await netease(text)
            case .qq: url = await resolved(url); list = try await qq(url)
            case .kugou: url = await resolved(url); list = try await kugou(url)
            case .kuwo: list = try await kuwo(await resolved(url))
            case .migu: list = try await migu(await resolved(url))
            case .qishui: list = try await qishui(await resolved(url))
            case .appleMusic: list = try await appleMusic(url)
            case .spotify: list = try await spotify(await resolved(url))
            case .youtubeMusic: list = try await youtube(url)
            }
            guard let list, !list.songs.isEmpty else { throw MusicPlaylistImport.LinkError.invalidLink }
            return MusicImportedList(name: list.name, songs: Array(list.songs.prefix(limit)))
        } catch {
            throw MusicPlaylistImport.LinkError.invalidLink
        }
    }

    // MARK: - Pieces

    /// Where a short link leads, the link itself when it leads nowhere new.
    static func resolved(_ url: URL) async -> URL { await MusicSharedLink.follow(url) ?? url }

    static func page(_ url: URL, headers: [String: String] = [:]) async throws -> String {
        let (data, response) = try await URLSession.shared.data(for: MusicHTTP.request(url, timeout: 20, headers: headers))
        guard (response as? HTTPURLResponse)?.statusCode ?? 0 < 400, data.count < 8_000_000 else { throw MusicPlaylistImport.LinkError.invalidLink }
        return String(decoding: data, as: UTF8.self)
    }

    static func object(_ text: String) -> Any? { try? JSONSerialization.jsonObject(with: Data(text.utf8)) }

    /// The text between two markers, for pulling JSON out of a page.
    static func between(_ text: String, _ start: String, _ end: String) -> String? {
        guard let a = text.range(of: start), let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return nil }
        return String(text[a.upperBound..<b.lowerBound])
    }

    /// The first number after `key=` or `key/` in a link.
    static func number(in url: URL, keys: [String]) -> String? {
        let whole = url.absoluteString
        for key in keys {
            if let match = whole.range(of: "\(key)[=/]\\w+", options: .regularExpression) {
                return String(whole[match].dropFirst(key.count + 1))
            }
        }
        return nil
    }

    static func songs(_ tracks: [MusicTrack]) -> [MusicImportSong] {
        tracks.map { MusicImportSong(title: $0.title, artist: $0.artists.first) }
    }

    // MARK: - Services with a catalog in the app

    static func netease(_ text: String) async throws -> MusicImportedList? {
        guard let collection = await MusicSharedLink.neteasePlaylist(in: text) else { return nil }
        let tracks = try await NeteaseMusicCatalog().tracks(of: collection)
        return MusicImportedList(name: collection.title, songs: songs(tracks))
    }

    static func qq(_ url: URL) async throws -> MusicImportedList? {
        guard let id = number(in: url, keys: ["playlist", "id", "disstid"]), Int(id) != nil else { return nil }
        let collection = MusicCollection(kind: .playlist, platform: .qq, collectionID: id, title: "")
        let tracks = try await QQMusicCatalog().tracks(of: collection)
        return MusicImportedList(name: "", songs: songs(tracks))
    }

    // MARK: - Services read from their public endpoints

    static func kugou(_ url: URL) async throws -> MusicImportedList? {
        let whole = url.absoluteString
        guard let id = number(in: url, keys: ["special_id", "specialid", "single", "special"]) ?? whole.range(of: #"\d{4,}(?=\.html)"#, options: .regularExpression).map({ String(whole[$0]) }) else { return nil }
        let api = MusicHTTP.url("https://mobiles.kugou.com/api/v5/special/song", [("specialid", id), ("page", "1"), ("pagesize", "\(limit)"), ("plat", "0"), ("version", "8000")])
        guard let json = object(try await page(api)) as? [String: Any], let info = (json["data"] as? [String: Any])?["info"] as? [[String: Any]] else { return nil }
        // Kugou lists a song as "artist - title".
        let songs: [MusicImportSong] = info.compactMap { item in
            guard let name = item["filename"] as? String else { return nil }
            let parts = name.components(separatedBy: " - ")
            return parts.count >= 2 ? MusicImportSong(title: parts.dropFirst().joined(separator: " - "), artist: parts[0]) : MusicImportSong(title: name)
        }
        return MusicImportedList(name: "", songs: songs)
    }

    static func kuwo(_ url: URL) async throws -> MusicImportedList? {
        guard let id = number(in: url, keys: ["playlist_detail", "pid", "playlist"]) else { return nil }
        let api = MusicHTTP.url("http://nplserver.kuwo.cn/pl.svc", [("op", "getlistinfo"), ("pid", id), ("pn", "0"), ("rn", "\(limit)"), ("encode", "utf8"), ("keyset", "pl2012"), ("identity", "kuwo"), ("pcmp4", "1"), ("vipver", "MUSIC_9.0.5.0_W1")])
        guard let json = object(try await page(api)) as? [String: Any], let list = json["musiclist"] as? [[String: Any]] else { return nil }
        let songs = list.compactMap { item -> MusicImportSong? in
            guard let name = item["name"] as? String, !name.isEmpty else { return nil }
            return MusicImportSong(title: name.replacingOccurrences(of: "&nbsp;", with: " "), artist: (item["artist"] as? String)?.replacingOccurrences(of: "&nbsp;", with: " "))
        }
        return MusicImportedList(name: (json["title"] as? String) ?? "", songs: songs)
    }

    static func migu(_ url: URL) async throws -> MusicImportedList? {
        guard let id = number(in: url, keys: ["playlist", "playlistId", "playlist_id", "id"]) else { return nil }
        let api = MusicHTTP.url("https://app.c.nf.migu.cn/MIGUM3.0/resource/playlist/song/v2.0", [("playlistId", id), ("pageNo", "1"), ("pageSize", "\(limit)")])
        let text = try await page(api, headers: ["Referer": "https://music.migu.cn/"])
        guard let json = object(text) as? [String: Any], let list = (json["data"] as? [String: Any])?["songList"] as? [[String: Any]] else { return nil }
        let songs = list.compactMap { item -> MusicImportSong? in
            guard let name = (item["songName"] as? String) ?? (item["name"] as? String), !name.isEmpty else { return nil }
            let singer = ((item["singerList"] as? [[String: Any]])?.first?["name"] as? String) ?? ((item["singers"] as? [[String: Any]])?.first?["name"] as? String) ?? (item["singer"] as? String)
            return MusicImportSong(title: name, artist: singer)
        }
        return MusicImportedList(name: "", songs: songs)
    }

    static func qishui(_ url: URL) async throws -> MusicImportedList? {
        let html = try await page(url)
        // The share page carries its data as _ROUTER_DATA JSON; ";\n" can only sit after the JSON,
        // since a literal newline is illegal inside a JSON string. Each entry is entity.track with a
        // name and artists.
        guard let blob = between(html, "_ROUTER_DATA = ", ";\n"), let json = object(blob) else { return nil }
        var seen = Set<String>()
        var songs: [MusicImportSong] = []
        collect(json, key: "track") { track in
            guard let name = track["name"] as? String, !name.isEmpty else { return }
            let artist = (track["artists"] as? [[String: Any]])?.first?["name"] as? String
            let key = name + "|" + (artist ?? "")
            if seen.insert(key).inserted { songs.append(MusicImportSong(title: name, artist: artist)) }
        }
        return MusicImportedList(name: "", songs: songs)
    }

    static func appleMusic(_ url: URL) async throws -> MusicImportedList? {
        let html = try await page(url)
        // The playlist's ld+json script tag moved its name= to an id=; anchor on the marker itself.
        guard let marker = html.range(of: "schema:music-playlist"),
              let open = html.range(of: ">", range: marker.upperBound..<html.endIndex),
              let close = html.range(of: "</script>", range: open.upperBound..<html.endIndex),
              let json = object(String(html[open.upperBound..<close.lowerBound])) as? [String: Any],
              let tracks = json["track"] as? [[String: Any]] else { return nil }
        let songs = tracks.compactMap { item -> MusicImportSong? in
            guard let name = item["name"] as? String else { return nil }
            return MusicImportSong(title: name, artist: (item["byArtist"] as? [String: Any])?["name"] as? String ?? (item["byArtist"] as? [[String: Any]])?.first?["name"] as? String)
        }
        return MusicImportedList(name: (json["name"] as? String) ?? "", songs: songs)
    }

    static func spotify(_ url: URL) async throws -> MusicImportedList? {
        guard let id = whole(url, after: "playlist/") else { return nil }
        let html = try await page(URL(string: "https://open.spotify.com/embed/playlist/\(id)")!)
        guard let blob = between(html, #"<script id="__NEXT_DATA__" type="application/json">"#, "</script>"),
              let json = object(blob) as? [String: Any] else { return nil }
        let entity = (((json["props"] as? [String: Any])?["pageProps"] as? [String: Any])?["state"] as? [String: Any])?["data"] as? [String: Any]
        let list = (entity?["entity"] as? [String: Any]) ?? entity
        guard let tracks = list?["trackList"] as? [[String: Any]] else { return nil }
        let songs = tracks.compactMap { item -> MusicImportSong? in
            guard let title = item["title"] as? String else { return nil }
            return MusicImportSong(title: title, artist: item["subtitle"] as? String)
        }
        return MusicImportedList(name: (list?["name"] as? String) ?? (list?["title"] as? String) ?? "", songs: songs)
    }

    static func youtube(_ url: URL) async throws -> MusicImportedList? {
        guard let id = number(in: url, keys: ["list"]) else { return nil }
        let html = try await page(URL(string: "https://www.youtube.com/playlist?list=\(id)")!, headers: ["Accept-Language": "en-US,en;q=0.9"])
        guard let blob = between(html, "var ytInitialData = ", ";</script>"), let json = object(blob) else { return nil }
        var songs: [MusicImportSong] = []
        // Playlist entries arrive as lockupViewModel; the older playlistVideoRenderer is gone from the page.
        collect(json, key: "lockupViewModel") { item in
            guard let metadata = (item["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any],
                  let title = (metadata["title"] as? [String: Any])?["content"] as? String, !title.isEmpty else { return }
            // A video title often reads "Artist - Song"; the list form splits it the other way round.
            if let parsed = MusicPlaylistImport.songs(inList: title).first, let first = parsed.artist {
                songs.append(MusicImportSong(title: first, artist: parsed.title))
            } else {
                songs.append(MusicImportSong(title: title))
            }
        }
        if songs.isEmpty {
            collect(json, key: "playlistVideoRenderer") { item in
                guard let title = ((item["title"] as? [String: Any])?["runs"] as? [[String: Any]])?.first?["text"] as? String else { return }
                let channel = (((item["shortBylineText"] as? [String: Any])?["runs"] as? [[String: Any]])?.first?["text"] as? String)?
                    .replacingOccurrences(of: " - Topic", with: "")
                if let parsed = MusicPlaylistImport.songs(inList: title).first, let first = parsed.artist {
                    songs.append(MusicImportSong(title: first, artist: parsed.title))
                } else {
                    songs.append(MusicImportSong(title: title, artist: channel))
                }
            }
        }
        return MusicImportedList(name: "", songs: songs)
    }

    // MARK: - Helpers

    static func whole(_ url: URL, after marker: String) -> String? {
        guard let range = url.absoluteString.range(of: marker) else { return nil }
        let rest = url.absoluteString[range.upperBound...]
        let id = rest.prefix { $0.isLetter || $0.isNumber }
        return id.isEmpty ? nil : String(id)
    }

    /// Every dictionary found under `key` anywhere in a JSON tree, depth first.
    static func collect(_ node: Any, key: String, _ visit: ([String: Any]) -> Void) {
        if let dict = node as? [String: Any] {
            for (name, value) in dict {
                if name == key, let item = value as? [String: Any] { visit(item) } else { collect(value, key: key, visit) }
            }
        } else if let array = node as? [Any] {
            for value in array { collect(value, key: key, visit) }
        }
    }

}
