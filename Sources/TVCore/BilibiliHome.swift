import Foundation

/// Bilibili's own front pages for the big-screen entry: Recommended, Popular, Ranking and the account's Subscriptions,
/// and the address a video plays from. It talks to Bilibili's public web interface directly, like the rest of
/// `BilibiliAPI`, and needs no subscription. It is an unofficial viewer, not Bilibili's own client.
public enum BilibiliHome {
    public enum Category: String, CaseIterable, Sendable, Identifiable {
        case recommended, popular, ranking, subscriptions
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .recommended: L10n.text("Recommended")
            case .popular: L10n.text("Popular")
            case .ranking: L10n.text("Ranking")
            case .subscriptions: L10n.text("Subscriptions")
            }
        }
    }

    public static func videos(_ category: Category, page: Int = 1) async throws -> [Video] {
        switch category {
        case .popular:
            let reply = try await BilibiliAPI.get("https://api.bilibili.com/x/web-interface/popular?ps=24&pn=\(page)")
            return items(reply["data"]?.object?["list"]?.array)
        case .ranking:
            let reply = try await BilibiliAPI.get("https://api.bilibili.com/x/web-interface/ranking/v2?rid=0&type=all")
            return items(reply["data"]?.object?["list"]?.array)
        case .recommended:
            let reply = try await BilibiliAPI.get("https://api.bilibili.com/x/web-interface/wbi/index/top/feed/rcmd",
                                                  signed: ["fresh_type": "4", "ps": "24", "fresh_idx": String(page), "fresh_idx_1h": String(page), "feed_version": "V8"])
            return items(reply["data"]?.object?["item"]?.array)
        case .subscriptions:
            guard BilibiliAPI.signedIn else { throw TVError.unsupported(L10n.text("Sign in to Bilibili in Settings to see your subscriptions.")) }
            let reply = try await BilibiliAPI.get("https://api.bilibili.com/x/polymer/web-dynamic/v1/feed/all?type=video&timezone_offset=-480")
            return (reply["data"]?.object?["items"]?.array ?? []).compactMap(\.object).compactMap { item in
                let modules = item["modules"]?.object
                guard let archive = modules?["module_dynamic"]?.object?["major"]?.object?["archive"]?.object,
                      let id = archive["bvid"]?.string, !id.isEmpty else { return nil }
                let owner = modules?["module_author"]?.object?["name"]?.string ?? ""
                let views = archive["stat"]?.object?["play"]?.string ?? ""
                let remarks = [archive["duration_text"]?.string ?? "", owner, views.isEmpty ? "" : views + L10n.text(" views")].filter { !$0.isEmpty }.joined(separator: " · ")
                return Video(id: id, name: HTMLText.name(archive["title"]?.string ?? id), poster: BilibiliAPI.picture(archive["cover"]),
                             posterHeaders: Bilibili.mediaHeaders, remarks: remarks)
            }
        }
    }

    private static func items(_ list: [JSONValue]?) -> [Video] {
        (list ?? []).compactMap(\.object).compactMap { item in
            guard let id = item["bvid"]?.string, !id.isEmpty else { return nil }
            if let goto = item["goto"]?.string, goto != "av" { return nil }
            let seconds = item["duration"]?.int ?? 0
            let clock = seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) : String(format: "%d:%02d", seconds / 60, seconds % 60)
            let views = item["stat"]?.object?["view"]?.int
            let remarks = [seconds > 0 ? clock : "", item["owner"]?.object?["name"]?.string ?? "",
                           views.map { BilibiliAPI.count($0) + L10n.text(" views") } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
            return Video(id: id, name: HTMLText.name(item["title"]?.string ?? id), poster: BilibiliAPI.picture(item["pic"]),
                         posterHeaders: Bilibili.mediaHeaders, remarks: remarks)
        }
    }

    /// What plays for a video's first part: Bilibili's own single-file stream, with the headers its CDN needs.
    public static func channel(bvid: String, title: String) async throws -> Channel {
        let view = try await BilibiliAPI.get("https://api.bilibili.com/x/web-interface/view?bvid=" + (bvid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? bvid))
        guard let data = view["data"]?.object, let aid = data["aid"]?.int, let cid = data["cid"]?.int ?? data["pages"]?.array?.first?.object?["cid"]?.int, aid > 0, cid > 0 else {
            throw TVError.unsupported(L10n.text("Bilibili refused the request. Try again later."))
        }
        let reply = try await BilibiliAPI.get("https://api.bilibili.com/x/player/wbi/playurl",
                                              signed: ["bvid": bvid, "cid": String(cid), "qn": "64", "fnval": "1", "fnver": "0", "fourk": "0", "platform": "html5", "high_quality": "1"])
        guard let text = reply["data"]?.object?["durl"]?.array?.first?.object?["url"]?.string, let url = URL(string: text) else {
            throw TVError.unsupported(L10n.text("Bilibili gave no stream for this video."))
        }
        let name = HTMLText.name(data["title"]?.string ?? title)
        return Channel(name: name.isEmpty ? title : name, group: L10n.text("Bilibili"), url: url, headers: Bilibili.mediaHeaders,
                       bilibiliPart: BilibiliAPI.Part(address: "\(aid)_\(cid)"))
    }
}
