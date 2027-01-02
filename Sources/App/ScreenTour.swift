// Opens one screen straight away when the app is launched for screenshots (the simulator job,
// .github/workflows/screens.yml): `-KestrelShow browse`, `player`, `player-landscape`, `mini`,
// `channel`, `search`, `settings`, `following`, `emotes`, `emotes-scroll` (scrolled down through
// them, as a finger would), `emotes-scroll-back` (down, then partway back up),
// `emotes-pick-scroll` (the fourth section picked in the strip, then scrolled on). `player-controls`
// and `player-controls-landscape` are paused, so the buttons stay up; `player-ad` is what's said while an ad's
// waited out. Without the launch argument it does nothing. `vod` opens a recent VOD (for its seek bar).
// `categories` and `category` (the biggest one), `search-results`, `recordings`, `multiview` (the four
// most watched streams) and `multiview-dock` (the same, tucked away).

import SwiftUI

#if DEBUG
  /// (For trying signing in without an account: a made-up Twitch that approves the code so many seconds
  /// after it was asked for: `-KestrelSampleSignIn 8`.)
  final class SampleSignIn: HTTPClient, @unchecked Sendable {
    static let shared = UserDefaults.standard.double(forKey: "KestrelSampleSignIn") > 0 ? SampleSignIn() : nil
    private let after = UserDefaults.standard.double(forKey: "KestrelSampleSignIn")
    private let began = Date()

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
      try await Task.sleep(nanoseconds: 150_000_000)
      let path = request.url?.path ?? ""
      var status = 200
      let answer: String
      if path.hasSuffix("device") {
        answer = #"{"device_code":"sample","expires_in":1800,"interval":5,"user_code":"SAMPLECD","verification_uri":"https://example.com/"}"#
      } else if path.hasSuffix("validate") {
        answer = #"{"client_id":"\#(TwitchDeviceLogin.clientID)","login":"sample_viewer","user_id":"1","expires_in":14000}"#
      } else if Date().timeIntervalSince(began) < after {
        status = 400
        answer = #"{"status":400,"message":"authorization_pending"}"#
      } else {
        answer = #"{"access_token":"sample","refresh_token":"sample","expires_in":14000}"#
      }
      return (Data(answer.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
  }
#endif

/// A made-up account, to see what only shows signed in (the message box, points, polls, follows)
/// without anyone's own: `-KestrelSampleAccount YES`, with `-KestrelSamplePoll YES` or
/// `-KestrelSamplePrediction YES` for those. Debug builds only. Requests to Twitch stay a guest's
/// (they go by `TwitchAuth`, which never hears of it), and nothing typed is sent.
enum SampleAccount {
  #if DEBUG
  static let on = UserDefaults.standard.bool(forKey: "KestrelSampleAccount")
  #else
  static let on = false
  #endif
  static let session = TwitchAuth.Session(token: "", login: "sample_viewer", userID: "0", deviceID: nil)

  static let points = ChannelPoints(
    channelID: "0", balance: 48_250, claimID: "sample", name: "Channel Points", iconURL: nil, enabled: true,
    rewards: [("Hydrate", 300, "Take a sip"), ("Highlight my message", 1000, ""), ("Pick the next map", 25_000, "Which one?"), ("Play a game with me", 100_000, "")].map {
      ChannelReward(
        id: $0.0, title: $0.0, cost: $0.1, prompt: $0.2, needsText: $0.2.hasSuffix("?"), enabled: true, paused: false, inStock: true,
        imageURL: nil, color: "#9147FF", cooldownEndsAt: nil)
    })

  static var poll: ChannelPoll? {
    guard UserDefaults.standard.bool(forKey: "KestrelSamplePoll") else { return nil }
    return ChannelPoll(
      id: "sample", title: "Which map should we play next?", status: "ACTIVE", endsAt: Date().addingTimeInterval(170),
      choices: [("Customs", 412), ("Lighthouse", 268), ("Streets of Tarkov", 731)].map { .init(id: $0.0, title: $0.0, votes: $0.1) },
      pointsPerExtraVote: nil, myChoices: [], userID: nil)
  }

  static var prediction: ChannelPrediction? {
    guard UserDefaults.standard.bool(forKey: "KestrelSamplePrediction") else { return nil }
    return ChannelPrediction(
      id: "sample", title: "Do we get out alive?", status: "ACTIVE", locksAt: Date().addingTimeInterval(95),
      outcomes: [
        .init(id: "yes", title: "Yes, easily", users: 1204, points: 3_410_000, color: "BLUE"),
        .init(id: "no", title: "Not a chance", users: 873, points: 2_120_500, color: "PINK"),
      ], myOutcome: nil, myPoints: 0)
  }
}

enum ScreenTour {
  static var requested: String? { UserDefaults.standard.string(forKey: "KestrelShow") }
  /// `-KestrelMuted YES`: streams start muted (for a run on a Mac somebody's using).
  static let muted = UserDefaults.standard.bool(forKey: "KestrelMuted")

  @MainActor
  static func run() async {
    #if DEBUG
      _ = URLSessionHTTPClient.launched
      let back = UserDefaults.standard.double(forKey: "KestrelOnlineAfter")
      if back > 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + back + 0.2) { NotificationCenter.default.post(name: NetworkWatch.changed, object: nil) }
      }
    #endif
    // `-KestrelLogEcho YES`: the activity log is printed too (read with `simctl launch --console-pty`).
    if UserDefaults.standard.bool(forKey: "KestrelLogEcho") {
      ActivityLog.shared.echo = true
      setvbuf(stdout, nil, _IOLBF, 0)
    }
    guard let screen = requested else { return }
    // `-KestrelSleepIn 20`: the sleep timer, in seconds (its menu starts at 15 minutes).
    let sleep = UserDefaults.standard.double(forKey: "KestrelSleepIn")
    if sleep > 0 { SleepTimer.shared.set(seconds: sleep) }
    let app = AppModel.shared
    ActivityLog.shared.add("Screen tour: \(screen)")
    switch screen {
    case "following": app.tab = .following
    case "vod":
      // A VOD with chapters (caseoh_ changes category often), its controls up: the seek bar.
      app.tab = .browse
      for login in ["caseoh_", "xqc", "kaicenat"] {
        guard let video = try? await TwitchAPI.shared.videos(login: login, first: 1).items.first else { continue }
        app.playing = .video(video)
        try? await Task.sleep(nanoseconds: 9_000_000_000)
        NotificationCenter.default.post(name: pausePlayer, object: nil)
        break
      }
    case "soak":
      // The simulator soak (.github/workflows/soak.yml): the most watched stream (or the one asked
      // for with -KestrelSoakLogin) played for as long as the job runs, the activity log written
      // out every ten seconds for the job to read.
      app.tab = .browse
      let asked = UserDefaults.standard.string(forKey: "KestrelSoakLogin")
      var channel: Channel?
      if let asked, let page = try? await TwitchAPI.shared.channelPage(login: asked), page.stream != nil { channel = page.channel }
      // (A few asked for: Twitch leaves some out of its answer, and one asked for can come back as none.)
      if channel == nil { channel = try? await TwitchAPI.shared.topStreams(first: 5).items.first?.channel }
      guard let channel else { return note(screen, "no live stream to play") }
      note(screen, "playing \(channel.login)")
      app.playing = .live(channel)
      let formatter = ISO8601DateFormatter()
      var writtenUpTo = Date.distantPast
      while true {
        try? await Task.sleep(nanoseconds: 10_000_000_000)
        guard let file = folder?.appendingPathComponent("soak.log") else { continue }
        // (Added to, not rewritten: the log in memory keeps only its last few hundred lines.)
        let fresh = ActivityLog.shared.all.filter { $0.date > writtenUpTo }
        guard let newest = fresh.last?.date else { continue }
        writtenUpTo = newest
        let text = fresh.map { "\(formatter.string(from: $0.date))  \($0.message)\n" }.joined()
        if let handle = try? FileHandle(forWritingTo: file) {
          handle.seekToEndOfFile()
          handle.write(Data(text.utf8))
          try? handle.close()
        } else {
          try? text.write(to: file, atomically: true, encoding: .utf8)
        }
      }
    case "browse": app.tab = .browse
    case "categories":
      app.tab = .browse
      try? await Task.sleep(nanoseconds: 700_000_000)
      NotificationCenter.default.post(name: showCategories, object: nil)
    case "category":
      app.tab = .browse
      guard let top = try? await TwitchAPI.shared.topCategories(after: nil).items.first else { return }
      app.push(.category(top))
    case "recordings":
      app.tab = .following
      app.push(.recordings)
    case "multiview", "multiview-dock":
      app.tab = .browse
      guard let top = try? await TwitchAPI.shared.topStreams(first: 4).items, !top.isEmpty else { return }
      if screen == "multiview" {
        app.openMultiview(top.prefix(4).map(\.channel))
      } else {
        for stream in top.prefix(4) { app.addToMultiview(stream.channel) }
      }
    case "search": app.tab = .search
    case "search-results":
      app.tab = .search
      try? await Task.sleep(nanoseconds: 700_000_000)
      NotificationCenter.default.post(name: searchFor, object: "chess")
    case "settings": app.tab = .settings
    case "page-ads", "page-notifications", "page-alerts", "page-log", "page-drops", "page-rewards", "page-picker",
      "page-login":
      // One of the pages behind a tap, on its own.
      app.tab = .settings
      try? await Task.sleep(nanoseconds: 600_000_000)
      let page: AnyView
      switch screen {
      case "page-ads": page = AnyView(AdBlockingView())
      case "page-notifications": page = AnyView(NotificationSettingsView())
      case "page-alerts": page = AnyView(InstantAlertsView())
      case "page-log": page = AnyView(ActivityLogView())
      case "page-drops": page = AnyView(DropsView())
      case "page-login": page = AnyView(TwitchLoginView())
      case "page-picker": page = AnyView(MultiviewPicker(model: MultiviewModel()))
      default:
        guard let top = try? await TwitchAPI.shared.topStreams(first: 1).items.first else { return }
        let community = CommunityModel(channel: top.channel)
        community.start()
        page = AnyView(RewardsSheet(community: community))
      }
      let own = ["page-rewards", "page-picker", "page-login"].contains(screen)
      let host = UIHostingController(
        rootView: Group { if own { page } else { NavigationStack { page } } }
          .environmentObject(app).environmentObject(FavoritesStore.shared).environmentObject(AppSettings.shared)
          .preferredColorScheme(.dark).tint(.accentTeal))
      AppWindow.current?.rootViewController?.present(host, animated: false)
    case "cycle":
      // Streams, videos and multi-view opened and closed over and over: nothing should be left behind.
      app.tab = .browse
      guard let streams = try? await TwitchAPI.shared.topStreams(first: 6).items, let top = streams.first else { return }
      let videos = (try? await TwitchAPI.shared.videos(login: top.channel.login, first: 3).items) ?? []
      for round in 0..<12 {
        if round % 4 == 3, let video = videos.first(where: { $0.previewURL?.contains("404") != true }) { app.playing = .video(video) } else { app.playing = .live(streams[round % streams.count].channel) }
        try? await Task.sleep(nanoseconds: 2_600_000_000)
        app.playing = nil
        try? await Task.sleep(nanoseconds: 900_000_000)
      }
      app.openMultiview(streams.prefix(3).map(\.channel))
      try? await Task.sleep(nanoseconds: 4_000_000_000)
      app.closeMultiview()
      try? await Task.sleep(nanoseconds: 3_000_000_000)
      print("CYCLE done")
      fflush(stdout)
    case "motion":
      // Every large movement, one after the other, 2 seconds apart, to film (each noted as it starts).
      app.tab = .browse
      guard let streams = try? await TwitchAPI.shared.topStreams(first: 5).items, let top = streams.first else { return }
      func step(_ name: String, _ seconds: Double = 2, _ act: () -> Void) async {
        print("MOTION \(Date().timeIntervalSince1970) \(name)")
        fflush(stdout)
        act()
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
      }
      try? await Task.sleep(nanoseconds: 2_000_000_000)
      await step("categories") { NotificationCenter.default.post(name: showCategories, object: nil) }
      await step("live") { NotificationCenter.default.post(name: showCategories, object: nil) }
      await step("channel") { app.push(.channel(top.channel)) }
      await step("player", 6) { app.playing = .live(top.channel) }
      await step("emotes-up") { NotificationCenter.default.post(name: openEmotes, object: nil) }
      await step("emotes-down") { EmotePickerArea.close() }
      await step("mini") { withAnimation(PlayerScreen.spring) { app.playerMinimized = true } }
      await step("expand") { withAnimation(PlayerScreen.spring) { app.playerMinimized = false } }
      await step("close") { app.playing = nil }
      await step("multiview", 5) { app.openMultiview(streams.prefix(4).map(\.channel)) }
      await step("dock") { app.multiviewMinimized = true }
      await step("undock") { app.multiviewMinimized = false }
      await step("end") { app.closeMultiview() }
    case "channel", "player", "player-stats", "player-landscape", "player-controls", "player-controls-landscape", "player-ad", "mini", "emotes", "emotes-scroll", "emotes-scroll-back",
      "emotes-pick-scroll":
      // (With the video stats on: what the picture enhancer is doing shows.)
      if screen == "player-stats" { AppSettings.shared.showVideoStats = true }
      app.tab = .browse
      // The most watched stream right now (a sure one to be live).
      guard let top = try? await TwitchAPI.shared.topStreams(first: 5).items.first else { return note(screen, "no live stream to show") }
      if screen == "channel" {
        app.push(.channel(top.channel))
        return
      }
      app.playing = .live(top.channel)
      try? await Task.sleep(nanoseconds: 6_000_000_000)
      switch screen {
      case "player-landscape": OrientationLock.force(.landscape)
      case "player-controls", "player-controls-landscape":
        if screen.hasSuffix("landscape") { OrientationLock.force(.landscape) }
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        NotificationCenter.default.post(name: pausePlayer, object: nil)
      case "player-ad":
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        for index in 0..<3 {
          NotificationCenter.default.post(name: showAd, object: nil)
          try? await Task.sleep(nanoseconds: 60_000_000)
          frame(screen, index)
        }
      case "mini": withAnimation { app.playerMinimized = true }
      case "emotes":
        // (`-KestrelSideways YES`: the same, held sideways.)
        if UserDefaults.standard.bool(forKey: "KestrelSideways") {
          OrientationLock.force(.landscape)
          try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        NotificationCenter.default.post(name: openEmotes, object: nil)
      case "emotes-scroll", "emotes-scroll-back", "emotes-pick-scroll":
        NotificationCenter.default.post(name: openEmotes, object: nil)
        // Until the emotes have come (up to 75 s: slow on the simulator job), then a moment for them to settle.
        for _ in 0..<150 where pickerState.isEmpty { try? await Task.sleep(nanoseconds: 500_000_000) }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        note(screen, "open · \(pickerState)")
        if screen == "emotes-pick-scroll" {
          NotificationCenter.default.post(name: pickEmoteSection, object: nil)
          try? await Task.sleep(nanoseconds: 1_500_000_000)
          note(screen, "picked · \(pickerState)")
        }
        guard let scroll = emoteScrollView() else {
          ActivityLog.shared.add("Screen tour: no emote list to scroll")
          return
        }
        let height = scroll.contentSize.height - scroll.bounds.height
        ActivityLog.shared.add("Screen tour: emote list \(Int(scroll.contentSize.height)) tall")
        // Moved in steps, each animated, the way a swipe moves it.
        let start = scroll.contentOffset.y
        let stops: [CGFloat] =
          switch screen {
          case "emotes-scroll": [0.15, 0.3, 0.45, 0.55].map { height * $0 }
          case "emotes-scroll-back": [0.2, 0.45, 0.7, 0.85, 0.6, 0.42].map { height * $0 }
          default: [120, 260, 420, 600].map { min(height, start + $0) }
          }
        note(screen, "list frame \(scroll.convert(scroll.bounds, to: nil)) content \(scroll.contentSize) at \(scroll.contentOffset.y) · \(pickerState)")
        frame(screen, 0)
        for (index, stop) in stops.enumerated() {
          scroll.setContentOffset(CGPoint(x: 0, y: stop.rounded()), animated: true)
          try? await Task.sleep(nanoseconds: 900_000_000)
          note(screen, "step \(index + 1): to \(Int(stop)), at \(Int(scroll.contentOffset.y)) · \(pickerState)")
          frame(screen, index + 1)
        }
      default: break
      }
    default: break
    }
  }

  /// What the emote picker takes as the section scrolled to (screen tour only).
  static var pickerState = ""

  /// Where the tour's own frames and notes go (the job copies them out of the app's folder).
  private static var folder: URL? {
    guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
    let folder = documents.appendingPathComponent("tour", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  private static func note(_ screen: String, _ line: String) {
    ActivityLog.shared.add("Screen tour: \(line)")
    guard let file = folder?.appendingPathComponent("\(screen).txt") else { return }
    let old = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    try? (old + line + "\n").write(to: file, atomically: true, encoding: .utf8)
  }

  /// A picture of the screen as it is now.
  @MainActor
  private static func frame(_ screen: String, _ index: Int) {
    let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
    guard let window = windows.first(where: \.isKeyWindow) ?? windows.first, let folder else { return }
    let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
      window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
    }
    try? image.pngData()?.write(to: folder.appendingPathComponent("\(screen)-\(index).png"))
  }

  /// The emote picker's list: the lowest scroll view up and down on screen that isn't chat (the
  /// picker sits under it).
  @MainActor
  private static func emoteScrollView() -> UIScrollView? {
    let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
    var found: [UIScrollView] = []
    func walk(_ view: UIView) {
      if let scroll = view as? UIScrollView, !(scroll is UITableView), !(scroll is UITextView),
        scroll.contentSize.height > scroll.bounds.height + 100, scroll.bounds.width > 150
      {
        found.append(scroll)
      }
      view.subviews.forEach(walk)
    }
    windows.forEach(walk)
    for scroll in found { ActivityLog.shared.add("Screen tour: scroll view \(scroll.convert(scroll.bounds, to: nil)) content \(scroll.contentSize)") }
    return found.max { $0.convert($0.bounds, to: nil).minY < $1.convert($1.bounds, to: nil).minY }
  }

  /// Asks chat's message box to open the emote picker (screen tour only).
  static let openEmotes = Notification.Name("KestrelTourOpenEmotes")
  /// Asks the player to pause, so its controls stay up (screen tour only).
  static let pausePlayer = Notification.Name("KestrelTourPausePlayer")
  /// Asks the player to say an ad's being waited out, for a moment (screen tour only).
  static let showAd = Notification.Name("KestrelTourShowAd")
  /// Asks Browse to show its categories (screen tour only).
  static let showCategories = Notification.Name("KestrelTourShowCategories")
  /// Asks Search to look something up (screen tour only).
  static let searchFor = Notification.Name("KestrelTourSearchFor")
  /// Asks the emote picker to pick its fourth section, as a tap in its strip would (screen tour only).
  static let pickEmoteSection = Notification.Name("KestrelTourPickEmoteSection")
}
