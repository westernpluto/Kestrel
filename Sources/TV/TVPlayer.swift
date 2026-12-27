// Kestrel for Apple TV: the player. The stream comes through the same ad-free session and local
// playlist server as the iPhone app's Apple player; chat sits beside the video. On the Siri
// Remote: play/pause pauses, left or right shows or hides chat, up writes in chat (signed in), a
// click shows what's playing, and Back closes the player.

import AVFoundation
import SwiftUI
import UIKit

@MainActor
final class TVPlayerModel: ObservableObject {
  enum Phase: Equatable {
    case loading
    case playing
    case offline
    case failed(String)
  }

  let player = AVPlayer()
  @Published private(set) var phase: Phase = .loading
  @Published private(set) var paused = false
  /// An ad is in the stream and no ad-free copy was found: covered and muted meanwhile.
  @Published private(set) var coveringAd = false
  /// While an ad's on: when the stream is back at the latest.
  @Published private(set) var adsUntil: Date?
  @Published private(set) var info: ChannelPage?
  /// Kestrel's own low-latency player (see KestrelEngine), when it's the one playing; the Apple
  /// player takes over if it can't play the stream.
  @Published private(set) var engine: KestrelEngine?
  private var lowLatencySession: LowLatencySession?
  private var session: StreamSession?
  private var statusObservation: NSKeyValueObservation?
  private var stopped = false

  /// How far behind live to play. The Apple player keeps a few segments in hand (Twitch's are two
  /// seconds each): asked to stay this close, it does, instead of drifting back to its default
  /// of about three times the segment length plus whatever a stall cost.
  static let behindLive: Double = 4.5

  func start(_ channel: Channel, adBlocking: Bool, lowLatency: Bool = true) async {
    guard session == nil, engine == nil, !stopped else { return }
    Task { [weak self] in
      let page = try? await TwitchAPI.shared.channelPage(login: channel.login)
      self?.info = page
    }
    if lowLatency, await startKestrel(channel, adBlocking: adBlocking) { return }
    await startApple(channel, adBlocking: adBlocking)
  }

  // MARK: Kestrel's own player

  /// - Returns: false when the Apple player should play it instead.
  private func startKestrel(_ channel: Channel, adBlocking: Bool) async -> Bool {
    var config = LowLatencyConfig()
    config.codecs = "h265,h264"
    config.adFreeProxies = adBlocking ? AdFreeProxy.automaticHosts : []
    config.adFreeServersForAdsOnly = true
    config.checkAccountFirst = TwitchAuth.shared.session != nil
    let session = LowLatencySession(
      login: channel.login, config: config, http: URLSessionHTTPClient(timeout: 8), tokens: TwitchAPI.shared
    ) { [weak self] update in
      Task { @MainActor in self?.apply(update) }
    }
    let found: [HLSVariant]
    do {
      found = try await session.start()
    } catch StreamSession.StartError.offline {
      phase = .offline
      return true
    } catch {
      return false
    }
    guard !stopped else { return true }
    let videos = found.indices.filter { !found[$0].isAudioOnly }.sorted {
      (found[$0].height, found[$0].frameRate, found[$0].bandwidth) > (found[$1].height, found[$1].frameRate, found[$1].bandwidth)
    }
    guard let best = videos.first else { return false }
    let engine = KestrelEngine(rendition: best, renditions: videos) { [session] index in
      let result = await session.mediaPlaylist(index)
      return result.status == 200 ? result.body : nil
    }
    engine.news = session.news
    engine.onAdSeen = { [weak session] in Task { await session?.adSeen() } }
    engine.onState = { [weak self] state in
      guard let model = self else { return }
      model.showAd()
      switch state {
      case .playing: model.phase = .playing
      case .failed: model.fallBack(channel, adBlocking: adBlocking, reason: "it failed")
      default: break
      }
    }
    lowLatencySession = session
    self.engine = engine
    engine.start()
    ActivityLog.shared.add("Kestrel player (Apple TV): \(channel.login) at \(found[best].label)")
    // No picture after a while: the Apple player instead. (Not for an ad that's being waited out.)
    Task { [weak self] in
      try? await Task.sleep(nanoseconds: 10_000_000_000)
      while let model = self, model.engine === engine, model.adWaiting { try? await Task.sleep(nanoseconds: 5_000_000_000) }
      guard let model = self, model.engine === engine, model.phase != .playing else { return }
      model.fallBack(channel, adBlocking: adBlocking, reason: "nothing played within 10 s")
    }
    return true
  }

  private func fallBack(_ channel: Channel, adBlocking: Bool, reason: String) {
    guard engine != nil, !stopped else { return }
    ActivityLog.shared.add("Kestrel player (Apple TV): \(reason); playing in the Apple player instead")
    engine?.shutDown()
    engine?.audio.shutDown()
    engine = nil
    lowLatencySession = nil
    phase = .loading
    Task { await startApple(channel, adBlocking: adBlocking) }
  }

  // MARK: The Apple player

  private func startApple(_ channel: Channel, adBlocking: Bool) async {
    guard session == nil, !stopped else { return }
    var config = StreamSessionConfig()
    // Apple TV 4K decodes HEVC in hardware: Enhanced Broadcasting channels' sharper renditions too.
    config.codecs = "h265,h264"
    config.adFreeProxies = adBlocking ? AdFreeProxy.automaticHosts : []
    config.checkAccountFirst = TwitchAuth.shared.session != nil
    config.fallback = .muteAndCover
    let session = StreamSession(
      login: channel.login, config: config, http: URLSessionHTTPClient(timeout: 8), tokens: TwitchAPI.shared
    ) { [weak self] state, _ in
      Task { @MainActor in self?.adStateChanged(state) }
    }
    do {
      _ = try await session.start()
      guard !stopped else { return }
      self.session = session
      let url = try StreamProxy.shared.register(session)
      play(url)
    } catch StreamSession.StartError.offline {
      phase = .offline
    } catch {
      phase = .failed(error.localizedDescription)
    }
  }

  private func play(_ url: URL) {
    let item = AVPlayerItem(url: url)
    item.automaticallyPreservesTimeOffsetFromLive = true
    item.configuredTimeOffsetFromLive = CMTime(seconds: Self.behindLive, preferredTimescale: 1000)
    item.preferredForwardBufferDuration = 2
    statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
      let status = item.status
      let message = item.error?.localizedDescription ?? "Playback failed."
      Task { @MainActor in
        guard let model = self else { return }
        switch status {
        case .readyToPlay: model.phase = .playing
        case .failed: model.phase = .failed(message)
        default: break
        }
      }
    }
    player.automaticallyWaitsToMinimizeStalling = true
    player.replaceCurrentItem(with: item)
    player.play()
  }

  /// Kestrel's player never gets the ad itself: with no copy to play, it waits.
  private var adWaiting = false

  private func apply(_ update: LowLatencyUpdate) {
    engine?.ignoresAds = update.accountAdFree
    engine?.setAds(update.state)
    adsUntil = update.adsUntil.map { $0.addingTimeInterval(4.5) }
    adWaiting = update.state == .searching || update.state == .covering
    showAd()
  }

  private func showAd() {
    guard let engine else { return }
    let covering = adWaiting && engine.state != .playing && !engine.settling
    if covering != coveringAd { coveringAd = covering }
  }

  private func adStateChanged(_ state: AdState) {
    let covering = state == .covering
    guard covering != coveringAd else { return }
    coveringAd = covering
    player.isMuted = covering
    engine?.setMuted(covering)
  }

  func togglePause() {
    guard phase == .playing else { return }
    if let engine {
      // (Resuming starts again at live.)
      engine.setPaused(!paused)
      paused.toggle()
      return
    }
    if paused {
      // Back to live, not to where it was paused.
      if let item = player.currentItem, let end = item.seekableTimeRanges.last?.timeRangeValue.end {
        player.seek(to: end - CMTime(seconds: Self.behindLive, preferredTimescale: 1000))
      }
      player.play()
    } else {
      player.pause()
    }
    paused.toggle()
  }

  func stop() {
    stopped = true
    engine?.shutDown()
    engine?.audio.shutDown()
    engine = nil
    lowLatencySession = nil
    player.pause()
    player.replaceCurrentItem(with: nil)
    statusObservation = nil
    if let session { StreamProxy.shared.remove(session.id) }
    session = nil
  }
}

/// The Kestrel player's picture: its display layer, filling the view.
struct TVKestrelSurface: UIViewRepresentable {
  let engine: KestrelEngine

  final class LayerView: UIView {
    var videoLayer: AVSampleBufferDisplayLayer? {
      didSet {
        oldValue?.removeFromSuperlayer()
        if let videoLayer { layer.addSublayer(videoLayer) }
        setNeedsLayout()
      }
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      videoLayer?.frame = bounds
      CATransaction.commit()
    }
  }

  func makeUIView(context: Context) -> LayerView {
    let view = LayerView()
    view.backgroundColor = .black
    view.videoLayer = engine.displayLayer
    return view
  }

  func updateUIView(_ view: LayerView, context: Context) {
    if view.videoLayer !== engine.displayLayer { view.videoLayer = engine.displayLayer }
  }
}

/// The video, filling its frame (black bars where the shape differs).
struct TVVideoSurface: UIViewRepresentable {
  let player: AVPlayer

  final class PlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
  }

  func makeUIView(context: Context) -> PlayerView {
    let view = PlayerView()
    view.backgroundColor = .black
    view.playerLayer.videoGravity = .resizeAspect
    view.playerLayer.player = player
    return view
  }

  func updateUIView(_ view: PlayerView, context: Context) {
    if view.playerLayer.player !== player { view.playerLayer.player = player }
  }
}

struct TVPlayerView: View {
  let channel: Channel
  @EnvironmentObject private var store: TVStore
  @Environment(\.dismiss) private var dismiss
  @StateObject private var model = TVPlayerModel()
  @StateObject private var chat = TVChat()
  @State private var chatShown = true
  /// Typing a message (up on the remote, signed in).
  @State private var composing = false
  @State private var draft = ""
  @State private var infoShown = false
  @State private var hideInfo: Task<Void, Never>?

  var body: some View {
    HStack(spacing: 0) {
      ZStack {
        if let engine = model.engine {
          TVKestrelSurface(engine: engine)
        } else {
          TVVideoSurface(player: model.player)
        }
        overlay
      }
      if chatShown {
        TVChatPanel(chat: chat, channel: channel, signedIn: TwitchAuth.shared.session != nil)
          .frame(width: 560)
          .transition(.move(edge: .trailing))
      }
    }
    .background(Color.black)
    .ignoresSafeArea()
    .focusable()
    .onPlayPauseCommand { model.togglePause() }
    .onMoveCommand { direction in
      switch direction {
      case .left, .right:
        withAnimation(.easeInOut(duration: 0.3)) { chatShown.toggle() }
      case .up:
        // Up: write in chat (signed in), with chat showing.
        guard chat.canSend else { return }
        if !chatShown { withAnimation(.easeInOut(duration: 0.3)) { chatShown = true } }
        composing = true
      default:
        break
      }
    }
    .alert("Chat in \(channel.name)", isPresented: $composing) {
      TextField("Message", text: $draft)
      Button("Send") {
        chat.send(draft)
        draft = ""
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Emotes by name work too (KEKW, catJAM…).")
    }
    .onTapGesture { showInfo() }
    .onExitCommand { dismiss() }
    .task {
      chatShown = store.chatShown
      chat.start(channel)
      await model.start(channel, adBlocking: store.adBlocking, lowLatency: store.lowLatencyPlayer)
      showInfo()
    }
    .onDisappear {
      model.stop()
      chat.stop()
    }
  }

  @ViewBuilder private var overlay: some View {
    switch model.phase {
    case .loading:
      ProgressView().scaleEffect(1.5)
    case .offline:
      message("\(channel.name) is offline", systemImage: "moon.zzz.fill")
    case .failed(let text):
      message(text, systemImage: "exclamationmark.triangle.fill")
    case .playing:
      ZStack {
        if model.coveringAd {
          Color.black.opacity(model.engine == nil ? 1 : 0.55)
          TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = model.adsUntil.map { $0.timeIntervalSince(context.date).rounded(.up) } ?? 0
            VStack(spacing: 10) {
              Text("Waiting out Twitch's ad").font(.headline)
              Text(left >= 1 ? "The stream is back in \(Int(min(left, 600))) s, or sooner" : "The stream is back in a moment")
                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
          }
        }
        if model.paused {
          Image(systemName: "pause.fill").font(.system(size: 90)).foregroundStyle(.white.opacity(0.85))
        }
        if infoShown { infoBar }
      }
    }
  }

  /// Who and what, along the bottom of the video (shown on a click and when the stream opens).
  private var infoBar: some View {
    VStack {
      Spacer()
      HStack(alignment: .bottom, spacing: 24) {
        AsyncImage(url: channel.profileImageURL.flatMap(URL.init(string:))) { image in
          image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
          Color.white.opacity(0.1)
        }
        .frame(width: 90, height: 90)
        .clipShape(Circle())
        VStack(alignment: .leading, spacing: 6) {
          Text(channel.name).font(.title3.weight(.bold))
          if let stream = model.info?.stream {
            Text(stream.title).font(.callout).lineLimit(2)
            Text([stream.category?.name, "\(TVFormat.viewers(stream.viewers)) watching"].compactMap { $0 }.joined(separator: " · "))
              .font(.caption).foregroundStyle(.secondary)
          }
        }
        Spacer()
      }
      .padding(50)
      .background(LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom))
    }
    .transition(.opacity)
  }

  private func message(_ text: String, systemImage: String) -> some View {
    VStack(spacing: 20) {
      Image(systemName: systemImage).font(.system(size: 60))
      Text(text).font(.title3)
      Text("Press Back to return").font(.caption).foregroundStyle(.secondary)
    }
    .foregroundStyle(.white)
  }

  private func showInfo() {
    withAnimation(.easeInOut(duration: 0.25)) { infoShown = true }
    hideInfo?.cancel()
    hideInfo = Task {
      try? await Task.sleep(nanoseconds: 5_000_000_000)
      guard !Task.isCancelled else { return }
      withAnimation(.easeInOut(duration: 0.4)) { infoShown = false }
    }
  }
}

// MARK: - Chat

/// The channel's chat over Twitch's IRC WebSocket: the last couple of hundred messages, starting
/// with the recent ones from before it was opened, with Twitch's emotes and the channel's 7TV, BTTV
/// and FFZ ones (moving, as on the iPhone). Signed in, it joins as you and you can chat (up on the
/// remote); otherwise it reads anonymously.
@MainActor
final class TVChat: ObservableObject {
  @Published private(set) var messages: [ChatMessage] = []
  /// 7TV, BTTV and FFZ emotes by name (channel and global).
  @Published private(set) var emotes: [String: URL] = [:]
  /// Joined as the signed-in account (messages can be sent).
  @Published private(set) var canSend = false
  private var socket: URLSessionWebSocketTask?
  private var channel: Channel?
  private var login = ""
  private var stopped = false
  /// Signed in, but Twitch turned the login away: anonymous from then on.
  private var anonymousOnly = false
  /// How you look in this chat (from Twitch's USERSTATE), for your own messages.
  private var me: (displayName: String, color: String?, badges: String) = ("", nil, "")
  private static let keep = 200

  func start(_ channel: Channel) {
    self.channel = channel
    login = channel.login.lowercased()
    stopped = false
    let login = self.login
    Task { [weak self] in
      let recent = await ThirdPartyEmotes.recentMessages(login: login, http: URLSessionHTTPClient(timeout: 8))
      guard let self, !self.stopped else { return }
      let earlier = recent.compactMap { ChatMessage(irc: $0) }.filter { $0.kind != .notice }
      self.messages = Array((earlier + self.messages).suffix(Self.keep))
    }
    Task { [weak self] in
      let sets = await ThirdPartyEmotes.load(channelID: channel.id.isEmpty ? nil : channel.id, http: URLSessionHTTPClient(timeout: 10))
      guard let self, !self.stopped else { return }
      self.emotes = sets.byName
    }
    connect()
  }

  func stop() {
    stopped = true
    canSend = false
    socket?.cancel(with: .goingAway, reason: nil)
    socket = nil
  }

  /// Sends a message as the signed-in account; it shows in chat straight away (Twitch doesn't
  /// echo your own messages back).
  func send(_ raw: String) {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard canSend, !text.isEmpty, let socket, let session = TwitchAuth.shared.session else { return }
    socket.send(.string("PRIVMSG #\(login) :\(text)")) { _ in }
    let name = me.displayName.isEmpty ? session.login : me.displayName
    var tags = "display-name=\(name);id=local-\(UUID().uuidString);login=\(session.login);badges=\(me.badges)"
    if let color = me.color { tags += ";color=\(color)" }
    if let line = IRCMessage.parse("@\(tags) :\(session.login)!\(session.login)@\(session.login).tmi.twitch.tv PRIVMSG #\(login) :\(text)"),
      let message = ChatMessage(irc: line)
    {
      messages = Array((messages + [message]).suffix(Self.keep))
    }
  }

  private func connect() {
    guard !stopped else { return }
    let task = URLSession.shared.webSocketTask(with: URL(string: "wss://irc-ws.chat.twitch.tv:443")!)
    socket = task
    task.resume()
    var lines = ["CAP REQ :twitch.tv/tags twitch.tv/commands"]
    if !anonymousOnly, let session = TwitchAuth.shared.session {
      lines += ["PASS oauth:\(session.token)", "NICK \(session.login.lowercased())"]
    } else {
      lines += ["PASS SCHMOOPIIE", "NICK justinfan\(Int.random(in: 10_000...99_999))"]
    }
    lines.append("JOIN #\(login)")
    for line in lines { task.send(.string(line)) { _ in } }
    receive(task)
  }

  private func receive(_ task: URLSessionWebSocketTask) {
    task.receive { [weak self] result in
      Task { @MainActor in
        guard let self, self.socket === task, !self.stopped else { return }
        switch result {
        case .success(let message):
          if case .string(let text) = message { self.handle(text, on: task) }
          self.receive(task)
        case .failure:
          // Dropped: join again in a moment.
          self.socket = nil
          self.canSend = false
          try? await Task.sleep(nanoseconds: 3_000_000_000)
          self.connect()
        }
      }
    }
  }

  private func handle(_ text: String, on task: URLSessionWebSocketTask) {
    var added: [ChatMessage] = []
    for line in text.split(whereSeparator: { $0 == "\r\n" || $0 == "\n" || $0 == "\r" }) {
      guard let irc = IRCMessage.parse(String(line)) else { continue }
      switch irc.command {
      case "PING":
        task.send(.string("PONG :\(irc.trailing ?? "tmi.twitch.tv")")) { _ in }
      case "PRIVMSG", "USERNOTICE":
        if let message = ChatMessage(irc: irc) { added.append(message) }
      case "GLOBALUSERSTATE", "USERSTATE":
        // Joined as you: what you look like here, and you can chat.
        if TwitchAuth.shared.session != nil, !anonymousOnly {
          me = (irc.tags["display-name"] ?? me.displayName, irc.tags["color"].flatMap { $0.isEmpty ? nil : $0 } ?? me.color, irc.tags["badges"] ?? me.badges)
          canSend = true
        }
      case "NOTICE":
        let notice = irc.trailing ?? ""
        if notice.localizedCaseInsensitiveContains("authentication failed") || notice.localizedCaseInsensitiveContains("improperly formatted auth") {
          // The sign-in wasn't accepted for chat: read anonymously instead.
          anonymousOnly = true
          canSend = false
          socket?.cancel(with: .goingAway, reason: nil)
          socket = nil
          connect()
          return
        }
        // Twitch saying why a message didn't go (followers-only, slow mode, …): shown in chat.
        if !notice.isEmpty, let note = Self.notice(notice) { added.append(note) }
      case "CLEARCHAT", "CLEARMSG":
        // Deleted messages and timeouts: taken out of the list.
        if let id = irc.tags["target-msg-id"] {
          messages.removeAll { $0.id == id }
        } else if let user = irc.trailing?.lowercased(), irc.params.count > 1 {
          messages.removeAll { $0.login == user }
        }
      default:
        break
      }
    }
    guard !added.isEmpty else { return }
    messages = Array((messages + added).suffix(Self.keep))
  }

  /// One of Twitch's notices, as a line in chat.
  private static func notice(_ text: String) -> ChatMessage? {
    // (Tag values can't hold ";" or a space as is.)
    let safe = text.replacingOccurrences(of: ";", with: ",").replacingOccurrences(of: " ", with: "\\s")
    guard let irc = IRCMessage.parse("@id=notice-\(UUID().uuidString);system-msg=\(safe) :tmi.twitch.tv USERNOTICE #kestrel :") else { return nil }
    return ChatMessage(irc: irc)
  }
}

struct TVChatPanel: View {
  @ObservedObject var chat: TVChat
  let channel: Channel
  let signedIn: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("Chat").font(.headline).padding(.horizontal, 30).padding(.top, 40).padding(.bottom, 16)
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(chat.messages) { message in
              TVChatLine(message: message, emotes: chat.emotes).id(message.id)
            }
          }
          .padding(.horizontal, 30)
          .padding(.bottom, 20)
        }
        .onChange(of: chat.messages.last?.id) { _, last in
          guard let last else { return }
          proxy.scrollTo(last, anchor: .bottom)
        }
      }
      // How to chat from the remote.
      HStack(spacing: 10) {
        Image(systemName: chat.canSend ? "chevron.up.circle.fill" : "person.crop.circle.badge.questionmark")
        Text(chat.canSend ? "Press up to chat" : signedIn ? "Joining chat…" : "Sign in (Settings) to chat")
      }
      .font(.caption)
      .foregroundStyle(.secondary)
      .padding(.horizontal, 30)
      .padding(.vertical, 22)
    }
    .frame(maxHeight: .infinity, alignment: .top)
    .background(Color(white: 0.07))
  }
}

/// One message: the name, then its words and emotes, wrapping like text.
struct TVChatLine: View {
  let message: ChatMessage
  let emotes: [String: URL]

  static let fontSize: CGFloat = 24
  static let emoteHeight: CGFloat = 34

  var body: some View {
    if message.kind == .system {
      Text(message.systemText ?? message.text)
        .font(.system(size: Self.fontSize))
        .foregroundStyle(.purple)
    } else {
      let color = Self.color(message.color)
      let textColor = message.kind == .action ? color : Color.white
      TVFlow(spacing: 0, lineSpacing: 4) {
        Text(message.displayName).bold().foregroundColor(color)
        Text(message.kind == .action ? " " : ": ").foregroundColor(.white)
        ForEach(Array(pieces.enumerated()), id: \.offset) { _, piece in
          switch piece {
          case .word(let word): Text(word).foregroundColor(textColor)
          case .emote(let name, let url, let gif): TVEmote(url: url, name: name, height: gif ? Self.emoteHeight * 2.4 : Self.emoteHeight)
          }
        }
      }
      .font(.system(size: Self.fontSize))
    }
  }

  private enum Piece {
    case word(String)
    case emote(name: String, url: URL, gif: Bool)
  }

  /// Words (each keeping its space, so lines wrap between words) and emotes.
  private var pieces: [Piece] {
    var out: [Piece] = []
    for fragment in message.fragments(thirdParty: emotes) {
      switch fragment {
      case .text(let text):
        var word = ""
        for character in text {
          word.append(character)
          if character == " " {
            out.append(.word(word))
            word = ""
          }
        }
        if !word.isEmpty { out.append(.word(word)) }
      case .emote(let name, let url): out.append(.emote(name: name, url: url, gif: false))
      case .gif(let name, let url): out.append(.emote(name: name, url: url, gif: true))
      }
    }
    return out
  }

  /// A name's colour from chat (#RRGGBB), lightened a little if it's too dark on black.
  static func color(_ hex: String?) -> Color {
    guard let hex, hex.hasPrefix("#"), hex.count == 7, let value = Int(hex.dropFirst(), radix: 16) else {
      return Color(red: 0.6, green: 0.55, blue: 1)
    }
    var r = Double((value >> 16) & 0xFF) / 255, g = Double((value >> 8) & 0xFF) / 255, b = Double(value & 0xFF) / 255
    let light = 0.299 * r + 0.587 * g + 0.114 * b
    if light < 0.35 {
      r = r + (1 - r) * 0.45
      g = g + (1 - g) * 0.45
      b = b + (1 - b) * 0.45
    }
    return Color(red: r, green: g, blue: b)
  }
}

/// An emote in a chat line, at its own width (wide 7TV ones too) once its picture is in, moving
/// if it's animated (the iPhone app's image pipeline).
struct TVEmote: View {
  let url: URL
  let name: String
  let height: CGFloat
  @State private var aspect: CGFloat = 1

  var body: some View {
    CachedImage(url: url, maxPixels: height * 3, contentMode: .scaleAspectFit, placeholder: nil)
      .frame(width: height * aspect, height: height)
      .padding(.trailing, 4)
      .accessibilityLabel(name)
      .onAppear {
        if let cached = ImagePipeline.shared.cached(url, maxPixels: height * 3), cached.size.height > 0 {
          aspect = min(4, cached.size.width / cached.size.height)
          return
        }
        ImagePipeline.shared.load(url, maxPixels: height * 3) { image in
          guard let image, image.size.height > 0 else { return }
          aspect = min(4, image.size.width / image.size.height)
        }
      }
  }
}

/// Lays its items out in lines, starting a new line when one is full (words and emotes in chat).
struct TVFlow: Layout {
  var spacing: CGFloat = 0
  var lineSpacing: CGFloat = 4

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? .infinity
    var x: CGFloat = 0
    var y: CGFloat = 0
    var lineHeight: CGFloat = 0
    var widest: CGFloat = 0
    for subview in subviews {
      let size = subview.sizeThatFits(.unspecified)
      if x > 0, x + size.width > width {
        y += lineHeight + lineSpacing
        x = 0
        lineHeight = 0
      }
      x += size.width + spacing
      lineHeight = max(lineHeight, size.height)
      widest = max(widest, x - spacing)
    }
    return CGSize(width: proposal.width ?? widest, height: subviews.isEmpty ? 0 : y + lineHeight)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    // Each line's items sit on a shared centre line (text and emotes level with each other).
    var lines: [[(index: Int, size: CGSize)]] = [[]]
    var x: CGFloat = 0
    for (index, subview) in subviews.enumerated() {
      let size = subview.sizeThatFits(.unspecified)
      if x > 0, x + size.width > bounds.width {
        lines.append([])
        x = 0
      }
      lines[lines.count - 1].append((index, size))
      x += size.width + spacing
    }
    var y = bounds.minY
    for line in lines where !line.isEmpty {
      let height = line.map(\.size.height).max() ?? 0
      var x = bounds.minX
      for item in line {
        subviews[item.index].place(at: CGPoint(x: x, y: y + (height - item.size.height) / 2), proposal: ProposedViewSize(item.size))
        x += item.size.width + spacing
      }
      y += height + lineSpacing
    }
  }
}
