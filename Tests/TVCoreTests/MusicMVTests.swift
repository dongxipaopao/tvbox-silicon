import Foundation
import Testing
@testable import TVCore

private func song(_ title: String, _ artist: String, duration: Double? = 240) -> MusicTrack {
    MusicTrack(platform: .qq, songID: "x", title: title, artists: [artist], duration: duration)
}

@Test func strictMatchAcceptsTheSongsOwnMV() {
    let track = song("海阔天空", "Beyond")
    #expect(MusicMVResolver.accepts(title: "Beyond《海阔天空》官方MV", author: "Beyond官方", duration: 245, for: track))
}

@Test func strictMatchRejectsOtherVersionsAndOtherArtists() {
    let track = song("晴天", "周杰伦")
    #expect(!MusicMVResolver.accepts(title: "晴天 翻唱 cover", author: "路人", duration: 240, for: track))
    #expect(!MusicMVResolver.accepts(title: "晴天 现场版 Live", author: "周杰伦", duration: 240, for: track))
    #expect(!MusicMVResolver.accepts(title: "晴天 钢琴教学", author: "周杰伦", duration: 240, for: track))
    #expect(!MusicMVResolver.accepts(title: "晴天 MV", author: "某某", duration: 240, for: track))
    #expect(!MusicMVResolver.accepts(title: "周杰伦 晴天 MV", author: "", duration: 900, for: track))
    #expect(MusicMVResolver.accepts(title: "周杰伦 晴天 MV", author: "", duration: 250, for: track))
}

@Test func parsesBilibiliAndPlatformAnswers() {
    let reply: [String: JSONValue] = ["data": .object(["result": .array([.object([
        "bvid": .string("BV1xx"), "title": .string("<em class=\"keyword\">晴天</em> MV"), "author": .string("周杰伦"), "duration": .string("4:05")])])])]
    let hits = MusicMVResolver.parseBilibili(reply)
    #expect(hits.first?.bvid == "BV1xx")
    #expect(hits.first?.duration == 245)
    #expect(MusicMVResolver.clock("1:02:03") == 3723)
    let brs: [String: JSONValue] = ["240": .string("http://v.example/a.mp4"), "1080": .string("http://v.example/b.mp4"), "480": .string("")]
    #expect(MusicMVResolver.bestNetease(brs)?.absoluteString == "https://v.example/b.mp4")
    let kg: JSONValue = .object(["mvdata": .object(["sd": .object(["downurl": .string("http://v.example/c.mp4")])])])
    #expect(MusicMVResolver.kugouURL(kg)?.lastPathComponent == "c.mp4")
}
