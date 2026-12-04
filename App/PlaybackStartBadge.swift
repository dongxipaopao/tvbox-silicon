#if !os(macOS)
import SwiftUI
import TVCore

/// A light frosted card at the top left for a few seconds when a video starts: the size with its range tag, the codec
/// with its depth and the bitrate, and the sound. It takes no focus and no touches, and it fades on its own.
struct PlaybackStartBadge: View {
    let session: PlaybackSession
    let channel: Channel
    @State private var sampler = PlaybackInfoSampler()
    @State private var badge: PlaybackInfo.StartBadge?
    @State private var shown = false

    var body: some View {
        Group {
            if let badge { card(badge).opacity(shown ? 1 : 0).transition(.opacity) }
        }
        .allowsHitTesting(false)
        .task(id: channel) { await run() }
    }

    /// Reads the playing item until its size, bitrate and sound are known (or a few seconds pass once the size is), shows
    /// the card for five seconds, then fades it. Once per video.
    private func run() async {
        badge = nil; shown = false
        var firstSeen: Date?
        var latest: PlaybackInfo.StartBadge?
        let began = Date()
        while !Task.isCancelled, Date().timeIntervalSince(began) < 40 {
            if session.showsPicture, session.error == nil, let info = await sampler.sample(session), let found = info.startBadge {
                latest = found
                firstSeen = firstSeen ?? Date()
                if (info.audioCodec != nil && info.bitrate != nil) || Date().timeIntervalSince(firstSeen ?? Date()) >= 3 { break }
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard !Task.isCancelled, let latest else { return }
        badge = latest
        withAnimation(.easeOut(duration: 0.4)) { shown = true }
        try? await Task.sleep(for: .seconds(5))
        guard !Task.isCancelled else { return }
        withAnimation(.easeIn(duration: 0.6)) { shown = false }
    }

    private func card(_ badge: PlaybackInfo.StartBadge) -> some View {
        HStack(spacing: Metrics.gap) {
            VStack(alignment: .leading, spacing: Metrics.line) {
                HStack(spacing: Metrics.chipGap) {
                    Text(badge.resolution).font(.system(size: Metrics.big, weight: .bold))
                    Text(badge.range).font(.system(size: Metrics.chip, weight: .bold))
                        .padding(.horizontal, Metrics.chipPad).padding(.vertical, Metrics.chipPad / 3)
                        .background(Capsule().fill(color(badge.rangeKind)))
                }
                if !badge.detail.isEmpty {
                    Text(badge.detail).font(.system(size: Metrics.small, weight: .medium)).opacity(0.9)
                }
            }
            if let audio = badge.audio {
                Rectangle().fill(.white.opacity(0.45)).frame(width: 1, height: Metrics.big * 1.5)
                VStack(alignment: .leading, spacing: Metrics.line) {
                    Text(audio).font(.system(size: Metrics.big * 0.85, weight: .bold))
                    if let channels = badge.channels { Text(channels).font(.system(size: Metrics.small, weight: .medium)).opacity(0.9) }
                }
            }
        }
        .lineLimit(1).fixedSize()
        .foregroundStyle(.white)
        .padding(.horizontal, Metrics.padX).padding(.vertical, Metrics.padY)
        .background(RoundedRectangle(cornerRadius: Metrics.corner, style: .continuous).fill(Color(red: 0.62, green: 0.69, blue: 0.80).opacity(0.5)))
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Metrics.corner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Metrics.corner, style: .continuous).strokeBorder(.white.opacity(0.35), lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 10, y: 3)
        .padding(.leading, Metrics.outerX).padding(.top, Metrics.outerY)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([badge.resolution, badge.range, badge.detail, badge.audio, badge.channels].compactMap { $0 }.joined(separator: " "))
        .accessibilityIdentifier("player.startBadge")
    }

    private func color(_ kind: String) -> Color {
        switch kind {
        case "dv": Color(red: 0.55, green: 0.30, blue: 0.85)
        case "hdr": Color(red: 0.86, green: 0.55, blue: 0.10)
        case "hlg": Color(red: 0.12, green: 0.62, blue: 0.62)
        default: Color.white.opacity(0.28)
        }
    }

    private enum Metrics {
        #if os(tvOS)
        static let big: CGFloat = 38, chip: CGFloat = 20, small: CGFloat = 22, gap: CGFloat = 22, line: CGFloat = 2, chipGap: CGFloat = 10, chipPad: CGFloat = 12
        static let padX: CGFloat = 26, padY: CGFloat = 14, corner: CGFloat = 30, outerX: CGFloat = 80, outerY: CGFloat = 50
        #else
        static let big: CGFloat = 20, chip: CGFloat = 11, small: CGFloat = 12, gap: CGFloat = 12, line: CGFloat = 1, chipGap: CGFloat = 6, chipPad: CGFloat = 7
        static let padX: CGFloat = 14, padY: CGFloat = 8, corner: CGFloat = 16, outerX: CGFloat = 16, outerY: CGFloat = 10
        #endif
    }
}
#endif
