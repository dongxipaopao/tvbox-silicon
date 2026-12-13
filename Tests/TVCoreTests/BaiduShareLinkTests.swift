import Foundation
import Testing
@testable import TVCore

private func share(_ text: String) -> BaiduShareLink? { URL(string: text).flatMap { BaiduShareLink(url: $0) } }

/// #2811: Baidu share links in a Telegram channel's posts. A post is anyone's text, so only codes shaped like Baidu's
/// are opened; anything else is left to the "open it in the drive's app" hint instead of crashing on a bad address.
@Test func baiduShareLinksAreReadOnlyWhenShapedLikeBaidus() throws {
    let link = try #require(share("https://pan.baidu.com/s/1AbC-d_9xYz?pwd=ab12"))
    #expect(link.code == "1AbC-d_9xYz" && link.password == "ab12" && link.surl == "AbC-d_9xYz")
    #expect(share("https://yun.baidu.com/s/1abc")?.password == "")
    #expect(share("https://pan.baidu.com/s/1ab%20cd?pwd=x") == nil)
    #expect(share("https://pan.baidu.com/s/1abc?pwd=a%26b") == nil)
    #expect(share("https://pan.baidu.com/s/%E4%BD%A0%E5%A5%BD") == nil)
    #expect(share("https://pan.baidu.com/disk/home") == nil)
    #expect(share("https://pan.baidu.com.evil.example/s/1abc") == nil)
}

@Test func baiduTelegramExpandsRootAndThreeNestedLevelsAndKeepsExactSelection() async throws {
    let entries: [String: ([BaiduFiles.SharedVideo], [String])] = [
        "/season": ([.init(fsID: "2", name: "Episode 2.mp4", path: "/season/2.mp4")], ["/season/set", "/season"]),
        "/season/set": ([.init(fsID: "3", name: "Episode 3.mp4", path: "/season/set/3.mp4")], ["/season/set/final"]),
        "/season/set/final": ([.init(fsID: "4", name: "Episode 4.mp4", path: "/season/set/final/4.mp4")], ["/season/set/final/fourth"]),
        "/season/set/final/fourth": ([.init(fsID: "5", name: "Episode 5.mp4", path: "/season/set/final/fourth/5.mp4")], [])
    ]
    let root = BaiduFiles.SharedVideo(fsID: "1", name: "Episode 1.mp4", path: "/1.mp4")
    let videos = try await BaiduFiles.walkShareFolders(videos: [root, root], folders: ["/season"]) { folder in
        try #require(entries[folder])
    }
    #expect(videos.map(\.fsID) == ["1", "2", "3", "4"])
    let fields: [String: JSONValue] = ["vod_play_url": .string("Baidu$https://pan.baidu.com/s/1synthetic?pwd=qa12"), "vod_play_from": .string("Telegram")]
    let expanded = try await TelegramSource.expandBaiduShares(fields) { link in
        #expect(link.password == "qa12")
        return videos
    }
    let rows = try #require(expanded["vod_play_url"]?.string).split(separator: "#")
    #expect(rows.count == 4)
    let last = try #require(rows.last).split(separator: "$", maxSplits: 1)
    #expect(last.first == "Episode 4")
    let selected = try #require(last.last.flatMap { share(String($0)) })
    #expect(selected.password == "qa12")
    #expect(BaiduFiles.selectedShareVideo(videos, fileID: selected.fileID)?.fsID == "4")
    #expect(BaiduFiles.selectedShareVideo(videos, fileID: "99") == nil)
}

@Test func baiduTelegramKeepsOriginalLineIfListingNeedsSignIn() async throws {
    let original = "Baidu$https://pan.baidu.com/s/1synthetic?pwd=qa12"
    let out = try await TelegramSource.expandBaiduShares(["vod_play_url": .string(original)]) { _ in
        throw CloudFilesError.signInRequired("Baidu")
    }
    #expect(out["vod_play_url"]?.string == original)
    #expect(share("https://pan.baidu.com/s/1synthetic?xiplayer_file=1&xiplayer_file=2") == nil)
}

@Test func baiduTelegramFolderOnlyRootNeverBecomesAnEpisode() async throws {
    let nested: [String: ([BaiduFiles.SharedVideo], [String])] = [
        "/folder": ([], ["/folder/season"]),
        "/folder/season": ([.init(fsID: "21", name: "Episode 2.mp4", path: "/folder/season/2.mp4")], ["/folder/season/part"]),
        "/folder/season/part": ([.init(fsID: "31", name: "Episode 3.mp4", path: "/folder/season/part/3.mp4")], [])
    ]
    let videos = try await BaiduFiles.walkShareFolders(videos: [], folders: ["/folder"]) { folder in
        try #require(nested[folder])
    }
    #expect(videos.map(\.fsID) == ["21", "31"])
    let fields: [String: JSONValue] = ["vod_play_url": .string("Baidu$https://pan.baidu.com/s/1synthetic?pwd=qa12")]
    let expanded = try await TelegramSource.expandBaiduShares(fields) { _ in videos }
    let value = try #require(expanded["vod_play_url"]?.string)
    let rows = value.split(separator: "#").map { $0.split(separator: "$", maxSplits: 1) }
    #expect(rows.count == 2)
    #expect(rows.compactMap(\.first).map(String.init) == ["Episode 2", "Episode 3"])
    #expect(rows.compactMap { $0.last.flatMap { share(String($0))?.fileID } } == ["21", "31"])
}

@Test func baiduTelegramFolderListingStillRequiresTheExistingAccount() async throws {
    let link = try #require(share("https://pan.baidu.com/s/1synthetic?pwd=qa12"))
    let signedOut = BaiduFiles(account: { "" })
    await #expect(throws: CloudFilesError.signInRequired(L10n.text("Baidu Netdisk"))) {
        try await signedOut.videos(in: link)
    }
}

@Test(arguments: [false, true]) func telegramQuarkAndUCFolderOnlyRootExposeThirdLevel(uc: Bool) async throws {
    let rootHost = uc ? "drive.uc.cn" : "pan.quark.cn"
    let source = "https://\(rootHost)/s/synthetic?pwd=qa12"
    let fixture: [String: [QuarkShare.ShareFile]] = [
        "0": [.init(fid: "level1", token: "", name: "A", isFolder: true, size: 0)],
        "level1": [.init(fid: "level2", token: "", name: "B", isFolder: true, size: 0)],
        "level2": [.init(fid: "level3", token: "", name: "C", isFolder: true, size: 0),
                   .init(fid: "video2", token: "", name: "Episode 2.mp4", isFolder: false, size: 27)],
        "level3": [.init(fid: "video3", token: "", name: "Episode 3.mp4", isFolder: false, size: 42),
                   .init(fid: "level4", token: "", name: "D.mp4", isFolder: true, size: 0),
                   .init(fid: "text", token: "", name: "readme.txt", isFolder: false, size: 10)]
    ]
    let fields: [String: JSONValue] = ["vod_play_url": .string("Drive$" + source)]
    let out = await TelegramSource.expandQuarkShares(fields) { share in
        #expect(share.uc == uc && share.passcode == "qa12")
        return try await QuarkShare.walkVideoFolders { folder in try #require(fixture[folder]) }
    }
    let value = try #require(out["vod_play_url"]?.string)
    let rows = value.split(separator: "#").map { $0.split(separator: "$", maxSplits: 1) }
    #expect(rows.count == 2)
    #expect(rows.compactMap(\.first).map(String.init) == ["Episode 2", "Episode 3"])
    let address = try #require(rows.last?.last.flatMap { QuarkShare.address(String($0)) })
    #expect(address.uc == uc && address.passcode == "qa12" && address.fid == "video3")
    let selected = try await QuarkShare.walkVideoFolders(wantedID: address.fid, stopAfterFirst: true) { folder in
        try #require(fixture[folder])
    }
    #expect(selected.map(\.fid) == ["video3"])
}
