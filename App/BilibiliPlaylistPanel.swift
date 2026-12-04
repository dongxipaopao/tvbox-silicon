import SwiftUI
import TVCore

#if os(iOS) || os(tvOS)
/// The Bilibili list that is playing, in a narrow panel (a fifth of the width) on the left of the full-screen player.
/// With a creator picked on the Subscriptions tab the list holds only their videos. Choosing a row plays it; the list
/// grows by a page when its end comes into view.
struct BilibiliPlaylistPanel: View {
    @Environment(Store.self) private var store
    let close: () -> Void
    @State private var videos: [Video] = []
    @State private var current = 0
    @State private var extending = false
    @State private var lastTouch = Date()
    @FocusState private var focus: String?
    /// Seconds without a press after which the panel closes by itself.
    private static let idleSeconds = 10.0

    private func reload() {
        guard let feed = store.bilibiliFeed else { return }
        videos = feed.videos
        current = feed.index
    }

    private func extend() {
        guard !extending, let feed = store.bilibiliFeed else { return }
        extending = true
        Task { @MainActor in
            await feed.extend()
            reload()
            extending = false
        }
    }

    private func row(_ index: Int, _ video: Video) -> some View {
        Button {
            lastTouch = Date()
            store.playBilibili(at: index)
            close()
        } label: {
            HStack(alignment: .top, spacing: 6) {
                if index == current { Image(systemName: "play.fill") }
                Text(video.name).lineLimit(3).multilineTextAlignment(.leading)
            }
            #if os(tvOS)
            .font(.caption)
            #else
            .font(.caption2)
            #endif
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6).padding(.horizontal, 8)
            .foregroundStyle(index == current ? Color.accentColor : Color.white)
            .contentShape(Rectangle())
        }
        #if os(iOS)
        .buttonStyle(.plain)
        #endif
        .focused($focus, equals: video.id)
        .id(video.id)
        .onAppear { if index >= videos.count - 3 { extend() } }
    }

    var body: some View {
        GeometryReader { screen in
            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(videos.enumerated()), id: \.element.id) { index, video in row(index, video) }
                        }
                        .padding(.vertical, 20)
                    }
                    .onAppear {
                        reload()
                        if videos.indices.contains(current) {
                            proxy.scrollTo(videos[current].id, anchor: .center)
                            focus = videos[current].id
                        }
                    }
                }
                .frame(width: screen.size.width / 5)
                .background(Color.black.opacity(0.75))
                #if os(iOS)
                // A tap beside the panel puts it away.
                Color.clear.contentShape(Rectangle()).onTapGesture(perform: close)
                #else
                Spacer(minLength: 0)
                #endif
            }
        }
        #if os(tvOS)
        .ignoresSafeArea()
        .onMoveCommand { _ in lastTouch = Date() }
        .onExitCommand(perform: close)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Date().timeIntervalSince(lastTouch) >= Self.idleSeconds { close(); break }
            }
        }
        #endif
        .accessibilityIdentifier("bilibili.playlist")
    }
}
#endif
