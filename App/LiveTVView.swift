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
/// While a live channel plays: the channel list on the right of the picture, and the categories to its right. Opened by the
/// centre click that shows the transport bar. Up, Down, Left and Right move inside the lists (they never change channel
/// here); Select on a channel plays it; Menu closes the lists.
struct LiveRail: View {
    @Environment(Store.self) private var store
    let close: () -> Void
    @FocusState private var focus: String?

    private var groups: [String] {
        var seen = Set<String>()
        return store.liveAll.map(\.group).filter { seen.insert($0).inserted }
    }
    var body: some View {
        HStack(spacing: 0) {
            Spacer()
            VStack(alignment: .leading, spacing: 14) {
                Text(store.playing?.name ?? "").font(.headline).lineLimit(1).accessibilityIdentifier("live.rail.now")
                HStack(alignment: .top, spacing: 24) {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(store.liveList) { channel in
                                    Button { store.playing = channel } label: {
                                        HStack {
                                            Text(channel.name).lineLimit(1)
                                            Spacer(minLength: 8)
                                            if channel.id == store.playing?.id { Image(systemName: "play.fill") }
                                        }.frame(width: 520, alignment: .leading)
                                    }
                                    .accessibilityIdentifier("live.rail.channel")
                                    .focused($focus, equals: "c:" + channel.id).id(channel.id)
                                }
                            }
                        }
                        .onAppear { if let id = store.playing?.id { proxy.scrollTo(id, anchor: .center) } }
                    }.frame(width: 560).frame(maxHeight: .infinity, alignment: .top).tvFocusSection()
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            Button { store.liveGroup = nil } label: { Text(L10n.text("All")).frame(width: 260, alignment: .leading) }
                                .accessibilityIdentifier("live.rail.group").focused($focus, equals: "g:")
                            ForEach(groups, id: \.self) { name in
                                Button { store.liveGroup = name } label: { Text(name.isEmpty ? L10n.text("Ungrouped") : name).lineLimit(1).frame(width: 260, alignment: .leading) }
                                    .accessibilityIdentifier("live.rail.group").focused($focus, equals: "g:" + name)
                            }
                        }
                    }.frame(width: 300).frame(maxHeight: .infinity, alignment: .top).tvFocusSection()
                }
            }
            .padding(30)
            .frame(maxHeight: .infinity)
            .background(Color.black.opacity(0.7))
        }
        .ignoresSafeArea()
        .onAppear { if let id = store.playing?.id { focus = "c:" + id } }
        .onExitCommand(perform: close)
        #if DEBUG
        .onChange(of: focus) { _, new in qaPlayerPost("rail focus=\(new ?? "nil")") }
        #endif
        // Right goes to the category list and Left back to the channels, by name: the focus engine alone left focus on nothing here.
        .onMoveCommand { direction in
            #if DEBUG
            qaPlayerPost("rail move \(direction) focus=\(focus ?? "nil")")
            #endif
            switch direction {
            // Right drops focus off the buttons (focus reads nil): set it by name whatever it was, unless already on a category.
            case .right: if focus?.hasPrefix("g:") != true { focus = "g:" + (store.liveGroup ?? "") }
            case .left: if focus?.hasPrefix("c:") != true, let id = store.playing?.id { focus = "c:" + id }
            default: break
            }
        }
    }
}
#endif
