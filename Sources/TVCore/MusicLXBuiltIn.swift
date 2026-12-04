import Foundation

/// LX Music sources shipped inside the app (published at github.com/pdone/lx-music-source), so adding one needs no
/// network to fetch the script, and no VPN where GitHub is out of reach. None is on until the listener adds it; the
/// list's order after adding is the playback priority, like any other source.
public struct LXBuiltInSource: Identifiable, Hashable, Sendable {
    public let key: String
    public let name: String
    public var id: String { "builtin-" + key }
    var asset: String { "assets://music/lx/\(key).js" }
    public var script: String? { ScriptAssets.bundled(asset) }

    public static let all: [LXBuiltInSource] = [
        ("changqing", "长青SVIP音源"), ("feichangdao", "非常刀"), ("fish", "fish_music"), ("flower", "野花"),
        ("grass", "野草"), ("helloworld", "Hello World"), ("huanyin", "幻音音源"), ("huibq", "Huibq_lxmusic"),
        ("hyw", "HYWmusic_公益版"), ("ikun", "ikun音源"), ("jiexiang", "杰翔聚合音源"), ("juhe", "聚合API接口(CF)"),
        ("qdy", "全豆要[聚合音源]"), ("qingliang", "轻量音源"), ("sixyin", "六音音源"), ("suyin", "溯音音源"),
        ("xinghai", "星海音乐源"), ("xinglan", "星澜聚合音源"), ("yuningxi", "lx-玉宁熙-Pro"),
    ].map { LXBuiltInSource(key: $0.0, name: $0.1) }
}
