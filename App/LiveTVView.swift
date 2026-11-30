import SwiftUI
import TVCore

/// Live TV: the live playlists of the subscriptions (a TVBox configuration's `lives`, or an M3U / TXT playlist added as a
/// subscription of its own), and the channels each one lists. Apple TV first.
struct LiveTVView: View {
    @Environment(Store.self) private var store
    @State private var adding = false
    @State private var address = ""
    @State private var removing: SubscriptionEntry?

    private var playlists: [LiveSource] { store.subscription?.lives ?? [] }

    /// The subscription that is just this playlist (an M3U or TXT address added on its own); removing it removes the playlist.
    /// A TVBox configuration's playlists are managed in Settings with the configuration.
    private func ownSubscription(_ source: LiveSource) -> SubscriptionEntry? {
        store.subscriptions.first { entry in
            guard let document = store.documents[entry.address] else { return false }
            return document.sites.isEmpty && document.lives.count == 1 && document.lives[0].url == source.url
        }
    }

    private func add(_ text: String) {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return }
        Task { await store.importSubscription(address: typed) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                HStack(spacing: 24) {
                    Button { adding = true } label: { Label(L10n.text("Add Live Playlist"), systemImage: "plus") }
                        .disabled(store.importing)
                        .accessibilityIdentifier("live.add")
                    if store.importing { ProgressView() }
                }.tvFocusSection()
                if let error = store.importError {
                    Text(error).foregroundStyle(Brand.amber).accessibilityIdentifier("live.error")
                } else if let notice = store.notice {
                    Text(notice).foregroundStyle(.secondary).accessibilityIdentifier("live.notice")
                }
                if playlists.isEmpty {
                    EmptyResults(symbol: "tv", title: L10n.text("No Live Playlists"),
                                 message: L10n.text("Add an M3U or TXT live playlist, or a TVBox subscription that lists live playlists."))
                } else {
                    VStack(alignment: .leading, spacing: Layout.headerSpacing) {
                        SectionHeader(title: L10n.text("Live Playlists"))
                        LazyVGrid(columns: Layout.cardColumns, spacing: Layout.cardSpacing) {
                            ForEach(playlists) { source in
                                RouteLink { LiveChannelsView(source: source) } label: { LivePlaylistTile(source: source) }
                                    .tileButton()
                                    .accessibilityIdentifier("live.playlist")
                                    .contextMenu {
                                        if let entry = ownSubscription(source) {
                                            Button(role: .destructive) { removing = entry } label: {
                                                Label(L10n.text("Remove Playlist"), systemImage: "trash")
                                            }
                                        }
                                    }
                            }
                        }.tvFocusSection()
                    }
                }
            }.pageContainer()
        }
        .screenBackdrop()
        .tabTitle(L10n.text("Live TV"))
        .alert(L10n.text("Add Live Playlist"), isPresented: $adding) {
            TextField("https://…", text: $address).autocorrectionDisabled()
            Button(L10n.text("Cancel"), role: .cancel) { address = "" }
            Button(L10n.text("Add")) { add(address); address = "" }
        } message: {
            Text(L10n.text("The address of an M3U or TXT live playlist, or of a TVBox subscription that lists live playlists."))
        }
        .confirmationDialog(removing.map { L10n.text("Remove the playlist %@?", $0.title) } ?? "",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button(L10n.text("Remove Playlist"), role: .destructive) { if let removing { store.removeSubscription(removing) } }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.text("It was added as a subscription of its own, so the subscription is removed too."))
        }
        #if DEBUG
        // `-qaLiveAdd <url>` adds a playlist the way the Add Live Playlist dialog does, which a UI test can't type into.
        .task { if let text = UserDefaults.standard.string(forKey: "qaLiveAdd") { add(text) } }
        #endif
    }
}

/// A live playlist as a tile: its name, and where it lives.
struct LivePlaylistTile: View {
    @Environment(\.isFocused) private var isFocused
    let source: LiveSource
    var body: some View {
        HStack(spacing: 20) {
            Image(systemName: "tv").font(.system(size: 40)).frame(width: 72, height: 72)
            VStack(alignment: .leading, spacing: 4) {
                Text(source.name).font(.headline).lineLimit(1)
                Text(source.url.host() ?? source.url.lastPathComponent).font(.subheadline).lineLimit(1)
                    .foregroundStyle(isFocused ? Color.black.opacity(0.6) : Color.secondary)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(isFocused ? Color.black : Color.primary)
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background { TileSurface(focused: isFocused, radius: 28) }
        .accessibilityElement(children: .combine)
    }
}

/// One playlist's channels: its groups as chips, the channels as tiles; a channel plays in the player.
struct LiveChannelsView: View {
    let source: LiveSource
    @Environment(Store.self) private var store
    @State private var channels: [Channel] = []
    @State private var group: String?
    @State private var query = ""
    @State private var loading = false
    @State private var loaded = false
    @State private var error: String?
    @FocusState private var focusedChannel: String?

    /// The groups in the order the playlist lists them.
    private var groups: [String] {
        var seen = Set<String>()
        return channels.map(\.group).filter { seen.insert($0).inserted }
    }
    private var filtered: [Channel] {
        channels.filter { (group == nil || $0.group == group) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Layout.headerSpacing) {
                if loading && channels.isEmpty { ProgressView(L10n.text("Loading channels…")) }
                if let error {
                    EmptyResults(symbol: "exclamationmark.triangle", title: L10n.text("Unable to Load Channels"), message: error,
                                 action: L10n.text("Refresh"), perform: { Task { await load() } })
                }
                if !channels.isEmpty {
                    if groups.count > 1 {
                        ChipRow {
                            HStack(spacing: 12) {
                                Chip(title: L10n.text("All"), selected: group == nil) { group = nil }
                                ForEach(groups, id: \.self) { value in
                                    Chip(title: value.isEmpty ? L10n.text("Ungrouped") : value, selected: group == value) { group = value }
                                }
                            }
                        }.tvFocusSection()
                    }
                    Text(L10n.text("Channels: %lld", filtered.count)).font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("live.count")
                    LazyVGrid(columns: Layout.cardColumns, spacing: Layout.cardSpacing) {
                        ForEach(filtered) { channel in
                            Button { store.liveAll = channels; store.liveGroup = group; store.playing = channel } label: { LiveChannelTile(channel: channel) }
                                .tileButton().accessibilityIdentifier("live.channel")
                                .focused($focusedChannel, equals: channel.id)
                        }
                    }.tvFocusSection()
                }
            }.pageContainer()
        }
        .screenBackdrop()
        .tvSearchEntry(text: $query, prompt: L10n.text("Search channels"))
        .task(id: source.id) { if !loaded { await load() } }
    }

    private func load() async {
        guard !loading else { return }
        loading = true; error = nil
        defer { loading = false; if !Task.isCancelled { loaded = true } }
        do {
            channels = try await HTTPClient().liveChannels(source)
            focusedChannel = channels.first?.id
            if let group, !groups.contains(group) { self.group = nil }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            Diagnostics.shared.record(.warning, "live", "playlist host=\(source.url.host() ?? "-") failed")
            self.error = error.localizedDescription
        }
    }
}

struct LiveChannelTile: View {
    @Environment(\.isFocused) private var isFocused
    let channel: Channel
    var body: some View {
        HStack(spacing: 20) {
            ChannelLogo(channel: channel)
            VStack(alignment: .leading, spacing: 4) {
                Text(channel.name).font(.headline).lineLimit(1)
                Text((channel.group.isEmpty ? L10n.text("Ungrouped") : channel.group)).font(.subheadline).lineLimit(1)
                    .foregroundStyle(isFocused ? Color.black.opacity(0.6) : Color.secondary)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(isFocused ? Color.black : Color.primary)
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background { TileSurface(focused: isFocused, radius: 28) }
        .accessibilityElement(children: .combine)
    }
}

#if os(tvOS)
/// A name in the lists: it shows `width` points and, while focused and longer than that, scrolls to its end and back.
private struct RailLabel: View {
    let text: String
    let width: CGFloat
    var playing = false
    @Environment(\.isFocused) private var focused
    @State private var full: CGFloat = 0
    @State private var offset: CGFloat = 0
    @State private var run = 0
    private var window: CGFloat { width - (playing ? 36 : 0) }
    var body: some View {
        HStack(spacing: 8) {
            Text(text).lineLimit(1).fixedSize()
                .background(GeometryReader { box in Color.clear.onAppear { full = box.size.width }.onChange(of: box.size.width) { _, new in full = new } })
                .offset(x: offset).frame(width: window, alignment: .leading).clipped()
            if playing { Image(systemName: "play.fill") }
        }
        .frame(width: width, alignment: .leading)
        .onChange(of: focused) { _, now in restart(now) }
        .onChange(of: full) { _, _ in restart(focused) }
    }
    private func restart(_ on: Bool) {
        run += 1
        let token = run, overflow = max(0, full - window)
        var reset = Transaction(animation: nil)
        reset.disablesAnimations = true
        withTransaction(reset) { offset = 0 }
        guard on, overflow > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            guard token == run else { return }
            withAnimation(.linear(duration: Double(overflow) / 45).delay(0.8).repeatForever(autoreverses: true)) { offset = -overflow }
        }
    }
}

/// While a live channel plays: a list floating over the left third of the picture, the channels with the categories
/// beside them. Opened by a swipe right (or the centre click) while the channel list is known. Up, Down, Left and Right
/// move inside the lists (they never change channel here); Select on a channel plays it; Menu closes the lists, and so
/// do ten seconds without a press.
struct LiveRail: View {
    @Environment(Store.self) private var store
    let close: () -> Void
    @FocusState private var focus: String?
    @State private var lastTouch = Date()
    @State private var lastFocus: String?
    /// Seconds without a press after which the lists close.
    static let idleSeconds = 10.0

    private var groups: [String] { store.liveGroups }
    private func touch() { lastTouch = Date() }
    /// The channel the focus goes to after a group is picked or Left is pressed: the playing one when the shown list has it,
    /// otherwise the list's first (a group the playing channel is not in).
    private var channelTarget: String? {
        if let id = store.playing?.id, store.liveIDs.contains(id), store.liveList.contains(where: { $0.id == id }) { return "c:" + id }
        return store.liveList.first.map { "c:" + $0.id }
    }
    /// Picks a group, then puts the focus on a channel name of its list (the playing channel when it is in that group).
    private func pick(_ name: String?) {
        touch()
        store.liveGroup = name
        DispatchQueue.main.async { if let target = channelTarget { focus = target } }
    }

    var body: some View {
        GeometryReader { screen in
            let panel = screen.size.width / 3
            let inner = panel - 48
            let groupColumn = (inner * 0.36).rounded(), channelColumn = inner - groupColumn - 12
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 14) {
                    Text(store.playing?.name ?? "").font(.callout).lineLimit(1).accessibilityIdentifier("live.rail.now")
                    HStack(alignment: .top, spacing: 12) {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 8) {
                                    ForEach(store.liveList) { channel in
                                        Button { touch(); store.playing = channel } label: {
                                            RailLabel(text: channel.name, width: channelColumn - 68, playing: channel.id == store.playing?.id)
                                        }
                                        .font(.callout)
                                        .accessibilityIdentifier("live.rail.channel")
                                        .focused($focus, equals: "c:" + channel.id).id(channel.id)
                                    }
                                }
                            }
                            .onAppear { if let id = store.playing?.id { proxy.scrollTo(id, anchor: .center) } }
                        }.contentMargins(.horizontal, 12, for: .scrollContent).scrollClipDisabled()
                        .frame(width: channelColumn).frame(maxHeight: .infinity, alignment: .top).tvFocusSection()
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                Button { pick(nil) } label: { RailLabel(text: L10n.text("All"), width: groupColumn - 68) }
                                    .font(.callout)
                                    .accessibilityIdentifier("live.rail.group").focused($focus, equals: "g:")
                                ForEach(groups, id: \.self) { name in
                                    Button { pick(name) } label: { RailLabel(text: name.isEmpty ? L10n.text("Ungrouped") : name, width: groupColumn - 68) }
                                        .font(.callout)
                                        .accessibilityIdentifier("live.rail.group").focused($focus, equals: "g:" + name)
                                }
                            }
                        }.contentMargins(.horizontal, 12, for: .scrollContent).scrollClipDisabled()
                        .frame(width: groupColumn).frame(maxHeight: .infinity, alignment: .top).tvFocusSection()
                    }
                }
                .padding(.horizontal, 24).padding(.vertical, 40)
                .frame(width: panel, height: screen.size.height, alignment: .topLeading)
                .background(Color.black.opacity(0.7))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("live.rail.panel")
                Spacer(minLength: 0)
            }
        }
        .ignoresSafeArea()
        .onAppear { touch(); if let id = store.playing?.id { focus = "c:" + id } }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Date().timeIntervalSince(lastTouch) >= Self.idleSeconds { close(); break }
            }
        }
        .onExitCommand(perform: close)
        .onChange(of: focus) { _, new in
            touch()
            if let new { lastFocus = new } else {
                // Focus read nothing (a list that was replaced under it): put it back on a name, so Menu stays with the lists.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(200))
                    guard focus == nil else { return }
                    if let last = lastFocus, last.hasPrefix("g:") { focus = last } else if let target = channelTarget { focus = target }
                }
            }
            #if DEBUG
            qaPlayerPost("rail focus=\(new ?? "nil")")
            #endif
        }
        // Right goes to the category list and Left back to the channels, by name: the focus engine alone left focus on nothing here.
        .onMoveCommand { direction in
            touch()
            #if DEBUG
            qaPlayerPost("rail move \(direction) focus=\(focus ?? "nil")")
            #endif
            switch direction {
            // Right drops focus off the buttons (focus reads nil): set it by name whatever it was, unless already on a category.
            case .right: if focus?.hasPrefix("g:") != true { focus = "g:" + (store.liveGroup ?? "") }
            case .left: if focus?.hasPrefix("c:") != true, let target = channelTarget { focus = target }
            default: break
            }
        }
    }
}
#endif
