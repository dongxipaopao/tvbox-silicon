import Foundation

/// A conclusive reason to stop a UC line. A short clip, low rate, generic HTTP 403 or stalled decoder isn't one.
public enum UCPlaybackIssue: LocalizedError, Equatable, Sendable {
    case membershipRequired, accessDenied, nonMedia, wrongFile, chooseFile

    public var errorDescription: String? {
        switch self {
        case .membershipRequired: L10n.text("UC says this video requires membership. Try another line.")
        case .accessDenied: L10n.text("UC says this video is not available to this account. Try another line.")
        case .nonMedia: L10n.text("UC did not return playable media for this file. Try another line.")
        case .wrongFile: L10n.text("UC returned a different file than the one selected. Try another line.")
        case .chooseFile: L10n.text("Open this UC share's episode list and select the exact video, or try another line.")
        }
    }

    static func restriction(_ message: String) -> Self? {
        let message = message.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let membership = ["仅限会员播放", "仅会员可播放", "开通会员后观看", "开通会员后播放", "需要会员才能播放",
                          "會員專享", "僅限會員播放", "開通會員後觀看", "開通會員後播放", "需要會員才能播放",
                          "membership required", "vip membership required", "members only"]
        if membership.contains(where: { message == $0 || message == $0 + "." || message == $0 + "。" }) { return .membershipRequired }
        let denied = ["无权播放此视频", "没有权限播放此视频", "無權播放此影片", "playback not permitted for this account",
                      "this account is not authorized to play this video"]
        if denied.contains(where: { message == $0 || message == $0 + "." || message == $0 + "。" }) { return .accessDenied }
        return nil
    }

    static let prefixLimit = 4096

    /// Inspect a bounded prefix from the existing request, before sending bytes to either decoder.
    /// Sniff only unmistakable text responses. The MP4 signature proves a container, not the episode identity.
    static func mediaResponse(status: Int, mime: String?, prefix: Data, atStart: Bool) -> Self? {
        let mime = mime?.split(separator: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let textual = mime == "text/html" || mime == "text/plain" || mime == "application/xhtml+xml"
            || mime == "application/json" || mime.hasSuffix("+json") || mime == "application/xml" || mime == "text/xml"
        let text = String(decoding: prefix.prefix(prefixLimit), as: UTF8.self)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        let lower = text.lowercased()
        let html = lower.hasPrefix("<!doctype html") || lower.hasPrefix("<html") || lower.hasPrefix("<head>") || lower.hasPrefix("<body>")
        let startsJSON = lower.hasPrefix("{") || lower.hasPrefix("[")
        let isResponseStart = atStart || !(200..<300).contains(status) || textual
        let envelope = (isResponseStart && startsJSON) ? (try? JSONSerialization.jsonObject(with: Data(prefix.prefix(prefixLimit)))) : nil
        if isResponseStart, textual || envelope != nil || html, !text.isEmpty {
            if let envelope = envelope as? [String: Any] {
                for key in ["message", "msg"] {
                    if let message = envelope[key] as? String, let issue = restriction(message) { return issue }
                }
            } else if let issue = restriction(text) { return issue }
        }
        guard (200..<300).contains(status) else { return nil }
        // A real playlist can be labelled text/plain by a CDN. Do not mistake it for an error page.
        if lower.hasPrefix("#extm3u") { return nil }
        // A media server may use text/plain as its default even for bytes with a real container signature.
        if atStart, prefix.count >= 12, prefix.dropFirst(4).prefix(4).elementsEqual("ftyp".utf8) { return nil }
        if (textual && mime != "text/plain") || (textual && !lower.contains("�") && !lower.isEmpty) ||
            (atStart && (html || envelope != nil || lower.hasPrefix("<?xml"))) { return .nonMedia }
        return nil
    }

    /// When the server names a different file, never fall back to the first item. A single unnamed response is
    /// allowed because some responses to a single-file request omit the echoed ID entirely.
    static func selectedItem(_ items: [[String: Any]], id: String) throws -> [String: Any]? {
        if let item = items.first(where: { ($0["fid"] as? String) == id }) { return item }
        if items.count == 1, items[0]["fid"] == nil { return items[0] }
        if items.isEmpty { return nil }
        throw UCPlaybackIssue.wrongFile
    }
}
