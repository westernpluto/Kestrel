import SwiftUI

/// Loads pages of items on demand for infinite lists.
@MainActor
final class Paginator<Item: Identifiable & Sendable>: ObservableObject {
  @Published private(set) var items: [Item] = []
  @Published private(set) var isLoading = false
  @Published private(set) var error: String?
  /// The list goes on, but Twitch won't send the rest: said at its end.
  @Published private(set) var cutShort = false
  private var cursor: String?
  private var hasMore = true
  private var seen: Set<AnyHashable> = []
  /// Which refresh is under way: an answer to an earlier one is dropped.
  private var round = 0
  // (Set once, in the nonisolated init, and only read on the main actor after.)
  nonisolated(unsafe) private let fetch: (String?) async throws -> Page<Item>

  nonisolated init(fetch: @escaping (String?) async throws -> Page<Item>) {
    self.fetch = fetch
  }

  /// - Parameter other: something else is asked for now (a filter): what's there goes if it doesn't come.
  func refresh(other: Bool = false) async {
    round += 1
    cursor = nil
    hasMore = true
    seen = []
    await loadMore(reset: true)
    if other, error != nil { items = [] }
  }

  func loadMoreIfNeeded(current item: Item) {
    guard let index = items.firstIndex(where: { $0.id == item.id }), index >= items.count - 6 else { return }
    Task { await loadMore(reset: false) }
  }

  func loadMore(reset: Bool) async {
    // (A refresh doesn't wait for a page on its way: it was skipped then, so a language picked while
    // the list was still loading showed the streams of the languages before.)
    guard reset || (!isLoading && hasMore) else { return }
    let mine = round
    isLoading = true
    defer { if mine == round { isLoading = false } }
    do {
      let page = try await fetch(reset ? nil : cursor)
      guard mine == round else { return }
      let fresh = page.items.filter { seen.insert(AnyHashable($0.id)).inserted }
      if reset { items = fresh } else { items += fresh }
      cursor = page.cursor
      hasMore = page.hasNextPage && page.cursor != nil && !page.items.isEmpty
      if cutShort != page.cutShort { cutShort = page.cutShort }
      error = nil
    } catch where error.isCancellation {
      // A refresh that was interrupted isn't an error: keep what's on screen.
    } catch {
      guard mine == round else { return }
      self.error = error.plain
      // (What was there stays: pulling to refresh with no connection used to empty the list. More of it can
      // still be asked for once there is one.)
      if reset {
        seen = Set(items.map { AnyHashable($0.id) })
        hasMore = false
      }
    }
  }
}

extension Error {
  /// What went wrong, in words to show. (iOS's own can come out as "The operation couldn't be completed.
  /// (NSURLErrorDomain error -1009.)".)
  var plain: String {
    guard (self as NSError).domain == NSURLErrorDomain else { return localizedDescription }
    switch URLError.Code(rawValue: (self as NSError).code) {
    case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive: return "There's no internet connection."
    case .timedOut: return "Twitch took too long to answer."
    case .networkConnectionLost: return "The connection was lost."
    case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed: return "Couldn't reach Twitch."
    default: return localizedDescription
    }
  }

  /// A request cancelled because the screen asking for it went away (not worth showing).
  var isCancellation: Bool {
    if self is CancellationError { return true }
    if let url = self as? URLError, url.code == .cancelled { return true }
    return (self as NSError).domain == NSURLErrorDomain && (self as NSError).code == NSURLErrorCancelled
  }
}

/// Pull to refresh that isn't cut short: SwiftUI cancels a `refreshable` task as soon as the list
/// redraws mid-refresh, which cancelled the requests and showed "cancelled". The work runs in
/// its own task and the spinner waits for it.
func detachedRefresh(_ work: @escaping @MainActor () async -> Void) async {
  let started = Date()
  await Task { @MainActor in await work() }.value
  // A quick refresh still shows the spinner for a moment (snapping straight back looks broken).
  let elapsed = Date().timeIntervalSince(started)
  if elapsed < 0.45 { try? await Task.sleep(nanoseconds: UInt64((0.45 - elapsed) * 1_000_000_000)) }
}

/// A list of rows with the system's pull to refresh (the same spinner and spring-back as other
/// apps; a SwiftUI scroll view's version stuttered and left gaps). It tells what's inside how wide
/// it is, so wide screens (iPhone Duo's inner display, iPad) get tiles in columns.
/// Inside a page of a paged TabView: the band iOS lays along the top of the pager (iOS 26 on) goes. It's
/// the pager's own, out of SwiftUI's reach.
struct PagerEdgeEffectOff: UIViewRepresentable {
  func makeUIView(context: Context) -> Probe { Probe() }
  func updateUIView(_ view: Probe, context: Context) {}

  final class Probe: UIView {
    override func didMoveToWindow() {
      super.didMoveToWindow()
      isUserInteractionEnabled = false
      guard window != nil, #available(iOS 26, *) else { return }
      var above = superview
      while let view = above {
        (view as? UIScrollView)?.topEdgeEffect.isHidden = true
        above = view.superview
      }
    }
  }
}

struct FeedList<Content: View>: View {
  var refresh: @MainActor () async -> Void
  @ViewBuilder var content: () -> Content
  @State private var width: CGFloat = 0
  @State private var foldGap: CGFloat = 0
  @State private var margins = PageMarginProbe.latest
  @Environment(\.outerMargins) private var outer

  var body: some View {
    List {
      content()
      MiniPlayerSpacer()
    }
    .listStyle(.plain)
    .blackPage()
    .environment(\.defaultMinListRowHeight, 1)
    .environment(\.feedWidth, width)
    .environment(\.feedFoldGap, foldGap)
    .environment(\.pageMargins, outer ?? margins)
    .refreshable { await detachedRefresh(refresh) }
    .background(PageMarginProbe(margins: $margins).ignoresSafeArea())
    .background(
      GeometryReader { proxy in
        let gap = Self.foldGap(proxy)
        Color.clear
          .onAppear {
            width = proxy.size.width
            foldGap = gap
          }
          .onChange(of: proxy.size.width) { newWidth in width = newWidth }
          .onChange(of: gap) { newGap in withAnimation(Motion.large) { foldGap = newGap } }
      }
    )
  }

  /// iPhone Duo partly folded like a book, with the fold down the middle of the feed: how wide it
  /// is (the middle gap between columns of tiles widens to it, so no tile runs across the fold).
  private static func foldGap(_ proxy: GeometryProxy) -> CGFloat {
    if #available(iOS 27.1, *) {
      guard let crease = proxy.reservedRegions(kind: .division).first?.frame, crease.height > crease.width,
        abs(crease.midX - proxy.size.width / 2) < 48
      else { return 0 }
      return crease.width
    }
    return 0
  }
}

private struct FeedWidthKey: EnvironmentKey {
  static let defaultValue: CGFloat = 0
}

private struct FeedFoldGapKey: EnvironmentKey {
  static let defaultValue: CGFloat = 0
}

private struct FeedColumnsKey: EnvironmentKey {
  static let defaultValue = 1
}

extension EnvironmentValues {
  /// The width of the feed a view is in (0 until it's measured).
  var feedWidth: CGFloat {
    get { self[FeedWidthKey.self] }
    set { self[FeedWidthKey.self] = newValue }
  }

  /// iPhone Duo partly folded: the fold's width down the middle of the feed (0: none).
  var feedFoldGap: CGFloat {
    get { self[FeedFoldGapKey.self] }
    set { self[FeedFoldGapKey.self] = newValue }
  }

  /// How many columns of tiles the feed shows (1: a list of rows).
  var feedColumns: Int {
    get { self[FeedColumnsKey.self] }
    set { self[FeedColumnsKey.self] = newValue }
  }
}

enum FeedGrid {
  /// One column on a phone. On a wide screen, as many tiles of at least `tile` points as fit. Up to iPhone
  /// Duo's width in an even number of columns: its fold runs down the middle of the inner display, and an even
  /// count keeps it between tiles instead of across one.
  static func columns(_ width: CGFloat, tile: CGFloat = 300) -> Int {
    guard width >= 600 else { return 1 }
    let fit = Int(width / tile)
    return width >= 1000 ? fit : max(2, fit / 2 * 2)
  }
}

/// Items in a FeedList: rows on a phone, tiles in columns on a wide screen (one list row per line
/// of tiles). Tiles can read `feedColumns` to pick their look.
struct AdaptiveFeed<Item: Identifiable, Tile: View>: View {
  let items: [Item]
  /// Narrowest a tile gets on a wide screen.
  var tileWidth: CGFloat = 300
  /// Space above and below each row on a phone.
  var rowPadding: CGFloat = Space.small
  /// The item came on screen (to load more).
  var reached: (Item) -> Void = { _ in }
  @ViewBuilder var tile: (Item) -> Tile
  @Environment(\.feedWidth) private var width
  @Environment(\.feedFoldGap) private var foldGap

  var body: some View {
    let columns = FeedGrid.columns(width, tile: tileWidth)
    if columns <= 1 {
      ForEach(items) { item in
        tile(item)
          .feedRow(top: rowPadding, bottom: rowPadding)
          .onAppear { reached(item) }
      }
    } else {
      let lines = stride(from: 0, to: items.count, by: columns).map { Array(items[$0..<min($0 + columns, items.count)]) }
      ForEach(lines, id: \.first?.id) { line in
        let half = columns / 2
        HStack(alignment: .top, spacing: Space.gap) {
          ForEach(Array(line.prefix(half))) { item in
            tile(item).frame(maxWidth: .infinity, alignment: .topLeading)
          }
          // The last line's tiles stay the same width as the others.
          ForEach(0..<max(0, half - line.count), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity, maxHeight: 0) }
          // iPhone Duo partly folded: the middle gap as wide as the fold.
          if foldGap > 0 { Color.clear.frame(width: max(0, foldGap - Space.gap), height: 0) }
          ForEach(Array(line.dropFirst(half))) { item in
            tile(item).frame(maxWidth: .infinity, alignment: .topLeading)
          }
          ForEach(0..<(columns - max(line.count, half)), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity, maxHeight: 0) }
        }
        .environment(\.feedColumns, columns)
        .feedRow()
        .onAppear { if let last = line.last { reached(last) } }
      }
    }
  }
}

/// A live stream in a feed: a row on a phone, a card with a big picture in columns.
struct StreamTile: View {
  let stream: LiveStream
  var showCategory = true
  /// Tapped, before it opens.
  var opened: () -> Void = {}
  @Environment(\.feedColumns) private var columns
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    // UIKit's hold menu: it opens at the finger, the card staying where it is (SwiftUI's lifted
    // the card, or the whole row, out on a see-through background).
    // (A card at the largest text sizes too: beside the picture there was room for a word or two.)
    if columns > 1 || typeSize.isAccessibilitySize {
      HoldMenuTile(cornerRadius: Corner.card, menu: { StreamMenu.make(stream) }) {
        StreamCard(stream: stream, showChannel: true, showCategory: showCategory, holdMenu: false, opened: opened)
      }
    } else {
      HoldMenuTile(cornerRadius: Corner.picture, menu: { StreamMenu.make(stream) }) {
        StreamRow(stream: stream, showCategory: showCategory, holdMenu: false, opened: opened)
      }
    }
  }
}

/// What holding a live stream offers.
enum StreamMenu {
  @MainActor
  static func make(_ stream: LiveStream) -> UIMenu {
    let app = AppModel.shared
    let channel = stream.channel
    // (Held for its menu: "Watch" is the likely pick, so the stream's warmed meanwhile.)
    KestrelController.warm(channel.login)
    let items: [UIMenuElement] = [
      UIAction(title: "Watch", image: UIImage(systemName: "play.fill")) { _ in
        Task { @MainActor in app.playing = .live(channel) }
      },
      multiviewAction(channel),
      UIAction(title: "Open channel", image: UIImage(systemName: "person.crop.circle")) { _ in
        Task { @MainActor in app.push(.channel(channel)) }
      },
      UIAction(title: "Share", image: UIImage(systemName: "square.and.arrow.up")) { _ in
        Task { @MainActor in TwitchLink.share(TwitchLink.channel(channel.login)) }
      },
    ]
    return UIMenu(children: items)
  }

  @MainActor
  static func multiviewAction(_ channel: Channel) -> UIAction {
    let app = AppModel.shared
    let added = app.multiview?.contains(channel) ?? false
    let full = app.multiview?.isFull ?? false
    let action = UIAction(
      title: added ? "In multi-view" : "Add to multi-view", image: UIImage(systemName: added ? "checkmark" : "rectangle.split.2x2")
    ) { _ in
      Task { @MainActor in app.addToMultiview(channel) }
    }
    if added || full { action.attributes = .disabled }
    return action
  }
}

/// A view with UIKit's hold menu on it alone: the preview is exactly this view, wherever it sits
/// (in a list row shared with other tiles, SwiftUI's menu lifted the whole row). Taps go through to
/// the SwiftUI content as usual.
struct HoldMenuTile<Content: View>: UIViewRepresentable {
  var cornerRadius: CGFloat = 12
  var menu: () -> UIMenu?
  @ViewBuilder var content: () -> Content

  private var hosted: AnyView {
    AnyView(
      content()
        .environmentObject(AppModel.shared)
        .environment(\.colorScheme, .dark)
        .tint(.accentTeal))
  }

  func makeUIView(context: Context) -> HoldMenuHostView {
    let view = HoldMenuHostView(rootView: hosted)
    view.menu = menu
    view.cornerRadius = cornerRadius
    return view
  }

  func updateUIView(_ view: HoldMenuHostView, context: Context) {
    view.host.rootView = hosted
    view.setNeedsLayout()
    view.menu = menu
    view.cornerRadius = cornerRadius
  }

  func sizeThatFits(_ proposal: ProposedViewSize, uiView view: HoldMenuHostView, context: Context) -> CGSize? {
    // (Asked for its ideal size, it answers for the width it has, or a card's usual width.)
    let proposed = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    let width = proposed ?? (view.bounds.width > 0 ? view.bounds.width : 320)
    return view.fit(width: width)
  }
}

/// Holds HoldMenuTile's SwiftUI content, with the hold menu on it.
final class HoldMenuHostView: UIView, UIContextMenuInteractionDelegate {
  let host: UIHostingController<AnyView>
  var menu: (() -> UIMenu?)?
  var cornerRadius: CGFloat = 12

  init(rootView: AnyView) {
    host = UIHostingController(rootView: rootView)
    super.init(frame: .zero)
    backgroundColor = .clear
    host.view.backgroundColor = .clear
    if #available(iOS 16.4, *) { host.safeAreaRegions = [] }
    addSubview(host.view)
    addInteraction(UIContextMenuInteraction(delegate: self))
  }

  required init?(coder: NSCoder) { fatalError() }

  /// How tall the content comes to at this width.
  func fit(width: CGFloat) -> CGSize {
    CGSize(width: width, height: host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height.rounded(.up))
  }

  /// At the top, as tall as it is. (Filling this view, it was centred in it: measured a hair narrower than it
  /// was then shown, a title took a line less, and the whole tile sat lower than its neighbours.)
  /// (Measured each time: the text size can change with the width as it was. SwiftUI remembers its answer.)
  override func layoutSubviews() {
    super.layoutSubviews()
    host.view.frame = CGRect(origin: .zero, size: fit(width: bounds.width))
  }

  /// Where the finger is: the menu opens from there, with nothing lifted out (the whole card used
  /// to come up on a see-through background, moved into view if it was partly off screen).
  private var anchor: UIView?
  private var touchPoint = CGPoint.zero

  func contextMenuInteraction(
    _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
  ) -> UIContextMenuConfiguration? {
    guard let menu = menu?() else { return nil }
    touchPoint = location
    return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
  }

  private func anchorPreview() -> UITargetedPreview {
    let view = anchor ?? UIView()
    view.backgroundColor = .clear
    view.isUserInteractionEnabled = false
    view.frame = CGRect(x: touchPoint.x - 1, y: touchPoint.y - 1, width: 2, height: 2)
    if view.superview !== self { addSubview(view) }
    anchor = view
    let parameters = UIPreviewParameters()
    parameters.backgroundColor = .clear
    parameters.visiblePath = UIBezierPath(rect: view.bounds)
    parameters.shadowPath = UIBezierPath()
    return UITargetedPreview(view: view, parameters: parameters)
  }

  func contextMenuInteraction(
    _ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
    highlightPreviewForItemWithIdentifier identifier: any NSCopying
  ) -> UITargetedPreview? {
    anchorPreview()
  }

  func contextMenuInteraction(
    _ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
    dismissalPreviewForItemWithIdentifier identifier: any NSCopying
  ) -> UITargetedPreview? {
    anchorPreview()
  }
}

struct LiveBadge: View {
  var viewers: Int?
  var body: some View {
    HStack(spacing: Space.tight) {
      Circle().fill(Color.liveRed).frame(width: 6, height: 6)
      Text(viewers.map(Format.viewers) ?? "LIVE")
        .accessibilityLabel(viewers.map { "Live, \(Format.viewers($0)) watching" } ?? "Live")
    }
    .pictureBadge()
  }
}

/// A live stream as a compact row, like Twitch's lists: the picture on the left, who and what on
/// the right, with the stream's tags. The whole row is one tile that opens the stream (hold it for
/// the channel or category).
struct StreamRow: View {
  /// A row's picture (a video's in a list too).
  static let pictureWidth: CGFloat = 156
  let stream: LiveStream
  var showCategory = true
  /// Its own SwiftUI hold menu (off when HoldMenuTile gives it UIKit's).
  var holdMenu = true
  var opened: () -> Void = {}
  @EnvironmentObject private var app: AppModel

  var body: some View {
    Button {
      opened()
      app.playing = .live(stream.channel)
    } label: {
      HStack(alignment: .top, spacing: Space.edge) {
        RemoteImage(url: TwitchAPI.image(stream.previewImageURL, width: 440, height: 248))
          .aspectRatio(16 / 9, contentMode: .fit)
          .frame(width: Self.pictureWidth)
          .overlay(alignment: .bottomLeading) { LiveBadge(viewers: stream.viewers).padding(Space.tight) }
          .overlay(alignment: .bottomTrailing) { UptimeBadge(since: stream.startedAt).padding(Space.tight) }
          .clipShape(RoundedRectangle(cornerRadius: Corner.picture, style: .continuous))
          .overlay(alignment: .topTrailing) { MultiviewQuickAdd(channel: stream.channel, compact: true).padding(Space.tight) }

        VStack(alignment: .leading, spacing: Space.line) {
          HStack(spacing: Space.small) {
            Avatar(url: stream.channel.profileImageURL, size: 20)
            Text(stream.channel.name).font(.subheadline.weight(.semibold)).foregroundColor(.primary).lineLimit(1)
          }
          Text(stream.title.isEmpty ? stream.channel.name : stream.title)
            // (On a category's own page the line that names it is free: the title has it.)
            .font(.footnote).foregroundColor(.secondary).lineLimit(showCategory ? 2 : 3)
            .multilineTextAlignment(.leading)
          StreamSubline(stream: stream, showCategory: showCategory)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(PressableStyle(scale: 0.98, onPress: { KestrelController.warm(stream.channel.login) }))
    .contextMenu {
      if holdMenu {
        Button { app.playing = .live(stream.channel) } label: { Label("Watch", systemImage: "play.fill") }
        MultiviewMenuButton(channel: stream.channel)
        Button { app.push(.channel(stream.channel)) } label: { Label("Open channel", systemImage: "person.crop.circle") }
      }
    }
  }
}

/// With multi-view open (or tucked away), a + on each live stream's picture adds it in one tap
/// (holding every card for its menu was slow); a tick once it's in.
struct MultiviewQuickAdd: View {
  let channel: Channel
  var compact = false
  @EnvironmentObject private var app: AppModel

  var body: some View {
    if let multiview = app.multiview {
      let added = multiview.contains(channel)
      Button {
        guard !added else { return }
        Haptics.tap()
        withAnimation(Motion.small) { app.addToMultiview(channel) }
      } label: {
        Image(systemName: added ? "checkmark" : "plus")
          .font(.system(size: compact ? 12 : 14, weight: .bold))
          .foregroundColor(added ? .black : .white)
          .frame(width: compact ? 26 : 32, height: compact ? 26 : 32)
          .background(added ? Color.accentTeal : Color.black.opacity(0.65), in: Circle())
          .overlay(Circle().stroke(Color.white.opacity(added ? 0 : 0.35), lineWidth: 1))
          .contentShape(Circle().inset(by: -6))
      }
      .buttonStyle(PressableStyle(scale: 0.85))
      .disabled(!added && multiview.isFull)
      .opacity(!added && multiview.isFull ? 0.4 : 1)
      .transition(.scale.combined(with: .opacity))
      .accessibilityLabel(added ? "In multi-view" : "Add to multi-view")
    }
  }
}

/// "Add to multi-view" in a SwiftUI hold menu (checked once it's in).
struct MultiviewMenuButton: View {
  let channel: Channel
  @EnvironmentObject private var app: AppModel

  var body: some View {
    let added = app.multiview?.contains(channel) ?? false
    Button {
      app.addToMultiview(channel)
    } label: {
      Label(added ? "In multi-view" : "Add to multi-view", systemImage: added ? "checkmark" : "rectangle.split.2x2")
    }
    .disabled(added || (app.multiview?.isFull ?? false))
  }
}

/// How long a stream's been live, in the corner of its picture.
struct UptimeBadge: View {
  let since: Date?

  var body: some View {
    if let uptime = Format.uptime(since: since) {
      Text(uptime).pictureBadge()
        .accessibilityLabel("for \(uptime)")
    }
  }
}

/// What's on, under a stream's title, and its language when it isn't one of yours. (Every tag used to
/// be here, as chips: "English" on nearly every stream, "DropsEnabled", and rows of all heights. They're
/// under the video, and Search finds streams by them.)
struct StreamSubline: View {
  let stream: LiveStream
  var showCategory = true

  var body: some View {
    let category = showCategory ? stream.category?.name : nil
    let language = StreamLanguage.foreign(in: stream.tags)
    if category != nil || language != nil {
      HStack(spacing: Space.tight) {
        if let category { Text(category).foregroundColor(.accentTeal) }
        if let language {
          Text(category == nil ? language : "· \(language)").foregroundColor(.secondary).layoutPriority(1)
            .accessibilityLabel("in \(language)")
        }
      }
      .font(.footnote)
      .lineLimit(1)
    }
  }
}

/// Which of a stream's tags is its language: Twitch tags each stream with it, in that language
/// ("Deutsch", "日本語").
@MainActor
enum StreamLanguage {
  private static let own: Set<String> = Set(
    (Locale.preferredLanguages + ["en"]).compactMap { Locale(identifier: $0).language.languageCode?.identifier }.map(name))
  private static let all = Set(StreamFilter.languageCodes.map { name($0.lowercased().components(separatedBy: "_")[0]) })

  private static func name(_ code: String) -> String { (Locale(identifier: code).localizedString(forLanguageCode: code) ?? code).lowercased() }

  /// The language, unless it's one the phone's set to (or English).
  static func foreign(in tags: [String]) -> String? {
    guard let tag = tags.first(where: { all.contains($0.lowercased()) }), !own.contains(tag.lowercased()) else { return nil }
    return tag
  }
}

/// The title in the bar at the top, only once the page's own heading (its name, big, beside its
/// picture) has scrolled away: both at once said the same thing twice.
struct ScrolledTitle: ViewModifier {
  let title: String
  let shown: Bool
  @Environment(\.horizontalSizeClass) private var sizeClass
  @State private var margins = PageMarginProbe.latest

  func body(content: Content) -> some View {
    // (On an iPad and a Mac the sections have the middle of the bar, and a title went in a second bar under
    // it. On iPhone Duo the buttons are down the side, and the bar was there for the title alone. Either
    // way: an empty band over the page's own heading. One page whichever it is: as two, a window made
    // narrower started it again from the top.)
    if #available(iOS 18, *) {
      let bare = Self.sectionsOnTop(sizeClass) || margins.buttonsAtSide
      content
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: bare ? .title : nil)
        .toolbar { if !bare { heading } }
        .background(PageMarginProbe(margins: $margins).ignoresSafeArea())
    } else {
      content
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { heading }
    }
  }

  private var heading: some ToolbarContent {
    ToolbarItem(placement: .principal) {
      Text(title).font(.headline).lineLimit(1)
        .opacity(shown ? 1 : 0)
        .animation(Motion.fade, value: shown)
        .accessibilityHidden(!shown)
    }
  }

  static func sectionsOnTop(_ sizeClass: UserInterfaceSizeClass?) -> Bool {
    sizeClass == .regular && UIDevice.current.userInterfaceIdiom != .phone
  }
}

extension View {
  func scrolledTitle(_ title: String, shown: Bool) -> some View { modifier(ScrolledTitle(title: title, shown: shown)) }
}

/// A row of a page's main buttons: filled for the first thing to do, quiet for the rest.
struct PillLabel: View {
  let title: String
  let systemImage: String
  var filled = false
  var tint: Color = .white

  var body: some View {
    // (Not a Label: in a list it sets its icon apart, in a column of its own.)
    HStack(spacing: Space.small) {
      Image(systemName: systemImage)
      Text(title)
    }
    .font(.subheadline.weight(.semibold))
    .lineLimit(1)
    .padding(.horizontal, Space.gap)
    .frame(minHeight: 40)
    .foregroundColor(filled ? .black : tint)
    .background(filled ? Color.accentTeal : Color.white.opacity(0.1), in: Capsule())
    .contentShape(Capsule())
  }
}

struct TagChip: View {
  let text: String

  var body: some View {
    Text(text)
      .font(.caption2.weight(.semibold))
      .lineLimit(1)
      .fixedSize()
      .padding(.horizontal, Space.small)
      .padding(.vertical, Space.tight)
      .background(Color.chip, in: Capsule())
      .foregroundColor(.chipText)
  }
}

/// One tile (picture and text) that opens the stream: the channel page's "Live now", and streams
/// in columns on a wide screen (then with the channel's name, and held for more).
struct StreamCard: View {
  let stream: LiveStream
  var showChannel = false
  var showCategory = true
  /// Its own SwiftUI hold menu (off when HoldMenuTile gives it UIKit's).
  var holdMenu = true
  var opened: () -> Void = {}
  @EnvironmentObject private var app: AppModel

  var body: some View {
    Button {
      opened()
      app.playing = .live(stream.channel)
    } label: {
      VStack(alignment: .leading, spacing: Space.small) {
        RemoteImage(url: TwitchAPI.image(stream.previewImageURL, width: 640, height: 360))
          .aspectRatio(16 / 9, contentMode: .fit)
          // (In the same corners as on a row's picture.)
          .overlay(alignment: .bottomLeading) { LiveBadge(viewers: stream.viewers).padding(Space.small) }
          .overlay(alignment: .bottomTrailing) { UptimeBadge(since: stream.startedAt).padding(Space.small) }
          .overlay {
            if !showChannel {
              Image(systemName: "play.fill").font(.system(size: 30, weight: .bold)).foregroundColor(.white)
                .shadow(color: .black.opacity(0.6), radius: 6)
            }
          }
          .clipShape(RoundedRectangle(cornerRadius: Corner.card, style: .continuous))
          .overlay(alignment: .topTrailing) { MultiviewQuickAdd(channel: stream.channel).padding(Space.small) }
        VStack(alignment: .leading, spacing: Space.line) {
          if showChannel {
            HStack(spacing: Space.small) {
              Avatar(url: stream.channel.profileImageURL, size: 24)
              Text(stream.channel.name).font(.subheadline.weight(.bold)).foregroundColor(.primary).lineLimit(1)
            }
          }
          Text(stream.title.isEmpty ? stream.channel.name : stream.title)
            .font(showChannel ? Font.subheadline : Font.subheadline.weight(.semibold))
            .foregroundColor(showChannel ? .secondary : .primary)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
          StreamSubline(stream: stream, showCategory: showCategory)
        }
        // (All of it: sharing the height with the picture, at large text sizes the title lost its second line.)
        .fixedSize(horizontal: false, vertical: true)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(PressableStyle(scale: 0.98, onPress: { KestrelController.warm(stream.channel.login) }))
    .contextMenu {
      if showChannel, holdMenu {
        Button { app.playing = .live(stream.channel) } label: { Label("Watch", systemImage: "play.fill") }
        MultiviewMenuButton(channel: stream.channel)
        Button { app.push(.channel(stream.channel)) } label: { Label("Open channel", systemImage: "person.crop.circle") }
      }
    }
  }
}

struct ChannelRow: View {
  let channel: Channel
  var subtitle: String?
  var liveViewers: Int?
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    HStack(spacing: Space.edge) {
      Avatar(url: channel.profileImageURL, size: 44)
        .overlay(alignment: .bottomTrailing) {
          if liveViewers != nil { Circle().fill(Color.liveRed).frame(width: 12, height: 12).overlay(Circle().stroke(.black, lineWidth: 2)) }
        }
      VStack(alignment: .leading, spacing: Space.line) {
        Text(channel.name).font(.body.weight(.semibold)).lineLimit(1)
        if let subtitle { Text(subtitle).font(.footnote).foregroundColor(.secondary).lineLimit(typeSize.isAccessibilitySize ? 2 : 1) }
      }
      Spacer()
      if let liveViewers { LiveBadge(viewers: liveViewers) }
    }
    .contentShape(Rectangle())
  }
}

struct CategoryTile: View {
  let category: Category

  var body: some View {
    VStack(alignment: .leading, spacing: Space.line) {
      RemoteImage(url: TwitchAPI.image(category.boxArtURL, width: 285, height: 380))
        .aspectRatio(285 / 380, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: Corner.picture, style: .continuous))
        .padding(.bottom, Space.tight)
      Text(category.name).font(.caption.weight(.semibold)).lineLimit(1)
      if category.viewers > 0 {
        Text("\(Format.viewers(category.viewers)) watching").font(.caption2).foregroundColor(.secondary)
      }
    }
    // The whole tile takes the tap, box art included (pictures don't take touches themselves, so
    // without this only the text did).
    .contentShape(Rectangle())
  }
}

/// Over a list that couldn't be brought up to date: it's still there, from before.
struct StaleNote: View {
  let message: String

  var body: some View {
    HStack(spacing: Space.small) {
      Image(systemName: "exclamationmark.triangle").foregroundColor(.orange)
      Text(message)
      Spacer(minLength: 0)
    }
    .font(.footnote).foregroundColor(.secondary)
    .accessibilityElement(children: .combine)
    .feedRow(top: Space.tight, bottom: Space.tight)
  }
}

extension View {
  /// Loads again by itself once there's a connection again, if it couldn't before.
  func reloadsWhenBack(_ failed: Bool, _ reload: @escaping @MainActor () async -> Void) -> some View {
    onReceive(NotificationCenter.default.publisher(for: NetworkWatch.changed)) { _ in
      guard failed, NetworkWatch.shared.kind != .none else { return }
      Task {
        // (A moment for it to be usable.)
        try? await Task.sleep(nanoseconds: 700_000_000)
        await reload()
      }
    }
  }
}

struct ErrorBanner: View {
  let message: String
  var retry: (() -> Void)?

  var body: some View {
    VStack(spacing: Space.edge) {
      Image(systemName: "exclamationmark.triangle").font(.title2).foregroundColor(.orange)
      Text(message).font(.footnote).multilineTextAlignment(.center).foregroundColor(.secondary)
      if let retry { Button("Try again", action: retry).buttonStyle(.bordered) }
    }
    .frame(maxWidth: .infinity)
    .padding(Space.section)
  }
}

/// A tap and a double tap on the same picture. Two quick taps far apart are a tap (SwiftUI takes any
/// two for a double tap: showing the controls and going straight for a button went full screen).
private struct TapOrDoubleTap: ViewModifier {
  /// Told where across it (0 at the left edge to 1 at the right).
  let tap: (CGFloat) -> Void
  let doubleTap: (CGFloat) -> Void
  @State private var frame = CGRect.zero
  /// Where and when the last two landed.
  @State private var recent: [(place: CGPoint, time: Date)] = []
  private static let reach: CGFloat = 60

  func body(content: Content) -> some View {
    content
      .gesture(
        SpatialTapGesture(count: 2, coordinateSpace: .global).onEnded { second in
          let first = recent.first { Date().timeIntervalSince($0.time) < 0.7 }?.place ?? second.location
          let apart = hypot(second.location.x - first.x, second.location.y - first.y)
          if apart <= Self.reach { doubleTap(across(second.location)) } else { tap(across(second.location)) }
        }
      )
      .gesture(SpatialTapGesture(coordinateSpace: .global).onEnded { tap(across($0.location)) })
      .simultaneousGesture(
        SpatialTapGesture(coordinateSpace: .global).onEnded { recent = recent.suffix(1) + [($0.location, Date())] })
      .background(
        GeometryReader { proxy in
          Color.clear.onAppear { frame = proxy.frame(in: .global) }.onChange(of: proxy.frame(in: .global)) { frame = $0 }
        })
  }

  private func across(_ point: CGPoint) -> CGFloat { frame.width > 0 ? (point.x - frame.minX) / frame.width : 0.5 }
}

extension View {
  func onTap(_ tap: @escaping (CGFloat) -> Void, double: @escaping (CGFloat) -> Void) -> some View {
    modifier(TapOrDoubleTap(tap: tap, doubleTap: double))
  }
}

/// The end of a list Twitch only sends the start of: says so, with somewhere to go on from.
struct ListEnd: View {
  let message: String
  var action: (title: String, run: () -> Void)?

  var body: some View {
    VStack(spacing: Space.edge) {
      Text(message).font(.footnote).multilineTextAlignment(.center).foregroundColor(.secondary)
      if let action { Button(action.title, action: action.run).buttonStyle(.bordered) }
    }
    .frame(maxWidth: .infinity)
    .padding(.horizontal, Space.section)
    .padding(.vertical, Space.gap)
  }
}

struct EmptyState: View {
  let systemImage: String
  let title: String
  /// (Can have symbols in it: "Tap ⃝ …".)
  let message: LocalizedStringKey

  var body: some View {
    VStack(spacing: Space.small) {
      Image(systemName: systemImage).font(.system(size: 34)).foregroundColor(.secondary)
      Text(title).font(.headline)
      Text(message).font(.subheadline).foregroundColor(.secondary).multilineTextAlignment(.center)
    }
    .frame(maxWidth: .infinity)
    .padding(.horizontal, Space.gap).padding(.vertical, Space.section)
  }
}

/// Shared navigation destinations for every tab.
struct AppDestinations: ViewModifier {
  func body(content: Content) -> some View {
    content
      .navigationDestination(for: Route.self) { route in
        switch route {
        case .channel(let channel): ChannelView(channel: channel).miniPlayerRoom()
        case .category(let category): CategoryView(category: category).miniPlayerRoom()
        case .recordings: RecordingsView().miniPlayerRoom()
        }
      }
  }
}

extension View {
  func appDestinations() -> some View { modifier(AppDestinations()) }
}

/// The heart: follows on Twitch when signed in (kept in sync with the account), otherwise adds the
/// channel to Kestrel's own Following list.
struct FollowButton: View {
  let channel: Channel
  var font: Font = .title3
  var tint: Color = .white
  /// With its word on it (a channel's page), not the heart alone.
  var pill = false
  @EnvironmentObject private var favorites: FavoritesStore
  @ObservedObject private var following = FollowingStore.shared
  @ObservedObject private var account = TwitchAccount.shared
  @State private var confirming = false

  private var onTwitch: Bool { following.twitchFollowIDs.contains(channel.id) }
  private var hearted: Bool { onTwitch || favorites.contains(channel) }

  var body: some View {
    Button {
      if account.session == nil {
        withAnimation(Motion.small) { favorites.toggle(channel) }
      } else if hearted {
        confirming = true
      } else {
        Task { await following.setFollowed(channel, true) }
      }
    } label: {
      if pill {
        PillLabel(title: hearted ? "Following" : "Follow", systemImage: hearted ? "heart.fill" : "heart", filled: !hearted, tint: .white)
          .animation(Motion.small, value: hearted)
      } else {
        Image(systemName: hearted ? "heart.fill" : "heart")
          .font(font)
          .foregroundColor(hearted ? .liveRed : tint)
          .scaleEffect(hearted ? 1.1 : 1)
          .animation(Motion.small, value: hearted)
          .frame(minWidth: 44, minHeight: 44)
          .contentShape(Rectangle())
      }
    }
    .buttonStyle(PressableStyle(scale: pill ? 0.95 : 0.8))
    .accessibilityLabel(hearted ? "Unfollow" : "Follow")
    .confirmationDialog("Unfollow \(channel.name)?", isPresented: $confirming, titleVisibility: .visible) {
      Button("Unfollow", role: .destructive) {
        if onTwitch {
          Task { await following.setFollowed(channel, false) }
        } else if favorites.contains(channel) {
          favorites.toggle(channel)
        }
      }
    }
  }
}

/// Runs `body` in `animation`, then `completion` once the animation has finished: SwiftUI's own
/// completion (iOS 17 on), instead of guessing its length with a timer; iOS 16 has no completion
/// for animations, so there it's after `fallback` seconds.
@MainActor
func animate(_ animation: Animation, _ body: () -> Void, then completion: @escaping () -> Void, fallback: TimeInterval) {
  if #available(iOS 17, tvOS 17, *) {
    withAnimation(animation, completionCriteria: .logicallyComplete, body, completion: completion)
  } else {
    withAnimation(animation, body)
    DispatchQueue.main.asyncAfter(deadline: .now() + fallback, execute: completion)
  }
}
