import AVFoundation
import SwiftUI

@main
struct KestrelApp: App {
  @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  @StateObject private var app = AppModel.shared
  @StateObject private var favorites = FavoritesStore.shared
  @StateObject private var settings = AppSettings.shared
  @Environment(\.scenePhase) private var scenePhase

  init() {
    // Before anything reads the Keychain: a reinstall starts signed out.
    AppReset.clearLeftoversAfterReinstall()
    signal(SIGPIPE, SIG_IGN)
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    _ = try? StreamProxy.shared.ensureRunning()
    ImagePipeline.prefetchLimit = { NetworkWatch.shared.kind == .wifi && !NetworkWatch.shared.constrained ? 8 : 2 }
  }

  var body: some Scene {
    WindowGroup {
      RootView()
        .task { await ScreenTour.run() }
        .onAppear { AudioOutput.warmUp() }
        .environmentObject(app)
        .environmentObject(favorites)
        .environmentObject(settings)
        .preferredColorScheme(.dark)
        .tint(.accentTeal)
    }
    .onChange(of: scenePhase) { phase in
      switch phase {
      case .active:
        PlaybackWarmup.run()
        Task { await TwitchAccount.shared.renewIfNeeded() }
        LiveNotifier.shared.appBecameActive()
        AutoRecorder.shared.appBecameActive()
        DropsWatcher.shared.appBecameActive()
        if settings.farmDrops { DropFarmer.shared.start() }
      case .background:
        LiveNotifier.shared.appEnteredBackground()
        AutoRecorder.shared.appEnteredBackground()
      default: break
      }
    }
  }
}

struct RootView: View {
  @EnvironmentObject private var app: AppModel
  @EnvironmentObject private var favorites: FavoritesStore
  @EnvironmentObject private var settings: AppSettings
  @ObservedObject private var navigation = AppModel.shared.navigation
  @ObservedObject private var account = TwitchAccount.shared

  /// The player or multi-view fills the screen.
  private var covered: Bool {
    (app.playing != nil && !app.playerMinimized) || (app.multiview != nil && !app.multiviewMinimized)
  }

  var body: some View {
    ZStack {
      // The system tab bar: the floating Liquid Glass bar (slide a finger along it to switch
      // sections). On iPhone Duo the system moves it to the side when that leaves more room.
      TabView(selection: $navigation.tab) {
        NavigationStack(path: $navigation.followingPath) { FollowingView().appDestinations().miniPlayerRoom().sectionsHidden(covered) }
          .tabItem { Label("Following", systemImage: "heart") }
          .tag(AppTab.following)
        NavigationStack(path: $navigation.browsePath) { BrowseView().appDestinations().miniPlayerRoom().sectionsHidden(covered) }
          .tabItem { Label("Browse", systemImage: "square.grid.2x2") }
          .tag(AppTab.browse)
        NavigationStack(path: $navigation.searchPath) { SearchView().appDestinations().miniPlayerRoom().sectionsHidden(covered) }
          .tabItem { Label("Search", systemImage: "magnifyingglass") }
          .tag(AppTab.search)
        NavigationStack { SettingsView().miniPlayerRoom().sectionsHidden(covered) }
          .tabItem { Label("Settings", systemImage: "gearshape") }
          .tag(AppTab.settings)
      }
      // Multi-view tucked away: its dock where the mini player sits, laid over the tabs on its own
      // so the rest of the app stays usable.
      .overlay(alignment: .bottomTrailing) {
        // (In a container that's always there, so the dock's going is animated too.)
        ZStack(alignment: .bottomTrailing) {
          if let session = app.multiview, app.multiviewMinimized {
            MultiviewDockSpot(model: session)
              .transition(.opacity.combined(with: .scale(scale: 0.6, anchor: .bottomTrailing)))
          }
        }
        .animation(Motion.large, value: app.multiview?.id)
      }
      .background(FollowNoticeAlert())
      // (Covered by the player or multi-view, VoiceOver still walked through all of it.)
      .accessibilityHidden(covered)
      // The player sits over the app (not in a separate screen) so it can shrink into the mini
      // player and keep playing while you browse.
      if let target = app.playing, let key = app.playerKey {
        PlayerScreen(target: target, key: key)
          .id(key)
          // (It rises by itself: see PlayerScreen.)
          .transition(.asymmetric(insertion: .identity, removal: .opacity))
          .zIndex(1)
      }
      if let session = app.multiview {
        MultiviewPresenter(model: session, minimized: app.multiviewMinimized)
          .id(session.id)
          .zIndex(2)
      }
    }
    .animation(Motion.large, value: app.playing?.id)
    .animation(Motion.large, value: app.multiview?.id)
    .animation(Motion.large, value: app.multiviewMinimized)
    // A stream opened on its own: multi-view steps aside into its dock, stopped, until the dock is
    // tapped (one thing plays at a time).
    .onChange(of: app.playing?.id) { playing in
      // The stream that was playing stops now, not whenever its screen is finally taken away.
      app.stopPlayers(except: app.playerKey)
      guard playing != nil, let session = app.multiview else { return }
      session.park()
      if !app.multiviewMinimized { app.multiviewMinimized = true }
    }
    .background(WindowSizeReporter())
    .background(KeyboardDismisser())
    .task(id: account.session?.login) {
      if let login = account.session?.login { await FollowingStore.shared.loadFollows(of: login) }
    }
    // kestrel://live/<channel> (instant alerts), kestrel://recordings, …
    .onOpenURL { DeepLink.open($0) }
  }
}

/// A tap anywhere outside the message box puts the keyboard away, wherever it lands. It watches
/// taps on the whole window without taking them, so whatever was tapped still gets the tap. Taps
/// on the message box's row (the box, emote and send buttons, and the suggestions above it) keep
/// the keyboard up.
struct KeyboardDismisser: UIViewRepresentable {
  func makeUIView(context: Context) -> DismisserView {
    let view = DismisserView()
    view.isUserInteractionEnabled = false
    return view
  }

  func updateUIView(_ view: DismisserView, context: Context) {}

  final class DismisserView: UIView, UIGestureRecognizerDelegate {
    private weak var installedOn: UIWindow?
    private lazy var tap: UITapGestureRecognizer = {
      let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
      tap.cancelsTouchesInView = false
      tap.delaysTouchesBegan = false
      tap.delaysTouchesEnded = false
      tap.delegate = self
      return tap
    }()

    override func didMoveToWindow() {
      super.didMoveToWindow()
      guard let window, window !== installedOn else { return }
      installedOn?.removeGestureRecognizer(tap)
      window.addGestureRecognizer(tap)
      installedOn = window
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
      // The emote picker open (no keyboard): a tap outside it and the message box closes it, as
      // a tap outside puts the keyboard away.
      if let window = installedOn, let picker = EmotePickerArea.frame, FirstResponder.current == nil {
        if !picker.contains(recognizer.location(in: window)) { EmotePickerArea.close() }
        return
      }
      guard let window = installedOn, let editor = FirstResponder.current as? UIView, editor.window === window else { return }
      let point = recognizer.location(in: window)
      let field = editor.convert(editor.bounds, to: window)
      // (Only beside the box itself: in landscape the video sits level with it, and a tap there
      // should put the keyboard away.)
      if point.y >= field.minY - 56, point.y <= field.maxY + 14, point.x >= field.minX - 60, point.x <= field.maxX + 110 { return }
      Keyboard.dismiss()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
      true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
      // Only while typing, and not on the text itself (moving the cursor). Not for a search
      // field: putting its keyboard away under a tap on a result shifted the list mid-tap and the
      // result often didn't open (search's keyboard goes away by scrolling, or with the result).
      if EmotePickerArea.frame != nil, FirstResponder.current == nil { return true }
      guard let editor = FirstResponder.current as? UIView, !(editor is UISearchTextField) else { return false }
      var view = touch.view
      while let current = view {
        if current is UITextView || current is UITextField { return false }
        view = current.superview
      }
      return true
    }
  }
}

/// Where the open emote picker is (with the message box above it), in window coordinates, and how
/// to close it: a tap anywhere else closes it (see KeyboardDismisser).
@MainActor
enum EmotePickerArea {
  static var frame: CGRect?
  static let closeNotification = Notification.Name("KestrelCloseEmotePicker")

  static func close() {
    NotificationCenter.default.post(name: closeNotification, object: nil)
  }
}

/// Puts the keyboard away, on the next turn of the main loop (not from inside a SwiftUI gesture or
/// update, where UIKit can't animate it).
enum Keyboard {
  private static var pending = false

  static func dismiss() {
    guard !pending else { return }
    pending = true
    DispatchQueue.main.async {
      pending = false
      FirstResponder.current?.resignFirstResponder()
    }
  }
}

/// Whatever has the keyboard right now (found by asking the responder chain).
enum FirstResponder {
  private final class Finder: NSObject {
    static weak var found: UIResponder?
  }

  static var current: UIResponder? {
    Finder.found = nil
    UIApplication.shared.sendAction(#selector(UIResponder.kestrelReportFirstResponder), to: nil, from: nil, for: nil)
    return Finder.found
  }

  fileprivate static func report(_ responder: UIResponder) { Finder.found = responder }
}

extension UIResponder {
  @objc fileprivate func kestrelReportFirstResponder() { FirstResponder.report(self) }
}

/// Tells the orientation lock how big the window is: it changes when iPhone Duo is opened or
/// closed, and a large window is used whichever way it's held.
struct WindowSizeReporter: View {
  var body: some View {
    GeometryReader { proxy in
      Color.clear
        .onAppear { OrientationLock.windowSizeChanged(proxy.size) }
        .onChange(of: proxy.size) { size in OrientationLock.windowSizeChanged(size) }
    }
    .ignoresSafeArea()
    .allowsHitTesting(false)
  }
}

/// Measures the tab bar, so the mini player sits just above it. (Room for the mini player under
/// lists is a spacer row at their end: shrinking the screen's safe area for it left a black
/// block above the tab bar, and flickered as the player shrank.)
struct MiniPlayerRoom: ViewModifier {
  @EnvironmentObject private var app: AppModel

  func body(content: Content) -> some View {
    content
      .background(TabBarProbe { height, rail in
        if abs(app.tabBarHeight - height) > 0.5 { app.tabBarHeight = height }
        if !app.tabRail.equalTo(rail) { app.tabRail = rail }
      })
  }
}

/// The last row of a list: room to scroll its end out from under the mini player.
struct MiniPlayerSpacer: View {
  @EnvironmentObject private var app: AppModel

  var body: some View {
    Color.clear
      // The same height whether the player is open or in the mini player: changing it as the
      // player shrank made every list re-lay out and animate, and lists take no touches while
      // they do (taps froze for a second or two).
      .frame(height: app.playing != nil ? PlayerLayout.miniInset : 1)
      // At once, not with the player's spring: the lists animated along with it, and UIKit takes
      // no touches on a view while it animates, so for a second or two after the player shrank
      // nothing behind it could be tapped.
      .transaction { $0.animation = nil }
      .listRowInsets(EdgeInsets())
      .listRowSeparator(.hidden)
      .listRowBackground(Color.clear)
      .accessibilityHidden(true)
  }
}

/// Reports how much of the screen's bottom the tab bar covers.
struct TabBarProbe: UIViewRepresentable {
  /// How much of the bottom a bottom bar covers, and a side rail's frame (`.null` if none).
  var report: (CGFloat, CGRect) -> Void

  func makeUIView(context: Context) -> ProbeView {
    let view = ProbeView()
    view.isUserInteractionEnabled = false
    view.report = report
    return view
  }

  func updateUIView(_ view: ProbeView, context: Context) {
    view.report = report
  }

  final class ProbeView: UIView {
    var report: ((CGFloat, CGRect) -> Void)?
    private var measuring = false

    override func didMoveToWindow() {
      super.didMoveToWindow()
      measureSoon()
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      measureSoon()
    }

    /// The bar settles after the screen does (and animates in iOS 26): measure now and again a
    /// moment later. Layout passes meanwhile (every frame of an animation) don't add more.
    private func measureSoon() {
      guard !measuring else { return }
      measuring = true
      DispatchQueue.main.async { [weak self] in self?.measure() }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
        self?.measuring = false
        self?.measure()
      }
    }

    private func measure() {
      guard let window, let tabs = tabBarController() else { return }
      // The safe area as it is now (with the status bar showing, most of the time): the mini
      // player's corner goes by the widest seen (see MiniCorner).
      MiniCorner.note(window.safeAreaInsets, size: window.bounds.size)
      // The classic bar, or (hidden, newer iOS on a big screen) the bar the system draws instead.
      let bar = tabs.tabBar
      let shown: UIView? =
        !bar.isHidden && bar.alpha > 0.01 && bar.window != nil ? bar : Self.drawnBar(in: tabs.view, depth: 0)
      guard let shown else {
        DispatchQueue.main.async { [weak self] in self?.report?(0, .null) }
        return
      }
      let frame = shown.convert(shown.bounds, to: window)
      guard frame.height > 0, frame.width > 0 else { return }
      // Only a bar along the bottom takes room from the mini player's corner. iPhone Duo's inner
      // display (and iPad) puts it down the side or along the top instead: then the mini player
      // sits right in the bottom corner, beside a rail rather than above it.
      let alongBottom = frame.width > frame.height && frame.maxY >= window.bounds.maxY - 60
      let covered = alongBottom ? window.bounds.maxY - frame.minY : 0
      guard covered == 0 || (covered > 20 && covered < 200) else { return }
      let rail = frame.height > frame.width && frame.width < 200 ? frame.integral : .null
      DispatchQueue.main.async { [weak self] in self?.report?(covered.rounded(), rail) }
    }

    /// A visible tab bar the system draws in place of the hidden classic one.
    private static func drawnBar(in view: UIView, depth: Int) -> UIView? {
      guard depth < 4 else { return nil }
      for sub in view.subviews where !sub.isHidden && sub.alpha > 0.01 && !(sub is UITabBar) {
        if String(describing: type(of: sub)).contains("TabBar"), sub.bounds.width > 20, sub.bounds.height > 20 {
          return sub
        }
        if let found = drawnBar(in: sub, depth: depth + 1) { return found }
      }
      return nil
    }

    private func tabBarController() -> UITabBarController? {
      var responder: UIResponder? = self
      while let current = responder {
        if let controller = current as? UIViewController, let tabs = controller.tabBarController { return tabs }
        if let tabs = current as? UITabBarController { return tabs }
        responder = current.next
      }
      return nil
    }
  }
}

extension View {
  func miniPlayerRoom() -> some View { modifier(MiniPlayerRoom()) }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
  func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    Mac.start()
    NetworkWatch.shared.start()
    AudioRouteWatch.start()
    // The keyboard's height, followed from launch (screens made later still know it).
    _ = KeyboardObserver.shared
    // Go-live alerts: background checks and taps on the notifications.
    LiveNotifier.register()
    AutoRecorder.register()
    return true
  }

  func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
    OrientationLock.mask
  }
}

/// A follow Twitch didn't take, told in an alert. On its own, so only it watches the follows list:
/// the whole app was redrawn from the top each time the list refreshed (every minute, for go-live
/// alerts, several changes each time), though only this ever read it.
private struct FollowNoticeAlert: View {
  @ObservedObject private var following = FollowingStore.shared

  var body: some View {
    Color.clear
      .alert(
        following.noticeTitle,
        isPresented: Binding(get: { following.notice != nil }, set: { if !$0 { following.notice = nil } })
      ) {
        Button("OK", role: .cancel) {}
      } message: {
        Text(following.notice ?? "")
      }
  }
}
