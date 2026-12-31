// What the player offers beyond play, pause and seek: how fast, a sleep timer, sharing, other streams
// without leaving full screen, and a keyboard's keys.

import SwiftUI
import UIKit

// MARK: - Sleep timer

/// Pauses whatever's playing after a while, the sound fading out first.
@MainActor
final class SleepTimer: ObservableObject {
  static let shared = SleepTimer()
  /// (Recordings have a player of their own.)
  static let fired = Notification.Name("KestrelSleepTimerFired")
  static let choices = [15, 30, 45, 60, 90]

  @Published private(set) var endsAt: Date?
  private var task: Task<Void, Never>?

  /// Nil: off.
  func set(minutes: Int?) { set(seconds: minutes.map { Double($0) * 60 }) }

  func set(seconds: Double?) {
    task?.cancel()
    task = nil
    endsAt = seconds.map { Date().addingTimeInterval($0) }
    guard let seconds else { return }
    ActivityLog.shared.add("Sleep timer: \(Int((seconds / 60).rounded())) minutes")
    task = Task { [weak self] in
      // By the clock on the wall: a sleep this long stands still while iOS has the app asleep, and
      // went off in the middle of the next morning's stream.
      while let left = self?.endsAt?.timeIntervalSinceNow, left > 0 {
        try? await Task.sleep(nanoseconds: UInt64(min(left, 15) * 1e9))
        guard !Task.isCancelled else { return }
      }
      let late = -(self?.endsAt?.timeIntervalSinceNow ?? 0)
      self?.endsAt = nil
      self?.task = nil
      guard late < 60 else { return ActivityLog.shared.add("Sleep timer: ran out while the app was asleep") }
      ActivityLog.shared.add("Sleep timer: time's up, pausing")
      NotificationCenter.default.post(name: Self.fired, object: nil)
      await NowPlaying.shared.goToSleep()
    }
  }

  var minutesLeft: Int? { endsAt.map { max(1, Int(($0.timeIntervalSinceNow / 60).rounded(.up))) } }
}

// MARK: - Menus

/// How fast recorded video plays, on the button itself.
struct SpeedMenu: View, Equatable {
  var speed: Float
  var pick: (Float) -> Void
  var opened: () -> Void = {}

  static let speeds: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]
  static func == (a: Self, b: Self) -> Bool { a.speed == b.speed }
  /// "1.5×"
  static func name(_ speed: Float) -> String { "\(speed.formatted(.number.precision(.fractionLength(0...2))))×" }

  var body: some View {
    Menu {
      Picker("Speed", selection: Binding(get: { speed }, set: { pick($0) })) {
        ForEach(Self.speeds, id: \.self) { Text($0 == 1 ? "Normal" : Self.name($0)).tag($0) }
      }
    } label: {
      MenuPill(text: Self.name(speed))
    }
    .accessibilityLabel("Speed")
    .accessibilityValue(speed == 1 ? "Normal" : Self.name(speed))
    .simultaneousGesture(TapGesture().onEnded { opened() })
  }
}

/// A menu's button on the video that says what it's set to.
struct MenuPill: View {
  let text: String

  var body: some View {
    Text(text)
      .font(.footnote.weight(.bold))
      .lineLimit(1)
      .fixedSize()
      .padding(.horizontal, 9).padding(.vertical, 5)
      .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
      .frame(minWidth: 44, minHeight: 44)
      .contentShape(Rectangle())
  }
}

/// How long until it pauses by itself, to put in a menu.
struct SleepTimerMenu: View {
  /// Minutes left (nil: off).
  var left: Int?
  var said: (String) -> Void = { _ in }

  var body: some View {
    Menu {
      if left != nil {
        Button("Turn off", role: .destructive) {
          SleepTimer.shared.set(minutes: nil)
          said("Sleep timer off")
        }
      }
      ForEach(SleepTimer.choices, id: \.self) { minutes in
        Button("\(minutes) minutes") {
          SleepTimer.shared.set(minutes: minutes)
          said("Pauses in \(minutes) minutes")
        }
      }
    } label: {
      Label(left.map { "Sleep timer · \($0) min left" } ?? "Sleep timer", systemImage: left == nil ? "moon" : "moon.fill")
    }
  }
}

/// What's used now and then, in one place. (Built from plain values: see `QualityMenu`.)
struct PlayerMoreMenu: View, Equatable {
  /// Minutes until the sleep timer pauses (nil: off).
  var sleepIn: Int?
  /// Loud moments brought down, quiet ones up (nil: this player can't).
  var evensOut: Bool?
  var showsStats: Bool
  var setEvensOut: (Bool) -> Void
  var setStats: (Bool) -> Void
  /// (The link is worked out when it's asked for: a video's has the time in it, and a menu whose
  /// contents change every second flickers.)
  var share: () -> Void
  var said: (String) -> Void
  var opened: () -> Void

  static func == (a: Self, b: Self) -> Bool {
    a.sleepIn == b.sleepIn && a.evensOut == b.evensOut && a.showsStats == b.showsStats
  }

  var body: some View {
    Menu {
      SleepTimerMenu(left: sleepIn, said: said)
      if let evensOut {
        Toggle(isOn: Binding(get: { evensOut }, set: setEvensOut)) { Label("Even out loud and quiet", systemImage: "waveform") }
      }
      Toggle(isOn: Binding(get: { showsStats }, set: setStats)) { Label("Statistics", systemImage: "chart.bar") }
      Button(action: share) { Label("Share", systemImage: "square.and.arrow.up") }
    } label: {
      Image(systemName: sleepIn == nil ? "ellipsis.circle" : "moon.circle.fill")
        .font(.system(size: 18, weight: .semibold))
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
    .accessibilityLabel("More")
    .accessibilityValue(sleepIn.map { "Sleep timer, \($0) minutes left" } ?? "")
    .simultaneousGesture(TapGesture().onEnded { opened() })
  }
}

// MARK: - Sharing

extension TwitchLink {
  /// iOS's share sheet, from a UIKit menu (SwiftUI's has ShareLink).
  @MainActor
  static func share(_ url: URL?) {
    guard let url, var top = AppWindow.current?.rootViewController else { return }
    while let next = top.presentedViewController { top = next }
    let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
    // (iPad shows it as a popover, which has to come from somewhere.)
    sheet.popoverPresentationController?.sourceView = top.view
    sheet.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
    sheet.popoverPresentationController?.permittedArrowDirections = []
    top.present(sheet, animated: true)
  }
}

// MARK: - Skipping by double tap

/// "10 s" on the side that was tapped, adding up while it goes on.
struct SkipFlash: View {
  /// Seconds, below 0 for back.
  let seconds: Int

  var body: some View {
    HStack(spacing: 6) {
      if seconds < 0 { Image(systemName: "backward.fill") }
      Text("\(abs(seconds)) s").monospacedDigit()
      if seconds > 0 { Image(systemName: "forward.fill") }
    }
    .font(.subheadline.weight(.bold))
    .foregroundColor(.white)
    .padding(.horizontal, 14).padding(.vertical, 9)
    .background(.black.opacity(0.55), in: Capsule())
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: seconds < 0 ? .leading : .trailing)
    .padding(.horizontal, 28)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

// MARK: - Other streams, in full screen

/// Along the bottom of a full-screen stream: who else you follow is live, then more in the same
/// category. A tap switches, still in full screen. (Picked, never swiped to: Twitch's app went to the
/// next channel on a sideways swipe, and people kept leaving streams by accident.)
struct ChannelTray: View {
  let watching: String
  let category: Category?
  var insets: EdgeInsets
  var pick: (Channel) -> Void
  var close: () -> Void
  @ObservedObject private var following = FollowingStore.shared
  @State private var others: [LiveStream] = []
  @State private var loaded = false

  var body: some View {
    let followed = following.live.filter { $0.channel.id != watching }
    let more = others.filter { stream in stream.channel.id != watching && !followed.contains { $0.channel.id == stream.channel.id } }
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(followed.isEmpty ? category.map { "More in \($0.name)" } ?? "Popular right now" : "Live now")
          .font(.subheadline.weight(.bold)).lineLimit(1)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        Button(action: close) {
          Image(systemName: "xmark").font(.system(size: 14, weight: .bold)).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle(scale: 0.85))
        .accessibilityLabel("Close")
      }
      .frame(height: 32)
      ScrollView(.horizontal, showsIndicators: false) {
        LazyHStack(alignment: .top, spacing: 12) {
          ForEach(followed) { card($0, about: $0.category?.name ?? $0.title) }
          if !followed.isEmpty, !more.isEmpty {
            Rectangle().fill(Color.white.opacity(0.2)).frame(width: 1, height: 84)
          }
          // (All in the one category: what each is doing says more.)
          ForEach(more) { card($0, about: $0.title) }
          if followed.isEmpty, more.isEmpty {
            Group {
              if loaded { Text("Nothing else came back from Twitch.").font(.footnote).foregroundColor(.white.opacity(0.7)) } else { ProgressView().tint(.white) }
            }
            .frame(height: 84)
          }
        }
      }
      .frame(height: 130)
    }
    .foregroundColor(.white)
    .padding(.leading, insets.leading + 8)
    .padding(.trailing, insets.trailing + 8)
    .padding(.top, 28)
    .padding(.bottom, insets.bottom + 4)
    .background(
      LinearGradient(colors: [.clear, .black.opacity(0.85), .black.opacity(0.92)], startPoint: .top, endPoint: .bottom)
    )
    // (Down the way it came up.)
    .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { if $0.translation.height > 40 { close() } })
    .dynamicTypeSize(...DynamicTypeSize.xLarge)
    .accessibilityAction(.escape, close)
    .task {
      async let list: Void = following.refreshIfStale()
      let page: Page<LiveStream>?
      if let category {
        page = try? await TwitchAPI.shared.categoryStreams(id: category.id, first: 20, languages: StreamFilter.shared.snapshot.languages)
      } else {
        page = try? await TwitchAPI.shared.topStreams(first: 20)
      }
      others = page?.items ?? []
      loaded = true
      await list
    }
  }

  private func card(_ stream: LiveStream, about: String) -> some View {
    Button {
      pick(stream.channel)
    } label: {
      VStack(alignment: .leading, spacing: 4) {
        RemoteImage(url: TwitchAPI.image(stream.previewImageURL, width: 440, height: 248))
          .frame(width: 150, height: 84)
          .overlay(alignment: .bottomLeading) {
            HStack(spacing: 3) {
              Circle().fill(Color.liveRed).frame(width: 6, height: 6)
              Text(Format.viewers(stream.viewers)).font(.caption2.weight(.semibold)).monospacedDigit()
            }
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 3))
            .padding(4)
          }
          .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        Text(stream.channel.name).font(.footnote.weight(.semibold))
        Text(about).font(.caption2).foregroundColor(.white.opacity(0.7))
      }
      .lineLimit(1)
      .frame(width: 150, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(PressableStyle(scale: 0.95, onPress: { KestrelController.warm(stream.channel.login) }))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(stream.channel.name), \(about), \(Format.viewers(stream.viewers)) watching")
    .accessibilityAddTraits(.isButton)
  }
}

// MARK: - A keyboard's keys

/// Space, arrows, F, M and Esc on a connected keyboard, as in other players (hold ⌘ to see them).
/// Not while typing in chat.
struct PlayerKeys: View {
  /// (Asked when a key's pressed: the player screen isn't redrawn as this changes.)
  var canSkip: () -> Bool
  var playPause: () -> Void
  var skip: (Double) -> Void
  var mute: () -> Void
  var fullScreen: () -> Void
  var leave: () -> Void
  /// Up or down a step (on a Mac, whose own volume is everything's).
  var volume: ((Float) -> Void)?
  @State private var typing = false
  @State private var held = HeldKeys()

  /// When each key last came in. One held down comes in again and again, and one that opens or closes
  /// full screen on a Mac can stay "held" though it's been let go: its release is lost as the window
  /// changes places, and it went in and out of full screen without end.
  private final class HeldKeys {
    private var last: [String: Date] = [:]
    /// Pressed anew: not heard for `gap` seconds.
    func pressed(_ key: String, gap: TimeInterval) -> Bool {
      let before = last[key]
      last[key] = Date()
      return before.map { Date().timeIntervalSince($0) > gap } ?? true
    }
  }

  var body: some View {
    ZStack {
      if !typing {
        key("Play or pause", .space) { if held.pressed("space", gap: 0.3) { playPause() } }
        key("Mute", "m") { if held.pressed("m", gap: 0.3) { mute() } }
        key("Full screen", "f") { if held.pressed("f", gap: Mac.running ? 1.2 : 0.4) { fullScreen() } }
        key("Leave full screen or shrink the player", .escape) { if held.pressed("escape", gap: Mac.running ? 1.2 : 0.4) { leave() } }
        key("Back 10 seconds", .leftArrow) { if canSkip() { skip(-10) } }
        key("Forward 10 seconds", .rightArrow) { if canSkip() { skip(10) } }
        if Mac.running, let volume {
          key("Louder", .upArrow) { volume(0.1) }
          key("Quieter", .downArrow) { volume(-0.1) }
        }
      }
    }
    .frame(width: 0, height: 0)
    .opacity(0)
    .accessibilityHidden(true)
    .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification)) { _ in typing = true }
    .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidEndEditingNotification)) { _ in typing = false }
    .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { _ in typing = true }
    .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidEndEditingNotification)) { _ in typing = false }
  }

  private func key(_ title: String, _ key: KeyEquivalent, _ action: @escaping () -> Void) -> some View {
    Button(title, action: action).keyboardShortcut(key, modifiers: [])
  }
}
