import Testing
import Foundation
@testable import TVCore

@Suite struct MusicPlaylistImportTests {
    @Test func readsLines() {
        let list = MusicPlaylistImport.songs(inList: "1. 七里香 - 周杰伦\n晴天-周杰伦\n\nBlinding Lights – The Weeknd\n七里香 - 周杰伦\nSolo Title\n03 夜曲 / 周杰伦")
        #expect(list.map(\.title) == ["七里香", "晴天", "Blinding Lights", "Solo Title", "夜曲"])
        #expect(list.map(\.artist) == ["周杰伦", "周杰伦", "The Weeknd", nil, "周杰伦"])
    }

    @Test func platformsByHost() {
        func p(_ s: String) -> MusicImportPlatform? { MusicImportPlatform.platform(in: s) }
        #expect(p("分享歌单 https://music.163.com/playlist?id=1 (来自网易云)") == .netease)
        #expect(p("https://music.apple.com/us/playlist/x/pl.abc") == .appleMusic)
        #expect(p("https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M?si=x") == .spotify)
        #expect(p("https://music.youtube.com/playlist?list=PLx") == .youtubeMusic)
        #expect(p("https://www.kugou.com/songlist/gcid_1/") == .kugou)
        #expect(p("https://example.com/a") == nil)
    }

    @Test func neteaseSearchAcceptsWholeShareAndRejectsOtherLinks() {
        #expect(MusicSharedLink.mentionsNetEasePlaylist("分享歌单: 测试收藏 https://163cn.tv/Example8 (@网易云音乐)"))
        #expect(MusicSharedLink.mentionsNetEasePlaylist("参考 https://example.com/hello 歌单 https://music.163.com/playlist?id=123"))
        #expect(!MusicSharedLink.mentionsNetEasePlaylist("https://music.163.com/song?id=123"))
        #expect(!MusicSharedLink.mentionsNetEasePlaylist("https://evil163cn.tv/Example8"))
        #expect(!MusicSharedLink.mentionsNetEasePlaylist("https://open.spotify.com/playlist/abc"))
        #expect(!MusicSharedLink.mentionsNetEasePlaylist("晴天 - 周杰伦\n告白气球 - 周杰伦"))
    }

    @Test func matchesBestOrSkips() async {
        let right = MusicTrack(platform: .netease, songID: "1", title: "七里香", artists: ["周杰伦"])
        let other = MusicTrack(platform: .netease, songID: "2", title: "七里香 (Live)", artists: ["某人"])
        let matches = await MusicPlaylistImport.match(
            [MusicImportSong(title: "七里香", artist: "周杰伦"), MusicImportSong(title: "不存在的歌", artist: "无名")],
            search: { query in query.contains("七里香") ? [other, right] : [] })
        #expect(matches[0].track?.id == right.id)
        #expect(matches[1].track == nil)
    }
}
