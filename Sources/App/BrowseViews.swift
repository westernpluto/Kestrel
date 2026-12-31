import SwiftUI

/// Live channels and categories, side by side: swipe between them or use the switch on top.
struct BrowseView: View {
  enum Mode: String, CaseIterable, Hashable { case live = "Live", categories = "Categories" }
  @State private var margins = PageMarginProbe.latest
  @State private var width: CGFloat = 0
  @Environment(\.horizontalSizeClass) private var sizeClass
  @State private var mode: Mode = .live
  @StateObject private var streams = Paginator<LiveStream> { cursor in
    let filter = StreamFilter.shared.snapshot
    return try await TwitchAPI.shared.topStreams(after: cursor, sort: filter.sort, languages: filter.languages)
  }
  @ObservedObject private var filter = StreamFilter.shared
  @StateObject private var categories = Paginator<Category> { try await TwitchAPI.shared.topCategories(after: $0, first: 100) }

  /// The switch in the middle, under the sections: an iPad too narrow for it beside them.
  private var switchBelow: Bool { ScrolledTitle.sectionsOnTop(sizeClass) && !Mac.running && width < 1000 }

  var body: some View {
    TabView(selection: $mode) {
      FeedList(refresh: { [streams] in await streams.refresh() }) {
        StreamRows(
          paginator: streams, ending: "Twitch only sends the start of this list. Pick a category to see more.",
          onward: ("See categories", { withAnimation(Motion.large) { mode = .categories } }))
      }
      .background(PagerEdgeEffectOff())
      .tag(Mode.live)
      FeedList(refresh: { [categories] in await categories.refresh() }) {
        CategoryRows(paginator: categories)
      }
      .background(PagerEdgeEffectOff())
      .tag(Mode.categories)
    }
    .tabViewStyle(.page(indexDisplayMode: .never))
    // (Inside a pager iOS gives its pages a small phone's margins, whatever the screen: read out here.)
    .environment(\.outerMargins, margins)
    .background(PageMarginProbe(margins: $margins).ignoresSafeArea())
    .background(
      GeometryReader { proxy in
        Color.clear.onAppear { width = proxy.size.width }.onChange(of: proxy.size.width) { width = $0 }
      }
    )
    // (A paged TabView cuts its pages off at the safe area: the feed ended in a hard edge above the
    // tab bar and under the buttons at the top, where every other list runs on underneath them.)
    .ignoresSafeArea(.container, edges: .vertical)
    // (Nor can the bar tell what's under it in here: it stayed a grey box the whole time, cut off beside
    // iPhone Duo's status strip. The feed fades out under the buttons instead, as in the other lists.)
    .toolbarBackground(.hidden, for: .navigationBar)
    .overlay(alignment: .top) {
      GeometryReader { proxy in
        LinearGradient(
          stops: [.init(color: .black.opacity(0.9), location: 0), .init(color: .black.opacity(0.65), location: 0.6), .init(color: .clear, location: 1)],
          startPoint: .top, endPoint: .bottom
        )
        .frame(height: proxy.safeAreaInsets.top + 12)
        .ignoresSafeArea()
      }
      .allowsHitTesting(false)
    }
    .toolbar {
      ToolbarItem(placement: .navigationBarTrailing) {
        if mode == .live { StreamFilterMenu(filter: filter, inCategory: false) }
      }
      // (At the side, not in the middle: there it moved over as the filter came and went.)
      // (On an iPad with room for it beside the sections; else under them: without the room iOS put it away in
      // a menu.)
      ToolbarItem(placement: switchBelow ? .principal : .navigationBarLeading) {
        Picker("Browse", selection: $mode.animation(Motion.large)) {
          ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .frame(width: 240)
      }
    }
    // (Its name is for the back button of the pages opened from it: the switch says what this is.)
    .untitled("Browse", middle: switchBelow)
    .task {
      if streams.items.isEmpty { await streams.refresh() }
      // (Ready for the switch: loading as it was tapped, they cut its slide short, to a spinner.)
      if categories.items.isEmpty { await categories.refresh() }
    }
    .onChange(of: filter.version) { _ in Task { await streams.refresh(other: true) } }
    .reloadsWhenBack(streams.error != nil) { [streams] in await streams.refresh() }
    .reloadsWhenBack(categories.error != nil) { [categories] in await categories.refresh() }
    .onReceive(NotificationCenter.default.publisher(for: ScreenTour.showCategories)) { _ in
      withAnimation(Motion.large) { mode = mode == .categories ? .live : .categories }
    }
    .onChange(of: mode) { newMode in
      if newMode == .categories, categories.items.isEmpty, !categories.isLoading { Task { await categories.refresh() } }
    }
  }
}

/// Live streams inside a FeedList: rows on a phone, cards in columns on a wide screen.
struct StreamRows: View {
  @ObservedObject var paginator: Paginator<LiveStream>
  var showCategory = true
  /// Shown at the end when Twitch won't send the rest, with a way to see more.
  var ending = "Twitch only sends the start of this list. Pick a language at the top to see others."
  var onward: (title: String, run: () -> Void)?

  var body: some View {
    if let error = paginator.error, !paginator.items.isEmpty { StaleNote(message: error) }
    AdaptiveFeed(items: paginator.items, reached: { paginator.loadMoreIfNeeded(current: $0) }) { stream in
      StreamTile(stream: stream, showCategory: showCategory)
    }
    if paginator.isLoading {
      ProgressView().frame(maxWidth: .infinity).padding().feedRow()
    } else if paginator.cutShort {
      ListEnd(message: ending, action: onward).feedRow()
    }
    if let error = paginator.error, paginator.items.isEmpty {
      ErrorBanner(message: error) { Task { await paginator.refresh() } }.feedRow()
    }
  }
}

/// Categories as rows of box art (inside a FeedList): three to a row on a phone, more on a wide
/// screen (an even number, so iPhone Duo's fold falls between them).
struct CategoryRows: View {
  @ObservedObject var paginator: Paginator<Category>

  var body: some View {
    CategoryGrid(items: paginator.items) { paginator.loadMoreIfNeeded(current: $0) }
    if paginator.isLoading {
      ProgressView().frame(maxWidth: .infinity).padding().feedRow()
    } else if paginator.cutShort {
      ListEnd(message: "Twitch only lists its top \(paginator.items.count) categories. Search finds the others.").feedRow()
    }
    if let error = paginator.error, paginator.items.isEmpty {
      ErrorBanner(message: error) { Task { await paginator.refresh() } }.feedRow()
    }
  }
}

/// Categories side by side, a line of them to a list row (Browse's, and Search's before anything's typed).
struct CategoryGrid: View {
  let items: [Category]
  /// Only as many as fill their lines (where there's no more to come, and nothing says how many there are).
  var wholeLines = false
  /// The last of a line came on screen (to load more).
  var reached: (Category) -> Void = { _ in }
  @EnvironmentObject private var app: AppModel
  @Environment(\.feedWidth) private var width
  @Environment(\.dynamicTypeSize) private var typeSize

  private var columns: Int {
    // (An even number on a wide screen, so iPhone Duo's fold falls between them. Two at the largest text
    // sizes: in three, a name was a few letters.)
    width >= 600 ? FeedGrid.columns(width, tile: 124) : typeSize.isAccessibilitySize ? 2 : 3
  }

  var body: some View {
    let columns = self.columns
    let items = wholeLines && self.items.count > columns ? Array(self.items.prefix(self.items.count / columns * columns)) : self.items
    let rows = stride(from: 0, to: items.count, by: columns).map { Array(items[$0..<min($0 + columns, items.count)]) }
    ForEach(rows, id: \.first?.id) { row in
      HStack(alignment: .top, spacing: Space.edge) {
        ForEach(row) { category in
          Button {
            Keyboard.dismiss()
            app.push(.category(category))
          } label: {
            CategoryTile(category: category)
          }
          .buttonStyle(PressableStyle(scale: 0.96))
          .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        // Keep the last row's tiles the same width as the others.
        ForEach(0..<(columns - row.count), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity) }
      }
      .feedRow()
      .onAppear { if let last = row.last { reached(last) } }
    }
  }
}

struct CategoryView: View {
  let category: Category
  @StateObject private var streams: Paginator<LiveStream>

  init(category: Category) {
    self.category = category
    let id = category.id
    _streams = StateObject(
      wrappedValue: Paginator { cursor in
        let filter = StreamFilter.shared.snapshot
        return try await TwitchAPI.shared.categoryStreams(
          id: id, after: cursor, sort: filter.categorySort, languages: filter.languages)
      })
  }

  @ObservedObject private var filter = StreamFilter.shared
  @State private var pastHeader = false

  var body: some View {
    FeedList(refresh: { [streams] in await streams.refresh() }) {
      HStack(spacing: Space.edge) {
        RemoteImage(url: TwitchAPI.image(category.boxArtURL, width: 285, height: 380))
          .frame(width: 72, height: 96)
          .clipShape(RoundedRectangle(cornerRadius: Corner.picture, style: .continuous))
        VStack(alignment: .leading, spacing: Space.line) {
          Text(category.name).font(.title2.weight(.bold)).lineLimit(3)
          if category.viewers > 0 {
            Text("\(Format.viewers(category.viewers)) watching").font(.subheadline).foregroundColor(.secondary)
          }
        }
        Spacer(minLength: 0)
      }
      .accessibilityElement(children: .combine)
      .accessibilityAddTraits(.isHeader)
      .feedRow(top: Space.tight)
      .onAppear { pastHeader = false }
      .onDisappear { pastHeader = true }
      StreamRows(paginator: streams, showCategory: false)
    }
    .scrolledTitle(category.name, shown: pastHeader)
    .toolbar {
      ToolbarItem(placement: .navigationBarTrailing) { StreamFilterMenu(filter: filter, inCategory: true) }
    }
    .onChange(of: filter.version) { _ in Task { await streams.refresh(other: true) } }
    .reloadsWhenBack(streams.error != nil) { [streams] in await streams.refresh() }
    .task { if streams.items.isEmpty { await streams.refresh() } }
  }
}

/// The most watched live streams right now (a couple of hundred), kept for a couple of minutes:
/// what Search shows before anything's typed, and what it looks through for titles, tags and
/// categories (Twitch's own search only knows channel and category names).
@MainActor
final class LiveIndex {
  static let shared = LiveIndex()
  private(set) var streams: [LiveStream] = []
  private var fetchedAt = Date.distantPast
  private var loading: Task<[LiveStream], Never>?

  /// - Parameter firstPage: the first page, if it's just been fetched (Search's top streams are
  ///   the same page: it was fetched twice).
  func load(force: Bool = false, firstPage: Page<LiveStream>? = nil) async -> [LiveStream] {
    if !force, !streams.isEmpty, Date().timeIntervalSince(fetchedAt) < 120 { return streams }
    if let loading { return await loading.value }
    let task = Task { () -> [LiveStream] in
      // Twitch's own page size (bigger pages came back empty).
      var all: [LiveStream] = firstPage?.items ?? []
      var cursor: String? = firstPage?.cursor
      if let firstPage, !firstPage.hasNextPage || cursor == nil { return all }
      for _ in 0..<(firstPage == nil ? 7 : 6) {
        guard let page = try? await TwitchAPI.shared.topStreams(after: cursor, first: 30), !page.items.isEmpty else { break }
        all += page.items
        cursor = page.cursor
        if !page.hasNextPage || cursor == nil || all.count >= 200 { break }
      }
      return all
    }
    loading = task
    let result = await task.value
    loading = nil
    if !result.isEmpty {
      // Each channel once (a stream can show up on two pages while viewer counts move).
      var seen = Set<String>()
      streams = result.filter { seen.insert($0.channel.id).inserted }
      fetchedAt = Date()
    }
    return streams
  }

  /// Every word of the search is somewhere in the stream's title, tags, category or name.
  static func matches(_ stream: LiveStream, words: [String]) -> Bool {
    let text = ([stream.title, stream.channel.name, stream.channel.login, stream.category?.name ?? ""] + stream.tags)
      .joined(separator: " ")
    return words.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
  }
}

/// Channels opened from Search, newest first (the search page shows them before anything's typed).
struct RecentChannel: Codable, Hashable, Identifiable {
  var id: String
  var login: String
  var name: String
  var image: String?

  init(_ channel: Channel) {
    id = channel.id
    login = channel.login
    name = channel.name
    image = channel.profileImageURL
  }

  var channel: Channel { Channel(id: id, login: login, displayName: name, profileImageURL: image) }
}

@MainActor
final class SearchModel: ObservableObject {
  @Published var text = ""
  /// Streamers opened from Search, newest first.
  @Published private(set) var recent: [RecentChannel] = SearchModel.loadRecent()
  private static let recentKey = "searchRecentChannels.v1"
  @Published private(set) var channels: [ChannelSearchResult] = []
  /// Live streams whose title, tags or category match.
  @Published private(set) var streams: [LiveStream] = []
  @Published private(set) var categories: [Category] = []
  /// The biggest categories right now (shown before anything's typed).
  @Published private(set) var top: [Category] = []
  private var topLoadedAt = Date.distantPast
  @Published private(set) var isLoading = false
  @Published private(set) var error: String?
  private var task: Task<Void, Never>?
  /// When the results on screen were fetched (who's live changes: old results get refreshed).
  private var searchedAt = Date.distantPast

  var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

  /// - Parameter debounce: wait a moment first (while typing).
  func search(debounce: Bool = true) {
    task?.cancel()
    let query = self.query
    guard query.count >= 2 else {
      channels = []
      streams = []
      categories = []
      error = nil
      return
    }
    task = Task {
      if debounce { try? await Task.sleep(nanoseconds: 300_000_000) }
      guard !Task.isCancelled else { return }
      isLoading = true
      defer { isLoading = false }
      let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
      async let c = TwitchAPI.shared.searchChannels(query)
      async let g = TwitchAPI.shared.searchCategories(query, first: 10)
      // A single word may be a tag ("speedrun", "English").
      async let tagged: [LiveStream] = words.count == 1 ? ((try? await TwitchAPI.shared.tagStreams(query)) ?? []) : []
      let index = Task { await LiveIndex.shared.load() }
      do {
        let (foundChannels, foundCategories) = try await (c, g)
        let fromTags = await tagged
        let live = await index.value
        guard !Task.isCancelled else { return }
        // Live channels first, then by followers.
        channels = foundChannels.sorted { a, b in
          if (a.liveViewers != nil) != (b.liveViewers != nil) { return a.liveViewers != nil }
          return (a.followers ?? 0) > (b.followers ?? 0)
        }
        categories = foundCategories
        // Streams that match by title, tag or category, most watched first (a channel found by
        // name already has its own row).
        let named = Set(channels.map(\.channel.id))
        var seen = Set<String>()
        streams = (fromTags + live.filter { LiveIndex.matches($0, words: words) })
          .filter { !named.contains($0.channel.id) && seen.insert($0.channel.id).inserted }
          .sorted { $0.viewers > $1.viewers }
          .prefix(40)
          .map { $0 }
        error = nil
        searchedAt = Date()
      } catch {
        if !Task.isCancelled { self.error = error.plain }
      }
    }
  }

  /// Couldn't fetch what's on (shown with a retry instead of a spinner that never ends).
  @Published private(set) var topError: String?

  /// Somewhere to go before anything's typed (the index for searching titles and tags fills in
  /// behind it).
  func loadTop(force: Bool = false) async {
    // (Each time the tab came up: fetched again only once a minute old.)
    if !force, !top.isEmpty, Date().timeIntervalSince(topLoadedAt) < 60 { return }
    topLoadedAt = Date()
    do {
      let page = try await TwitchAPI.shared.topCategories(after: nil, first: 24)
      top = page.items
      topError = page.items.isEmpty ? "Nothing came back from Twitch." : nil
    } catch {
      if top.isEmpty { topError = error.plain }
    }
    Task { _ = await LiveIndex.shared.load(force: force) }
  }

  /// Back on the search after a while: fetch the results again (live or not, viewers).
  func refreshIfStale() {
    guard query.count >= 2, Date().timeIntervalSince(searchedAt) > 20 else { return }
    search(debounce: false)
  }

  /// Pull to refresh.
  func refresh() async {
    if query.count >= 2 {
      search(debounce: false)
      await task?.value
    } else {
      await loadTop(force: true)
    }
  }

  /// A streamer was opened from Search: first in the recent row.
  func remember(_ channel: Channel) {
    recent.removeAll { $0.id == channel.id }
    recent.insert(RecentChannel(channel), at: 0)
    recent = Array(recent.prefix(16))
    if let data = try? JSONEncoder().encode(recent) { UserDefaults.standard.set(data, forKey: Self.recentKey) }
  }

  func forget(_ channel: RecentChannel) {
    recent.removeAll { $0.id == channel.id }
    if let data = try? JSONEncoder().encode(recent) { UserDefaults.standard.set(data, forKey: Self.recentKey) }
  }

  func clearRecent() {
    recent = []
    UserDefaults.standard.removeObject(forKey: Self.recentKey)
  }

  private static func loadRecent() -> [RecentChannel] {
    guard let data = UserDefaults.standard.data(forKey: recentKey) else { return [] }
    return (try? JSONDecoder().decode([RecentChannel].self, from: data)) ?? []
  }
}

/// Search: streamers you've looked up before and the biggest categories until you type (it was the
/// same live streams as Browse, over again); then channels by name, live streams by title, tag or category, and categories.
struct SearchView: View {
  @StateObject private var model = SearchModel()
  @EnvironmentObject private var app: AppModel
  /// Removing streamers from Recent: each picture shows a ✕, and a tap takes it off.
  @State private var editingRecent = false

  var body: some View {
    // (The same rows as every other list: in grouped cards, streams looked one way here and another everywhere
    // else, and the cards' own insets took a sixth of a phone's width.)
    FeedList(refresh: { [model] in await model.refresh() }) {
      if model.query.isEmpty {
        if !model.recent.isEmpty { recentRow }
        if !model.top.isEmpty {
          FeedHeader(title: "Popular categories", first: model.recent.isEmpty)
          CategoryGrid(items: model.top, wholeLines: true)
        } else if let error = model.topError {
          ErrorBanner(message: error) { Task { await model.loadTop(force: true) } }.feedRow()
        } else {
          ProgressView().frame(maxWidth: .infinity).padding(Space.section).feedRow()
        }
      } else {
        results
      }
    }
    // Scrolling puts the search keyboard away (a tap on a result opens it straight away).
    .scrollDismissesKeyboard(.immediately)
    .task { await model.loadTop() }
    .onAppear { model.refreshIfStale() }
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
      model.refreshIfStale()
    }
    .searchable(text: $model.text, placement: .navigationBarDrawer(displayMode: .always), prompt: "Streamers, titles, tags, categories")
    .autocorrectionDisabled()
    .textInputAutocapitalization(.never)
    .onChange(of: model.text) { _ in model.search() }
    .onReceive(NotificationCenter.default.publisher(for: ScreenTour.searchFor)) { note in model.text = note.object as? String ?? "" }
    .onSubmit(of: .search) { model.search(debounce: false) }
    .reloadsWhenBack(model.topError != nil || model.error != nil) { [model] in await model.refresh() }
    .sectionTitle("Search")
  }

  // MARK: Before typing

  /// Streamers looked up before, as a row of pictures. Edit (or holding one) puts a ✕ on each, and
  /// a tap then takes just that one off.
  @ViewBuilder
  private var recentRow: some View {
    FeedHeader(title: "Recent", first: true) {
      HStack(spacing: Space.gap) {
        if editingRecent {
          Button("Clear all", role: .destructive) {
            withAnimation(Motion.small) {
              model.clearRecent()
              editingRecent = false
            }
          }
          .foregroundColor(.red)
        }
        Button(editingRecent ? "Done" : "Edit") {
          withAnimation(Motion.small) { editingRecent.toggle() }
        }
        .foregroundColor(.accentTeal)
      }
      .font(.subheadline.weight(.semibold))
      // (Plain: in a list, a tap anywhere on the row pressed every button in it.)
      .buttonStyle(.plain)
    }
    FeedStrip(spacing: Space.small, overhang: Self.recentOverhang) {
      ForEach(model.recent) { recent in recentAvatar(recent) }
    }
  }

  /// A name can be wider than its picture: the pictures, not the names' room, line up with the page's edge.
  private static let recentOverhang: CGFloat = 6

  private func recentAvatar(_ recent: RecentChannel) -> some View {
    VStack(spacing: Space.tight) {
      Avatar(url: recent.image, size: 56)
        .overlay(alignment: .topTrailing) {
          if editingRecent {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: 20, weight: .semibold))
              .symbolRenderingMode(.palette)
              .foregroundStyle(.white, Color(white: 0.35))
              .background(Circle().fill(Color.black).padding(2))
              .offset(x: 6, y: -6)
              .transition(.scale.combined(with: .opacity))
          }
        }
        .scaleEffect(editingRecent ? 0.92 : 1)
      Text(recent.name).font(.caption2.weight(.medium)).foregroundColor(.primary).lineLimit(1)
        .frame(width: 56 + 2 * Self.recentOverhang)
    }
    .contentShape(Rectangle())
    // Just this picture reacts (a link here lit up the whole row).
    .onTapGesture {
      if editingRecent {
        withAnimation(Motion.small) {
          model.forget(recent)
          if model.recent.isEmpty { editingRecent = false }
        }
      } else {
        model.remember(recent.channel)
        app.push(.channel(recent.channel))
      }
    }
    .onLongPressGesture(minimumDuration: 0.4) {
      guard !editingRecent else { return }
      UIImpactFeedbackGenerator(style: .medium).impactOccurred()
      withAnimation(Motion.small) { editingRecent = true }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(recent.name)
    .accessibilityAddTraits(.isButton)
    .accessibilityHint(editingRecent ? "Removes it from Recent" : "Opens the channel")
    .accessibilityAction(named: "Remove from Recent") { withAnimation(Motion.small) { model.forget(recent) } }
  }

  // MARK: Results

  @ViewBuilder
  private var results: some View {
    if !model.channels.isEmpty {
      FeedHeader(title: "Channels", first: true)
      AdaptiveFeed(items: Array(model.channels.prefix(8))) { result in
        // A plain button, not a link with a tap watcher added: that pair often swallowed the
        // tap in a list.
        Button {
          model.remember(result.channel)
          Keyboard.dismiss()
          app.push(.channel(result.channel))
        } label: {
          ChannelRow(
            channel: result.channel,
            subtitle: result.followers.map { "\(Format.viewers($0)) followers" },
            liveViewers: result.liveViewers)
        }
        .buttonStyle(PressableStyle(scale: 0.98))
        .swipeActions {
          if result.liveViewers != nil {
            Button("Watch") {
              model.remember(result.channel)
              app.playing = .live(result.channel)
            }
            .tint(.accentTeal)
          }
        }
      }
    }
    if !model.streams.isEmpty {
      FeedHeader(title: "Live streams", first: model.channels.isEmpty)
      AdaptiveFeed(items: model.streams) { stream in
        StreamTile(stream: stream) {
          model.remember(stream.channel)
          Keyboard.dismiss()
        }
      }
    }
    if !model.categories.isEmpty {
      FeedHeader(title: "Categories", first: model.channels.isEmpty && model.streams.isEmpty)
      FeedStrip(spacing: Space.edge) {
        ForEach(model.categories) { category in
          Button {
            Keyboard.dismiss()
            app.push(.category(category))
          } label: {
            CategoryTile(category: category).frame(width: 104)
          }
          .buttonStyle(PressableStyle(scale: 0.96))
        }
      }
    }
    if let error = model.error { ErrorBanner(message: error) { model.search() }.feedRow() }
    if model.query.count >= 2, !model.isLoading, model.channels.isEmpty, model.streams.isEmpty, model.categories.isEmpty,
      model.error == nil
    {
      EmptyState(systemImage: "magnifyingglass", title: "No results", message: "Try a streamer's name, a word from a title, or a tag.")
        .feedRow()
    }
    if model.isLoading, model.channels.isEmpty, model.streams.isEmpty {
      ProgressView().frame(maxWidth: .infinity).padding(Space.section).feedRow()
    }
  }
}

/// Who you follow: your Twitch follows when signed in, plus channels hearted in Kestrel.
@MainActor
final class FollowingStore: ObservableObject {
  static let shared = FollowingStore()

  struct OfflineChannel: Identifiable {
    var channel: Channel
    var lastLive: Date?
    var id: String { channel.id }
  }

  @Published private(set) var live: [LiveStream] = []
  @Published private(set) var offline: [OfflineChannel] = []
  /// Channels followed on Twitch (the player shows these hearts filled).
  @Published private(set) var twitchFollowIDs: Set<String> = []
  @Published private(set) var isLoading = false
  @Published private(set) var loaded = false
  @Published private(set) var error: String?
  /// Something to tell the user: a follow that didn't go through, a link that couldn't be opened.
  @Published var notice: String?
  private(set) var noticeTitle = "Following"

  func tell(_ message: String, title: String = "Following") {
    noticeTitle = title
    notice = message
  }
  private var lastRefresh = Date.distantPast
  /// Follows changed here recently: Twitch's list can take a moment to catch up.
  private var recentChanges: [String: (follow: Bool, at: Date)] = [:]

  private var current: Task<Void, Never>?

  func refreshIfStale() async {
    if Date().timeIntervalSince(lastRefresh) > 60 { await refresh() }
  }

  /// What the list was last loaded for (the account and hearted channels).
  private var loadedFor: String?

  /// For the Following tab: loaded again when what it's for has changed, else only once stale.
  func refresh(for key: String) async {
    if key != loadedFor {
      // (The first time, one already under way will do; after a change, a fresh one.)
      let changed = loadedFor != nil
      loadedFor = key
      if changed { await refresh(force: true) } else if Date().timeIntervalSince(lastRefresh) > 60 || !loaded { await refresh() }
    } else {
      await refreshIfStale()
    }
  }

  /// Whose follows were loaded last.
  private var followsOf: String?

  /// Signed in: who you follow, whichever section the app opened on. (Loaded only by the Following
  /// tab, every heart was empty until it had been opened once.)
  func loadFollows(of login: String) async {
    guard followsOf != login else { return }
    // (One already under way may do; from before signing in, it doesn't.)
    await refresh()
    if followsOf != login { await refresh(force: true) }
  }

  /// Runs one refresh at a time; a pull to refresh waits for the one already running.
  func refresh(force: Bool = false) async {
    if let current {
      await current.value
      if !force { return }
    }
    let task = Task { await load() }
    current = task
    await task.value
    current = nil
  }

  /// Follows or unfollows on Twitch, showing the change at once. If Twitch won't take it, a follow
  /// is kept in Kestrel's own list instead.
  @MainActor
  func setFollowed(_ channel: Channel, _ follow: Bool) async {
    if follow { twitchFollowIDs.insert(channel.id) } else { twitchFollowIDs.remove(channel.id) }
    recentChanges[channel.id] = (follow, Date())
    do {
      do {
        let headers = try await TwitchIntegrity.shared.headers()
        try await TwitchAPI.shared.setFollow(follow, channelID: channel.id, headers: headers)
      } catch TwitchAPIError.gql(let message) where message.localizedCaseInsensitiveContains("integrity") {
        // The token ran out or wasn't accepted: get a fresh one and try once more.
        let headers = try await TwitchIntegrity.shared.headers(refresh: true)
        try await TwitchAPI.shared.setFollow(follow, channelID: channel.id, headers: headers)
      }
      ActivityLog.shared.add(follow ? "Followed \(channel.name) on Twitch" : "Unfollowed \(channel.name) on Twitch")
      if !follow, FavoritesStore.shared.contains(channel) { FavoritesStore.shared.toggle(channel) }
      Task {
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        await refresh(force: true)
      }
    } catch {
      recentChanges[channel.id] = nil
      if follow { twitchFollowIDs.remove(channel.id) } else { twitchFollowIDs.insert(channel.id) }
      ActivityLog.shared.add("Couldn't \(follow ? "follow" : "unfollow") \(channel.name) on Twitch: \(error.localizedDescription)")
      if follow {
        if !FavoritesStore.shared.contains(channel) { FavoritesStore.shared.toggle(channel) }
        tell("Twitch didn't accept the follow, so \(channel.name) was added to Kestrel's Following list instead. (\(error.plain))")
      } else {
        tell("Twitch didn't accept the unfollow. (\(error.plain))")
      }
    }
  }

  private func load() async {
    isLoading = true
    defer { isLoading = false }
    lastRefresh = Date()
    var liveByID: [String: LiveStream] = [:]
    var offlineByID: [String: OfflineChannel] = [:]
    var problem: String?

    if SampleAccount.on {
      for stream in (try? await TwitchAPI.shared.topStreams(first: 12).items) ?? [] { liveByID[stream.channel.id] = stream }
      twitchFollowIDs = Set(liveByID.keys)
      followsOf = SampleAccount.session.login
    } else if TwitchAccount.shared.session != nil {
      do {
        let login = TwitchAccount.shared.session?.login
        let follows = try await TwitchAPI.shared.followedChannels()
        followsOf = login
        var ids = Set(follows.map(\.id))
        recentChanges = recentChanges.filter { Date().timeIntervalSince($0.value.at) < 120 }
        for (id, change) in recentChanges {
          if change.follow { ids.insert(id) } else { ids.remove(id) }
        }
        twitchFollowIDs = ids
        for follow in follows {
          if let stream = follow.stream {
            liveByID[follow.id] = stream
          } else {
            offlineByID[follow.id] = OfflineChannel(channel: follow.channel, lastLive: follow.lastLive)
          }
        }
      } catch where error.isCancellation {
      } catch {
        problem = "Couldn't load your Twitch follows. \(error.plain)"
      }
    } else {
      twitchFollowIDs = []
      followsOf = nil
    }

    let hearted = FavoritesStore.shared.channels.filter { liveByID[$0.id] == nil && offlineByID[$0.id] == nil }
    if !hearted.isEmpty {
      do {
        let results = try await TwitchAPI.shared.users(logins: hearted.map(\.login))
        FavoritesStore.shared.refresh(results.map(\.0))
        for (channel, stream) in results {
          if let stream { liveByID[channel.id] = stream } else { offlineByID[channel.id] = OfflineChannel(channel: channel) }
        }
      } catch where error.isCancellation {
      } catch {
        problem = problem ?? error.plain
      }
      for channel in hearted where liveByID[channel.id] == nil && offlineByID[channel.id] == nil {
        offlineByID[channel.id] = OfflineChannel(channel: channel)
      }
    }

    // (Couldn't be brought up to date: what was there stays, instead of an empty page.)
    if let problem, loaded, !live.isEmpty || !offline.isEmpty {
      error = problem
      return
    }
    live = liveByID.values.sorted { $0.viewers > $1.viewers }
    offline = offlineByID.values.sorted { a, b in
      switch (a.lastLive, b.lastLive) {
      case let (x?, y?): return x > y
      case (.some, nil): return true
      case (nil, .some): return false
      case (nil, nil): return a.channel.name.lowercased() < b.channel.name.lowercased()
      }
    }
    error = problem
    loaded = true
    LiveNotifier.shared.observe(live: live, complete: problem == nil)
    // The instant-alerts relay watches the same channels (only a complete list replaces its own).
    if problem == nil {
      let logins = (live.map(\.channel.login) + offline.map(\.channel.login)).map { $0.lowercased() }
      await InstantAlerts.shared.followsChanged(logins)
    }
  }
}

struct FollowingView: View {
  @EnvironmentObject private var favorites: FavoritesStore
  @EnvironmentObject private var app: AppModel
  @ObservedObject private var store = FollowingStore.shared
  @ObservedObject private var account = TwitchAccount.shared
  @State private var showLogin = false
  @State private var showOffline = true

  var body: some View {
    FeedList(refresh: { [store] in await store.refresh(force: true) }) {
      if account.session == nil { signInCard.feedRow(top: Space.tight) }
      RecordingsFeedRow()
      if let error = store.error {
        if store.live.isEmpty {
          ErrorBanner(message: error) { Task { await store.refresh() } }.feedRow()
        } else {
          StaleNote(message: error)
        }
      }
      if store.loaded, store.live.isEmpty, store.error == nil {
        // (Something to watch either way: this was an empty page, the first thing anyone saw.)
        Text(
          store.offline.isEmpty
            ? "The channels you follow go here. Tap \(Image(systemName: "heart")) on a channel or under a stream to add one."
            : "None of your channels is live right now."
        )
        .font(.subheadline).foregroundColor(.secondary)
        .feedRow(top: Space.tight, bottom: Space.tight)
        PopularRows(limit: store.offline.isEmpty ? 20 : 4)
      }
      if !store.live.isEmpty {
        FeedHeader(title: "Live", count: store.live.count, first: true) {
          if store.live.count > 1 {
            // Several at once (see Multiview).
            Button {
              app.openMultiview([])
            } label: {
              // (Not a Label: in a list it sets its icon apart, in a column of its own.)
              HStack(spacing: Space.small) {
                Image(systemName: "rectangle.split.2x2").foregroundColor(.accentTeal)
                Text("Multi-view").lineLimit(1).fixedSize()
              }
              .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
              .font(.subheadline.weight(.semibold))
              .padding(.horizontal, Space.edge)
              .frame(minHeight: 32)
              .background(Color.field, in: Capsule())
            }
            .buttonStyle(PressableStyle())
          }
        }
        AdaptiveFeed(items: store.live) { stream in StreamTile(stream: stream) }
      }
      if !store.offline.isEmpty {
        FeedHeader(
          title: "Offline", count: store.offline.count,
          action: { withAnimation(Motion.small) { showOffline.toggle() } }
        ) {
          Image(systemName: "chevron.down").font(.footnote.weight(.semibold))
            .rotationEffect(.degrees(showOffline ? 0 : -90)).foregroundColor(.secondary)
        }
        if showOffline {
          AdaptiveFeed(items: store.offline) { entry in
            Button {
              app.push(.channel(entry.channel))
            } label: {
              ChannelRow(channel: entry.channel, subtitle: entry.lastLive.map { "Last live \(Format.relative($0))" })
                .opacity(0.85)
            }
            .buttonStyle(.plain)
          }
        }
      }
      if store.isLoading && !store.loaded {
        ProgressView().frame(maxWidth: .infinity).padding(Space.section).feedRow()
      }
    }
    .sectionTitle("Following")
    // (Again when the account or the hearted channels change, or the list is a minute old: each
    // visit to the tab fetched every follow again.)
    .task(id: refreshKey) { await store.refresh(for: refreshKey) }
    .reloadsWhenBack(store.error != nil) { [store] in await store.refresh(force: true) }
    .sheet(isPresented: $showLogin) { TwitchLoginView() }
  }

  /// Reload when the account or the hearted channels change.
  private var refreshKey: String {
    (account.session?.login ?? "-") + "|" + favorites.channels.map(\.id).joined(separator: ",")
  }

  private var signInCard: some View {
    Button {
      showLogin = true
    } label: {
      HStack(spacing: Space.edge) {
        Image(systemName: "person.crop.circle.badge.plus").font(.title2).foregroundColor(.accentTeal).frame(width: 32)
        VStack(alignment: .leading, spacing: Space.line) {
          Text("Sign in with Twitch").font(.subheadline.weight(.semibold)).foregroundColor(.primary)
          Text("See who you follow and chat as yourself").font(.footnote).foregroundColor(.secondary)
        }
        Spacer()
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundColor(.secondary)
      }
      .padding(Space.edge)
      .background(Color.card, in: RoundedRectangle(cornerRadius: Corner.card, style: .continuous))
    }
    .buttonStyle(.plain)
  }
}

/// The most watched streams, on Following while none of your channels is live.
private struct PopularRows: View {
  let limit: Int
  @StateObject private var streams = Paginator<LiveStream> { try await TwitchAPI.shared.topStreams(after: $0) }

  var body: some View {
    FeedHeader(title: "Popular right now")
      .task { if streams.items.isEmpty { await streams.refresh() } }
    AdaptiveFeed(items: Array(streams.items.prefix(limit))) { StreamTile(stream: $0) }
    if streams.items.isEmpty {
      if let error = streams.error {
        ErrorBanner(message: error) { Task { await streams.refresh() } }.feedRow()
      } else {
        ProgressView().frame(maxWidth: .infinity).padding(Space.section).feedRow()
      }
    }
  }
}

/// Recordings of live streams (see Recordings.swift), at the top of Following once there are any. On
/// its own, so only it watches the recordings store: that changes every couple of seconds while
/// anything records, and the whole list was redrawn with it.
private struct RecordingsFeedRow: View {
  @EnvironmentObject private var app: AppModel
  @ObservedObject private var recordings = RecordingStore.shared
  @ObservedObject private var auto = AutoRecorder.shared

  var body: some View {
    if !recordings.recordings.isEmpty || !auto.rules.isEmpty { row.feedRow(top: Space.tight) }
  }

  private var row: some View {
    Button {
      app.push(.recordings)
    } label: {
      HStack(spacing: Space.edge) {
        Image(systemName: recordings.active.isEmpty ? "film.stack" : "record.circle.fill")
          .font(.title3)
          .foregroundColor(recordings.active.isEmpty ? .accentTeal : .liveRed)
          .frame(width: 32)
        Text("Recordings").font(.headline)
        // (Broadcasts, as the list shows them: a recording started again, after Kestrel was closed
        // or by hand, is another piece of the same one, not another recording.)
        Text("\(recordings.groups.count)").font(.subheadline.weight(.semibold)).foregroundColor(.secondary)
        if !recordings.active.isEmpty {
          Text("· recording \(recordings.active.count)").font(.subheadline).foregroundColor(.liveRed)
        }
        Spacer()
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundColor(.secondary)
      }
      .padding(Space.edge)
      .background(Color.card, in: RoundedRectangle(cornerRadius: Corner.card, style: .continuous))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }
}

/// Browse's live lists by language and order, as Twitch's directory filters them (kept between
/// launches; the same for Browse and every category).
@MainActor
final class StreamFilter: ObservableObject {
  static let shared = StreamFilter()

  enum Sort: String, CaseIterable {
    case viewers = "VIEWER_COUNT"
    case fewestViewers = "VIEWER_COUNT_ASC"
    case recommended = "RELEVANCE"
    case recent = "RECENT"

    var title: String {
      switch self {
      case .viewers: return "Most viewers"
      case .fewestViewers: return "Fewest viewers"
      case .recommended: return "Recommended"
      case .recent: return "Recently started"
      }
    }
  }

  /// Twitch's broadcast languages offered (its codes; "OTHER" for the rest).
  static let languageCodes = [
    "EN", "ES", "PT", "DE", "FR", "IT", "RU", "PL", "TR", "JA", "KO", "ZH", "ZH_HK", "AR", "NL", "SV", "NO", "DA", "FI", "CS", "HU",
    "UK", "TH", "VI", "ID", "MS", "TL", "HI", "EL", "RO", "BG", "SK", "CA", "ASL", "OTHER",
  ]

  static func name(of code: String) -> String {
    switch code {
    case "OTHER": return "Other"
    case "ASL": return "American Sign Language"
    case "ZH_HK": return "Cantonese"
    default:
      return Locale.current.localizedString(forLanguageCode: code.lowercased())?.capitalized(with: Locale.current) ?? code
    }
  }

  @Published var sort: Sort { didSet { save() } }
  @Published var languages: Set<String> { didSet { save() } }
  /// Bumped on every change (the lists refresh on it).
  @Published private(set) var version = 0

  private init() {
    let defaults = UserDefaults.standard
    sort = Sort(rawValue: defaults.string(forKey: "browseSort") ?? "") ?? .viewers
    languages = Set(defaults.stringArray(forKey: "browseLanguages") ?? [])
  }

  private func save() {
    UserDefaults.standard.set(sort.rawValue, forKey: "browseSort")
    UserDefaults.standard.set(Array(languages).sorted(), forKey: "browseLanguages")
    version += 1
  }

  var isFiltered: Bool { !languages.isEmpty || sort != .viewers }

  /// What a fetch uses (read on the main actor, sent with the request).
  var snapshot: (sort: String, categorySort: String, languages: [String]) {
    // Twitch's front page has nothing for "recently started": most viewers there instead.
    let top = sort == .recent ? Sort.viewers.rawValue : sort.rawValue
    return (top, sort.rawValue, Array(languages).sorted())
  }
}

/// For live lists: their order, and which languages, a button each.
struct StreamFilterMenu: View {
  @ObservedObject var filter: StreamFilter
  /// A category's list (it can also sort by recently started).
  var inCategory: Bool

  /// Something other than what everyone gets.
  private var changed: Bool { filter.sort != .viewers || !filter.languages.isEmpty }

  var body: some View {
    // (One button: order and languages were two, which iOS drew stuck together in one shape, and neither said
    // what it was.)
    Menu {
      Picker("Sort by", selection: $filter.sort) {
        ForEach(StreamFilter.Sort.allCases.filter { inCategory || $0 != .recent }, id: \.self) { Text($0.title).tag($0) }
      }
      .pickerStyle(.inline)
      languageMenu
      if changed {
        Button(role: .destructive) {
          if filter.sort != .viewers { filter.sort = .viewers }
          if !filter.languages.isEmpty { filter.languages = [] }
        } label: {
          Label("Reset", systemImage: "arrow.counterclockwise")
        }
      }
    } label: {
      Image(systemName: "line.3.horizontal.decrease").foregroundColor(changed ? .accentTeal : .white)
    }
    .accessibilityLabel("Filter")
    .accessibilityValue(changed ? "\(filter.sort.title), \(languageSummary)" : "")
  }

  private var languageMenu: some View {
    Menu {
      Button {
        filter.languages = []
      } label: {
        if filter.languages.isEmpty { Label("All languages", systemImage: "checkmark") } else { Text("All languages") }
      }
      // Picked ones first, then the rest by name.
      let ordered = StreamFilter.languageCodes.sorted {
        let a = filter.languages.contains($0), b = filter.languages.contains($1)
        return a != b ? a : StreamFilter.name(of: $0) < StreamFilter.name(of: $1)
      }
      ForEach(ordered, id: \.self) { code in
        Button {
          if filter.languages.contains(code) { filter.languages.remove(code) } else { filter.languages.insert(code) }
        } label: {
          if filter.languages.contains(code) {
            Label(StreamFilter.name(of: code), systemImage: "checkmark")
          } else {
            Text(StreamFilter.name(of: code))
          }
        }
      }
    } label: {
      // (The second line of a menu's row: what it's set to.)
      Label("Languages", systemImage: "globe")
      Text(languageSummary)
    }
  }

  private var languageSummary: String {
    switch filter.languages.count {
    case 0: return "All"
    case 1: return StreamFilter.name(of: filter.languages.first!)
    default: return "\(filter.languages.count) picked"
    }
  }
}
