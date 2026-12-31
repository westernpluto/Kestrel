import SwiftUI

/// The app's spacing: a few steps, each with one job (there were a dozen near-alike ones: the same
/// gap was 3, 4, 5, 6 or 7 points from one screen to the next).
enum Space {
  /// Between a line and the one under it that belongs with it.
  static let line: CGFloat = 2
  /// Around the words in a badge; between small things that go together.
  static let tight: CGFloat = 4
  /// Between the parts of one thing: an icon and its words, buttons side by side, a picture and its caption.
  static let small: CGFloat = 8
  /// The edge of everything in the player and its chat; inside a card; between a picture and the words beside it.
  static let edge: CGFloat = 12
  /// Between things: tiles, rows, cards.
  static let gap: CGFloat = 16
  /// Between a page's sections.
  static let section: CGFloat = 24

  /// Under a chat's message box: just clear of the home indicator (its whole inset left a band of nothing
  /// there), or of the keyboard (newer ones draw slightly above the frame they report).
  static func underChat(inset: CGFloat, keyboard: CGFloat) -> CGFloat { keyboard > 0 ? keyboard + 14 : max(0, inset - 20) }
}

/// How round things are, by size.
enum Corner {
  /// A badge on a picture.
  static let badge: CGFloat = 4
  /// Pictures.
  static let picture: CGFloat = 8
  /// Cards and what floats over the page.
  static let card: CGFloat = 12
}

/// How things move: three ways, by what moves. (There were some thirty near-alike curves, two of them often on
/// the same movement: its parts arrived one after the other.) None of them overshoots.
enum Motion {
  /// Something coming, going or changing colour where it is.
  static let fade = Animation.easeInOut(duration: 0.2)
  /// Something small making room or changing place: a row, a button, a line of text.
  static var small: Animation { reduced ? fade : .spring(response: 0.3, dampingFraction: 0.92) }
  /// The player, chat, the emotes, multi-view: anything that crosses the screen.
  static var large: Animation { reduced ? fade : .spring(response: 0.42, dampingFraction: 0.92) }

  private static var reduced: Bool { UIAccessibility.isReduceMotionEnabled }
}

extension View {
  /// Moves as one thing: what's in it that changes meanwhile stays in its place in it. (A button whose symbol
  /// changed as its row moved was already where the row was going.)
  @ViewBuilder func movesAsOne() -> some View {
    if #available(iOS 17, *) { geometryGroup() } else { self }
  }
}

/// How far a page's content is from its edges (inside the safe area): what iOS uses for its own titles,
/// search fields and grouped cards, which isn't one number. It's 16 on a small phone and 20 on a larger one,
/// and nothing beside iPhone Duo's status strip. (With 16 everywhere, lists were 4 points out of line with
/// their own titles on most devices, and stopped short of the strip.)
struct PageMargins: Equatable {
  var leading: CGFloat = 16
  var trailing: CGFloat = 16

  /// iPhone Duo: the bars' buttons are down the side of the page, which has no margin of its own there.
  var buttonsAtSide: Bool { trailing == 0 }
}

private struct PageMarginsKey: EnvironmentKey { static let defaultValue = PageMargins() }

private struct OuterMarginsKey: EnvironmentKey { static let defaultValue: PageMargins? = nil }

extension EnvironmentValues {
  /// The margins of the page a list is a part of, where it can't tell itself (see Browse).
  var outerMargins: PageMargins? {
    get { self[OuterMarginsKey.self] }
    set { self[OuterMarginsKey.self] = newValue }
  }

  var pageMargins: PageMargins {
    get { self[PageMarginsKey.self] }
    set { self[PageMarginsKey.self] = newValue }
  }
}

/// Reads iOS's own margins where it's put (behind a page).
struct PageMarginProbe: UIViewControllerRepresentable {
  @Binding var margins: PageMargins
  /// As last read, for a page to start with (the next page's are nearly always the same: nothing moves
  /// once it's been read there).
  @MainActor static var latest = PageMargins()

  func makeUIViewController(context: Context) -> Probe { Probe() }

  func updateUIViewController(_ probe: Probe, context: Context) {
    probe.found = { new in
      Self.latest = new
      if margins != new { margins = new }
    }
  }

  final class Probe: UIViewController {
    var found: ((PageMargins) -> Void)?
    private var last: PageMargins?

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .clear
      view.isUserInteractionEnabled = false
    }
    override func viewLayoutMarginsDidChange() {
      super.viewLayoutMarginsDidChange()
      report()
    }
    override func viewSafeAreaInsetsDidChange() {
      super.viewSafeAreaInsetsDidChange()
      report()
    }
    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      report()
    }

    private func report() {
      guard view.window != nil, view.bounds.width > 0 else { return }
      let whole = view.layoutMargins, safe = view.safeAreaInsets
      let left = max(0, whole.left - safe.left), right = max(0, whole.right - safe.right)
      let mirrored = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
      let margins = PageMargins(leading: mirrored ? right : left, trailing: mirrored ? left : right)
      guard margins != last else { return }
      last = margins
      // (Not from inside UIKit's layout: SwiftUI is in the middle of its own then.)
      DispatchQueue.main.async { [weak self] in self?.found?(margins) }
    }
  }
}

/// A page's rows, clear of its edges by iOS's own margins.
private struct FeedRow: ViewModifier {
  var top: CGFloat
  var bottom: CGFloat
  /// Runs to the edges (a strip that scrolls sideways).
  var wide: Bool
  @Environment(\.pageMargins) private var margins

  func body(content: Content) -> some View {
    content
      .listRowInsets(EdgeInsets(top: top, leading: wide ? 0 : margins.leading, bottom: bottom, trailing: wide ? 0 : margins.trailing))
      .listRowSeparator(.hidden)
      .listRowBackground(Color.clear)
  }
}

extension View {
  /// A row in a FeedList: no separator or highlight, with the page's margins.
  func feedRow(top: CGFloat = Space.small, bottom: CGFloat = Space.small, wide: Bool = false) -> some View {
    modifier(FeedRow(top: top, bottom: bottom, wide: wide))
  }

  /// One of the four sections: its name, big, up in the bar beside whatever else is there. (Under the bar,
  /// as iOS has it, it left the bar itself empty: a band of nothing across the top of the page.)
  @ViewBuilder func sectionTitle(_ title: String) -> some View {
    if #available(iOS 17, *) {
      navigationTitle(title).toolbarTitleDisplayMode(.inlineLarge)
    } else {
      navigationTitle(title)
    }
  }

  /// A page that shows no title in its bar, only on the way back to it.
  /// - Parameter middle: it has something of its own in the title's place (which goes with it otherwise).
  @ViewBuilder func untitled(_ title: String, middle: Bool = false) -> some View {
    if #available(iOS 18, *) {
      navigationTitle(title).navigationBarTitleDisplayMode(.inline).toolbar(removing: middle ? nil : .title)
    } else {
      navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .principal) { if !middle { Text("").accessibilityHidden(true) } } }
    }
  }

  /// A page of settings: its cards 12 points apart, near the bar, and no wider than reads well (across a
  /// Mac's window, a switch was a hand's width from what it switches).
  /// - Parameters:
  ///   - sheet: in a sheet, on the sheet's own grey.
  ///   - column: one of several side by side, which has its edges from them.
  func settingsPage(sheet: Bool = false, column: Bool = false) -> some View { modifier(SettingsPage(sheet: sheet, column: column)) }
}

/// Over a part of a page: what it is, how many, and what can be done with it.
struct FeedHeader<Trailing: View>: View {
  let title: String
  var count: Int?
  /// The first thing on its page.
  var first = false
  /// Tapped, the whole of it (to fold its part away).
  var action: (() -> Void)?
  @ViewBuilder var trailing: () -> Trailing

  var body: some View {
    Group {
      if let action {
        Button(action: action) { words.contentShape(Rectangle()) }.buttonStyle(.plain)
      } else {
        words
      }
    }
    .feedRow(top: first ? Space.tight : Space.gap, bottom: Space.tight)
  }

  private var words: some View {
    HStack(spacing: Space.small) {
      HStack(alignment: .firstTextBaseline, spacing: Space.small) {
        Text(title).font(.title3.weight(.bold))
        if let count { Text("\(count)").font(.subheadline.weight(.semibold)).foregroundColor(.secondary) }
      }
      .accessibilityElement(children: .combine)
      .accessibilityAddTraits(.isHeader)
      Spacer(minLength: Space.small)
      trailing()
    }
    .frame(minHeight: 32)
    // (At the largest text sizes "Live" broke in two beside its button.)
    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
  }
}

extension FeedHeader where Trailing == EmptyView {
  init(title: String, count: Int? = nil, first: Bool = false) {
    self.init(title: title, count: count, first: first) { EmptyView() }
  }
}

/// What's written on a picture's corner: how many watch, how long it's been on.
private struct PictureBadge: ViewModifier {
  var color: Color
  func body(content: Content) -> some View {
    content
      .font(.caption2.weight(.semibold).monospacedDigit())
      .foregroundColor(color)
      .lineLimit(1)
      .padding(.horizontal, 5).padding(.vertical, Space.line)
      .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: Corner.badge, style: .continuous))
  }
}

extension View {
  func pictureBadge(_ color: Color = .white) -> some View { modifier(PictureBadge(color: color)) }
}

private struct SettingsPage: ViewModifier {
  static let widest: CGFloat = 780
  var sheet: Bool
  var column: Bool
  @State private var width: CGFloat = 0

  func body(content: Content) -> some View {
    Group {
      if #available(iOS 17, *) {
        content
          .listSectionSpacing(Space.edge)
          .contentMargins(.top, Space.small, for: .scrollContent)
          .contentMargins(.horizontal, column ? Space.gap / 2 : width >= 1000 ? (width - Self.widest) / 2 : nil, for: .scrollContent)
      } else {
        content
      }
    }
    .environment(\.defaultMinListRowHeight, 1)
    .modifier(PageBackground(black: !sheet))
    .background(
      GeometryReader { proxy in
        Color.clear.onAppear { width = proxy.size.width }.onChange(of: proxy.size.width) { width = $0 }
      })
  }
}

/// A row of a page that scrolls sideways, from edge to edge, lined up with the rest of the page at rest.
struct FeedStrip<Content: View>: View {
  var spacing: CGFloat = Space.edge
  /// How far the first thing's own frame reaches past what's seen of it.
  var overhang: CGFloat = 0
  @ViewBuilder var content: () -> Content
  @Environment(\.pageMargins) private var margins

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(alignment: .top, spacing: spacing) { content() }
        .padding(.leading, max(0, margins.leading - overhang))
        .padding(.trailing, max(0, margins.trailing - overhang))
        // (Room for the ✕ that comes on a picture's corner: a scroll view cuts off what's past it.)
        .padding(.top, Space.small)
    }
    .feedRow(top: 0, bottom: 0, wide: true)
  }
}

private struct PageBackground: ViewModifier {
  let black: Bool
  func body(content: Content) -> some View {
    if black { content.blackPage() } else { content }
  }
}
