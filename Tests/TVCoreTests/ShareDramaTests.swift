import Foundation
import Testing
@testable import TVCore

@Test func shareDramaExtractsSpecificTitlesWithoutTreatingNumericFoldersAsTitles() {
    #expect(ShareDrama.title(filename: "《雨后书店》第１０話.mp4", folders: ["5", "短剧合集"]) == "雨后书店")
    #expect(ShareDrama.title(filename: "第4集.mp4", folders: ["5", "姐姐", "1080P"]) == "姐姐")
    #expect(ShareDrama.title(filename: "旧巷来信 S01E02.mp4", folders: []) == "旧巷来信")
    #expect(ShareDrama.title(filename: "74.mp4", folders: ["05", "合集"]) == nil)
}

@Test func shareDramaGroupsKeepExactFilesAndNeverAutoplayTheNextDrama() throws {
    let ep10 = Episode(id: "10", name: "第10集", address: "test-10", flag: "Baidu", dramaTitle: "姐姐")
    let ep2 = Episode(id: "2", name: "第2集", address: "test-2", flag: "Baidu", dramaTitle: "姐姐")
    let another = Episode(id: "11", name: "第10集", address: "test-11", flag: "Baidu", dramaTitle: "雨后书店")
    let alternateWrong = Episode(id: "x", name: "第10集", address: "test-x", flag: "UC", dramaTitle: "雨后书店")
    let other = Episode(id: "other", name: "花絮", address: "test-other", flag: "Baidu")
    let episodes = [ep10, ep2, another, other, alternateWrong]
    let groups = EpisodeDramaGroup.groups(in: episodes.filter { $0.flag == "Baidu" })
    #expect(groups.first(where: { $0.title == "姐姐" })?.episodes.map(\.address) == ["test-2", "test-10"])
    #expect(groups.last?.episodes == [other])
    #expect(EpisodeDramaGroup.groups(in: [ep10, ep2]).isEmpty)
    let origin = try #require(URL(string: "https://example.invalid/"))
    var context = PlaybackHistoryContext(origin: origin, sourceKey: "test", sourceName: "Test", videoID: "1", videoName: "Collection",
                                         episodeID: ep10.id, episodeName: ep10.name, episodeFlag: ep10.flag)
    #expect(context.episode(in: episodes) == nil)
    context.dramaTitle = ep10.dramaTitle
    let playlist = EpisodePlaylist(episodes)
    #expect(playlist.previous(before: context) == ep2)
    #expect(playlist.next(after: context) == nil)
    #expect(playlist.alternates(for: context).isEmpty)
    let history = PlaybackHistoryEntry(context: context, position: 80, duration: 120, updatedAt: Date())
    #expect(history.resumePosition(for: alternateWrong, among: episodes) == nil)
}

@Test(arguments: [false, true]) func telegramQuarkAndUCRetainDramaFoldersWithoutRewritingAddresses(uc: Bool) async throws {
    let folder = QuarkShare.ShareFile(fid: "a", token: "", name: "雨后书店", isFolder: true, size: 0)
    let episode = QuarkShare.ShareFile(fid: "ep", token: "", name: "第2集.mp4", isFolder: false, size: 100)
    let host = uc ? "drive.uc.cn" : "pan.quark.cn"
    let out = await TelegramSource.expandQuarkShares(["vod_id": .string("1"), "vod_play_url": .string("Drive$https://\(host)/s/synthetic?pwd=qa12")]) { _ in
        try await QuarkShare.walkVideoFolders { $0 == "0" ? [folder] : [episode] }
    }
    let origin = try #require(URL(string: "https://example.invalid/"))
    let row = try #require(Video(json: out, origin: origin)?.episodes.first)
    #expect(row.dramaTitle == "雨后书店")
    #expect(QuarkShare.address(row.address)?.fid == "ep")
    #expect(QuarkShare.address(row.address)?.passcode == "qa12")
}

@Test func telegramBaiduKeepsIdenticalEpisodeLabelsInSeparateDramas() async throws {
    let fields: [String: JSONValue] = ["vod_id": .string("1"), "vod_play_url": .string("Drive$https://pan.baidu.com/s/1synthetic?pwd=qa12")]
    let out = try await TelegramSource.expandBaiduShares(fields) { _ in
        [.init(fsID: "2", name: "第1集.mp4", path: "/5/雨后书店/第1集.mp4"),
         .init(fsID: "3", name: "第1集.mp4", path: "/5/姐姐/第1集.mp4")]
    }
    let origin = try #require(URL(string: "https://example.invalid/"))
    let video = try #require(Video(json: out, origin: origin))
    let groups = EpisodeDramaGroup.groups(in: video.episodes)
    #expect(groups.count == 2)
    let first = try #require(groups.first(where: { $0.title == "姐姐" })?.episodes.first)
    let address = try #require(URL(string: first.address))
    #expect(BaiduShareLink(url: address)?.fileID == "3")
    #expect(first.name == "第1集")
}
