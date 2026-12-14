import Foundation
import Testing
@testable import TVCore

@Test func shareEpisodeNumbersSortBeforeStableNonEpisodeFiles() {
    let input = ["第60集.mp4", "第9集.mp4", "PV_2026_1080p.mp4", "第56集.mp4", "第8集.mp4", "第4集.mp4",
                 "第７４話.mp4", "EP02 - opening.mp4", "E03.mp4", "s01e01.mkv", "S02E01.mkv",
                 "10.mp4", "短剧_12_1080p.mkv", "Trailer.mp4", "2024-06-02.mp4", "S01E13.mkv"]
    let order = ["s01e01.mkv", "EP02 - opening.mp4", "E03.mp4", "第4集.mp4", "第8集.mp4", "第9集.mp4", "10.mp4",
                 "短剧_12_1080p.mkv", "S01E13.mkv", "第56集.mp4", "第60集.mp4", "第７４話.mp4", "S02E01.mkv",
                 "2024-06-02.mp4", "PV_2026_1080p.mp4", "Trailer.mp4"]
    #expect(ShareEpisodeOrder.sorted(input, name: { $0 }, id: { $0 }) == order)
    #expect(ShareEpisodeOrder.sorted(Array(input.reversed()), name: { $0 }, id: { $0 }) == order)
}

@Test func baiduExpansionsKeepNumericEpisodeOrderAndExactIDs() async throws {
    let fixture = [9, 8, 60, 56, 4].map {
        BaiduFiles.SharedVideo(fsID: String($0), name: "第\($0)集.mp4", path: "/5/姐姐/\($0).mp4")
    }
    let videos = try await BaiduFiles.walkShareFolders(videos: [], folders: ["/5"]) { folder in
        if folder == "/5" { return ([], ["/5/姐姐"]) }
        #expect(folder == "/5/姐姐")
        return (fixture, [])
    }
    let out = try await TelegramSource.expandBaiduShares(["vod_play_url": .string("Baidu$https://pan.baidu.com/s/1synthetic?pwd=qa12")]) { _ in videos }
    let rows = try #require(out["vod_play_url"]?.string).split(separator: "#")
    #expect(rows.map { $0.split(separator: "$").first.map(String.init) } == ["第4集", "第8集", "第9集", "第56集", "第60集"])
    let ids = rows.compactMap { row in
        row.split(separator: "$", maxSplits: 1).last.flatMap { URL(string: String($0)) }.flatMap { BaiduShareLink(url: $0)?.fileID }
    }
    #expect(ids == ["4", "8", "9", "56", "60"])
}

@Test(arguments: [false, true]) func quarkAndUCOrderBeforeCapAndKeepStableFileIDs(uc: Bool) async throws {
    let files = [("c", "S01E60.mp4"), ("z", "S01E09.mp4"), ("b", "S01E08.mp4"), ("a", "S01E09.mp4")].map {
        QuarkShare.ShareFile(fid: $0.0, token: "", name: $0.1, isFolder: false, size: 1)
    }
    let host = uc ? "drive.uc.cn" : "pan.quark.cn"
    let out = await TelegramSource.expandQuarkShares(["vod_play_url": .string("Share$https://\(host)/s/synthetic?pwd=qa12")]) { link in
        #expect(link.uc == uc)
        return QuarkShare.orderedVideos(files, limit: 3)
    }
    let rows = try #require(out["vod_play_url"]?.string).split(separator: "#")
    #expect(rows.compactMap { $0.split(separator: "$").last.flatMap { QuarkShare.address(String($0))?.fid } } == ["b", "a", "z"])
}
