import AVKit
import UIKit

/// Opening Kestrel again brings the picture back into it. A window iOS opened because the app was
/// left can stay up (it does on iPad): the stream went on in a corner, over an empty player. One
/// opened with its button stays where it was put.
@MainActor
final class PictureInPictureReturn {
  static let shared = PictureInPictureReturn()

  private final class Watched {
    weak var pip: AVPictureInPictureController?
    var observation: NSKeyValueObservation?
    /// Opened as the app was left, not with the button.
    var openedByLeaving = false
    init(_ pip: AVPictureInPictureController) { self.pip = pip }
  }

  private var watched: [Watched] = []

  private init() {
    NotificationCenter.default.addObserver(
      forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { _ in
      Task { @MainActor in
        // (Where iOS puts the picture back by itself, it's done by now and there's nothing to do.)
        try? await Task.sleep(nanoseconds: 500_000_000)
        PictureInPictureReturn.shared.bringBack()
      }
    }
  }

  func watch(_ pip: AVPictureInPictureController) {
    watched.removeAll { $0.pip == nil }
    let entry = Watched(pip)
    entry.observation = pip.observe(\.isPictureInPictureActive, options: [.new]) { [weak entry] pip, _ in
      let active = pip.isPictureInPictureActive
      Task { @MainActor in entry?.openedByLeaving = active && UIApplication.shared.applicationState != .active }
    }
    watched.append(entry)
  }

  private func bringBack() {
    guard UIApplication.shared.applicationState == .active else { return }
    for entry in watched where entry.openedByLeaving {
      guard let pip = entry.pip, pip.isPictureInPictureActive else { continue }
      entry.openedByLeaving = false
      pip.stopPictureInPicture()
    }
  }
}
