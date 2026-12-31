// The watch screen, laid out like Twitch's app: video on top with controls that fade in on a
// tap (settings behind a gear: quality, low latency, video stats), chat below in portrait and
// beside the video in landscape.
//
// One layout for both orientations: the video, info bar and chat keep their identity and only
// move, so rotating, opening chat or bringing up the keyboard animates instead of rebuilding
// the player and chat. Safe areas and the keyboard are handled here (not by SwiftUI's keyboard
// avoidance, which left the message box under the keyboard in a full-screen cover).

import AVKit
import Combine
import SwiftUI

// MARK: - Apple player surface

final class PlayerLayerView: UIView {
  override class var layerClass: AnyClass { AVPlayerLayer.self }
  var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// AVPlayer on a plain layer (Kestrel draws its own controls), with Picture in Picture and
/// audio that keeps playing in the background.
struct ApplePlayerSurface: UIViewRepresentable {
  enum Role { case main, rewind }
  let model: PlayerModel
  var role: Role = .main
  var fill: Bool
  /// Off for multi-view tiles (one picture can't speak for several).
  var pictureInPicture = true

  private var player: AVPlayer { role == .main ? model.player : model.rewindPlayer }

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeUIView(context: Context) -> PlayerLayerView {
    let view = PlayerLayerView()
    view.backgroundColor = .black
    // A picture only: touches go to the controls and gestures over it.
    view.isUserInteractionEnabled = false
    view.playerLayer.player = player
    view.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
    context.coordinator.view = view
    context.coordinator.player = player
    if pictureInPicture, AVPictureInPictureController.isPictureInPictureSupported(),
      let pip = AVPictureInPictureController(playerLayer: view.playerLayer)
    {
      pip.canStartPictureInPictureAutomaticallyFromInline = true
      pip.delegate = context.coordinator
      PictureInPictureReturn.shared.watch(pip)
      context.coordinator.pip = pip
      switch role {
      case .main: model.applePictureInPicture = pip
      case .rewind: model.rewindPictureInPicture = pip
      }
    }
    return view
  }

  func updateUIView(_ view: PlayerLayerView, context: Context) {
    let gravity: AVLayerVideoGravity = fill ? .resizeAspectFill : .resizeAspect
    if view.playerLayer.videoGravity != gravity { view.playerLayer.videoGravity = gravity }
  }

  final class Coordinator: NSObject, AVPictureInPictureControllerDelegate {
    weak var view: PlayerLayerView?
    weak var player: AVPlayer?
    var pip: AVPictureInPictureController?
    private var pictureInPicture = false
    private var detached = false
    private var tokens: [NSObjectProtocol] = []

    override init() {
      super.init()
      let center = NotificationCenter.default
      tokens.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
        self?.enteredBackground()
      })
      tokens.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
        self?.enteringForeground()
      })
    }

    deinit { tokens.forEach(NotificationCenter.default.removeObserver) }

    private var settleWork: DispatchWorkItem?

    /// Taking the player off the layer keeps the sound going in the background. Picture in
    /// Picture starts on its own as the app goes (when it can), so this waits a moment first:
    /// taking the picture away right away stopped it.
    private func enteredBackground() {
      settleWork?.cancel()
      let work = DispatchWorkItem { [weak self] in self?.settleInBackground() }
      settleWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    private func settleInBackground() {
      guard UIApplication.shared.applicationState == .background, !pictureInPicture,
        !(pip?.isPictureInPictureActive ?? false), player?.currentItem != nil
      else { return }
      if AppSettings.shared.backgroundAudio {
        detached = true
        view?.playerLayer.player = nil
      } else {
        player?.pause()
      }
    }

    private func enteringForeground() {
      settleWork?.cancel()
      settleWork = nil
      guard detached else { return }
      detached = false
      view?.playerLayer.player = player
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) { pictureInPicture = true }
    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) { pictureInPicture = false }
    func pictureInPictureController(
      _ controller: AVPictureInPictureController,
      restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) { completionHandler(true) }
  }
}

struct AirPlayButton: UIViewRepresentable {
  func makeUIView(context: Context) -> AVRoutePickerView {
    let view = AVRoutePickerView()
    view.tintColor = .white
    view.activeTintColor = .accentTeal
    view.prioritizesVideoDevices = true
    return view
  }
  func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

// MARK: - Orientation, keyboard

/// Browsing stays portrait; the player turns with the phone. The full-screen button and swipes
/// force an orientation, which then holds until the phone is physically turned that way (so
/// tapping full screen while holding the phone upright doesn't flip straight back).
///
/// A large window (iPhone Duo's inner display, an iPad) is never locked or turned: the app is used
/// whichever way the device is held, and full screen there just gives the video the whole window.
enum OrientationLock {
  /// Read by `AppDelegate`.
  static var mask: UIInterfaceOrientationMask { largeWindow ? .all : lockedMask }
  private static var lockedMask: UIInterfaceOrientationMask = .portrait
  /// The window is big enough to use any way up (at least 600 points both ways).
  static private(set) var largeWindow = false
  private static var playerActive = false
  private static var forced: UIInterfaceOrientationMask?
  private static var observer: NSObjectProtocol?

  private static var sizeKnown = false
  private static var awayTokens: [NSObjectProtocol] = []
  /// In the background, or only just back from it: sizes then aren't to be trusted.
  private static var unsettled = false

  /// The window's size (it changes when iPhone Duo is opened or closed).
  static func windowSizeChanged(_ size: CGSize) {
    guard size.width > 0, size.height > 0 else { return }
    if awayTokens.isEmpty {
      let center = NotificationCenter.default
      awayTokens = [
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in unsettled = true },
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
          // (By the window as it is now, for one that got bigger; the rest once it has settled.)
          windowSizeChanged(AppWindow.bounds.size)
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            guard UIApplication.shared.applicationState != .background else { return }
            unsettled = false
            windowSizeChanged(AppWindow.bounds.size)
          }
        },
      ]
    }
    let large = isLarge(size)
    // Away, iOS lays the app out at sizes it's never shown at, for its pictures in the app switcher
    // (951x553 on iPhone Duo unfolded and held sideways). Taken for a phone's, that one locked the app
    // upright, to be turned back as it opened again. (Bigger, it's real: iPhone Duo was unfolded.)
    guard large || !sizeKnown || !unsettled else { return }
    sizeKnown = true
    guard large != largeWindow else { return }
    largeWindow = large
    forced = nil
    apply(lockedMask, rotateTo: nil)
  }

  static func isLarge(_ size: CGSize) -> Bool { min(size.width, size.height) >= 600 }

  static func playerVisible(_ visible: Bool) {
    // (From one stream straight to the next: full screen stays as it was.)
    if visible, playerActive { return }
    playerActive = visible
    forced = nil
    if visible {
      startObserving()
      apply(.allButUpsideDown, rotateTo: nil)
    } else {
      apply(.portrait, rotateTo: .portrait)
    }
  }

  /// `.portrait` or `.landscape`.
  static func force(_ orientation: UIInterfaceOrientationMask) {
    guard !largeWindow else { return }
    forced = orientation
    if orientation == .portrait {
      apply(.portrait, rotateTo: .portrait)
    } else {
      // Turn toward the side the phone is already tipped to, if any.
      let side: UIInterfaceOrientationMask = UIDevice.current.orientation == .landscapeRight ? .landscapeLeft : .landscapeRight
      apply(.landscape, rotateTo: side)
    }
  }

  private static func startObserving() {
    guard observer == nil else { return }
    UIDevice.current.beginGeneratingDeviceOrientationNotifications()
    observer = NotificationCenter.default.addObserver(
      forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
    ) { _ in releaseIfTurned() }
  }

  private static func releaseIfTurned() {
    guard playerActive, let forced else { return }
    let matches: Bool
    switch UIDevice.current.orientation {
    case .portrait: matches = forced == .portrait
    case .landscapeLeft, .landscapeRight: matches = forced == .landscape
    default: return
    }
    guard matches else { return }
    self.forced = nil
    apply(.allButUpsideDown, rotateTo: nil)
  }

  private static func apply(_ newMask: UIInterfaceOrientationMask, rotateTo target: UIInterfaceOrientationMask?) {
    lockedMask = newMask
    guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
    for window in scene.windows {
      var controller = window.rootViewController
      while let current = controller {
        current.setNeedsUpdateOfSupportedInterfaceOrientations()
        controller = current.presentedViewController
      }
    }
    if let target, !largeWindow { scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in } }
  }
}

/// The app's window: its size is what layouts go by. (Not "the screen": iPhone Duo has two, and
/// the window doesn't always fill one.)
enum AppWindow {
  static var current: UIWindow? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let active = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    return active?.windows.first { $0.isKeyWindow } ?? active?.windows.first
  }

  static var bounds: CGRect { current?.bounds ?? CGRect(x: 0, y: 0, width: 390, height: 844) }
}

/// Which way the interface is turned, so the layout knows which side the Dynamic Island is on
/// (a 180° turn doesn't change any sizes, so the layout can't tell by itself).
final class InterfaceOrientationObserver: ObservableObject {
  @Published private(set) var orientation: UIInterfaceOrientation = .portrait
  private var observation: NSKeyValueObservation?
  private var token: NSObjectProtocol?

  func start() {
    guard token == nil else { return }
    refresh()
    if let scene = Self.scene {
      observation = scene.observe(\.effectiveGeometry, options: [.new]) { [weak self] _, _ in
        DispatchQueue.main.async { self?.refresh() }
      }
    }
    UIDevice.current.beginGeneratingDeviceOrientationNotifications()
    token = NotificationCenter.default.addObserver(
      forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      // The interface follows the device a moment later.
      for delay in [0.05, 0.35, 0.8] {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self?.refresh() }
      }
    }
  }

  deinit {
    if let token { NotificationCenter.default.removeObserver(token) }
  }

  private func refresh() {
    guard let value = Self.currentOrientation, value != orientation else { return }
    orientation = value
  }

  /// The interface orientation, or the device's when the scene can't say.
  private static var currentOrientation: UIInterfaceOrientation? {
    if let value = scene?.effectiveGeometry.interfaceOrientation, value != .unknown { return value }
    switch UIDevice.current.orientation {
    case .landscapeLeft: return .landscapeRight  // device and interface name the sides oppositely
    case .landscapeRight: return .landscapeLeft
    case .portrait: return .portrait
    default: return nil
    }
  }

  private static var scene: UIWindowScene? {
    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
  }

  /// In landscape: whether the camera (Dynamic Island) is on the left, read right now.
  static var cameraOnLeftNow: Bool? { cameraOnLeft(currentOrientation) }

  /// Whether the interface is sideways right now, by the scene's own word (nil: it can't say).
  static var sceneLandscape: Bool? {
    guard let value = scene?.effectiveGeometry.interfaceOrientation, value != .unknown else { return nil }
    return value.isLandscape
  }

  /// The last orientation seen.
  var cameraOnLeft: Bool? { Self.cameraOnLeft(orientation) }

  private static func cameraOnLeft(_ orientation: UIInterfaceOrientation?) -> Bool? {
    switch orientation {
    case .landscapeRight?: return true  // the phone's top is on the left
    case .landscapeLeft?: return false
    default: return nil
    }
  }
}

/// The keyboard's height from the bottom of the screen, animated like the keyboard, from the
/// keyboard's own notifications. (A probe on UIKit's keyboard layout guide reported nonsense
/// inside SwiftUI and threw the message box to the top of the screen.)
final class KeyboardObserver: ObservableObject {
  /// One for the whole app, listening from launch (see KestrelApp): each screen made its own when
  /// it appeared, and a screen rebuilt while the keyboard came up (back from Picture in Picture,
  /// say) never heard it come, so it laid the message box out under the keyboard.
  static let shared = KeyboardObserver()

  @Published private(set) var overlap: CGFloat = 0
  /// The keyboard's height the last time it was up (the emote picker takes its place).
  private(set) static var lastHeight: CGFloat?
  private var tokens: [NSObjectProtocol] = []

  /// The keyboard's own motion: the very spring iOS moves it with (read off its layer), from the moment it
  /// set off. (A curve much like it, from whenever the first frame was ready, had the message box come up from
  /// behind the keyboard: laying out the first frame takes a while, and the keyboard doesn't wait.)
  static func animation() -> Animation {
    if #available(iOS 17, *) { return Animation(KeyboardMotion(start: CACurrentMediaTime())) }
    return .interpolatingSpring(stiffness: KeyboardSpring.stiffness, damping: KeyboardSpring.damping)
  }

  init() {
    let center = NotificationCenter.default
    for name in [
      UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardWillHideNotification,
      UIResponder.keyboardDidChangeFrameNotification, UIResponder.keyboardWillShowNotification,
      UIResponder.keyboardDidShowNotification, UIResponder.keyboardDidHideNotification,
    ] {
      tokens.append(
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
          self?.handle(note)
        })
    }
    // The window in front changed (the other display, back from Picture in Picture): the
    // keyboard's place worked out again against it, without waiting for the keyboard to move.
    for name in [UIWindow.didBecomeKeyNotification, UIScene.didActivateNotification] {
      tokens.append(
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          self?.measureAgain()
        })
    }
    // Back in front with the message box still holding the keyboard: iOS can bring the keyboard
    // back without saying so (see `recoverUnannouncedKeyboard`).
    tokens.append(
      center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        if self?.boxFocused == true || FirstResponder.current is UITextView { self?.checkSoon() }
      })
  }

  /// The keyboard's last frame (screen coordinates) and the screen it was on, while it's up.
  private var lastEnd: CGRect?
  private weak var lastScreen: UIScreen?

  /// The app's window on the screen the keyboard is on. iPhone Duo has two displays, each with its
  /// own window: measured against the other one, the keyboard seemed to cover nothing, and the
  /// message box stayed under it until the screen was made again (another stream).
  private static func window(on screen: UIScreen?) -> UIWindow? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    if let screen,
      let scene = scenes.first(where: { $0.screen === screen && $0.activationState == .foregroundActive })
        ?? scenes.first(where: { $0.screen === screen })
    {
      return scene.windows.first { $0.isKeyWindow } ?? scene.windows.first
    }
    return AppWindow.current
  }

  /// What the player screen last laid itself out with (see `checkSoon`).
  private(set) static var laidOutKeyboard: CGFloat = 0
  private(set) static var laidOutHeight: CGFloat = 0
  static func laidOut(keyboard: CGFloat, height: CGFloat) {
    laidOutKeyboard = keyboard
    laidOutHeight = height
  }

  /// Chat's message box just got the keyboard: a second on, the keyboard should be measured and
  /// the screen laid out around it. If not, measured again, and said in the Activity log either
  /// way (the message box stayed under the keyboard now and then, on iPhone Duo's inner display,
  /// until the stream was opened again; which part failed wasn't known).
  func checkSoon() {
    boxFocused = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
      guard let self else { return }
      let before = self.overlap
      if before == 0 { self.measureAgain() }
      if self.overlap == 0, self.lastEnd == nil, self.boxFocused || FirstResponder.current is UITextView {
        self.recoverUnannouncedKeyboard()
        return
      }
      let after = self.overlap
      let screen = Self.laidOutKeyboard
      guard before == 0 || screen == 0 else { return }
      let window = Self.window(on: self.lastScreen)
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        .map { "\($0.activationState == .foregroundActive ? "active" : "inactive") \(Int($0.screen.bounds.width))×\(Int($0.screen.bounds.height))" }
        .joined(separator: ", ")
      ActivityLog.shared.add(
        "Keyboard: typing, measured \(Int(before)) then \(Int(after)); screen laid out for \(Int(screen)) at \(Int(Self.laidOutHeight)) tall; "
          + "keyboard frame \(self.lastEnd.map { "\(Int($0.minY))–\(Int($0.maxY))" } ?? "never reported"), window \(Int(window?.bounds.height ?? 0)) tall; scenes: \(scenes)")
    }
  }

  /// Kept up by `recoverUnannouncedKeyboard` (no notification will take it down again).
  private var assumed = false
  /// Chat's message box has the keyboard, by its own word (asking UIKit which view has it came back
  /// with nothing now and then, and the keyboard covered chat until the box was tapped again).
  private(set) var boxFocused = false

  /// The keyboard's up for the message box, but iOS never said so (back from Picture in Picture or
  /// the background, it can bring the keyboard back without a word, and the message box stayed
  /// under it until the stream was opened again). Asked to say so; failing that, measured from the
  /// window's keyboard guide; failing that, the height it had last time in a window this size.
  private func recoverUnannouncedKeyboard() {
    FirstResponder.current?.reloadInputViews()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
      guard let self, self.boxFocused || FirstResponder.current is UITextView else { return }
      if self.lastEnd != nil {
        ActivityLog.shared.add("Keyboard: up without a word from iOS; asked again, measured \(Int(self.overlap))")
        return
      }
      let window = Self.window(on: nil)
      let height = window?.bounds.height ?? AppWindow.bounds.height
      var value: CGFloat = 0
      var how = "nothing to go on"
      if let window {
        window.layoutIfNeeded()
        let guide = window.keyboardLayoutGuide.layoutFrame
        let reach = window.bounds.maxY - guide.minY
        if guide.height > 40, reach > 40, reach < height * 0.62 {
          value = reach
          how = "from the window's keyboard guide"
        }
      }
      if value == 0, let remembered = Self.remembered(forWindowHeight: height) {
        value = remembered
        how = "as last time at this size"
      }
      ActivityLog.shared.add("Keyboard: up without a word from iOS; \(Int(value)) \(how)")
      guard value > 0 else { return }
      self.assumed = true
      withAnimation(Self.animation()) { self.overlap = value }
    }
  }

  /// The message box let go of the keyboard: a height that was only assumed goes (no
  /// notification would take it away).
  func messageBoxLeft() {
    boxFocused = false
    guard assumed else { return }
    assumed = false
    withAnimation(Self.animation()) { overlap = 0 }
  }

  /// The keyboard's height last seen in a window this tall (kept between launches).
  private static func remembered(forWindowHeight height: CGFloat) -> CGFloat? {
    let value = UserDefaults.standard.double(forKey: "keyboardHeight.\(Int(height))")
    return value > 40 ? CGFloat(value) : nil
  }

  private static func remember(_ value: CGFloat, forWindowHeight height: CGFloat) {
    UserDefaults.standard.set(Double(value), forKey: "keyboardHeight.\(Int(height))")
  }

  private func measureAgain() {
    guard let lastEnd else { return }
    let value = measured(for: lastEnd, screen: lastScreen)
    guard abs(value - overlap) > 0.5 else { return }
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) { overlap = value }
  }

  /// How far up from the bottom of the app's window the keyboard reaches (0: not over it).
  private func measured(for end: CGRect, screen: UIScreen?) -> CGFloat {
    let window = Self.window(on: screen)
    let frame: CGRect
    if let window, let windowScreen = window.windowScene?.screen, !end.isEmpty {
      frame = window.convert(end, from: windowScreen.coordinateSpace)
    } else {
      frame = end
    }
    let bounds = window?.bounds ?? AppWindow.bounds
    guard !end.isEmpty, frame.minY < bounds.maxY - 1 else { return 0 }
    // Never more than the keyboard can be (guards against a bogus frame).
    return min(bounds.height * 0.62, max(0, bounds.maxY - frame.minY))
  }

  deinit { tokens.forEach(NotificationCenter.default.removeObserver) }

  private func handle(_ note: Notification) {
    let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
    // (The keyboard's notifications come from the screen it's on.)
    let screen = note.object as? UIScreen
    let hidingNote = note.name == UIResponder.keyboardWillHideNotification || note.name == UIResponder.keyboardDidHideNotification
    // The keyboard's frame is in screen coordinates: where it starts in the app's window there.
    let value = hidingNote ? 0 : measured(for: end, screen: screen)
    if hidingNote || end.isEmpty {
      lastEnd = nil
    } else {
      lastEnd = end
      lastScreen = screen
      // Up (it says so), yet over none of the window: in the log, to find out why if it comes back.
      if value == 0, note.name == UIResponder.keyboardDidShowNotification {
        let window = Self.window(on: screen)
        ActivityLog.shared.add(
          "Keyboard: up but not over the window (keyboard \(Int(end.minY))–\(Int(end.maxY)), window \(Int(window?.bounds.height ?? 0)) tall, \(UIApplication.shared.connectedScenes.count) scenes)")
      }
    }
    if value > 40 {
      Self.lastHeight = value
      assumed = false
      Self.remember(value, forWindowHeight: Self.window(on: screen)?.bounds.height ?? AppWindow.bounds.height)
    }
    if hidingNote { assumed = false }
    let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
    guard abs(value - overlap) > 0.5 else { return }
    // "Did" notifications only correct a missed "will"; a zero duration means the keyboard itself
    // isn't animating (moving with it is the point).
    if note.name == UIResponder.keyboardDidChangeFrameNotification || note.name == UIResponder.keyboardDidShowNotification
      || note.name == UIResponder.keyboardDidHideNotification || duration <= 0.01
    {
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) { overlap = value }
    } else {
      withAnimation(Self.animation()) { overlap = value }
    }
  }
}

/// The spring iOS moves the keyboard with (mass 1, just damped enough not to overshoot).
enum KeyboardSpring {
  static let stiffness = 555.0265, damping = 47.118

  /// How far along it is after `time`: 0…1.
  static func progress(_ time: Double) -> Double {
    guard time > 0 else { return 0 }
    let pace = stiffness.squareRoot()
    return 1 - (1 + pace * time) * exp(-pace * time)
  }
}

/// Moves with the keyboard, by the clock: a frame that's late is where the keyboard is by then, not a step behind.
@available(iOS 17, *)
struct KeyboardMotion: CustomAnimation {
  /// When the keyboard was announced: it sets off a few thousandths of a second later, whatever the app is doing
  /// (the first layout with it takes a while).
  let start: CFTimeInterval
  /// What's drawn now is seen a frame later.
  private static let ahead = 1.0 / 60

  func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
    // (The first frame as it was: the keyboard isn't on the screen before the next.)
    guard time > 0.001 else { return value.scaled(by: 0) }
    let time = CACurrentMediaTime() - start + Self.ahead
    guard time < 0.6 else { return nil }
    return value.scaled(by: KeyboardSpring.progress(time))
  }
}

// MARK: - Layout

/// The window's size and insets from the last time the app was in front (see PlayerScreen).
final class LayoutHold {
  private var size: CGSize?
  private var insets = EdgeInsets()
  private var logged: String?

  /// When the app was last back in front.
  private var backAt = Date.distantPast
  private var wasActive = true
  /// Away in the background this time (Picture in Picture, the Home Screen), not just inactive a
  /// moment (iPhone Duo unfolding, Control Center).
  private var sawBackground = false
  private var backFromBackground = false
  private var ignoredNote: String?

  /// - Parameter sceneLandscape: whether the scene itself says it's sideways now (nil: unknown).
  func take(
    _ measured: (size: CGSize, insets: EdgeInsets), phase: ScenePhase, pass: Int = 0, sceneLandscape: Bool? = nil, now: Date = Date()
  ) -> (size: CGSize, insets: EdgeInsets) {
    let active = phase == .active
    if phase == .background { sawBackground = true }
    if active, !wasActive {
      backAt = now
      backFromBackground = sawBackground
      sawBackground = false
    }
    wasActive = active
    // Just back from the background, iOS can still report the size it gave the window while away
    // for a frame or two: laid out for it, the player jumped small into a corner (back from
    // Picture in Picture), then moved into place. That size is ignored for a second after coming
    // back. (Not after unfolding iPhone Duo: the new size is the real one, and the player stayed
    // laid out for the outer screen on the inner display.)
    // (Any size then, not just the one seen while away: on iPhone Duo's inner display, held
    // sideways, iOS also reported a passing phone-sized window, and the player showed the phone's
    // full-width picture without chat for a moment, then slid chat back in.)
    // A real turn of the phone meanwhile is taken at once: the new size matches the way the scene
    // says it's held now, and the kept one doesn't (turned straight after unlocking, the layout
    // waited out the second, then jumped).
    let turned = sceneLandscape.map { scene in
      (measured.size.width > measured.size.height) == scene && (size.map { $0.width > $0.height } ?? scene) != scene
    } ?? false
    if active, backFromBackground, !turned, let size, measured.size != size, now.timeIntervalSince(backAt) < 1 {
      let note = "\(Int(measured.size.width))x\(Int(measured.size.height))"
      if note != ignoredNote {
        ignoredNote = note
        ActivityLog.shared.add("Player: window \(note) just back (kept \(Int(size.width))x\(Int(size.height)))")
      }
      return (size, insets)
    }
    ignoredNote = nil
    if active || size == nil {
      size = measured.size
      insets = measured.insets
      return measured
    }
    if let size, size != measured.size {
      let note = "\(Int(measured.size.width))x\(Int(measured.size.height))"
      if note != logged {
        logged = note
        ActivityLog.shared.add("Player: window \(note) while away (kept \(Int(size.width))x\(Int(size.height)))")
      }
    }
    return (size ?? measured.size, insets)
  }
}

/// Where everything goes, in the coordinates of the safe area (frames can reach past it to the
/// screen edges).
struct PlayerLayout: Equatable {
  var video: CGRect
  /// Padding that keeps the controls inside the safe area. (Nothing on top of it: the buttons' own 44 points
  /// of touch put what's seen of them `Space.edge` from the side, in line with everything under the video.)
  var controls: EdgeInsets
  var info: CGRect?
  var panel: CGRect
  /// Padding inside the panel (camera side, home indicator, keyboard).
  var panelPadding: EdgeInsets
  var panelVisible: Bool
  var landscape: Bool
  /// A large window (iPhone Duo's inner display, iPad): never turned, chat stays beside or below
  /// the video, and full screen gives the video the whole window.
  var large = false
  /// Phone landscape, or full screen in a large window: the controls take their full-screen form
  /// (leave full screen, show or hide chat, the title on top).
  var fullScreen = false
  /// Large window, landscape: the room left under the video and its info bar, for the stream's
  /// details (the video is as wide as its column allows; a taller one would only add black bars).
  var details: CGRect?
  /// Landscape chat sits on the side away from the Dynamic Island (or iPhone Duo's status strip),
  /// so its text can run to the edge; the video takes the side with the camera instead.
  var chatOnLeft = false
  /// Chat lies over the video (phone landscape, by choice) instead of beside it.
  var chatOverlay = false
  /// Where the picture goes inside `video` (unless zoomed to fill): iPhone Duo's outer screen keeps
  /// it clear of the camera, and phone landscape keeps it above the keyboard while typing.
  var pictureInsets = EdgeInsets()
  /// Extra room the top bar, or the controls' bottom row, keeps from a camera beside it (only ever
  /// when that still leaves it plenty of width; otherwise it goes over the picture instead).
  var topBarExtra = EdgeInsets()
  var bottomRowExtra = EdgeInsets()
  /// Laid out around iPhone Duo's fold (see `aroundFold`): chat's width is the fold's to set.
  var foldAligned = false
  /// iPhone Duo standing up like a laptop: the controls on the half that lies on the table, where a
  /// tap doesn't rock the screen (and clear of the picture).
  var deck: CGRect?

  static let infoHeight: CGFloat = 40 + 2 * Space.edge
  static let deckHeight: CGFloat = 156
  /// iPhone Duo's outer screen: iOS keeps a status strip this wide (84 pt) clear along its right
  /// edge (held upright), but only the camera (at its top) and the clock and signal under it are
  /// in it. Wider than any iPhone's landscape inset for the Dynamic Island (59–62 pt).
  static let cornerStripWidth: CGFloat = 70
  /// The camera's corner, from the corner: along the strip's edge × away from it (pill plus air).
  static let cornerCamera = CGSize(width: 140, height: 74)
  /// Held upright: how far down the strip its clock and signal reach (below that it's empty).
  static let stripContentBottom: CGFloat = 250
  /// Narrowest landscape chat on a phone (iPhone Duo's outer screen is short of width).
  static let minPhoneChat: CGFloat = 200

  /// The narrowest chat beside the video in a large window (iPhone Duo's inner display): slim, so
  /// the stream gets the room (it was 280, nearly a third of the window), slimmer in theater mode.
  static func largeMinChat(theater: Bool) -> CGFloat { theater ? 200 : 220 }
  /// How far from the screen edge the Dynamic Island reaches in landscape (plus a little air).
  static let cameraClearance: CGFloat = 52

  /// - Parameters:
  ///   - safe: size of the safe area; `insets`: from it to the screen edges.
  ///   - keyboard: keyboard height from the bottom of the screen.
  ///   - chatOpen: phone: landscape chat shown; large window: not in full screen.
  ///   - cameraOnLeft: landscape only; nil = unknown (keep clear on both sides).
  ///   - large: a large window (see `large`).
  ///   - theater: large window, landscape: just the video (halfway down its column) and chat, with
  ///     no info bar or details.
  ///   - chatOverVideo: phone landscape: chat over the video (which then gets the whole screen).
  init(
    safe: CGSize, insets: EdgeInsets, keyboard: CGFloat, chatOpen: Bool, chatWidth: CGFloat, cameraOnLeft: Bool?,
    large: Bool = false, theater: Bool = false, chatOverVideo: Bool = false, picker: CGFloat = 0
  ) {
    landscape = safe.width > safe.height
    self.large = large
    // A little air above the keyboard (newer keyboards draw slightly above the frame they report).
    // Without it, the message box sits just above the home indicator (the indicator's whole
    // inset under it left a band of nothing under chat).
    let bottomPad = keyboard > 0 ? keyboard + 14 : max(0, insets.bottom - 20)
    // The window's edges, in safe-area coordinates.
    let windowLeft = -insets.leading
    let windowRight = safe.width + insets.trailing
    let windowTop = -insets.top
    let windowHeight = safe.height + insets.top + insets.bottom
    // A strip down one side that content has to stay out of: iPhone Duo's inner display runs its
    // status bar (and camera) down one edge in landscape.
    let stripOnRight = insets.trailing > insets.leading + 1
    if large && !chatOpen {
      // Full screen in a large window: the video gets all of it, whichever way it's held.
      fullScreen = true
      info = nil
      video = CGRect(x: windowLeft, y: windowTop, width: windowRight - windowLeft, height: windowHeight)
      controls = EdgeInsets(top: insets.top + 8, leading: insets.leading, bottom: insets.bottom + 4, trailing: insets.trailing)
      let chat = min(max(chatWidth, Self.largeMinChat(theater: theater)), (windowRight - windowLeft) * 0.45).rounded()
      chatOnLeft = landscape && stripOnRight
      panel = chatOnLeft
        ? CGRect(x: video.minX - chat - 1, y: video.minY, width: chat, height: video.height)
        : CGRect(x: video.maxX + 1, y: video.minY, width: chat, height: video.height)
      panelPadding = EdgeInsets(
        top: insets.top + 6, leading: chatOnLeft ? insets.leading : 0, bottom: bottomPad, trailing: chatOnLeft ? 0 : insets.trailing)
      panelVisible = false
      return
    }
    if large && landscape {
      // Chat in a full-height column on one side; the video at the top of the other, its info bar
      // under it, and the stream's details in the rest. When a strip runs down one side, the video
      // goes on that side and runs under it to the window's edge (only its controls and the text
      // below it keep clear), and chat takes the other side right up to that edge: chat beside the
      // strip would only leave an empty band, since text can't go under it.
      let chat = min(max(chatWidth, Self.largeMinChat(theater: theater)), (windowRight - windowLeft) * 0.45).rounded()
      chatOnLeft = stripOnRight
      let columnLeft: CGFloat
      let columnRight: CGFloat
      if chatOnLeft {
        panel = CGRect(x: windowLeft, y: windowTop, width: chat, height: windowHeight)
        panelPadding = EdgeInsets(top: insets.top + 6, leading: insets.leading, bottom: bottomPad, trailing: 0)
        columnLeft = panel.maxX + 1
        columnRight = windowRight
      } else {
        panel = CGRect(x: windowRight - chat, y: windowTop, width: chat, height: windowHeight)
        panelPadding = EdgeInsets(top: insets.top + 6, leading: 0, bottom: bottomPad, trailing: insets.trailing)
        columnLeft = windowLeft
        columnRight = panel.minX - 1
      }
      let column = columnRight - columnLeft
      let videoHeight = min((column * 9 / 16).rounded(), max(0, windowHeight - Self.infoHeight))
      // Text stays inside the safe area.
      let textLeft = max(columnLeft, 0)
      let textWidth = min(columnRight, safe.width) - textLeft
      let windowBottom = safe.height + insets.bottom
      // Typing: the keyboard runs the window's whole width, over this column too. The picture goes
      // into the room above it (smaller if it has to be); left where it was, the keyboard covered
      // most of it while chat's message box moved up.
      let keyboardTop: CGFloat? = keyboard > 0 ? windowBottom - keyboard : nil
      if theater {
        // Theater: the stream and chat, nothing else; the video halfway down its column (or the
        // room above the keyboard).
        let fullHeight = (column * 9 / 16).rounded()
        let room = (keyboardTop ?? windowBottom) - windowTop - (keyboardTop == nil ? 0 : 8)
        let height = max(0, min(fullHeight, windowHeight, room))
        let width = height < fullHeight ? (height * 16 / 9).rounded() : column
        video = CGRect(
          x: columnLeft + ((column - width) / 2).rounded(), y: windowTop + ((min(windowHeight, room) - height) / 2).rounded(),
          width: width, height: height)
        info = nil
      } else if let keyboardTop, windowTop + videoHeight > keyboardTop - 8 {
        // The video at the top, shrunk to end above the keyboard; no info or details meanwhile.
        let height = max(0, keyboardTop - 8 - windowTop)
        let width = min(column, (height * 16 / 9).rounded())
        video = CGRect(x: columnLeft + ((column - width) / 2).rounded(), y: windowTop, width: width, height: height)
        info = nil
        details = nil
      } else {
        video = CGRect(x: columnLeft, y: windowTop, width: column, height: videoHeight)
        info = CGRect(x: textLeft, y: video.maxY, width: textWidth, height: Self.infoHeight)
        let detailsTop = video.maxY + Self.infoHeight
        let room = (keyboardTop ?? windowBottom) - detailsTop
        details = room >= 80 ? CGRect(x: textLeft, y: detailsTop, width: textWidth, height: room) : nil
      }
      controls = EdgeInsets(
        top: max(0, -video.minY) + 2, leading: max(0, -columnLeft), bottom: 2,
        trailing: max(0, columnRight - safe.width))
      panelVisible = true
      return
    }
    if !landscape {
      let width = safe.width
      // A strip down one side (iPhone Duo's outer screen runs its status bar and camera down the
      // side in portrait too): the video runs under it to the window's edges, its controls kept
      // clear; text below stays inside the safe area.
      let videoLeft = insets.leading + insets.trailing > 0 ? windowLeft : 0
      let videoSpan = insets.leading + insets.trailing > 0 ? windowRight - windowLeft : width
      let fullHeight = (videoSpan * 9 / 16).rounded()
      let windowBottom = safe.height + insets.bottom
      // A large window (iPhone Duo's inner display) hides the status bar while the player is up,
      // and the video takes its band at the top (its controls stay below it).
      let videoTop: CGFloat = large ? windowTop : 0
      var videoHeight = fullHeight
      var showInfo = true
      if keyboard > 0 || picker > 0 {
        // Typing: the message box and some chat have to fit above the keyboard (or the emote
        // picker in its place). The info bar goes first, then the video shrinks (iPhone Duo's
        // inner display has a tall keyboard, and on its own it left no room at all).
        let room = windowBottom - max(bottomPad, picker) - videoTop
        let minChat: CGFloat = large ? 200 : 150
        if room - fullHeight - Self.infoHeight < minChat {
          showInfo = false
          videoHeight = min(fullHeight, max(min(110, fullHeight), room - minChat)).rounded()
        }
      }
      let videoWidth = videoHeight < fullHeight ? (videoHeight * 16 / 9).rounded() : videoSpan
      // Shrunk for the keyboard: within the safe area when it fits (clear of iPhone Duo's camera).
      let videoX =
        videoWidth < videoSpan && videoWidth <= width
        ? ((width - videoWidth) / 2).rounded() : videoLeft + ((videoSpan - videoWidth) / 2).rounded()
      video = CGRect(x: videoX, y: videoTop, width: videoWidth, height: videoHeight)
      controls = EdgeInsets(
        top: max(0, -videoTop) + 2, leading: max(0, -video.minX), bottom: 2, trailing: max(0, video.maxX - width))
      // iPhone Duo's outer screen: below the status strip's clock and signal, the strip is empty,
      // so the info bar and chat run the window's whole width (iOS keeps all of it clear).
      let sideStrip = !large && max(insets.leading, insets.trailing) > Self.cornerStripWidth
      let fullWidthFrom = Self.stripContentBottom - insets.top
      let rowLeft: (CGFloat) -> CGFloat = { y in sideStrip && y >= fullWidthFrom ? windowLeft : 0 }
      let rowWidth: (CGFloat) -> CGFloat = { y in sideStrip && y >= fullWidthFrom ? windowRight - windowLeft : width }
      let videoBottom = videoTop + videoHeight
      info = showInfo ? CGRect(x: rowLeft(videoBottom), y: videoBottom, width: rowWidth(videoBottom), height: Self.infoHeight) : nil
      let top = videoBottom + (showInfo ? Self.infoHeight : 0)
      panel = CGRect(x: rowLeft(top), y: top, width: rowWidth(top), height: max(0, windowBottom - top))
      panelPadding = EdgeInsets(top: 0, leading: 0, bottom: bottomPad, trailing: 0)
      panelVisible = true
      return
    }
    info = nil
    fullScreen = true
    let left = -insets.leading
    let right = safe.width + insets.trailing
    let screenWidth = right - left
    let top = -insets.top
    let height = safe.height + insets.top + insets.bottom
    let chat = min(max(chatWidth, Self.minPhoneChat), screenWidth * 0.5).rounded()
    // An iPhone's landscape inset is a little wider than its Dynamic Island reaches; a wider one
    // (iPhone Duo's status strip) is kept clear in full unless its camera's corner is known.
    let sideInset = max(insets.leading, insets.trailing)
    let clearance = sideInset > 62 ? sideInset : min(Self.cameraClearance, sideInset)
    // iPhone Duo's outer screen: its camera (top right, held upright) ends up in a corner along
    // the top or bottom edge, not down a side: the top left with the phone's top turned left, the
    // bottom right with it turned right. iOS keeps a whole side clear for it; only that corner needs
    // to be.
    let cornerCameraTop: Bool? =
      sideInset > Self.cornerStripWidth
      ? (cameraOnLeft ?? (insets.leading > insets.trailing + 1 ? true : insets.trailing > insets.leading + 1 ? false : nil))
      : nil
    // Typing: the keyboard's top edge (the picture moves up above it, so the stream stays in view).
    let keyboardTop: CGFloat? = keyboard > 0 ? top + height - keyboard : nil
    if let cameraTop = cornerCameraTop {
      chatOnLeft = !cameraTop
      // How much of the video's sides chat lies over (the controls keep clear of it).
      var covered: (leading: CGFloat, trailing: CGFloat) = (0, 0)
      if chatOpen && !chatOverVideo {
        // Chat beside the video, on the side away from the camera's corner.
        if chatOnLeft {
          panel = CGRect(x: left, y: top, width: chat, height: height)
          panelPadding = EdgeInsets(top: insets.top + 6, leading: 12, bottom: bottomPad, trailing: 0)
          video = CGRect(x: panel.maxX, y: top, width: right - panel.maxX, height: height)
        } else {
          panel = CGRect(x: right - chat, y: top, width: chat, height: height)
          panelPadding = EdgeInsets(top: insets.top + 6, leading: 0, bottom: bottomPad, trailing: 12)
          video = CGRect(x: left, y: top, width: panel.minX - left, height: height)
        }
        panelVisible = true
      } else {
        video = CGRect(x: left, y: top, width: screenWidth, height: height)
        if chatOpen {
          chatOverlay = true
          panel = chatOnLeft
            ? CGRect(x: left, y: top, width: chat, height: height) : CGRect(x: right - chat, y: top, width: chat, height: height)
          covered = chatOnLeft ? (chat, 0) : (0, chat)
          panelVisible = true
        } else {
          panel = chatOnLeft
            ? CGRect(x: left - chat - 1, y: top, width: chat, height: height) : CGRect(x: right + 1, y: top, width: chat, height: height)
          panelVisible = false
        }
        panelPadding = EdgeInsets(
          top: insets.top + 6, leading: chatOnLeft ? 12 : 0, bottom: bottomPad, trailing: chatOnLeft ? 0 : 12)
      }
      // The picture goes in the part of the video the camera's corner can't reach, and the bars
      // into the room left beside it where they fit (none of the picture covered by either).
      let camera =
        cameraTop
        ? CGRect(x: left, y: top, width: Self.cornerCamera.width, height: Self.cornerCamera.height)
        : CGRect(
          x: right - Self.cornerCamera.width, y: top + height - Self.cornerCamera.height, width: Self.cornerCamera.width,
          height: Self.cornerCamera.height)
      let placed = Self.place(in: video, camera: camera, keyboardTop: keyboardTop, covered: covered, safeBottom: safe.height)
      controls = placed.controls
      pictureInsets = placed.picture
      topBarExtra = placed.topBar
      bottomRowExtra = placed.bottomRow
      return
    }
    // Camera on the right: chat goes left. Unknown: chat right, clear of a camera on either side.
    chatOnLeft = cameraOnLeft == false
    let cameraOnChatSide = cameraOnLeft == nil
    if chatOpen && chatOverVideo {
      // Chat over the video: the video gets the whole screen (as wide as it goes), chat lies on
      // top of its side, and the controls keep to the uncovered part.
      chatOverlay = true
      video = CGRect(x: left, y: top, width: screenWidth, height: height)
      if chatOnLeft {
        panel = CGRect(x: left, y: top, width: chat, height: height)
        panelPadding = EdgeInsets(top: insets.top + 6, leading: 12, bottom: bottomPad, trailing: 0)
        controls = EdgeInsets(top: insets.top + 8, leading: chat, bottom: insets.bottom + 4, trailing: clearance)
      } else {
        panel = CGRect(x: right - chat, y: top, width: chat, height: height)
        panelPadding = EdgeInsets(
          top: insets.top + 6, leading: 0, bottom: bottomPad, trailing: cameraOnChatSide ? clearance : 12)
        controls = EdgeInsets(top: insets.top + 8, leading: clearance, bottom: insets.bottom + 4, trailing: chat)
      }
      panelVisible = true
    } else if chatOpen {
      // The video runs under the camera's side too (only its controls keep clear): every point of
      // width makes a 16:9 picture taller here.
      if chatOnLeft {
        panel = CGRect(x: left, y: top, width: chat, height: height)
        panelPadding = EdgeInsets(top: insets.top + 6, leading: 12, bottom: bottomPad, trailing: 0)
        video = CGRect(x: panel.maxX, y: top, width: right - panel.maxX, height: height)
        controls = EdgeInsets(top: insets.top + 8, leading: 0, bottom: insets.bottom + 4, trailing: clearance)
      } else {
        panel = CGRect(x: right - chat, y: top, width: chat, height: height)
        panelPadding = EdgeInsets(
          top: insets.top + 6, leading: 0, bottom: bottomPad, trailing: cameraOnChatSide ? clearance : 12)
        video = CGRect(x: left, y: top, width: panel.minX - left, height: height)
        controls = EdgeInsets(top: insets.top + 8, leading: clearance, bottom: insets.bottom + 4, trailing: 0)
      }
      panelVisible = true
    } else {
      // Full screen: a 16:9 picture at full height leaves room for the camera on its own.
      video = CGRect(x: left, y: top, width: screenWidth, height: height)
      controls = EdgeInsets(top: insets.top + 8, leading: clearance, bottom: insets.bottom + 4, trailing: clearance)
      panel = chatOnLeft
        ? CGRect(x: left - chat - 1, y: top, width: chat, height: height)
        : CGRect(x: right + 1, y: top, width: chat, height: height)
      panelPadding = EdgeInsets(
        top: insets.top + 6, leading: chatOnLeft ? 12 : 0, bottom: bottomPad, trailing: chatOnLeft ? 0 : 12)
      panelVisible = false
    }
    if let keyboardTop, panelVisible {
      // Typing in chat: the keyboard would cover most of the picture, so the picture shrinks into
      // the room above it (clear of the chat lying over the video, and of the Dynamic Island).
      let island = cameraOnLeft.map { onLeft in
        CGRect(
          x: onLeft ? left : right - Self.cameraClearance, y: top + ((height - Self.islandLength) / 2).rounded(),
          width: Self.cameraClearance, height: Self.islandLength)
      }
      let covered: (leading: CGFloat, trailing: CGFloat) = chatOverlay ? (chatOnLeft ? (chat, 0) : (0, chat)) : (0, 0)
      let placed = Self.place(in: video, camera: island, keyboardTop: keyboardTop, covered: covered, safeBottom: safe.height)
      controls = placed.controls
      pictureInsets = placed.picture
      topBarExtra = placed.topBar
      bottomRowExtra = placed.bottomRow
    }
  }

  // MARK: Picture and bars around a camera

  /// Where the picture and the controls' two bars go in an area (all as insets from its edges).
  struct Placement: Equatable {
    var picture = EdgeInsets()
    var controls = EdgeInsets()
    /// Beyond `controls`: the top bar's, or the bottom row's, own room (kept from the camera).
    var topBar = EdgeInsets()
    var bottomRow = EdgeInsets()
  }

  /// The controls' bars: height, the gap to the screen's edge, the gap to the picture, and the
  /// room from the picture's sides.
  private static let bar: CGFloat = 40
  private static let barEdge: CGFloat = 8
  private static let barGap: CGFloat = 2
  private static let barSide: CGFloat = 12
  /// The narrowest a bar may be beside the camera; any narrower and it goes over the picture.
  private static let minTopBar: CGFloat = 360
  private static let minBottomRow: CGFloat = 400
  /// The Dynamic Island's length in landscape, plus air.
  static let islandLength: CGFloat = 140

  /// Fits a 16:9 picture into `area` (safe-area coordinates) as big as it goes without the camera
  /// covering any of it, against the side away from the camera; then puts the top bar and the
  /// bottom row in the room left above and below it when they fit there clear of the camera (so
  /// they cover none of the picture), or over the picture's edges when they don't.
  /// - Parameters:
  ///   - camera: the camera's corner (iPhone Duo's outer screen) or the Dynamic Island, if known.
  ///   - keyboardTop: typing: where the keyboard starts; the picture and bars stay above it.
  ///   - covered: how far chat lies over the area's sides (the bars keep clear; while typing, the
  ///     picture too).
  ///   - safeBottom: the safe area's bottom (the bottom row keeps above the home indicator).
  static func place(
    in area: CGRect, camera: CGRect?, keyboardTop: CGFloat?, covered: (leading: CGFloat, trailing: CGFloat),
    safeBottom: CGFloat
  ) -> Placement {
    let bottom = keyboardTop.map { min(area.maxY, $0 - 6) } ?? area.maxY
    let typing = bottom < area.maxY
    let open = CGRect(
      x: area.minX + covered.leading, y: area.minY, width: max(0, area.width - covered.leading - covered.trailing),
      height: max(0, bottom - area.minY))
    // Chat lying over the video covers the picture's side by choice, but not while typing (the
    // picture is small then: it moves into the open part).
    let room = typing ? open : CGRect(x: area.minX, y: area.minY, width: area.width, height: open.height)
    let cam = camera.flatMap { $0.intersects(room) ? $0 : nil }
    let cameraTop = cam.map { $0.midY < room.midY } ?? false
    let cameraLeft = cam.map { $0.midX < room.midX } ?? false
    var width = min(room.width, room.height * 16 / 9)
    if let cam {
      // As big as it goes, in the corner away from the camera: if the camera still reaches it,
      // smaller, beside the camera or beyond it (whichever leaves the bigger picture).
      let far = CGRect(
        x: cameraLeft ? room.maxX - width : room.minX, y: cameraTop ? room.maxY - width * 9 / 16 : room.minY,
        width: width, height: width * 9 / 16)
      if far.intersects(cam) {
        let beyond = cameraTop ? room.maxY - cam.maxY : cam.minY - room.minY
        let beside = cameraLeft ? room.maxX - cam.maxX : cam.minX - room.minX
        width = max(min(room.width, beyond * 16 / 9), min(beside, room.height * 16 / 9))
      }
    }
    width = max(0, width.rounded(.down))
    let height = (width * 9 / 16).rounded(.down)
    let topLimit = max(room.minY, 0)
    let rowLimit = typing ? bottom : min(bottom, safeBottom)
    // Room a bar needs above or below the picture.
    let above = (topLimit - room.minY) + barEdge + bar + barGap
    let below = barGap + bar + barEdge + (room.maxY - rowLimit)
    let free = room.height - height
    var y: CGFloat
    if free >= above + below {
      // Both bars beside the picture: the picture as far from the camera as that allows.
      y = cam == nil ? room.minY + above + (free - above - below) / 2 : cameraTop ? room.maxY - below - height : room.minY + above
    } else {
      y = cam == nil ? room.minY + free / 2 : cameraTop ? room.maxY - height : room.minY
    }
    y = y.rounded()
    var x = (room.minX + (room.width - width) / 2).rounded()
    if let cam, CGRect(x: x, y: y, width: width, height: height).intersects(cam) {
      x = cameraLeft ? room.maxX - width : room.minX
    }
    let picture = CGRect(x: x, y: y, width: width, height: height)
    // The bars span the picture (clear of chat over the video).
    let low = max(picture.minX, open.minX) + barSide
    let high = max(low, min(picture.maxX, open.maxX) - barSide)
    /// A bar beside the picture, kept clear of the camera; nil when that leaves it too narrow.
    func beside(_ y: CGFloat, minWidth: CGFloat) -> CGRect? {
      let span = CGRect(x: low, y: y, width: high - low, height: bar)
      guard let cam, span.intersects(cam) else { return span }
      let start = cameraLeft ? max(span.minX, cam.maxX + 6) : span.minX
      let end = cameraLeft ? span.maxX : min(span.maxX, cam.minX - 6)
      return end - start >= minWidth ? CGRect(x: start, y: y, width: end - start, height: bar) : nil
    }
    var topBar = CGRect(x: low, y: max(picture.minY, topLimit) + barEdge, width: high - low, height: bar)
    if picture.minY - (topLimit + barEdge) >= bar + barGap, let outside = beside(picture.minY - barGap - bar, minWidth: minTopBar) {
      topBar = outside
    }
    var row = CGRect(x: low, y: min(picture.maxY, rowLimit) - barEdge - bar, width: high - low, height: bar)
    if rowLimit - barEdge - picture.maxY >= bar + barGap, let outside = beside(picture.maxY + barGap, minWidth: minBottomRow) {
      row = outside
    }
    return Placement(
      picture: EdgeInsets(
        top: picture.minY - area.minY, leading: picture.minX - area.minX, bottom: area.maxY - picture.maxY,
        trailing: area.maxX - picture.maxX),
      controls: EdgeInsets(top: topBar.minY - area.minY, leading: low - area.minX, bottom: area.maxY - row.maxY, trailing: area.maxX - high),
      topBar: EdgeInsets(top: 0, leading: topBar.minX - low, bottom: 0, trailing: high - topBar.maxX),
      bottomRow: EdgeInsets(top: 0, leading: row.minX - low, bottom: 0, trailing: high - row.maxX))
  }

  /// The offline banner's strip (see `folded`).
  static let foldedStrip: CGFloat = 54

  /// The channel is offline: chat only. The video's place folds into a strip (the offline banner)
  /// and what's under it moves up; once the stream starts it opens back up, animated, so the video
  /// slides into view beside chat. Phone landscape: chat across the whole screen under the strip.
  func folded(safe: CGSize, insets: EdgeInsets) -> PlayerLayout {
    var out = self
    let strip = Self.foldedStrip
    out.chatOverlay = false
    out.panelVisible = true
    out.pictureInsets = EdgeInsets()
    out.topBarExtra = EdgeInsets()
    out.bottomRowExtra = EdgeInsets()
    if landscape {
      // Sideways: chat across the whole window under the strip (a large window's info bar between
      // them), nothing beside it, until the stream starts.
      let left = -insets.leading
      let width = safe.width + insets.leading + insets.trailing
      let top = -insets.top
      out.video = CGRect(x: left, y: top, width: width, height: insets.top + strip)
      var chatTop = out.video.maxY
      out.details = nil
      if large, info != nil {
        out.info = CGRect(x: 0, y: chatTop, width: safe.width, height: Self.infoHeight)
        chatTop += Self.infoHeight
      } else {
        out.info = nil
      }
      out.foldAligned = false
      out.panel = CGRect(x: left, y: chatTop, width: width, height: safe.height + insets.bottom - chatTop)
      out.panelPadding = EdgeInsets(
        top: 2, leading: insets.leading, bottom: panelPadding.bottom, trailing: insets.trailing)
      out.controls = EdgeInsets(top: insets.top, leading: insets.leading, bottom: 0, trailing: insets.trailing)
      return out
    }
    // Portrait, or a large window: the strip at the top of the video's place.
    // (Under a hidden status bar's band, the strip grows by it.)
    let band = strip + max(0, -video.minY)
    // (Nothing to control: the controls' place goes too.)
    let lost = video.height - band + (deck?.height ?? 0)
    out.deck = nil
    out.video = CGRect(x: video.minX, y: video.minY, width: video.width, height: band)
    out.info = info?.offsetBy(dx: 0, dy: -lost)
    out.details = details.map { CGRect(x: $0.minX, y: $0.minY - lost, width: $0.width, height: $0.height + lost) }
    if !landscape {
      // Chat is under the video here (beside it in a large window held sideways).
      out.panel = CGRect(x: panel.minX, y: panel.minY - lost, width: panel.width, height: panel.height + lost)
    }
    out.controls = EdgeInsets(top: max(0, -video.minY), leading: controls.leading, bottom: 0, trailing: controls.trailing)
    return out
  }

  func foldedIf(_ fold: Bool, safe: CGSize, insets: EdgeInsets) -> PlayerLayout {
    fold ? folded(safe: safe, insets: insets) : self
  }

  /// iPhone Duo partly folded (the fold, `crease`, in safe-area coordinates): nothing sits across
  /// it. Folded like a book, the video (with its info bar and details) takes one side and chat the
  /// other; folded like a laptop, the video takes the top half and the controls, the info bar and
  /// chat the bottom. Typing (or picking emotes), each stays on its side: chat has its half to
  /// itself, the picture where it was. (It went back to the flat layout, everything jumping across
  /// the fold as the keyboard came up.) Full screen and the mini player keep their layouts.
  func aroundFold(_ crease: CGRect?, safe: CGSize, insets: EdgeInsets, keyboard: CGFloat, picker: CGFloat = 0) -> PlayerLayout {
    guard let crease, large, !fullScreen, panelVisible, crease.width > 0, crease.height > 0 else { return self }
    let typing = keyboard > 0 ? keyboard + 14 : 0
    var out = self
    let windowLeft = -insets.leading
    let windowRight = safe.width + insets.trailing
    let windowTop = -insets.top
    let windowBottom = safe.height + insets.bottom
    out.foldAligned = true
    out.chatOverlay = false
    if crease.height > crease.width {
      // Like a book: a side each. Chat goes on the side away from a status strip, as in landscape.
      guard crease.minX > windowLeft + 200, crease.maxX < windowRight - 200 else { return self }
      let chatOnLeft = insets.trailing > insets.leading + 1
      let columnLeft = chatOnLeft ? crease.maxX : windowLeft
      let columnRight = chatOnLeft ? windowRight : crease.minX
      let column = columnRight - columnLeft
      let height = windowBottom - windowTop
      // (The keyboard runs under both sides: the picture ends above it.)
      let room = typing > 0 ? height - keyboard - 8 : height - Self.infoHeight
      let videoHeight = min((column * 9 / 16).rounded(), max(0, room))
      let videoWidth = min(column, (videoHeight * 16 / 9).rounded(.up))
      out.video = CGRect(x: columnLeft + ((column - videoWidth) / 2).rounded(), y: windowTop, width: videoWidth, height: videoHeight)
      let textLeft = max(columnLeft, 0)
      let textWidth = min(columnRight, safe.width) - textLeft
      let info = CGRect(x: textLeft, y: out.video.maxY, width: textWidth, height: Self.infoHeight)
      let textBottom = typing > 0 ? windowBottom - keyboard : windowBottom
      out.info = info.maxY <= textBottom ? info : nil
      out.details = textBottom - info.maxY >= 80 ? CGRect(x: textLeft, y: info.maxY, width: textWidth, height: textBottom - info.maxY) : nil
      out.panel = chatOnLeft
        ? CGRect(x: windowLeft, y: windowTop, width: crease.minX - windowLeft, height: height)
        : CGRect(x: crease.maxX, y: windowTop, width: windowRight - crease.maxX, height: height)
      out.panelPadding = EdgeInsets(
        top: insets.top + 6, leading: chatOnLeft ? insets.leading : 0, bottom: typing > 0 ? typing : max(0, insets.bottom - 20),
        trailing: chatOnLeft ? 0 : insets.trailing)
      out.chatOnLeft = chatOnLeft
      out.landscape = true
      out.controls = EdgeInsets(
        top: max(0, -out.video.minY) + 2, leading: max(0, -out.video.minX), bottom: 2,
        trailing: max(0, out.video.maxX - safe.width))
    } else {
      // Like a laptop: the video above the fold, everything else below it.
      guard crease.minY > windowTop + 160, crease.maxY < windowBottom - 200 else { return self }
      let writing = max(typing, picker)
      // (No room for the message box and a few lines over the keyboard: the flat layout's.)
      if writing > 0, windowBottom - crease.maxY - writing < 110 { return self }
      let top = crease.minY - windowTop
      let span = windowRight - windowLeft
      let width = min(span, (top * 16 / 9).rounded())
      let height = min(top, (width * 9 / 16).rounded())
      out.video = CGRect(
        x: windowLeft + ((span - width) / 2).rounded(), y: windowTop + ((top - height) / 2).rounded(), width: width, height: height)
      var chatTop = crease.maxY
      if writing == 0 {
        let deck = CGRect(x: 0, y: chatTop, width: safe.width, height: Self.deckHeight)
        out.deck = deck
        out.info = CGRect(x: 0, y: deck.maxY, width: safe.width, height: Self.infoHeight)
        chatTop = deck.maxY + Self.infoHeight
      } else {
        // (Its controls go back on the picture meanwhile.)
        out.info = nil
      }
      out.details = nil
      out.panel = CGRect(x: 0, y: chatTop, width: safe.width, height: max(0, windowBottom - chatTop))
      out.panelPadding = EdgeInsets(top: 0, leading: 0, bottom: typing > 0 ? typing : max(0, insets.bottom - 20), trailing: 0)
      out.landscape = false
      out.controls = EdgeInsets(
        top: max(0, -out.video.minY) + 2, leading: max(0, -out.video.minX), bottom: 2,
        trailing: max(0, out.video.maxX - safe.width))
    }
    return out
  }

  /// The same layout moved by (dx, dy) (into another safe area's coordinates).
  func shifted(dx: CGFloat, dy: CGFloat) -> PlayerLayout {
    guard dx != 0 || dy != 0 else { return self }
    var moved = self
    moved.video = video.offsetBy(dx: dx, dy: dy)
    moved.info = info?.offsetBy(dx: dx, dy: dy)
    moved.panel = panel.offsetBy(dx: dx, dy: dy)
    moved.details = details?.offsetBy(dx: dx, dy: dy)
    moved.deck = deck?.offsetBy(dx: dx, dy: dy)
    return moved
  }

  /// Room to leave under scrolling content for the mini player.
  static var miniInset: CGFloat {
    let width = min(AppWindow.bounds.width, 520) * 0.5
    return (width * 9 / 16).rounded() + 2 * Space.edge
  }
}

/// The mini player's corner (the multi-view dock's too): bottom trailing, above a bottom tab bar,
/// beside a side rail.
enum MiniCorner {
  private static var widest: [String: UIEdgeInsets] = [:]

  /// Keeps the widest safe area seen for this window shape and turn: the one with the status bar
  /// showing. The open player hides the bar (on iPhone Duo's inner screen, a strip down the side),
  /// so while the player shrank the safe area was still the wider one: the mini player aimed into
  /// the strip, over the tab rail, and jumped back once the bar returned.
  static func note(_ insets: UIEdgeInsets, size: CGSize) {
    let key = key(size)
    let seen = widest[key] ?? insets
    widest[key] = UIEdgeInsets(
      top: max(seen.top, insets.top), left: max(seen.left, insets.left),
      bottom: max(seen.bottom, insets.bottom), right: max(seen.right, insets.right))
  }

  /// The mini player's frame in window coordinates.
  static func frame(window: CGSize, insets: UIEdgeInsets, tabBar: CGFloat, rail: CGRect) -> CGRect {
    note(insets, size: window)
    let steady = widest[key(window)] ?? insets
    let width = (min(window.width - steady.left - steady.right, 520) * 0.5).rounded()
    let height = (width * 9 / 16).rounded()
    // No bottom bar: just clear of the home indicator.
    let covered = tabBar > 0 ? max(tabBar, 49 + steady.bottom) : steady.bottom
    let maxY = window.height - covered - Space.edge
    // In line with the page behind it: iOS's own margins (see PageMargins), which are nothing beside iPhone
    // Duo's strip.
    let margin: CGFloat = steady.right > 0 ? 0 : window.width >= 414 ? 20 : 16
    var maxX = window.width - steady.right - margin
    if !rail.isNull, rail.midX > window.width / 2, rail.maxY > maxY - height, rail.minY < maxY {
      maxX = min(maxX, rail.minX - Space.small)
    }
    return CGRect(x: maxX - width, y: maxY - height, width: width, height: height)
  }

  private static func key(_ size: CGSize) -> String {
    let turn = AppWindow.current?.windowScene?.effectiveGeometry.interfaceOrientation.rawValue ?? 0
    return "\(Int(size.width))x\(Int(size.height))/\(turn)"
  }
}

private func lerp(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
  CGRect(
    x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
    width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t)
}

// MARK: - Screen

/// Owns a player screen's player and chat without passing their changes on (see `PlayerScreen`).
final class PlayerSession: ObservableObject {
  let model: PlayerModel
  let chat: ChatController
  /// Raids by the channel being watched (live only).
  let raids: RaidWatcher

  init(target: PlaybackTarget) {
    model = PlayerModel(target: target)
    raids = RaidWatcher()
    switch target {
    case .live(let channel):
      chat = ChatController(channel: channel)
    case .video(let video):
      let owner = video.owner ?? Channel(id: "", login: "", displayName: "", profileImageURL: nil)
      chat = ChatController(channel: owner, replayVideoID: video.id)
    }
  }
}

/// Keeps chat in step with the video: VOD chat replay, and chat from the VOD while rewinding.
private struct ChatFollower: View {
  @ObservedObject var model: PlayerModel
  let chat: ChatController

  var body: some View {
    Color.clear
      .frame(width: 0, height: 0)
      .allowsHitTesting(false)
      .onChange(of: model.position) { position in
        if chat.isReplay { chat.replay(at: position) }
      }
      // Rewinding a live stream: chat follows the VOD; back to live chat on return.
      .onChange(of: model.isRewinding) { rewinding in
        if rewinding, let videoID = model.rewind?.videoID {
          chat.startRewindReplay(videoID: videoID, at: model.rewindPosition)
        } else if !rewinding {
          chat.endRewindReplay()
        }
      }
      .onChange(of: model.rewindPosition) { position in
        if model.isRewinding { chat.replay(at: position) }
      }
  }
}

/// The player, shown over the app: full screen, or shrunk into the mini player.
struct PlayerScreen: View {
  let target: PlaybackTarget
  /// This opening of the player (see `AppModel.playerKey`).
  let key: String
  /// The player and chat are owned here but not watched: this screen's layout doesn't depend on
  /// their state, so it isn't rebuilt every time the player ticks (the views that show player
  /// state watch it themselves). Rebuilding all of it twice a second cost animations frames.
  @StateObject private var session: PlayerSession
  private var model: PlayerModel { session.model }
  private var chat: ChatController { session.chat }
  private var raids: RaidWatcher { session.raids }
  @ObservedObject private var keyboard = KeyboardObserver.shared
  @ObservedObject private var pickerSpace = ChatPickerSpace.shared
  @StateObject private var orientation = InterfaceOrientationObserver()
  @EnvironmentObject private var app: AppModel
  @AppStorage("landscapeChat") private var landscapeChat = true
  /// Landscape chat width, as a share of the screen width (drag the chat's edge to change it).
  @AppStorage("landscapeChatShare") private var chatShare = 0.32
  /// Chat's share of a large window's width (kept apart from the phone's: a slimmer column there,
  /// for the stream's sake).
  @AppStorage("largeChatShare") private var largeChatShare = 0.24
  /// Large window, landscape: theater mode (just the stream and chat).
  @AppStorage("largeTheater") private var theater = false
  /// Phone landscape: chat over the video instead of beside it.
  @AppStorage("chatOverVideo") private var chatOverVideo = false
  @State private var resizingFrom: CGFloat? = nil
  @State private var resizedWidth: CGFloat? = nil
  /// 0 = full screen … 1 = mini player, while a finger is moving it.
  @State private var dragProgress: CGFloat? = nil
  /// A pull starting this close to the top of the screen is the system's (Notification Center).
  static let systemEdge: CGFloat = 40
  /// The backdrop's pull is in progress (SwiftUI resets this when the touch ends or is taken away,
  /// which `onEnded` doesn't hear about).
  @GestureState private var backdropDragging = false
  /// The mini player following a finger (to throw it away).
  @State private var miniOffset: CGSize = .zero
  @State private var closing = false
  /// Full screen in a large window (iPhone Duo's inner display): the video takes the whole window
  /// instead of the phone being turned.
  @State private var largeFullScreen: Bool
  /// The channel is offline: just chat, the video folded into a strip until they're live again.
  @State private var folded: Bool

  static var spring: Animation { Motion.large }
  /// Up from the bottom as it opens. (Moved in here and not by the app around it: the layout goes by where the
  /// player is in the window, and moved as a whole it covered the page in black before it got there.)
  @State private var risen = false
  /// Players on screen: another one taking over fades in over it instead.
  private static var showing = 0
  @Environment(\.scenePhase) private var scenePhase
  @State private var hold = LayoutHold()
  /// Lays the screen out again a second after the app is back (the size ignored just after coming
  /// back may have been the real one, see `LayoutHold`).
  @State private var relayout = 0

  init(target: PlaybackTarget, key: String) {
    self.target = target
    self.key = key
    _session = StateObject(wrappedValue: PlayerSession(target: target))
    var offline = false
    if case .live(let channel) = target { offline = PlayerModel.openedOffline.contains(channel.login.lowercased()) }
    _folded = State(initialValue: offline)
    _largeFullScreen = State(initialValue: AppModel.shared.opensFullScreen)
  }

  /// In landscape, which side the camera is on, from the safe area of this very layout pass: the
  /// camera's side has the deeper inset. (Asked of the rotation notifications, it came a moment
  /// after the new size, re-checked up to 0.8 s later: the layout moved again after turning.)
  /// Nil when both sides are alike (no camera cut-out on that side of this screen).
  static func cameraSide(_ insets: EdgeInsets) -> Bool? {
    guard abs(insets.leading - insets.trailing) > 1 else { return nil }
    return insets.leading > insets.trailing
  }

  /// A phone held upright whose status bar has a band of its own, over the video (a Dynamic Island's or a
  /// notch's; a phone without one gives its thinner band to the video, and iPhone Duo has its strip).
  static func bandOnTop(_ insets: EdgeInsets) -> Bool { insets.top >= 44 && max(insets.leading, insets.trailing) < 1 }
  static func bandOnTop(_ insets: UIEdgeInsets?) -> Bool {
    insets.map { bandOnTop(EdgeInsets(top: $0.top, leading: $0.left, bottom: $0.bottom, trailing: $0.right)) } ?? false
  }

  var body: some View {
    GeometryReader { geometry in
      // Laid out by the window as it was while the app was in front until it's in front again:
      // coming back from Picture in Picture, iOS hands the app passing sizes, and the video
      // jumped to full screen and bounced back beside chat.
      let measured = (size: geometry.size, insets: Self.insets(geometry))
      let held = hold.take(measured, phase: scenePhase, pass: relayout, sceneLandscape: InterfaceOrientationObserver.sceneLandscape)
      let insets = held.insets
      let landscape = held.size.width > held.size.height
      let screenWidth = held.size.width + insets.leading + insets.trailing
      let screenHeight = held.size.height + insets.top + insets.bottom
      let large = OrientationLock.isLarge(CGSize(width: screenWidth, height: screenHeight))
      let chatOpen = folded || (large ? !largeFullScreen : landscape && landscapeChat)
      // A large window held sideways hides the status bar while the player is open, and iPhone
      // Duo's status strip goes with it. Shrinking the player brings them back: laid out by the
      // insets of that moment, chat jumped to the other side of the strip mid-shrink. So the
      // layout keeps to the window as it is with the player open (no strip), shifted to where
      // the safe area is right now.
      // Portrait: no room kept for iPhone Duo's status strip on one side. Typing on the front
      // screen, the window kept an empty strip down its right side (the status bar's, though it's
      // hidden), and chat and the stream squeezed over to the left of it. Both sides as the
      // narrower one (nothing on most phones); the strip's area is empty.
      let steadyInsets: EdgeInsets = {
        guard !landscape, !large else { return insets }
        var even = insets
        let side = min(insets.leading, insets.trailing)
        even.leading = side
        even.trailing = side
        return even
      }()
      let layoutInsets = large && (landscape || Mac.running) ? EdgeInsets(top: 0, leading: 0, bottom: insets.bottom, trailing: 0) : steadyInsets
      let layoutSafe = CGSize(
        width: screenWidth - layoutInsets.leading - layoutInsets.trailing,
        height: screenHeight - layoutInsets.top - layoutInsets.bottom)
      let _ = KeyboardObserver.laidOut(keyboard: keyboard.overlap, height: screenHeight)
      let layout = PlayerLayout(
        safe: layoutSafe, insets: layoutInsets, keyboard: keyboard.overlap, chatOpen: chatOpen,
        chatWidth: resizedWidth ?? screenWidth * (large ? largeChatShare : chatShare),
        cameraOnLeft: landscape && !large
          ? (Self.cameraSide(insets) ?? InterfaceOrientationObserver.cameraOnLeftNow ?? orientation.cameraOnLeft) : nil,
        large: large, theater: theater && !folded, chatOverVideo: chatOverVideo && !folded,
        picker: pickerSpace.height
      )
      .aroundFold(
        crease(geometry, large: large)?.offsetBy(dx: insets.leading - layoutInsets.leading, dy: insets.top - layoutInsets.top),
        safe: layoutSafe, insets: layoutInsets, keyboard: keyboard.overlap, picker: pickerSpace.height)
      .foldedIf(folded, safe: layoutSafe, insets: layoutInsets)
      .shifted(dx: layoutInsets.leading - insets.leading, dy: layoutInsets.top - insets.top)
      // The layout choice offered on the video, if any.
      let layoutToggle: LayoutToggle? =
        landscape && chatOpen
        ? (large
          ? LayoutToggle(title: "Theater mode", systemImage: "theatermasks", onImage: "theatermasks.fill", isOn: theater)
          : LayoutToggle(
            title: "Chat over video", systemImage: "rectangle.righthalf.inset.filled",
            onImage: "rectangle.righthalf.inset.filled", isOn: chatOverVideo, chatOverVideo: true))
        : nil
      // (Phone landscape can't be pulled down; a large window's full screen can. In the mini player it's
      // in the mini player, whatever the window: at a passing phone's size, iPhone Duo coming back
      // unfolded and sideways, the full player opened over the app, black.)
      let progress = app.playerMinimized
        ? (dragProgress ?? 1) : layout.fullScreen && !layout.large ? 0 : (dragProgress ?? 0)
      // In window coordinates, moved into the safe area's.
      let mini = MiniCorner.frame(
        window: CGSize(width: screenWidth, height: screenHeight),
        insets: AppWindow.current?.safeAreaInsets
          ?? UIEdgeInsets(top: insets.top, left: insets.leading, bottom: insets.bottom, right: insets.trailing),
        tabBar: app.tabBarHeight, rail: app.tabRail
      ).offsetBy(dx: miniOffset.width - insets.leading, dy: miniOffset.height - insets.top)
      let video = lerp(layout.video, mini, progress)
      let pullDistance = max(240, mini.minY - layout.video.minY)
      let expandedOpacity = Double(max(0, 1 - progress * 2.2))
      // In the mini player, the full player's own parts are still there, unseen: VoiceOver read them
      // all out (chat, Follow, Jump to live) from under the page you were on.
      let shrunk = progress > 0.5

      ZStack(alignment: .topLeading) {
        // Backdrop: fades away as the player shrinks, revealing the app.
        Color.black
          .frame(width: screenWidth, height: screenHeight)
          .contentShape(Rectangle())
          // The black around the video (theater mode's bars) pulls the player down too.
          .gesture(
            DragGesture(minimumDistance: 14, coordinateSpace: .global)
              .updating($backdropDragging) { _, dragging, _ in dragging = true }
              .onChanged { value in
                let dx = value.translation.width, dy = value.translation.height
                // (From the very top edge it's the system's: Notification Center.)
                guard dragProgress != nil || (dy > 8 && dy > abs(dx) * 1.2 && value.startLocation.y > Self.systemEdge) else { return }
                if dragProgress == nil { dismissKeyboard() }
                dragProgress = min(1, max(0, dy / pullDistance))
              }
              .onEnded { value in
                guard dragProgress != nil else { return }
                let finish = (dragProgress ?? 0) > 0.5 || value.predictedEndTranslation.height / pullDistance > 0.55
                if finish { Haptics.tap() }
                withAnimation(Self.spring) {
                  app.playerMinimized = finish
                  dragProgress = nil
                }
              }
          )
          .offset(x: -insets.leading, y: -insets.top)
          .opacity(Double(1 - progress))
          .allowsHitTesting(progress < 0.01 || dragProgress != nil)

        if let info = layout.info {
          StreamInfoBar(model: model, target: target, showsTitle: layout.details == nil)
            .frame(width: info.width, height: info.height)
            .offset(x: info.minX, y: info.minY + progress * 140)
            .opacity(expandedOpacity)
            .allowsHitTesting(progress == 0)
            .accessibilityHidden(shrunk)
        }

        if let details = layout.details {
          StreamDetailsPanel(model: model, target: target, roomy: details.height >= 180 && !app.playerMinimized)
            .frame(width: details.width, height: details.height)
            .offset(x: details.minX, y: details.minY + progress * 140)
            .opacity(expandedOpacity)
            .allowsHitTesting(progress == 0)
            .accessibilityHidden(shrunk)
        }

        if let deck = layout.deck {
          PlayerControls(
            model: model, landscape: false, chatOpen: chatOpen, visible: progress == 0, insets: EdgeInsets(), deck: true,
            minimize: minimize, enterFullScreen: enterFullScreen, exitFullScreen: exitFullScreen, interacted: { _ in })
            .frame(width: deck.width, height: deck.height)
            .offset(x: deck.minX, y: deck.minY + progress * 140)
            .opacity(expandedOpacity)
            .allowsHitTesting(progress == 0)
            .accessibilityHidden(shrunk)
        }

        sidePanel(layout, keyboardUp: keyboard.overlap > 0, safeBottom: layoutInsets.bottom)
          .frame(width: layout.panel.width, height: layout.panel.height)
          .background(layout.chatOverlay ? Color.black.opacity(0.55) : landscape ? Color.panel : Color.black)
          .overlay(alignment: .top) {
            if !landscape { Divider().overlay(Color.white.opacity(0.08)) }
          }
          // Chat beside the video: swiped toward its edge, it goes and the video takes the window.
          .simultaneousGesture(
            DragGesture(minimumDistance: 24, coordinateSpace: .global).onEnded { value in
              guard large, layout.landscape, layout.panelVisible, keyboard.overlap == 0 else { return }
              // (Not a swipe in the emote picker: along its strip of sections, or its grid, it's
              // the picker's own, and it put chat away.)
              if let picker = EmotePickerArea.frame, picker.insetBy(dx: 0, dy: -8).contains(value.startLocation) { return }
              let dx = value.translation.width, dy = value.translation.height
              guard abs(dx) > abs(dy) * 1.5 else { return }
              let towardEdge = layout.chatOnLeft ? dx < -80 : dx > 80
              if towardEdge {
                Haptics.tap()
                withAnimation(Self.spring) { largeFullScreen = true }
              }
            }
          )
          .offset(x: layout.panel.minX, y: layout.panel.minY + progress * 260)
          .opacity(layout.panelVisible ? expandedOpacity : 0)
          .allowsHitTesting(layout.panelVisible && progress == 0)
          .accessibilityHidden(shrunk || !layout.panelVisible)
          // Over the video when chat lies on top of it.
          .zIndex(layout.chatOverlay ? 1 : 0)

        // The mini player's shadow, cast from a fixed outline that moves with the video. (A shadow
        // worked out from the video's own pixels was redrawn on every frame while it moved, and
        // while lists scrolled underneath it.)
        MiniPlayerShadow()
          .frame(width: video.width, height: video.height)
          .offset(x: video.minX, y: video.minY)
          .opacity(Double(progress))
          .allowsHitTesting(false)

        PlayerVideoArea(
          model: model, landscape: layout.fullScreen, chatOpen: chatOpen, controlInsets: progress == 0 ? layout.controls : EdgeInsets(),
          pictureInsets: progress == 0 ? layout.pictureInsets : EdgeInsets(),
          topBarExtra: Mac.running ? Mac.windowButtons : layout.topBarExtra, bottomRowExtra: layout.bottomRowExtra,
          chromeVisible: progress == 0, minimized: app.playerMinimized, chatOnLeft: layout.chatOnLeft,
          sideChat: layout.large && layout.landscape,
          largeWindow: layout.large,
          viewersShownElsewhere: layout.details != nil,
          showsStreamer: layout.large && layout.landscape && !layout.fullScreen && layout.info == nil,
          controlsElsewhere: layout.deck != nil,
          chat: chat,
          layoutToggle: layoutToggle,
          setLayoutToggle: { on in
            withAnimation(Self.spring) {
              if large { theater = on } else { chatOverVideo = on }
            }
          },
          toggleChat: {
            withAnimation(Self.spring) {
              if large { largeFullScreen.toggle() } else { landscapeChat.toggle() }
            }
          },
          minimize: minimize,
          enterFullScreen: enterFullScreen,
          exitFullScreen: exitFullScreen,
          keyboardUp: keyboard.overlap > 0,
          onPull: { dy in
            if dragProgress == nil { dismissKeyboard() }
            dragProgress = min(1, max(0, dy / pullDistance))
          },
          onPullCancel: { settleCancelledDrag() },
          onPullEnd: { dy, predicted in
            let finish = (dragProgress ?? 0) > 0.5 || predicted / pullDistance > 0.55
            if finish { Haptics.tap() }
            withAnimation(Self.spring) {
              app.playerMinimized = finish
              dragProgress = nil
            }
          }
        )
        .frame(width: video.width, height: video.height)
        .clipShape(RoundedRectangle(cornerRadius: Corner.card * progress, style: .continuous))
        // The mini player's edge: a hairline, so it reads as floating over the list (its shadow
        // barely shows on the black behind it).
        .overlay(
          RoundedRectangle(cornerRadius: Corner.card * progress, style: .continuous)
            .strokeBorder(Color.white.opacity(0.16 * Double(progress)), lineWidth: 1)
            .allowsHitTesting(false)
        )
        .offset(x: video.minX, y: video.minY)
        // Folded away while offline (it still shows as the mini player).
        .opacity(folded ? Double(progress) : 1)
        .allowsHitTesting(!folded || progress > 0)
        .accessibilityHidden(shrunk || folded)

        if folded {
          OfflineBanner(model: model, minimize: minimize, close: close)
            .padding(.leading, layout.controls.leading)
            .padding(.trailing, layout.controls.trailing)
            .padding(.top, layout.controls.top)
            .frame(width: layout.video.width, height: layout.video.height)
            .offset(x: layout.video.minX, y: layout.video.minY + progress * 140)
            .opacity(expandedOpacity)
            .allowsHitTesting(progress == 0)
            .accessibilityHidden(shrunk)
            .transition(.opacity)
        }

        if progress == 0, !folded {
          PlayerKeys(
            canSkip: { model.canSkipBack }, playPause: model.togglePause, skip: model.skip, mute: model.toggleMute,
            // (Asked when pressed. A key goes on doing what it did when it was first set up: chosen here,
            // F went into full screen and never out, and Esc shrank the player instead.)
            fullScreen: { inFullScreen ? exitFullScreen() : enterFullScreen() },
            leave: { inFullScreen ? exitFullScreen() : minimize() }, volume: model.changeVolume)
        }

        // A raid by this channel: counting down, or offered (over the video, or the offline strip).
        RaidBanner(raids: raids)
          .padding(.horizontal, Space.edge)
          .padding(.bottom, folded ? 0 : 52)
          .frame(width: layout.video.width, height: layout.video.height, alignment: folded ? .center : .bottom)
          .offset(x: layout.video.minX, y: layout.video.minY)
          .opacity(expandedOpacity)
          .allowsHitTesting(progress == 0)
          .accessibilityHidden(shrunk)
          .zIndex(3)

        if layout.landscape && layout.panelVisible && progress == 0 && !folded && !layout.foldAligned {
          resizeHandle(layout, screenWidth: screenWidth).zIndex(2)
        }

        // (Always there, unseen while the player's open: put in as it shrank, its buttons were already in the
        // corner while the picture was still on its way.)
        MiniPlayerOverlay(
          model: model,
          expand: expand,
          close: close,
          onDrag: { translation in
            if translation.height < -8, abs(translation.height) > abs(translation.width) {
              miniOffset = .zero
              dragProgress = min(1, max(0, 1 + translation.height / pullDistance))
            } else if dragProgress == nil {
              miniOffset = translation
            }
          },
          onDragCancel: {
            withAnimation(Self.spring) {
              dragProgress = nil
              miniOffset = .zero
            }
          },
          onDragEnd: { translation, predicted in
            if dragProgress != nil {
              let expandIt = (dragProgress ?? 1) < 0.55 || predicted.height / pullDistance < -0.5
              withAnimation(Self.spring) {
                app.playerMinimized = !expandIt
                dragProgress = nil
              }
            } else if abs(predicted.width) > 160 || predicted.height > 120 {
              // Thrown away.
              withAnimation(.easeOut(duration: 0.22)) {
                miniOffset = CGSize(
                  width: abs(predicted.width) > 160 ? (predicted.width > 0 ? 1 : -1) * screenWidth : 0,
                  height: predicted.height > 120 ? 300 : 0)
              }
              close()
            } else {
              withAnimation(Self.spring) { miniOffset = .zero }
            }
          }
        )
        .frame(width: video.width, height: video.height)
        .offset(x: video.minX, y: video.minY)
        .opacity(Double(max(0, min(1, (progress - 0.5) * 2))))
        .allowsHitTesting(progress > 0.5)
        .accessibilityHidden(!shrunk)
      }
      .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
      .movesAsOne()
      .offset(y: risen || app.playerMinimized ? 0 : screenHeight)
      .opacity(closing ? 0 : 1)
      .scaleEffect(closing ? 0.96 : 1, anchor: .bottomTrailing)
      // A large window held sideways hides the status bar too (as an iPhone does in landscape):
      // on iPhone Duo's inner display it runs down one side of the video. It comes back once the
      // player is actually shrinking (not while a finger is still deciding): bringing it back
      // re-lays out the window, which cut the keyboard's slide short when a swipe put it away.
      // Portrait too: on iPhone Duo's front screen the time and signal sat over the picture.
      // (An iPhone with a camera in its screen keeps that room clear over the video either way: a black
      // band. There the time and battery stay in it.)
      .statusBarHidden((layout.fullScreen || layout.large || (!landscape && !Self.bandOnTop(insets))) && !app.playerMinimized)
      .persistentSystemOverlays(layout.fullScreen && !app.playerMinimized ? .hidden : .automatic)
    }
    .ignoresSafeArea(.keyboard)
    .preferredColorScheme(.dark)
    .animation(Self.spring, value: landscapeChat)
    .background(ChatFollower(model: model, chat: chat))
    // A drag the system takes over (Notification Center or Control Center pulled down over the
    // player) never ends: the player was left part-way to the mini player, glitching until it was
    // dragged again. The app goes inactive as the system's sheet comes down: the player springs
    // back to where it was.
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
      guard dragProgress != nil else { return }
      withAnimation(Self.spring) { dragProgress = nil }
    }
    // The system took the backdrop's touch away (Notification Center pulled, even part-way and
    // back, with the app never going inactive): `onEnded` never comes, so the player was left
    // part-way to the mini player. Back to where it was.
    .onChange(of: backdropDragging) { dragging in
      if !dragging { settleCancelledDrag() }
    }
    .onChange(of: scenePhase) { phase in
      guard phase == .active else { return }
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { relayout += 1 }
    }
    .onAppear {
      Self.showing += 1
      // Over another stream, or straight into the mini player: it's there already, and just fades in.
      if Self.showing > 1 || app.playerMinimized { risen = true } else { withAnimation(Motion.large) { risen = true } }
    }
    .task {
      orientation.start()
      app.playerFullScreen = largeFullScreen
      // (Opened straight into the mini player when following a raid from it.)
      OrientationLock.playerVisible(!app.playerMinimized)
      if app.playerMinimized { model.setMaxHeight(480) }
      // A screen that's already been replaced by another stream must not start.
      guard app.playerKey == key else { return }
      let id = key
      let player = model, chatRoom = chat, raidWatcher = raids
      app.registerPlayer(id) {
        player.stopAfterFade()
        chatRoom.stop()
        raidWatcher.stop()
      }
      chat.start()
      if case .live(let channel) = target {
        raids.follow = { next in
          let app = AppModel.shared
          guard app.playerKey == id else { return }
          // In the mini player, the raided stream carries on in the mini player.
          let minimized = app.playerMinimized
          app.playing = .live(next)
          if minimized { app.playerMinimized = true }
        }
        raids.start(channel: channel)
      }
      await model.start()
    }
    // Offline: fold the video away to chat; live again (and Watch tapped): it slides back open.
    .onReceive(model.$phase.combineLatest(model.$expectsOffline).removeDuplicates { $0 == $1 }) { value in
      let (phase, expects) = value
      let fold = model.isLive && (phase == .offline || (phase == .loading && expects))
      guard fold != folded else { return }
      withAnimation(Motion.large) { folded = fold }
    }
    .onChange(of: largeFullScreen) { app.playerFullScreen = $0 }
    .onChange(of: app.playerMinimized) { minimized in
      // The app is portrait; only the full-screen player turns.
      OrientationLock.playerVisible(!minimized)
      // The mini player is small: on Auto, nothing sharper than it shows is fetched or decoded
      // (less data and battery); full size again on the way back.
      model.setMaxHeight(minimized ? 480 : nil)
      if minimized {
        // (Full screen stays as it was: back from the mini player, chat stays away if it was.)
        dismissKeyboard()
      }
    }
    .onDisappear {
      Self.showing -= 1
      app.unregisterPlayer(key)
      model.stop()
      chat.stop()
      raids.stop()
      // (Multi-view taking over keeps the phone free to turn.)
      // (Nor does the next stream's player, open by now: this one's leaving turned it upright.)
      let next = app.playing != nil && !app.playerMinimized
      if !next, app.multiview == nil || app.multiviewMinimized { OrientationLock.playerVisible(false) }
    }
  }

  /// A drag the system took away (no `onEnded`): the player back to where it was, after this run
  /// of the loop (a drag that ended normally has settled itself by then).
  private func settleCancelledDrag() {
    DispatchQueue.main.async {
      guard dragProgress != nil else { return }
      withAnimation(Self.spring) { dragProgress = nil }
    }
  }

  /// The app is laid out in a large window (as `body` goes by it).
  private var inFullScreen: Bool {
    OrientationLock.largeWindow ? largeFullScreen : InterfaceOrientationObserver.sceneLandscape ?? false
  }

  private func enterFullScreen() {
    Mac.setFullScreen(true)
    if OrientationLock.largeWindow {
      dismissKeyboard()
      withAnimation(Self.spring) { largeFullScreen = true }
    } else {
      OrientationLock.force(.landscape)
    }
  }

  private func exitFullScreen() {
    Mac.setFullScreen(false)
    if OrientationLock.largeWindow {
      withAnimation(Self.spring) { largeFullScreen = false }
    } else {
      OrientationLock.force(.portrait)
    }
  }

  private func minimize() {
    dismissKeyboard()
    withAnimation(Self.spring) { app.playerMinimized = true }
  }

  private func expand() {
    withAnimation(Self.spring) {
      miniOffset = .zero
      app.playerMinimized = false
    }
  }

  private func close() {
    // Silent right away, and stopped for sure whatever becomes of the view.
    model.stopAfterFade()
    chat.stop()
    raids.stop()
    OrientationLock.playerVisible(false)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
      // Let other apps' audio carry on (fails harmlessly if something else is still playing).
      // (Off the main thread: it waits for the sound to stop, and froze taps for a second or two.)
      if !app.playsMedia {
        DispatchQueue.global(qos: .userInitiated).async {
          try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
      }
    }
    // (Gone once the fade has finished: SwiftUI says when.)
    animate(Motion.fade, { closing = true }, then: {
      if app.playerKey == key { app.playing = nil }
    }, fallback: 0.22)
  }

  private func dismissKeyboard() {
    Keyboard.dismiss()
  }

  /// iPhone Duo partly folded: where the fold runs through the player's area (in its safe area's
  /// coordinates), while the player is open in a large window.
  private func crease(_ geometry: GeometryProxy, large: Bool) -> CGRect? {
    guard large, !app.playerMinimized else { return nil }
    if #available(iOS 27.1, *) {
      return geometry.reservedRegions(kind: .division).first?.frame
    }
    return nil
  }

  /// Distances from the safe area to the window's edges (the window, not the screen: iPhone Duo
  /// has two screens, and the window can be smaller than either). Each side on its own: they're
  /// often uneven, e.g. iPhone Duo's status bar runs down one side.
  private static func insets(_ geometry: GeometryProxy) -> EdgeInsets {
    let frame = geometry.frame(in: .global)
    var window = AppWindow.bounds.size
    // Mid-rotation the window can still report the old orientation: trust the safe area's shape.
    if (window.width > window.height) != (geometry.size.width > geometry.size.height) {
      window = CGSize(width: window.height, height: window.width)
    }
    return EdgeInsets(
      top: max(0, frame.minY), leading: max(0, frame.minX),
      bottom: max(0, window.height - frame.maxY), trailing: max(0, window.width - frame.maxX))
  }

  private func sidePanel(_ layout: PlayerLayout, keyboardUp: Bool, safeBottom: CGFloat) -> some View {
    ChatPanel(
      chat: chat, bottomInset: layout.panelPadding.bottom, keyboardUp: keyboardUp, safeBottom: safeBottom,
      compact: layout.landscape && !layout.large, active: !app.playerMinimized,
      // (Over the video, what's typed with is on a panel of its own: emotes on a moving picture can't be
      // told apart.)
      surface: layout.chatOverlay || layout.landscape ? .panel : .black, overVideo: layout.chatOverlay,
      sides: EdgeInsets(top: 0, leading: layout.panelPadding.leading, bottom: 0, trailing: layout.panelPadding.trailing))
      .padding(.top, layout.panelPadding.top)
  }

  /// Drag the line between video and chat to make chat wider or narrower.
  private func resizeHandle(_ layout: PlayerLayout, screenWidth: CGFloat) -> some View {
    Capsule()
      .fill(Color.white.opacity(resizingFrom == nil ? 0.22 : 0.6))
      .frame(width: 4, height: 44)
      .frame(width: 24, height: layout.panel.height)
      .contentShape(Rectangle())
      .offset(x: (layout.chatOnLeft ? layout.panel.maxX : layout.panel.minX) - 12, y: layout.panel.minY)
      .gesture(
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
          .onChanged { value in
            if resizingFrom == nil { resizingFrom = layout.panel.width }
            let dx = layout.chatOnLeft ? value.translation.width : -value.translation.width
            let width = (resizingFrom ?? layout.panel.width) + dx
            resizedWidth = layout.large
              ? min(max(width, PlayerLayout.largeMinChat(theater: theater)), screenWidth * 0.45)
              : min(max(width, PlayerLayout.minPhoneChat), screenWidth * 0.5)
          }
          .onEnded { _ in
            if let width = resizedWidth {
              let share = Double(width / max(screenWidth, 1))
              if layout.large { largeChatShare = share } else { chatShare = share }
            }
            resizingFrom = nil
            resizedWidth = nil
          }
      )
      .accessibilityLabel("Resize chat")
  }
}

/// A soft shadow from a rounded outline (cheap to draw, unlike a shadow of the content itself).
struct MiniPlayerShadow: UIViewRepresentable {
  func makeUIView(context: Context) -> ShadowView { ShadowView() }
  func updateUIView(_ view: ShadowView, context: Context) {}

  final class ShadowView: UIView {
    override init(frame: CGRect) {
      super.init(frame: frame)
      isUserInteractionEnabled = false
      backgroundColor = .clear
      layer.shadowColor = UIColor.black.cgColor
      layer.shadowOpacity = 0.5
      layer.shadowRadius = 14
      layer.shadowOffset = CGSize(width: 0, height: 5)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
      super.layoutSubviews()
      layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: Corner.card).cgPath
    }
  }
}

/// On top of the mini player: tap to open, pause, close; drag up to open, throw to close.
struct MiniPlayerOverlay: View {
  @ObservedObject var model: PlayerModel
  var expand: () -> Void
  var close: () -> Void
  var onDrag: (CGSize) -> Void
  /// The system took the touch away mid-drag: back to where it was.
  var onDragCancel: () -> Void = {}
  var onDragEnd: (CGSize, CGSize) -> Void
  @GestureState private var dragging = false
  @State private var moving = false

  var body: some View {
    ZStack(alignment: .top) {
      Color.black.opacity(0.001)
        .contentShape(Rectangle())
        .onTapGesture(perform: expand)
        .accessibilityElement()
        .accessibilityLabel(["Mini player", model.channel?.name].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint("Opens the player")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, expand)
        .gesture(
          // Measured on the screen, not on the mini player (which moves with the finger: measuring
          // on it made it shake).
          DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .updating($dragging) { _, state, _ in state = true }
            .onChanged {
              moving = true
              onDrag($0.translation)
            }
            .onEnded {
              moving = false
              onDragEnd($0.translation, $0.predictedEndTranslation)
            }
        )
        .onChange(of: dragging) { now in
          // (Ended normally, `onEnded` has run by the time this looks.)
          guard !now else { return }
          DispatchQueue.main.async {
            if moving {
              moving = false
              onDragCancel()
            }
          }
        }
      LinearGradient(colors: [.black.opacity(0.45), .clear], startPoint: .top, endPoint: .center)
        .allowsHitTesting(false)
      HStack {
        Button {
          model.togglePause()
        } label: {
          Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
            .font(.system(size: 17, weight: .bold))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle(scale: 0.85))
        .accessibilityLabel(model.isPaused ? "Play" : "Pause")
        Spacer()
        Button(action: close) {
          Image(systemName: "xmark")
            .font(.system(size: 17, weight: .bold))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle(scale: 0.85))
        .accessibilityLabel("Close")
      }
      .foregroundColor(.white)
      .shadow(color: .black.opacity(0.6), radius: 3)
    }
  }
}

/// The channel is offline: the player is folded down to chat, with this strip where the video
/// was. When they go live it says so, and Watch opens the video back up beside chat.
struct OfflineBanner: View {
  @ObservedObject var model: PlayerModel
  var minimize: () -> Void
  var close: () -> Void
  @State private var pulse = false

  var body: some View {
    HStack(spacing: Space.small) {
      button("chevron.down", label: "Minimize", action: minimize)
      if let live = model.liveAgain {
        Circle()
          .fill(Color.red)
          .frame(width: 9, height: 9)
          .scaleEffect(pulse ? 1.2 : 0.8)
          .opacity(pulse ? 1 : 0.55)
          .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
          .onAppear { pulse = true }
        VStack(alignment: .leading, spacing: 1) {
          Text("Live now").font(.subheadline.weight(.bold))
          let detail = live.title.isEmpty ? live.category?.name ?? "" : live.title
          if !detail.isEmpty { Text(detail).font(.caption).foregroundColor(.white.opacity(0.7)) }
        }
        .lineLimit(1)
        Spacer(minLength: 6)
        Button {
          withAnimation(Motion.large) { model.watchLive() }
        } label: {
          Label("Watch", systemImage: "play.fill")
            .font(.subheadline.weight(.bold))
            .padding(.horizontal, Space.edge)
            .frame(minHeight: 32)
            .background(Color.accentTeal, in: Capsule())
            .foregroundColor(.black)
        }
        .buttonStyle(PressableStyle(scale: 0.95))
        .transition(.scale.combined(with: .opacity))
      } else {
        Image(systemName: "moon.zzz.fill").foregroundColor(.white.opacity(0.55))
        VStack(alignment: .leading, spacing: 1) {
          Text("Offline").font(.subheadline.weight(.bold))
          Text("Chat's open. This lights up when they go live.")
            .font(.caption).foregroundColor(.white.opacity(0.65))
            .minimumScaleFactor(0.85)
        }
        .lineLimit(1)
        Spacer(minLength: 6)
      }
      button("xmark", label: "Close", action: close)
    }
    .foregroundColor(.white)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .animation(Motion.small, value: model.liveAgain?.id)
  }

  private func button(_ systemImage: String, label: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: systemImage)
        .font(.system(size: 18, weight: .semibold))
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(PressableStyle(scale: 0.9))
    .accessibilityLabel(label)
  }
}
