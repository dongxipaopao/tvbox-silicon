import Foundation
import Testing
@testable import TVCore

/// Network probe of the built-in LX sources through the app's own script runtime. Runs only while the marker file
/// next to it exists, and only prints (`LXPROBE ...`): it records no failure for a source that is down.
@Test func lxBuiltInSourcesProbe() async throws {
    let marker = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/lx-probe-on")
    guard FileManager.default.fileExists(atPath: marker.path) else { return }
    let songs: [(String, MusicPlatform, String)] = [("tx", .qq, "0039MnYb0qxYhV"), ("wy", .netease, "186016"), ("mg", .migu, "600902000006889366_60054701923")]
    for entry in LXBuiltInSource.all {
        guard let script = entry.script else { print("LXPROBE \(entry.key) MISSING-ASSET"); continue }
        let info = LXSourceInfo(script: script)
        let source = LXSource(id: "probe-" + entry.key, info: info, sources: [:], origin: nil)
        let runtime = LXSourceRuntime()
        let library = LXSourceLibrary(folder: FileManager.default.temporaryDirectory.appending(path: "lxp-" + entry.key), defaults: UserDefaults(suiteName: "lxp-" + entry.key)!)
        let began = Date()
        do {
            let declared = try await runtime.start(source, script: script)
            let line = declared.keys.sorted().map { $0 + ":" + (declared[$0] ?? []).joined(separator: "/") }.joined(separator: " ")
            print("LXPROBE \(entry.key) name=\(info.name) init=\(String(format: "%.1f", Date().timeIntervalSince(began)))s declared=[\(line)]")
            for (key, platform, id) in songs {
                guard let qualities = declared[key] else { continue }
                let tier = LXSourceKey.quality(from: qualities, for: .high) ?? "320k"
                var track = MusicTrack(platform: platform, songID: id, title: "晴天", artists: ["周杰伦"], album: "叶惠美", duration: 269.4)
                track.ids[platform] = id
                let started = Date()
                do {
                    let url = try await runtime.musicURL(source, library: library, key: key, quality: tier, musicInfo: LXSourceKey.musicInfo(songID: id, platform: platform, track: track))
                    var detail = ""
                    do {
                        let probe = try await MusicProber().probe(ResolvedMusicStream(url: url), expected: 269.4)
                        detail = " audio=\(probe.format.label) \(probe.completeness.rawValue) dur=\(probe.duration.map { String(format: "%.0f", $0) } ?? "-")"
                    } catch { detail = " audio-probe-failed=\(MusicProviderError(error).detail)" }
                    print("LXPROBE \(entry.key) \(key) \(tier) OK \(String(format: "%.1f", Date().timeIntervalSince(started)))s host=\(url.host() ?? "-")\(detail)")
                } catch {
                    print("LXPROBE \(entry.key) \(key) \(tier) FAIL \(String(format: "%.1f", Date().timeIntervalSince(started)))s \(MusicProviderError(error).detail)")
                }
            }
        } catch {
            print("LXPROBE \(entry.key) START-FAILED \(String(format: "%.1f", Date().timeIntervalSince(began)))s \(String(describing: error).prefix(200))")
        }
        await runtime.close(source.id)
    }
    print("LXPROBE done")
}
