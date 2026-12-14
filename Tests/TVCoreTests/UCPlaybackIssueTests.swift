import Foundation
import Testing
@testable import TVCore

@Test func ucDistinguishesRestrictionFromTransportAndMedia() {
    func issue(_ status: Int, _ mime: String?, _ payload: String, atStart: Bool = true) -> UCPlaybackIssue? {
        UCPlaybackIssue.mediaResponse(status: status, mime: mime, prefix: Data(payload.utf8), atStart: atStart)
    }
    #expect(issue(403, nil, "Forbidden") == nil)
    #expect(issue(403, "text/html", "<html>Try again</html>") == nil)
    #expect(issue(429, "application/json", "{\"msg\":\"too many connections\"}") == nil)
    #expect(issue(403, "application/json", "{\"msg\":\"仅限会员播放\"}") == .membershipRequired)
    #expect(issue(200, "text/plain", "无权播放此视频。") == .accessDenied)
    #expect(issue(200, nil, "<!DOCTYPE HTML><h1>Unavailable</h1>") == .nonMedia)
    #expect(issue(206, "application/vnd.uc-error+json", "{\"msg\":\"try again\"}", atStart: false) == .nonMedia)
    #expect(issue(206, "video/mp4", "{garbage", atStart: false) == nil)
    #expect(issue(200, "text/plain", "#EXTM3U\n#EXT-X-VERSION:3") == nil)
    #expect(UCPlaybackIssue.restriction("Open the membership page for more information") == nil)
    // A valid-looking MP4, however small, does not prove which video it is.
    let mp4 = Data([0, 0, 0, 20]) + Data("ftypisom".utf8)
    #expect(UCPlaybackIssue.mediaResponse(status: 206, mime: "video/mp4", prefix: mp4, atStart: true) == nil)
    #expect(UCPlaybackIssue.mediaResponse(status: 206, mime: "text/plain", prefix: mp4, atStart: true) == nil)
}

@Test func ucSelectsOnlyTheRequestedFileEvenWhenItIsNotFirst() throws {
    let expected = "episode3"
    let items = [["fid": "episode1"], ["fid": expected]]
    let selected = try UCPlaybackIssue.selectedItem(items, id: expected)
    #expect(selected?["fid"] as? String == expected)
    #expect(throws: UCPlaybackIssue.wrongFile) { try UCPlaybackIssue.selectedItem(items, id: "episode4") }
    #expect(throws: UCPlaybackIssue.wrongFile) { try UCPlaybackIssue.selectedItem([[:], [:]], id: expected) }
    #expect(try UCPlaybackIssue.selectedItem([["size": 100]], id: expected) != nil)
}

@Test func ucStopsAFalseVideoBeforeEitherDecoderConsumesIt() async {
    let page = Data("<html><head><title>Unavailable</title></head></html>".utf8)
    let url = RangeServer.add("uc-non-media-\(UUID().uuidString).mp4", page)
    let source = CloudStreams.Source(url: url, headers: [:], length: page.count, name: "episode.mp4", ucPlayback: true)
    let stream = CloudByteStream(source: source, session: RangeServer.session, parallel: 1) { nil }
    await #expect(throws: UCPlaybackIssue.nonMedia) { try await stream.checkUCStart() }
    await #expect(throws: UCPlaybackIssue.nonMedia) { try await stream.contentType() }
    #expect(stream.counter.value == 0)
    await stream.clear()
}

@Test func ucBareOrAmbiguousShareDoesNotAutoplayAnUnselectedFile() async {
    // No account and no network: invalid selection is rejected before opening the provider.
    let drive = QuarkFiles(.uc, account: { "" })
    for query in ["", "?fid", "?fid=one&fid=two"] {
        await #expect(throws: UCPlaybackIssue.chooseFile) {
            try await QuarkShare.play("https://drive.uc.cn/s/synthetic" + query, drive: drive)
        }
    }
    await #expect(throws: CloudFilesError.signInRequired("UC")) {
        try await QuarkShare.play("https://drive.uc.cn/s/synthetic?fid=one", drive: drive)
    }
}
