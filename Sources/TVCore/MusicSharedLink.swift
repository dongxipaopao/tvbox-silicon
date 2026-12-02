import Foundation

/// A NetEase Cloud Music playlist someone shared: pasted into the music search box, the share
/// text or a bare link opens the playlist itself instead of searching for the words.
public enum MusicSharedLink {
    /// The text holds a NetEase playlist link, or a 163cn.tv short link that may be one: the
    /// share message wraps the link in the playlist's name and the app's tag.
    public static func mentionsNetEasePlaylist(_ text: String) -> Bool {
        guard let url = url(in: text) else { return false }
        return playlistID(url) != nil || isShortLink(url)
    }

    /// The playlist the text's link points to, following a 163cn.tv short link first. Nil when
    /// it is not a playlist or the link could not be read.
    public static func neteasePlaylist(in text: String) async -> MusicCollection? {
        guard let url = url(in: text) else { return nil }
        let id: String
        if let direct = playlistID(url) {
            id = direct
        } else if isShortLink(url), let target = await follow(url), let found = playlistID(target) {
            id = found
        } else {
            return nil
        }
        return await details(id: id)
    }

    /// The first URL in the text; the share message puts it after the playlist's name.
    static func url(in text: String) -> URL? {
        guard let match = text.range(of: #"https?://[^\s，。；、（）()"']+"#, options: .regularExpression) else { return nil }
        return URL(string: String(text[match]))
    }

    /// A link on NetEase's own shortener, which the share sheet produces.
    static func isShortLink(_ url: URL) -> Bool { url.host()?.hasSuffix("163cn.tv") == true }

    /// The playlist id in a music.163.com playlist URL, in any of its share forms: /playlist?id=,
    /// /m/playlist?id=, or the older #/playlist?id= fragment.
    static func playlistID(_ url: URL) -> String? {
        guard url.host()?.hasSuffix("music.163.com") == true else { return nil }
        let whole = url.absoluteString
        guard whole.contains("playlist"), let match = whole.range(of: #"[?&]id=\d+"#, options: .regularExpression) else { return nil }
        return String(whole[match].dropFirst(4))
    }

    /// Where a short link leads: the session follows the redirect, so the response's URL is the
    /// target. Some shorteners answer only a GET, which the retry covers.
    static func follow(_ url: URL) async -> URL? {
        let head = { () -> URLRequest in
            var request = MusicHTTP.request(url, timeout: 15, headers: ["Referer": "https://music.163.com/"])
            request.httpMethod = "HEAD"
            return request
        }()
        if let target = try? await URLSession.shared.data(for: head).1.url { return target }
        return try? await URLSession.shared.data(for: MusicHTTP.request(url, timeout: 15, headers: ["Referer": "https://music.163.com/"])).1.url
    }

    /// The playlist's name, creator and cover, so its page opens named rather than blank. One
    /// track is listed: the page reads them all itself when it opens.
    static func details(id: String) async -> MusicCollection? {
        let url = MusicHTTP.url("https://music.163.com/api/v6/playlist/detail", [("id", id), ("n", "1")])
        guard let json = try? await NeteaseMusicCatalog().neteaseJSON(url), let list = json["playlist"] else { return nil }
        return NeteaseMusicCatalog.playlist(list)
    }
}
