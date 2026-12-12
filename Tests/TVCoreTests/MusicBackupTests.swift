import Foundation
import Testing
@testable import TVCore

private func song(_ id: String, platform: MusicPlatform = .netease) -> MusicTrack {
    MusicTrack(platform: platform, songID: id, title: "S\(id)", artists: ["A"], duration: 200)
}

private func collection(_ id: String, kind: MusicCollection.Kind = .playlist) -> MusicCollection {
    MusicCollection(kind: kind, platform: .netease, collectionID: id, title: "C\(id)", trackCount: 3)
}

/// A backup written before music joined restores as before: no music section, everything else intact.
@Test func backupsWrittenBeforeMusicStillDecode() throws {
    let json = #"{"app":"XiPlayer","kind":"subscriptions-backup","version":1,"created":"2026-12-12T00:00:00Z","platform":"ios","subscriptions":[],"importedFiles":{}}"#
    let backup = try #require(SubscriptionBackup.decode(json))
    #expect(backup.music == nil && backup.subscriptions.isEmpty)
}

/// The music section survives the encoded round trip. Scripts never travel; origins do, sanitized.
@Test func musicSectionRoundTrips() throws {
    var music = MusicBackup()
    music.likedSongs = [song("1"), song("2")]
    music.likedCollections = [collection("a", kind: .album), collection("p")]
    music.likedArtists = [FavoriteArtist(name: "周杰伦")]
    music.playlists = [MusicPlaylist(name: "Mine", tracks: [song("1")], source: collection("p"))]
    music.lxSources = [MusicBackup.LXItem(id: "lx1", info: LXSourceInfo(name: "源一", version: "1.0"),
                                          origin: URL(string: "https://example.com/lx1.js"), enabled: true,
                                          added: Date(timeIntervalSince1970: 1000))]
    music.extensions = [MusicBackup.ExtensionItem(id: "ex1", name: "扩展一", summary: "", version: "2", author: "b",
                                                  origin: nil, enabled: false,
                                                  added: Date(timeIntervalSince1970: 2000))]
    var backup = SubscriptionBackup()
    backup.music = music
    let decoded = try #require(SubscriptionBackup.decode(String(decoding: try backup.encoded(), as: UTF8.self)))
    #expect(decoded.music == music)
}

/// The secrets boundary: only a plain https address on a known public code host survives; queries,
/// fragments, credentials, non-default ports, private hosts, non-web schemes and paths with
/// credential-like characters all drop the address to nil, and the record still restores.
@Test func originsAreStrippedOfAnythingThatCouldCarryCredentials() {
    #expect(MusicBackup.sanitizedOrigin(URL(string: "https://example.com/lx.js?token=secret")) == nil)
    #expect(MusicBackup.sanitizedOrigin(URL(string: "https://user:pass@example.com/lx.js")) == nil)
    #expect(MusicBackup.sanitizedOrigin(URL(string: "https://example.com/lx.js#frag")) == nil)
    #expect(MusicBackup.sanitizedOrigin(URL(string: "ftp://example.com/lx.js")) == nil)
    #expect(MusicBackup.sanitizedOrigin(URL(string: "http://github.com/pdone/lx-music-source")) == nil)
    #expect(MusicBackup.sanitizedOrigin(URL(string: "https://192.168.1.8:5244/lx.js")) == nil)
    #expect(MusicBackup.sanitizedOrigin(URL(string: "https://github.com:8443/pdone/lx-music-source")) == nil)
    #expect(MusicBackup.sanitizedOrigin(nil) == nil)
    #expect(MusicBackup.sanitizedOrigin(URL(string: "https://raw.githubusercontent.com/pdone/lx-music-source/main/fish/latest.js"))?.absoluteString
            == "https://raw.githubusercontent.com/pdone/lx-music-source/main/fish/latest.js")
    #expect(MusicBackup.sanitizedOrigin(URL(string: "https://gitee.com/someone/lx/raw/main/a.js")) != nil)
}

/// A backup cannot pick the path anything restores to: a hostile id writes no file and runs nothing.
@Test func aBackupCannotNameARestorePath() throws {
    let suite = "backup-path-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let folder = FileManager.default.temporaryDirectory.appending(path: suite)
    defer { try? FileManager.default.removeItem(at: folder) }
    let lx = LXSourceLibrary(folder: folder, defaults: defaults)
    let extensions = MusicExtensionLibrary(folder: folder, defaults: defaults)
    let hostile = "../../escape"
    #expect(lx.restoreDormant(id: hostile, info: LXSourceInfo(name: "x"), origin: nil, added: Date()))
    #expect(extensions.restoreDormant(id: hostile, name: "x", summary: "", version: "", author: "", origin: nil, added: Date()))
    // Records restore, but no file is written for a third-party record, inside or outside the folder.
    #expect(lx.scriptText(for: hostile) == nil)
    #expect(extensions.scriptText(for: hostile) == nil)
    #expect(!FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().appending(path: "escape.js").path))
    #expect((try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty != false)
}

/// Liked merges: current keeps order, new join at the old end in the backup's order, nothing repeats.
@Test func likedMergesKeepOrderAndDedup() {
    #expect(MusicBackup.mergedLikedSongs(current: [song("1"), song("2")], backup: [song("3"), song("2"), song("4")]).map(\.id)
            == ["netease:1", "netease:2", "netease:3", "netease:4"])
    #expect(MusicBackup.mergedCollections(current: [collection("a")], backup: [collection("b"), collection("a")]).map(\.collectionID) == ["a", "b"])
    #expect(MusicBackup.mergedArtists(current: [FavoriteArtist(name: "A")], backup: [FavoriteArtist(name: "B"), FavoriteArtist(name: "A")]).map(\.name) == ["A", "B"])
}

/// My Playlists: same id or same import source keeps the local copy untouched; others append.
@MainActor @Test func playlistRestoreKeepsLocalCopiesAndAppendsNewOnes() throws {
    let suite = "backup-playlists-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let mine = MusicPlaylists(defaults: defaults)
    let local = mine.create(name: "Local", fallback: "P", tracks: [song("1")])
    let imported = mine.importPlaylist(collection("p"), tracks: [song("2")])
    mine.remove(song("2"), from: imported.id)

    let sameID = MusicPlaylist(id: local.id, name: "Changed", tracks: [song("9"), song("9")])
    let sameSource = MusicPlaylist(name: "Twin", tracks: [song("2"), song("3")], source: collection("p"))
    let fresh = MusicPlaylist(name: "Fresh", tracks: [song("7")])
    #expect(mine.adopt([sameID, sameSource, fresh]) == 1)
    #expect(mine.playlists.map(\.name) == [imported.name, "Local", "Fresh"])
    #expect(mine.playlist(local.id)?.tracks == [song("1")])
    #expect(mine.playlist(imported.id)?.tracks.isEmpty == true)
    // Reopening shows the same single fresh copy, no duplicate from the shared source.
    #expect(MusicPlaylists(defaults: defaults).playlists.map(\.name) == [imported.name, "Local", "Fresh"])
}

/// Liked music from a backup merges without touching or reordering what is already there.
@MainActor @Test func likedRestoreMergesWithoutReordering() throws {
    let suite = "backup-liked-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let favorites = Favorites(defaults: defaults)
    favorites.toggle(.music(song("1")))
    favorites.like(collection("a", kind: .album))
    #expect(favorites.adoptLikedMusic(songs: [song("2"), song("1")], collections: [collection("a", kind: .album), collection("b")], artists: [FavoriteArtist(name: "X")]) == 3)
    #expect(favorites.musicTracks.map(\.id) == ["netease:1", "netease:2"])
    #expect(favorites.musicCollections.map(\.collectionID) == ["a", "b"])
    #expect(favorites.favoriteArtists.map(\.name) == ["X"])
    #expect(Favorites(defaults: defaults).musicTracks.map(\.id) == ["netease:1", "netease:2"])
}

/// A restored LX source is dormant metadata: recorded, off, no script written, never started, and
/// a source the listener already enabled is not overwritten or turned off by a repeated restore.
@Test func lxSourceRestoresDormantWithoutItsScript() throws {
    let suite = "backup-lx-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let folder = FileManager.default.temporaryDirectory.appending(path: suite)
    defer { try? FileManager.default.removeItem(at: folder) }
    let library = LXSourceLibrary(folder: folder, defaults: defaults)
    let info = LXSourceInfo(name: "备份源")
    #expect(library.restoreDormant(id: "lx1", info: info, origin: URL(string: "https://example.com/lx.js"), added: Date()))
    let source = try #require(library.sources.first)
    #expect(source.enabled == false && library.enabled.isEmpty)
    // Nothing was written or run: no script file, no network, no runtime.
    #expect(library.scriptText(for: "lx1") == nil)
    // The listener turns it on; a repeated restore must not turn it back off or duplicate it.
    library.setEnabled("lx1", true)
    #expect(library.restoreDormant(id: "lx1", info: info, origin: URL(string: "https://example.com/lx.js"), added: Date()) == false)
    #expect(library.sources.count == 1 && library.sources.first?.enabled == true)
    #expect(LXSourceLibrary(folder: folder, defaults: defaults).sources.count == 1)
}

/// A restored music extension is dormant metadata too, under the same rules.
@Test func musicExtensionRestoresDormantWithoutItsScript() throws {
    let suite = "backup-ext-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let folder = FileManager.default.temporaryDirectory.appending(path: suite)
    defer { try? FileManager.default.removeItem(at: folder) }
    let library = MusicExtensionLibrary(folder: folder, defaults: defaults)
    #expect(library.restoreDormant(id: "ex1", name: "扩展", summary: "s", version: "1", author: "a",
                                   origin: URL(string: "https://example.com/ex.js"), added: Date()))
    let item = try #require(library.extensions.first)
    #expect(item.enabled == false && library.enabled.isEmpty)
    #expect(library.scriptText(for: "ex1") == nil)
    #expect(library.restoreDormant(id: "ex9", name: "扩展", summary: "s", version: "1", author: "a",
                                   origin: URL(string: "https://example.com/ex.js"), added: Date()) == false)
    #expect(MusicExtensionLibrary(folder: folder, defaults: defaults).extensions.count == 1)
}

/// A restored music extension is dormant too: recorded, off, its script on disk, never started.
@Test func musicExtensionRestoresDormantWithItsScript() throws {
    let suite = "backup-ext-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let folder = FileManager.default.temporaryDirectory.appending(path: suite)
    defer { try? FileManager.default.removeItem(at: folder) }
    let library = MusicExtensionLibrary(folder: folder, defaults: defaults)
    #expect(library.restoreDormant(id: "ex1", name: "扩展", summary: "s", version: "1", author: "a",
                                   origin: URL(string: "https://example.com/ex.js"), added: Date(), script: "// x"))
    let item = try #require(library.extensions.first)
    #expect(item.enabled == false && library.enabled.isEmpty)
    #expect(library.scriptText(for: "ex1") == "// x")
    #expect(library.restoreDormant(id: "ex9", name: "扩展", summary: "s", version: "1", author: "a",
                                   origin: URL(string: "https://example.com/ex.js"), added: Date(), script: "// x") == false)
    #expect(MusicExtensionLibrary(folder: folder, defaults: defaults).extensions.count == 1)
}

/// Capture carries metadata only: no script text anywhere, origins sanitized.
@MainActor @Test func captureCarriesNoScriptTextAndSanitizesOrigins() throws {
    let suite = "backup-capture-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let folder = FileManager.default.temporaryDirectory.appending(path: suite)
    defer { try? FileManager.default.removeItem(at: folder) }
    let lx = LXSourceLibrary(folder: folder, defaults: defaults)
    #expect(lx.restoreDormant(id: "plain", info: LXSourceInfo(name: "plain"), origin: URL(string: "https://github.com/pdone/lx-music-source/blob/main/a.js"), added: Date()))
    #expect(lx.restoreDormant(id: "tokened", info: LXSourceInfo(name: "tokened"), origin: URL(string: "https://example.com/b.js?key=abc"), added: Date()))
    let extensions = MusicExtensionLibrary(folder: folder, defaults: defaults)
    #expect(extensions.restoreDormant(id: "ex", name: "e", summary: "", version: "", author: "", origin: nil, added: Date()))
    let music = MusicBackup.capture(favorites: Favorites(defaults: defaults), playlists: MusicPlaylists(defaults: defaults),
                                    lx: lx, extensions: extensions)
    #expect(music.lxSources.map(\.id) == ["plain", "tokened"])
    #expect(music.lxSources[0].origin?.absoluteString == "https://github.com/pdone/lx-music-source/blob/main/a.js")
    #expect(music.lxSources[1].origin == nil)
    #expect(music.extensions.first?.origin == nil)
    // The section is metadata + library state: no field can hold a script.
    let text = String(decoding: try JSONEncoder().encode(music), as: UTF8.self)
    #expect(!text.contains("script") && !text.contains("token") && !text.contains("key=abc"))
}
