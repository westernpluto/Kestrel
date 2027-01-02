// What the Mac version (Mac Catalyst: the iPad's app, built for the Mac) does its own way: its window,
// real full screen, the pointer, the volume, and closing.

import SwiftUI
import UIKit

enum Mac {
  #if targetEnvironment(macCatalyst)
  static let running = true
  #else
  static let running = false
  #endif

  /// "Mac", "iPhone", "iPad". (Asked, a Mac says it's an iPad.)
  @MainActor static var deviceName: String { running ? "Mac" : UIDevice.current.model }

  /// Room for the window's red, yellow and green buttons, over the video's top left corner.
  @MainActor static var windowButtons: EdgeInsets {
    running && !isFullScreen ? EdgeInsets(top: 6, leading: 92, bottom: 0, trailing: 0) : EdgeInsets()
  }

  @MainActor static var isFullScreen: Bool {
    guard running, #available(iOS 16, *) else { return false }
    return AppWindow.current?.windowScene?.isFullScreen ?? false
  }

  /// The whole screen, or back to a window (as the green button does).
  @MainActor static func setFullScreen(_ on: Bool) {
    guard running, on != isFullScreen, let app = appKit("NSApplication", "sharedApplication"),
      let windows = app.value(forKey: "windows") as? [NSObject]
    else { return }
    let toggle = NSSelectorFromString("toggleFullScreen:")
    windows.first { ($0.value(forKey: "isVisible") as? Bool) == true && $0.responds(to: toggle) && ($0.value(forKey: "canBecomeMainWindow") as? Bool) == true }?
      .perform(toggle, with: nil)
  }

  /// The pointer goes until the mouse moves again (full screen, nothing touched for a while).
  static func hidePointer() {
    guard running, let cursor = NSClassFromString("NSCursor") else { return }
    let name = NSSelectorFromString("setHiddenUntilMouseMoves:")
    guard let method = class_getClassMethod(cursor, name) else { return }
    typealias Call = @convention(c) (AnyClass, Selector, Bool) -> Void
    unsafeBitCast(method_getImplementation(method), to: Call.self)(cursor, name, true)
  }

  private static func appKit(_ name: String, _ getter: String) -> NSObject? {
    (NSClassFromString(name) as? NSObject.Type)?.perform(NSSelectorFromString(getter))?.takeUnretainedValue() as? NSObject
  }

  /// The window as it opens: no title over the page (the sections are up there), and never too small for
  /// the video with chat beside it. Closing it quits, unless something's being recorded.
  @MainActor static func start() {
    guard running else { return }
    let center = NotificationCenter.default
    // (In the Activity log: when full screen has really begun and ended, after macOS's own animation.)
    for (name, words) in [("NSWindowDidEnterFullScreenNotification", "full screen"), ("NSWindowDidExitFullScreenNotification", "back in a window")] {
      center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in ActivityLog.shared.add("Mac: \(words)") }
    }
    center.addObserver(forName: UIScene.willConnectNotification, object: nil, queue: .main) { note in
      MainActor.assumeIsolated {
        guard let scene = note.object as? UIWindowScene, AppWindow.isMain(scene) else { return }
        setUp(scene)
      }
    }
    center.addObserver(forName: UIScene.didDisconnectNotification, object: nil, queue: .main) { note in
      MainActor.assumeIsolated {
        // (The window itself: on a Mac every sheet is a scene too, and closing one, signing in say, quit
        // Kestrel.)
        guard let scene = note.object as? UIWindowScene, AppWindow.isMain(scene) else { return }
        AppModel.shared.playing = nil
        AppModel.shared.closeMultiview()
        guard RecordingStore.shared.active.isEmpty else { return }
        exit(0)
      }
    }
  }

  @MainActor private static func setUp(_ scene: UIWindowScene) {
    #if targetEnvironment(macCatalyst)
    scene.titlebar?.titleVisibility = .hidden
    scene.sizeRestrictions?.minimumSize = CGSize(width: 900, height: 640)
    #endif
  }
}

extension View {
  /// Black, as everywhere else (a Mac's own page is dark grey).
  @ViewBuilder func blackPage() -> some View {
    if Mac.running { scrollContentBackground(.hidden).background(Color.black.ignoresSafeArea()) } else { self }
  }

  /// The sections, in the Mac window's title bar, make way while the player has the window: they lay over
  /// the video.
  @ViewBuilder func sectionsHidden(_ hidden: Bool) -> some View {
    if Mac.running { toolbar(hidden ? .hidden : .automatic, for: .tabBar) } else { self }
  }
}
