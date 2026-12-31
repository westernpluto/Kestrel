import AVFoundation
import AVKit
import SwiftUI
import UIKit


@MainActor
final class PlayerModel: ObservableObject {
  enum Phase: Equatable {
    case loading
    case playing
    case offline
    case failed(String)
  }

  struct Quality: Identifiable, Hashable {
    let id: Int?  // nil = Auto
    let label: String
  }

  let target: PlaybackTarget
  let player = AVPlayer()
  @Published var phase: Phase = .loading {
    didSet {
      guard phase != oldValue else { return }
      if phase == .offline {
        watchForLive()
      } else {
        offlineWatch?.cancel()
        offlineWatch = nil
        liveWatch?.stop()
        liveWatch = nil
        if phase == .playing, expectsOffline {
          // Opened for chat, but live after all: now it needs the sound (see `start`).
          expectsOffline = false
          try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
          try? AVAudioSession.sharedInstance().setActive(true)
        }
      }
    }
  }
  /// Channels opened for their chat while known to be offline (ChannelView's Chat button): the
  /// player starts folded away to chat instead of showing a big empty video first.
  nonisolated(unsafe) static var openedOffline: Set<String> = []
  /// Opened for chat while the channel was offline (see `openedOffline`).
  @Published private(set) var expectsOffline = false
  /// Offline: Twitch is asked every half minute whether they're live; this is their stream once
  /// they are (the player offers to start it).
  @Published private(set) var liveAgain: LiveStream?
  private var offlineWatch: Task<Void, Never>?
  @Published var qualities: [Quality] = []
  @Published var selectedQuality: Int?
  @Published var adState: AdState = .none
  @Published var coveringAd = false
  /// While an ad's on: when the stream is back at the latest.
  @Published var adsUntil: Date?
  /// When the broadcast began, by Twitch's playlist (the uptime's fallback while Twitch's API
  /// doesn't list the stream yet: joined in its first minute or two, no uptime showed at all).
  @Published var broadcastStart: Date?
  /// When the stream began: Twitch's API, else the playlist.
  var startedAt: Date? { stream?.startedAt ?? broadcastStart }
  @Published private(set) var latency: Double?
  @Published private(set) var stream: LiveStream?
  @Published private(set) var channel: Channel?
  @Published var isBuffering = true
  /// Buffering because the stream itself stopped coming in for a moment (the broadcaster's side),
  /// not this app or connection: said under the spinner.
  @Published var waitingForStream = false
  /// The video stats overlay's rows (only filled while it's switched on).
  @Published var stats: [StatLine] = []
  /// The live player in use (VODs always use the Apple player).
  @Published private(set) var engine: PlayerEngine
  @Published var isPaused = false
  /// Zoomed to fill the screen (crops the sides) instead of fitting.
  @Published var fillsScreen = false
  @Published private(set) var pictureInPictureActive = false
  /// Playing the audio-only rendition (the picture would only freeze, so the player says so).
  enum AudioOnly: Equatable {
    /// Picked in the quality menu.
    case chosen
    /// Switched to in the background; the picture is on its way back.
    case returning
  }
  @Published var audioOnly: AudioOnly?

  // VOD position, for the seek bar.
  @Published var position: Double = 0
  @Published private(set) var duration: Double = 0
  /// Set by the Apple player's view.
  weak var applePictureInPicture: AVPictureInPictureController? {
    didSet { observeApplePictureInPicture() }
  }
  private var pipObservation: NSKeyValueObservation?
  /// Where the live stream's playlist came from (stats overlay).
  @Published var route: StreamRoute?

  // Rewinding a live stream: the broadcast's VOD while it's being recorded.
  /// Set when the channel is recording a VOD of this broadcast and it plays for this account.
  @Published private(set) var rewind: LiveArchive?
  /// Playing the VOD (behind live) instead of the live stream.
  @Published private(set) var isRewinding = false
  /// Seconds into the broadcast being watched while rewinding.
  @Published private(set) var rewindPosition: Double = 0
  /// Seconds since the broadcast started (the live edge on the seek bar).
  @Published private(set) var broadcastElapsed: Double = 0
  let rewindPlayer = AVPlayer()
  /// The VOD is on screen (until then the paused live picture stays up, so going back in time
  /// doesn't flash black).
  @Published private(set) var rewindShowing = false
  /// Back to live: the VOD's last picture stays up until the live stream plays again.
  @Published private(set) var rewindLinger = false
  private var lingerSince: Date?
  private var rewindSeeking = false
  /// The VOD stays loaded (paused, out of sight) for a while after going back to live, and is
  /// loaded as soon as the seek bar is touched, so going back in time only has to seek.
  private var rewindIdleSince: Date?
  private var scrubTarget: Double?
  private var scrubSeeking = false
  /// A seek in a VOD is under way (playback state isn't read from the player meanwhile).
  private var seeking = false
  weak var rewindPictureInPicture: AVPictureInPictureController? {
    didSet { observeRewindPictureInPicture() }
  }
  private var rewindPipObservation: NSKeyValueObservation?
  private var rewindVariants: [HLSVariant] = []
  /// The rendition picked for the broadcast's VOD (nil: Auto).
  private var rewindQuality: Int?
  private var rewindPendingSeek: Double?
  private var rewindItemObservation: NSKeyValueObservation?
  private var rewindEndSince: Date?
  private var lastArchiveCheck = Date.distantPast
  private var checkingArchive = false

  /// Parts Twitch muted for copyright (seconds into the video): the VOD's, and the broadcast's VOD
  /// for rewinding. Marked on the seek bar.
  @Published private(set) var mutedParts: [ClosedRange<Double>] = []
  @Published private(set) var rewindMutedParts: [ClosedRange<Double>] = []
  /// The muted part playing right now (offered to skip).
  @Published private(set) var currentMutedPart: ClosedRange<Double>?
  private var lastMutedCheck: Double?

  /// VOD seek previews (VODs, and live streams that can be rewound).
  @Published private(set) var storyboard: Storyboard?
  /// Where the picture enhancer takes the picture from (see VideoUpscaler): the VOD while
  /// rewinding, else Kestrel's player or Apple's.
  var enhanceSource: UpscaleFrameSource? {
    if (isRewinding || rewindLinger) && rewindShowing { return rewindFrames }
    if let engine = kestrelEngine {
      if engineFrames?.isFor(engine) != true { engineFrames = EngineFrames(engine: engine) }
      return engineFrames
    }
    return mainFrames
  }
  private var engineFrames: EngineFrames?
  /// What the picture enhancer is doing, for the stats.
  private var enhanceStats: [StatLine] {
    AppSettings.shared.enhancePicture ? [StatLine(label: "Picture", value: UpscaleMonitor.status)] : []
  }
  private lazy var mainFrames = PlayerItemFrames(player: player)
  private lazy var rewindFrames = PlayerItemFrames(player: rewindPlayer)

  /// A VOD's chapters: where its category changed (empty when it has none, or for live).
  @Published private(set) var chapters: [BroadcastChapter] = []
  private var storyboardSource: (url: URL, videoID: String, duration: Double?)?

  // VODs
  /// VOD playlists served through the local server (muted parts fixed).
  private var vodSource: VODPlaylists?
  private var rewindSource: VODPlaylists?
  /// Where to start once the item is ready (VODs: the beginning or where you left off).
  private var pendingStart: Double?
  /// The VOD is still being recorded (its length grows).
  @Published private(set) var vodIsRecording = false
  /// Shown for a few seconds after resuming where you left off.
  @Published private(set) var resumedAt: Double?
  private var lastSavedPosition = Date()
  private var lastSyncedPosition = Date()
  private var lastExtended = Date.distantPast
  private var lastRewindReload = Date.distantPast
  /// Stall watchdog (VODs and rewinding): where playback got stuck and since when.
  private var stall: (position: Double, since: Date)?
  private var storyboardLoaded = Date.distantPast


  private var session: StreamSession?
  private var adRanges: [ClosedRange<Date>] = []
  private var timer: Timer?
  private var mutedForAd = false
  private var itemObservation: NSKeyValueObservation?
  private var statusObservation: NSKeyValueObservation?
  private var notificationTokens: [NSObjectProtocol] = []
  private var lastCatchUp = Date.distantPast
  private var lastInfoRefresh = Date.distantPast
  private var stopped = false
  /// Twitch `supported_codecs` for this playback; steps down to H.264 if a codec won't play.
  private var codecs = AppSettings.shared.codecs
  /// Rendition to start on (the Apple player taking over for a 1440p stream, or a quality picked
  /// that only plays without the ad-free server).
  private(set) var preferredQualityLabel: String?
  /// Better renditions Twitch offers straight away than the ad-free server's copy has (it asks
  /// anonymously, so e.g. 1440p for signed-in viewers can be missing).
  @Published private(set) var directOnly: [HLSVariant] = []
  /// Playing straight from Twitch for one of those, for this stream only (ads possible).
  private(set) var forceDirect = false
  private var checkedDirect = false

  /// What the ad-free server's copy goes up to (its best rendition's height), and the renditions
  /// only Twitch itself had: to offer the way back.
  private var adFreeBestHeight = 0
  private var directOffer: [HLSVariant] = []
  private var engineBeforeDirect: PlayerEngine?
  static let directQualityBase = 2000

  /// One of several streams in multi-view: no lock-screen controls or Picture in Picture of its
  /// own, Auto quality up to `tileMaxHeight`, sound only when it's the one listened to.
  var isTile = false
  /// Multi-view: this is the picked stream, the one that can go into Picture in Picture.
  var pictureInPictureAllowed = false {
    didSet {
    }
  }
  /// Muted by hand (the button; multi-view's streams that aren't the one heard).
  @Published private(set) var userMuted = false
  private var tileMaxHeight: Int?
  private(set) var volume: Float = 1

  /// Kestrel's own live player (see KestrelController), when it's the one playing.
  private(set) var kestrel: KestrelController?
  /// Its engine once it's set up (the video view shows its picture).
  @Published private(set) var kestrelEngine: KestrelEngine?

  func kestrelEngineReady() {
    kestrelEngine = kestrel?.engine
  }

  /// Kestrel's player ran dry and Twitch says the channel is offline: the stream ended.
  func kestrelOffline() {
    guard !stopped, kestrel != nil else { return }
    ActivityLog.shared.add("Kestrel player: the stream ended")
    teardownPlayback()
    waitingForStream = false
    phase = .offline
  }

  private func startKestrel(_ channel: Channel) {
    let controller = KestrelController(login: channel.login, model: self)
    kestrel = controller
    // (A cap set before it started, multi-view's above all, goes in from the start: it was lost,
    // and every tile opened at 1080p.)
    if let tileMaxHeight { controller.setMaxHeight(tileMaxHeight) }
    controller.start()
    if userMuted { controller.setMuted(true) }
    if volume < 1 { controller.setVolume(volume) }
  }

  /// This stream's own volume (multi-view, with several heard at once).
  func setVolume(_ value: Float) {
    volume = min(1, max(0, value))
    kestrel?.setVolume(volume)
    player.volume = volume
    rewindPlayer.volume = volume
  }

  /// Its page on Twitch: a video's, from where it's playing.
  var link: URL? {
    if case .video(let video) = target { return TwitchLink.video(video.id, at: position) }
    return channel.flatMap { TwitchLink.channel($0.login) }
  }

  /// The arrow keys on a Mac: this stream's own volume (said over the picture: see `volumeShown`).
  @Published private(set) var volumeShown: Int?
  private var volumeShownTask: Task<Void, Never>?

  func changeVolume(by step: Float) {
    if userMuted, step > 0 { toggleMute() }
    setVolume(((volume + step) * 10).rounded() / 10)
    volumeShown = Int((volume * 100).rounded())
    volumeShownTask?.cancel()
    volumeShownTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 1_200_000_000)
      if !Task.isCancelled { self?.volumeShown = nil }
    }
  }

  /// The mute button: this stream alone, with other apps' sound free to play meanwhile.
  func toggleMute() {
    setMuted(!userMuted)
    NowPlaying.shared.muteChanged(self)
  }

  func setMuted(_ muted: Bool) {
    if userMuted != muted { userMuted = muted }
    rewindPlayer.isMuted = muted
    if let kestrel {
      kestrel.setMuted(muted)
      return
    }
    player.isMuted = muted || mutedForAd
  }

  // MARK: - How fast

  /// A past broadcast, or going back in a live one: it can be skipped through and sped up.
  var isRecorded: Bool { !isLive || isRewinding }
  /// How fast recorded video plays (kept for this video only).
  @Published private(set) var speed: Float = 1
  /// A finger held on the video: double speed until it's lifted.
  @Published private(set) var isFast = false

  func setSpeed(_ value: Float) {
    speed = value
    applySpeed()
    NowPlaying.shared.update(self)
  }

  func setFast(_ on: Bool) {
    guard on != isFast, !on || (isRecorded && !isPaused) else { return }
    isFast = on
    applySpeed()
  }

  /// (Playing on after a pause or a seek goes at `defaultRate`.)
  private func applySpeed() {
    let rate = isFast ? 2 : speed
    for each in [player, rewindPlayer] {
      each.defaultRate = each === player && isLive ? 1 : rate
      if each.timeControlStatus != .paused, each !== player || !isLive { each.rate = rate }
    }
  }

  /// The tallest picture worth fetching for how big it's shown (nil: any).
  func setMaxHeight(_ height: Int?) {
    guard height != tileMaxHeight else { return }
    tileMaxHeight = height
    kestrel?.setMaxHeight(height)
    player.currentItem?.preferredMaximumResolution = Self.resolution(forHeight: height)
  }

  private static func resolution(forHeight height: Int?) -> CGSize {
    height.map { CGSize(width: CGFloat($0) * 16 / 9, height: CGFloat($0)) } ?? .zero
  }

  nonisolated init(target: PlaybackTarget) {
    self.target = target
    if ScreenTour.muted { _userMuted = Published(initialValue: true) }
    if case .live(let channel) = target {
      // Kestrel's own player (the default) or the Apple player, chosen in Settings; the Apple one also as a
      // fallback.
      _engine = Published(initialValue: PlayerEngine.preferredDefault)
      _expectsOffline = Published(initialValue: Self.openedOffline.contains(channel.login.lowercased()))
    } else {
      _engine = Published(initialValue: .standard)
    }
  }

  var isLive: Bool {
    if case .live = target { return true }
    return false
  }

  func start() async {
    guard session == nil, phase == .loading, !stopped else { return }
    // Opened for chat while offline: nothing plays yet, so other apps' audio carries on.
    if !expectsOffline {
      try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: userMuted && !isTile ? .mixWithOthers : [])
      try? AVAudioSession.sharedInstance().setActive(true)
    }
    if !isTile { NowPlaying.shared.attach(self) }
    switch target {
    case .live(let channel):
      self.channel = channel
      Self.openedOffline.remove(channel.login.lowercased())
      lastInfoRefresh = Date()
      Task { await refreshInfo() }
      if engine == .kestrel {
        // (Multi-view's tiles too: their pictures go into its all-streams Picture in Picture
        // window, see MultiviewControlsPiP.)
        startKestrel(channel)
        startTimer()
        return
      }
      startObservingAVPlayer()
      await startLive(channel)
    case .video(let video):
      channel = video.owner
      startObservingAVPlayer()
      await startVideo(video)
    }
    if !stopped { startTimer() }
  }

  private func startObservingAVPlayer() {
    guard statusObservation == nil else { return }
    player.automaticallyWaitsToMinimizeStalling = true
    statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
      let buffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
      let playing = player.timeControlStatus == .playing
      guard let model = self else { return }
      Task { @MainActor in
        model.isBuffering = buffering
        // Back from rewinding: hand over from the VOD the moment live plays.
        if playing, model.isLive { model.liveResumed() }
      }
    }
  }

  // MARK: - Apple player (live)

  private func startLive(_ channel: Channel) async {
    var config = AppSettings.shared.sessionConfig
    config.codecs = codecs
    config.adFreeProxies = adFreeProxies
    config.checkAccountFirst = TwitchAuth.shared.session != nil
    let session = StreamSession(
      login: channel.login, config: config, http: AppSettings.shared.playbackClient(timeout: 8),
      mediaHTTP: AppSettings.shared.mediaClient(), tokens: TwitchAPI.shared
    ) { [weak self] state, ranges in
      guard let model = self else { return }
      Task { @MainActor in
        model.adState = state
        model.adRanges = ranges
      }
    }
    do {
      let info = try await session.start()
      guard !stopped, engine == .standard else { return }
      route = await session.route
      self.session = session
      _ = try StreamProxy.shared.register(session)
      var named = Set<String>()
      // One per name (the same size in two codecs: the first, the better one).
      qualities = info.variants.enumerated().filter { named.insert($0.element.label).inserted }.map { Quality(id: $0.offset, label: $0.element.label) }
        + [Quality(id: nil, label: "Auto")]
      // Always the highest quality: the player is given only that one rendition, so it can't drop
      // to a lower one on its own. (Picking another in the menu applies to this stream only.) A
      // multi-view tile plays on Auto, up to its size.
      selectedQuality = isTile ? nil : preferredQualityLabel.flatMap { label in info.variants.firstIndex { $0.label == label } } ?? 0
      preferredQualityLabel = nil
      liveVariants = info.variants
      play(StreamProxy.shared.masterURL(for: session, quality: selectedQuality))
      phase = .playing
      checkDirectQualities(served: info.variants)
    } catch StreamSession.StartError.offline {
      phase = .offline
    } catch {
      phase = .failed(error.plain)
    }
  }

  private var liveVariants: [HLSVariant] = []
  private var vodVariants: [HLSVariant] = []

  // MARK: - Apple player (VOD)

  struct VODError: LocalizedError {
    var errorDescription: String?
  }

  /// A VOD's renditions, best first (then audio only). Sub-only VODs play straight from Twitch's
  /// video servers (see RestrictedVOD).
  private func vodRenditions(id: String) async throws -> [HLSVariant] {
    let result = try await TwitchAPI.shared.vodRenditions(id: id, codecs: codecs)
    if result.unlocked, Self.notedUnlocked.insert(id).inserted {
      ActivityLog.shared.add(
        result.restricted
          ? "Twitch restricts video \(id) (sub-only): playing it straight from Twitch's video servers"
          : "Twitch's playlist server didn't hand over video \(id): playing it straight from Twitch's video servers")
    }
    return result.variants
  }

  /// Videos already noted in the log as played from the video servers (rewinding a broadcast
  /// asks again each time).
  private static var notedUnlocked: Set<String> = []

  private func startVideo(_ video: Video) async {
    do {
      async let renditions = vodRenditions(id: video.id)
      async let saved = WatchHistory.shared.resumePosition(for: video)
      vodVariants = try await renditions
      let resume = await saved
      guard !stopped else { return }
      await StreamProxy.shared.ensureResponsive()
      let source = VODPlaylists(variants: vodVariants, http: URLSessionHTTPClient(timeout: 10), unmute: AppSettings.shared.unmuteVODs)
      _ = try StreamProxy.shared.register(source)
      vodSource = source
      var named = Set<String>()
      // One per name (the same size in two codecs: the first, the better one).
      qualities = vodVariants.enumerated().filter { named.insert($0.element.label).inserted }.map { Quality(id: $0.offset, label: $0.element.label) }
        + [Quality(id: nil, label: "Auto")]
      selectedQuality = nil
      // VODs start at the beginning (a VOD that's still recording would otherwise start at its
      // end), or where you left off.
      let length = Double(video.lengthSeconds)
      var start = 0.0
      if let resume, resume > 15, length <= 0 || resume < length - 20 {
        start = resume
        resumedAt = resume
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
          withAnimation(Motion.fade) { self?.resumedAt = nil }
        }
      }
      position = start
      // (Low Data Mode: never above 480p, see `play`.)
      vodAdapts = NetworkWatch.shared.constrained
      play(url(of: source, quality: nil, adapts: vodAdapts), startAt: start)
      phase = .playing
      loadStoryboard(videoID: video.id, known: nil, duration: length > 0 ? length : nil)
      // Where its category changed (Twitch's chapters), for the seek bar and the chapters menu.
      Task { [weak self] in
        let found = await TwitchAPI.shared.videoChapters(id: video.id)
        guard let self, !self.stopped, found.count > 1 else { return }
        self.chapters = found
      }
    } catch {
      phase = .failed(error.plain)
    }
  }

  /// On Auto a VOD plays at the best quality, held there, until the connection can't carry it; from
  /// then on (this) Apple's player has all of them to go between. It was always held at the best: on a
  /// weak signal it never got going, with nothing lower to go to. Given all of them from the start,
  /// Apple's player began at 480p on any connection, and stayed there for minutes.
  private var vodAdapts = false
  private var rewindAdapts = false
  /// Since when the VOD has been waiting for video.
  private var waitingSince: Date?
  /// Waiting this long means the connection can't carry it (a seek takes a second or so).
  private static let tooLong: TimeInterval = 4

  /// A VOD's playlist at the quality picked, or on Auto.
  private func url(of source: VODPlaylists, quality: Int?, adapts: Bool) -> URL? {
    if quality == nil, adapts { return StreamProxy.shared.masterURL(for: source, quality: nil) }
    return StreamProxy.shared.mediaURL(for: source, index: quality ?? 0)
  }

  /// Whether a VOD on Auto has waited too long for video (see `vodAdapts`).
  private func waitedTooLong(_ player: AVPlayer, _ item: AVPlayerItem) -> Bool {
    guard !isPaused, item.status == .unknown || player.timeControlStatus == .waitingToPlayAtSpecifiedRate else {
      waitingSince = nil
      return false
    }
    let since = waitingSince ?? Date()
    waitingSince = since
    guard Date().timeIntervalSince(since) > Self.tooLong else { return false }
    waitingSince = nil
    ActivityLog.shared.add("The connection isn't keeping up with this video's best quality; letting it go lower")
    return true
  }

  /// Auto says what it's playing now, as with live streams ("Auto · 720p60").
  private func nameAuto(_ item: AVPlayerItem, of variants: [HLSVariant]) -> String {
    let height = Int(item.presentationSize.height)
    guard height > 0, let playing = variants.first(where: { !$0.isAudioOnly && abs($0.height - height) < 20 }) else { return "Auto" }
    return "Auto · \(playing.label)"
  }

  /// "Start over" after resuming.
  func startOver() {
    resumedAt = nil
    seek(to: 0)
  }

  // MARK: - Seek previews

  private func loadStoryboard(videoID: String, known: URL?, duration: Double?) {
    Task {
      let url: URL?
      if let known { url = known } else { url = await TwitchAPI.shared.seekPreviewsURL(videoID: videoID) }
      guard let url, !stopped else { return }
      storyboardSource = (url, videoID, duration)
      await reloadStoryboard()
    }
  }

  private func reloadStoryboard() async {
    guard let source = storyboardSource else { return }
    storyboardLoaded = Date()
    // A VOD that's still recording: its storyboard covers its current length.
    var duration = source.duration
    if duration == nil || vodIsRecording || isLive {
      duration = await TwitchAPI.shared.videoProgress(videoID: source.videoID).length ?? duration
    }
    if let board = await TwitchAPI.shared.storyboard(url: source.url, duration: duration), !stopped {
      storyboard = board
    }
  }

  /// While scrubbing a recording: the storyboard grows with it.
  func refreshStoryboardIfStale() {
    guard isLive || vodIsRecording || storyboard == nil, Date().timeIntervalSince(storyboardLoaded) > 60 else { return }
    Task { await reloadStoryboard() }
  }

  /// - Parameter startAt: seconds to start from once the item is ready (VODs); nil plays at once
  ///   (live: the player picks the live edge).
  private func play(_ url: URL?, startAt seconds: Double? = nil) {
    guard let url else {
      phase = .failed("Couldn't start the local stream server.")
      return
    }
    let item = AVPlayerItem(url: url)
    item.audioTimePitchAlgorithm = .spectral
    if !isLive, selectedQuality == nil, NetworkWatch.shared.constrained { item.preferredMaximumResolution = Self.resolution(forHeight: 480) }
    if tileMaxHeight != nil { item.preferredMaximumResolution = Self.resolution(forHeight: tileMaxHeight) }
    pendingStart = seconds
    itemObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
      let status = item.status
      let message = item.error?.localizedDescription ?? "Playback failed."
      guard let model = self else { return }
      Task { @MainActor in
        switch status {
        case .failed: model.handleItemFailure(message)
        case .readyToPlay: model.itemReady()
        default: break
        }
      }
    }
    player.replaceCurrentItem(with: item)
    if seconds == nil { player.play() }
  }

  private func itemReady() {
    guard let start = pendingStart else { return }
    pendingStart = nil
    if let vodSource, vodSource.isRecording != vodIsRecording { vodIsRecording = vodSource.isRecording }
    // A VOD starts at its beginning by itself: only seek for a later start.
    guard start >= 1 else {
      if !isPaused { player.play() }
      return
    }
    seeking = true
    player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: Self.seekTolerance) {
      [weak self] _ in
      Task { @MainActor in
        guard let model = self else { return }
        model.seeking = false
        guard !model.stopped, !model.isPaused else { return }
        model.player.play()
      }
    }
  }

  /// Seeks land on the first keyframe at or after the target (Twitch puts one every 2 s): quicker
  /// than an exact frame, and never before the target, so the seek bar doesn't jump back.
  static let seekTolerance = CMTime(seconds: 2, preferredTimescale: 600)

  /// The rendition the Apple player is on (nil = Auto).
  private var currentVariant: HLSVariant? {
    let variants = isLive ? liveVariants : vodVariants
    guard let index = selectedQuality, index < variants.count else { return nil }
    return variants[index]
  }

  private var recentFailures: [Date] = []

  private func handleItemFailure(_ message: String) {
    guard !stopped, engine == .standard else { return }
    // A 1440p HEVC/AV1 rendition the decoder rejected: ask Twitch again without that codec.
    if let variant = currentVariant ?? (isLive ? nil : vodVariants.first), variant.codecFamily != "avc", let fallback = DeviceCodecs.fallback(after: codecs) {
      ActivityLog.shared.add("\(variant.label) didn't play (\(message)); retrying with \(fallback)")
      codecs = fallback
      restartPlayback()
      return
    }
    recentFailures = recentFailures.filter { Date().timeIntervalSince($0) < 90 } + [Date()]
    guard isLive, case .live(let channel) = target, recentFailures.count <= 3 else {
      phase = .failed(message)
      return
    }
    // The stream may have ended, its token expired, or iOS reclaimed the local server.
    Task {
      if let page = try? await TwitchAPI.shared.channelPage(login: channel.login), page.stream == nil {
        phase = .offline
        return
      }
      if !StreamProxy.shared.isAlive { _ = try? StreamProxy.shared.restart() }
      if let session { StreamProxy.shared.remove(session.id) }
      session = nil
      ActivityLog.shared.add("Playback error (\(message)), reconnecting")
      await startLive(channel)
    }
  }

  /// The quality menu: the live stream's, or the VOD's while rewinding.
  var menuQualities: [Quality] {
    if isRewinding {
      return rewindVariants.enumerated().map { Quality(id: $0.offset, label: $0.element.label) } + [Quality(id: nil, label: rewindAutoLabel)]
    }
    if forceDirect {
      // Playing straight from Twitch for a better quality: the ones the ad-free server also has
      // say so, and picking one goes back to it.
      return qualities.map { quality in
        guard quality.id == nil || adFreeHas(quality.label) else { return quality }
        return Quality(id: quality.id, label: "\(quality.label) · ad-free")
      }
    }
    guard !directOnly.isEmpty else { return qualities }
    var list = qualities
    let extra = directOnly.enumerated().map {
      Quality(id: Self.directQualityBase + $0.offset, label: "\($0.element.label) · no ad-free server")
    }
    list.insert(contentsOf: extra, at: list.firstIndex { $0.id == nil } ?? list.count)
    return list
  }

  /// The ad-free servers to use (none once a quality only Twitch itself offers was picked).
  var adFreeProxies: [String] { forceDirect ? [] : AppSettings.shared.adFreeProxyHosts }

  /// Hands over the quality to start on (once).
  func takePreferredQualityLabel() -> String? {
    defer { preferredQualityLabel = nil }
    return preferredQualityLabel
  }

  /// Played through an ad-free server: does Twitch itself offer a better quality? Then it's
  /// listed in the quality menu, to play straight from Twitch at the viewer's choice.
  func checkDirectQualities(served: [HLSVariant]) {
    guard !isTile, case .live(let channel) = target, !forceDirect, !checkedDirect, case .adFreeServer? = route else { return }
    checkedDirect = true
    let codecs = self.codecs
    Task { [weak self] in
      guard let token = try? await TwitchAPI.shared.streamToken(login: channel.login, playerType: "site", platform: "web")
      else { return }
      let url = Usher.live(login: channel.login, token: token, codecs: codecs, lowLatency: false)
      guard let (data, response) = try? await URLSessionHTTPClient(timeout: 8).data(for: Usher.playlistRequest(url)),
        response.statusCode == 200, let text = String(data: data, encoding: .utf8)
      else { return }
      let best = served.filter { !$0.isAudioOnly }.map(\.height).max() ?? 0
      let better = HLSMaster.parse(text, base: response.url ?? url).videoVariants.filter { $0.height > best }
      guard let model = self, !model.stopped, !better.isEmpty else { return }
      model.adFreeBestHeight = best
      model.directOffer = better
      model.directOnly = better
      ActivityLog.shared.add(
        "Twitch itself offers \(better.map(\.label).joined(separator: ", ")), which the ad-free server's copy doesn't: it's in the quality menu (plays without the ad-free server)")
    }
  }

  /// Restarts this stream straight from Twitch on a rendition the ad-free server didn't have.
  private func playDirect(_ variant: HLSVariant) {
    guard case .live = target, !stopped else { return }
    ActivityLog.shared.add("Playing \(variant.label) straight from Twitch for this stream (no ad-free server; ads possible)")
    forceDirect = true
    directOnly = []
    preferredQualityLabel = variant.label
    engineBeforeDirect = engine
    teardownPlayback()
    phase = .loading
    Task { await start() }
  }

  /// Whether the ad-free server's copy has this quality ("1080p60", "Audio only").
  private func adFreeHas(_ label: String) -> Bool {
    let digits = label.prefix { $0.isNumber }
    guard let height = Int(digits) else { return true }
    return height <= adFreeBestHeight
  }

  /// Back from playing straight from Twitch to the ad-free server (no ads), at `label`.
  private func returnToAdFree(label: String?) {
    guard case .live = target, !stopped else { return }
    ActivityLog.shared.add("Back to the ad-free server" + (label.map { " at \($0)" } ?? ""))
    forceDirect = false
    directOnly = directOffer
    preferredQualityLabel = label
    // The Apple player may have taken over for the better quality: back to the usual player.
    if let previous = engineBeforeDirect { engine = previous }
    engineBeforeDirect = nil
    teardownPlayback()
    phase = .loading
    Task { await start() }
  }

  var menuSelectedQuality: Int? { isRewinding ? rewindQuality : selectedQuality }

  func selectQuality(_ quality: Quality) {
    if isRewinding {
      guard quality.id != rewindQuality, quality.id.map({ $0 < rewindVariants.count }) ?? true else { return }
      rewindQuality = quality.id
      rewindAdapts = false
      startRewindItem(at: rewindPosition)
      return
    }
    if let id = quality.id, id >= Self.directQualityBase {
      let offset = id - Self.directQualityBase
      if offset < directOnly.count { playDirect(directOnly[offset]) }
      return
    }
    if forceDirect, quality.id != selectedQuality {
      let label = qualities.first { $0.id == quality.id }?.label
      if quality.id == nil || label.map(adFreeHas) == true {
        returnToAdFree(label: quality.id == nil ? nil : label)
        return
      }
    }
    guard quality.id != selectedQuality else { return }
    if let kestrel {
      selectedQuality = quality.id
      kestrel.select(quality.id)
      return
    }
    if let session {
      selectedQuality = quality.id
      play(StreamProxy.shared.masterURL(for: session, quality: quality.id))
    } else if quality.id.map({ $0 < vodVariants.count }) ?? true, let vodSource {
      selectedQuality = quality.id
      vodAdapts = NetworkWatch.shared.constrained
      play(url(of: vodSource, quality: quality.id, adapts: vodAdapts), startAt: player.currentTime().seconds)
    }
  }

  /// Jumps back to the live edge (Apple player) after stalls have pushed it behind.
  func goLive() {
    if isRewinding {
      returnToLive()
      return
    }
    if let kestrel {
      kestrel.goLive()
      isPaused = false
      return
    }
    guard isLive, let item = player.currentItem, let range = item.seekableTimeRanges.last?.timeRangeValue else { return }
    lastCatchUp = Date()
    let offset = item.recommendedTimeOffsetFromLive.isValid ? item.recommendedTimeOffsetFromLive : CMTime(seconds: 6, preferredTimescale: 600)
    let target = CMTimeSubtract(CMTimeRangeGetEnd(range), offset)
    player.seek(to: CMTimeMaximum(target, range.start), toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
    player.play()
  }

  // MARK: - Controls (both players)

  func togglePause() {
    setPaused(!isPaused)
  }

  /// Play or pause (the button, the lock screen, headphones).
  func setPaused(_ paused: Bool) {
    defer { NowPlaying.shared.update(self) }
    if isRewinding {
      if paused { rewindPlayer.pause() } else { rewindPlayer.play() }
      isPaused = paused
      return
    }
    if let kestrel {
      kestrel.setPaused(paused)
      isPaused = paused
      return
    }
    if !paused {
      if isLive { goLive() } else { player.play() }
      isPaused = false
    } else {
      player.pause()
      isPaused = true
      if case .video(let video) = target {
        WatchHistory.shared.save(videoID: video.id, position: position, length: duration, syncToTwitch: true)
      }
    }
  }

  /// The lock screen's progress bar.
  func seekFromRemote(to seconds: Double) {
    if isLive {
      if rewind != nil { seekBroadcast(to: seconds) }
    } else {
      seek(to: min(max(0, seconds), max(0, duration - 1)))
    }
  }

  /// Ten seconds back or forward (the player's skip buttons, the lock screen's).
  func skip(by seconds: Double) {
    if isRewinding {
      // Forward to within the last stretch returns to live.
      seekBroadcast(to: max(0, rewindPosition + seconds))
    } else if isLive {
      if seconds < 0, rewind != nil { seekBroadcast(to: broadcastElapsed - 30 + seconds) }
    } else {
      seek(to: min(max(0, position + seconds), max(0, duration - 1)))
    }
  }

  func togglePictureInPicture() {
    if isRewinding, let pip = rewindPictureInPicture {
      if pip.isPictureInPictureActive { pip.stopPictureInPicture() } else { pip.startPictureInPicture() }
      return
    }
    if let kestrel {
      kestrel.togglePictureInPicture()
      return
    }
    guard let pip = applePictureInPicture else { return }
    if pip.isPictureInPictureActive { pip.stopPictureInPicture() } else { pip.startPictureInPicture() }
  }

  private func observeRewindPictureInPicture() {
    rewindPipObservation = rewindPictureInPicture?.observe(\.isPictureInPictureActive, options: [.initial, .new]) {
      [weak self] pip, _ in
      let active = pip.isPictureInPictureActive
      guard let model = self else { return }
      Task { @MainActor in
        if model.isRewinding { model.pictureInPictureActive = active }
      }
    }
  }

  private func observeApplePictureInPicture() {
    pipObservation = applePictureInPicture?.observe(\.isPictureInPictureActive, options: [.initial, .new]) { [weak self] pip, _ in
      let active = pip.isPictureInPictureActive
      guard let model = self else { return }
      Task { @MainActor in model.pictureInPictureActive = active }
    }
  }

  /// Twitch's low-latency mode (the low-latency player only).
  func setFill(_ fill: Bool) {
    fillsScreen = fill
    kestrel?.setFill(fill)
  }

  /// Ten-second skips (`skip(by:)`): back through a VOD or the broadcast (from live, into the
  /// recording, which runs a little behind); forward while there's somewhere to go.
  var canSkipBack: Bool { isLive ? isRewinding || (rewind != nil && broadcastElapsed > 60) : duration > 0 }
  var canSkipForward: Bool { isLive ? isRewinding : duration > 0 }

  /// Where playback is in the video being watched (the VOD, or the broadcast while rewinding).
  var currentPosition: Double { isRewinding ? rewindPosition : position }

  /// The muted parts of what's playing (none while watching live).
  var currentMutedParts: [ClosedRange<Double>] { isRewinding ? rewindMutedParts : (isLive ? [] : mutedParts) }

  /// Past the muted part playing now.
  func skipMutedPart() {
    guard let part = currentMutedPart else { return }
    currentMutedPart = nil
    let target = part.upperBound + 0.1
    if isRewinding {
      seekBroadcast(to: target)
    } else if !isLive {
      seek(to: min(target, max(0, duration - 1)))
    }
  }

  /// Notes the muted part at `position`, and with Skip muted parts on, skips it when playback
  /// runs into it (not when you've gone into one yourself).
  private func checkMutedPart(at position: Double, in parts: [ClosedRange<Double>], settling: Bool) {
    defer { lastMutedCheck = position }
    let part = parts.first { $0.contains(position) && position < $0.upperBound - 1 }
    if part != currentMutedPart { currentMutedPart = part }
    guard let part, !settling, !isPaused, AppSettings.shared.skipMutedParts else { return }
    let reached = lastMutedCheck.map { $0 < part.lowerBound + 0.75 && part.lowerBound - $0 < 3 } ?? (position < part.lowerBound + 2)
    guard reached else { return }
    ActivityLog.shared.add("Skipped a muted part (\(Format.duration(Int(part.upperBound - part.lowerBound))))")
    skipMutedPart()
  }

  func seek(to seconds: Double) {
    position = seconds
    resumedAt = nil
    seeking = true
    player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: Self.seekTolerance) {
      [weak self] _ in
      Task { @MainActor in
        guard let model = self else { return }
        model.seeking = false
        if !model.isPaused { model.player.play() }
      }
    }
    if case .video(let video) = target { WatchHistory.shared.save(videoID: video.id, position: seconds, length: duration, syncToTwitch: false) }
  }

  func retry() {
    recentFailures = []
    codecs = AppSettings.shared.codecs
    restartPlayback()
  }

  private func restartPlayback() {
    teardownPlayback()
    phase = .loading
    Task { await start() }
  }

  /// Stops whichever player is running, keeping the model usable.
  private func teardownPlayback() {
    stopRewindPlayback()
    kestrel?.stop()
    kestrel = nil
    kestrelEngine = nil
    player.pause()
    player.replaceCurrentItem(with: nil)
    itemObservation = nil
    if let session { StreamProxy.shared.remove(session.id) }
    session = nil
    if let vodSource { StreamProxy.shared.remove(vodSource.id) }
    vodSource = nil
    qualities = []
    selectedQuality = nil
    latency = nil
    smoothedLatency = nil
    adState = .none
    adRanges = []
    coveringAd = false
    adsUntil = nil
    broadcastStart = nil
    if mutedForAd {
      player.isMuted = userMuted
      mutedForAd = false
    }
    isBuffering = true
  }

  private lazy var awakeKey = "player-\(ObjectIdentifier(self).hashValue)"

  /// Silent at once, and stopped once its picture has had time to fade: stopped straight away, it went black
  /// with a spinner on it first.
  func stopAfterFade() {
    guard !stopped else { return }
    // (Nothing to fade yet: at once. Its sound could still have started meanwhile.)
    guard phase == .playing else { return stop() }
    kestrel?.setMuted(true)
    player.isMuted = true
    rewindPlayer.isMuted = true
    // (Holding on to itself: it stops whatever becomes of the screen it was on.)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.stop() }
  }

  func stop() {
    ScreenAwake.set(awakeKey, false)
    guard !stopped else { return }
    if case .video(let video) = target, position > 0, phase == .playing {
      WatchHistory.shared.save(videoID: video.id, position: position, length: duration, syncToTwitch: true)
    }
    if let rewindSource { StreamProxy.shared.remove(rewindSource.id) }
    NowPlaying.shared.detach(self)
    stopped = true
    offlineWatch?.cancel()
    offlineWatch = nil
    liveWatch?.stop()
    liveWatch = nil
    timer?.invalidate()
    timer = nil
    teardownPlayback()
    statusObservation = nil
    notificationTokens.forEach(NotificationCenter.default.removeObserver)
    notificationTokens = []
  }

  /// The rewind's one retry after it couldn't play (see `rewindItemChanged`).
  private var rewindRetried = false

  /// Makes sure the local playlist server answers; started again if it doesn't. Returns whether it
  /// had to be.
  nonisolated static func reviveLocalServer() async -> Bool {
    if let port = try? StreamProxy.shared.ensureRunning(), let url = URL(string: "http://127.0.0.1:\(port)/ping") {
      var request = URLRequest(url: url)
      request.timeoutInterval = 1.5
      if (try? await URLSession.shared.data(for: request)) != nil { return false }
    }
    _ = try? StreamProxy.shared.restart()
    return true
  }

  /// Called when the app returns to the foreground.
  func ensureServerAlive() {
    guard isLive, let session, !stopped else { return }
    Task.detached {
      var alive = false
      if let port = try? StreamProxy.shared.ensureRunning(), let url = URL(string: "http://127.0.0.1:\(port)/ping") {
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.5
        alive = (try? await URLSession.shared.data(for: request)) != nil
      }
      if !alive {
        _ = try? StreamProxy.shared.restart()
        await MainActor.run { [weak self] in
          guard let self, self.session === session else { return }
          self.play(StreamProxy.shared.masterURL(for: session, quality: self.selectedQuality))
        }
      }
    }
  }

  // MARK: - Ticking: latency, ad cover

  private func startTimer() {
    guard timer == nil else { return }
    timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      guard let model = self else { return }
      Task { @MainActor in model.tick() }
    }
    // Let iOS line it up with other work instead of waking just for it.
    timer?.tolerance = 0.1
    notificationTokens.append(
      NotificationCenter.default.addObserver(
        forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
      ) { [weak self] _ in
        guard let model = self else { return }
        Task { @MainActor in model.ensureServerAlive() }
      })
  }

  /// Latency as shown (to a tenth of a second), published only when that changes: every view
  /// watching the player redraws on each change, and it ticks twice a second.
  /// The latency as shown: an average over the last few seconds. The raw reading goes up and down
  /// by a few tenths with every piece of video that arrives (it's measured to the newest frame
  /// in hand), which made the number bounce around though nothing changed; a real change (a
  /// stall, catching up) still shows straight away or within a couple of seconds.
  func setLatency(_ value: Double?) {
    let now = Date()
    guard let value, value.isFinite, value >= 0 else {
      smoothedLatency = nil
      if latency != nil { latency = nil }
      return
    }
    if let previous = smoothedLatency, let at = smoothedAt, abs(value - previous) < 1.5 {
      let weight = 1 - exp(-now.timeIntervalSince(at) / 2.5)
      smoothedLatency = previous + (value - previous) * weight
    } else {
      // First reading, or a big jump (a stall, a skip to live): show it as it is.
      smoothedLatency = value
    }
    smoothedAt = now
    let shown = ((smoothedLatency ?? value) * 10).rounded() / 10
    // (Multi-view: only the stream heard shows it. Each change redrew its picture's tile, and with
    // nine streams that was most of what moved twice a second.)
    if isTile, userMuted { return }
    // (In the background, Picture in Picture included, nothing shows it: the screen's views were
    // worked out again twice a second for nobody. The first reading back in the app shows.)
    if UIApplication.shared.applicationState == .background { return }
    // Only when it moves by more than a tenth (no flicking between two neighbouring values).
    if let current = latency, abs(shown - current) < 0.15 { return }
    latency = shown
  }

  private var smoothedLatency: Double?
  private var smoothedAt: Date?

  private func tick() {
    let now = Date()
    NowPlaying.shared.update(self)
    ScreenAwake.set(awakeKey, phase == .playing && !isPaused)
    // Every minute; every 15 s while Twitch's API doesn't list the stream yet (just started).
    // (Multi-view's streams: once they have their stream, multi-view asks for all of them together.)
    if isLive, !(isTile && stream != nil), now.timeIntervalSince(lastInfoRefresh) > (stream?.startedAt == nil && phase == .playing ? 15 : 60) {
      lastInfoRefresh = now
      Task { await refreshInfo() }
    }
    if isLive, phase == .playing, !isTile { checkForArchive() }
    if let rewind {
      // Whole seconds (all that's shown): fewer changes for the views watching the player.
      let elapsed = max(0, now.timeIntervalSince(rewind.startedAt)).rounded(.down)
      if elapsed != broadcastElapsed { broadcastElapsed = elapsed }
    }
    if let rewindSource {
      let parts = rewindSource.mutedParts
      if parts != rewindMutedParts { rewindMutedParts = parts }
    }
    if isRewinding {
      tickRewind()
      return
    }
    if isLive, currentMutedPart != nil {
      currentMutedPart = nil
      lastMutedCheck = nil
    }
    if rewindLinger, let since = lingerSince {
      // Live is playing again (or it's taking too long): let the VOD's picture go.
      if (!isBuffering && phase == .playing && now.timeIntervalSince(since) > 0.3) || now.timeIntervalSince(since) > 8 {
        withAnimation(Motion.fade) { endRewindLinger() }
      }
    } else if rewindPlayer.currentItem != nil, !scrubSeeking, scrubTarget == nil, let idle = rewindIdleSince,
      now.timeIntervalSince(idle) > 180
    {
      // Not gone back in time for a while: let the VOD go.
      rewindIdleSince = nil
      rewindItemObservation = nil
      rewindPlayer.replaceCurrentItem(with: nil)
    }
    let wantsStats = AppSettings.shared.showVideoStats
    if !wantsStats, !stats.isEmpty { stats = [] }
    // (Not worked out in the background, Picture in Picture included: nothing shows them.)
    let showing = UIApplication.shared.applicationState != .background
    if let kestrel {
      kestrel.tick()
      // (Published only when a line changed: every view watching the player redraws on each.)
      if wantsStats, showing { let lines = kestrel.stats() + enhanceStats; if lines != stats { stats = lines } }
      if pictureInPictureActive != kestrel.pictureInPictureActive { pictureInPictureActive = kestrel.pictureInPictureActive }
      return
    }
    if wantsStats, showing { let lines = appleStats() + enhanceStats; if lines != stats { stats = lines } }
    // Only once the item is ready and not mid-start or mid-seek: before that the player reports
    // "paused" while it loads, which used to stop VODs from ever starting.
    if pendingStart == nil, !seeking, player.currentItem?.status == .readyToPlay, phase == .playing {
      let paused = player.timeControlStatus == .paused
      if paused != isPaused { isPaused = paused }
    }
    if !isLive, let item = player.currentItem {
      let seconds = item.duration.seconds
      if seconds.isFinite, seconds > 0, abs(seconds - duration) > 0.5 { duration = seconds }
      let current = player.currentTime().seconds
      // Held at the target while a seek is under way (the player still reports the old spot).
      if current.isFinite, pendingStart == nil, !seeking { position = current }
      if selectedQuality == nil, !vodAdapts, !seeking, let vodSource, waitedTooLong(player, item) {
        vodAdapts = true
        play(url(of: vodSource, quality: nil, adapts: true), startAt: pendingStart ?? position)
      }
      if let last = qualities.last, last.id == nil {
        let label = nameAuto(item, of: vodVariants)
        if last.label != label { qualities[qualities.count - 1] = Quality(id: nil, label: label) }
      }
      if let vodSource {
        let parts = vodSource.mutedParts
        if parts != mutedParts { mutedParts = parts }
      }
      checkMutedPart(at: position, in: mutedParts, settling: pendingStart != nil || seeking)
      // Still recording: it was loaded as what's been recorded so far; near the end, load it
      // again to get what's been recorded since.
      if vodIsRecording, duration > 0, position > duration - 30, pendingStart == nil,
        now.timeIntervalSince(lastExtended) > 45, let vodSource
      {
        lastExtended = now
        ActivityLog.shared.add("The VOD is still recording: loading what's been recorded since")
        play(url(of: vodSource, quality: selectedQuality, adapts: vodAdapts), startAt: position)
      }
      watchForStall(player, position: position, pending: pendingStart != nil || seeking)
      if case .video(let video) = target, player.timeControlStatus == .playing, position > 0 {
        if now.timeIntervalSince(lastSavedPosition) > 15 {
          lastSavedPosition = now
          let sync = now.timeIntervalSince(lastSyncedPosition) > 60
          if sync { lastSyncedPosition = now }
          WatchHistory.shared.save(videoID: video.id, position: position, length: duration, syncToTwitch: sync)
        }
      }
    }
    guard isLive, let item = player.currentItem else { return }
    let currentDate = item.currentDate()
    if let currentDate { setLatency(max(0, now.timeIntervalSince(currentDate))) }

    let inAd = currentDate.map { date in adRanges.contains { $0.contains(date) } } ?? false
    if inAd != coveringAd { coveringAd = inAd }
    if inAd, !mutedForAd {
      player.isMuted = true
      mutedForAd = true
    } else if !inAd, mutedForAd {
      player.isMuted = userMuted
      mutedForAd = false
    }

    // No speed-up tricks (they starved the buffer and froze the picture). Only if repeated stalls
    // have left playback far behind, jump back once in a while.
    if let latency, latency > 30, player.timeControlStatus == .playing, !inAd, now.timeIntervalSince(lastCatchUp) > 60 {
      ActivityLog.shared.add(String(format: "%.0f s behind live, jumping ahead", latency))
      goLive()
    }
  }

  /// Video stats for the Apple player.
  private func appleStats() -> [StatLine] {
    guard let item = player.currentItem else { return [] }
    var lines = [StatLine(label: "Player", value: isLive ? "Apple (AVPlayer)" : "Apple (AVPlayer), video")]
    if let variant = currentVariant {
      lines.append(StatLine(label: "Quality", value: variant.label))
      lines.append(StatLine(label: "Codecs", value: variant.codecs.isEmpty ? "–" : variant.codecs))
      if variant.frameRate > 0 { lines.append(StatLine(label: "Frame rate", value: String(format: "%.0f fps", variant.frameRate))) }
    } else {
      lines.append(StatLine(label: "Quality", value: "Auto"))
    }
    let size = item.presentationSize
    if size.width > 0 { lines.append(StatLine(label: "Resolution", value: "\(Int(size.width))×\(Int(size.height))")) }
    let events = item.accessLog()?.events ?? []
    if let event = events.last {
      lines.append(StatLine(label: "Bitrate", value: StatFormat.mbps(event.indicatedBitrate)))
      lines.append(StatLine(label: "Bandwidth", value: StatFormat.mbps(event.observedBitrate)))
    }
    let current = item.currentTime().seconds
    let buffered = item.loadedTimeRanges.map(\.timeRangeValue)
      .first { $0.start.seconds <= current + 0.5 && CMTimeRangeGetEnd($0).seconds >= current }
      .map { CMTimeRangeGetEnd($0).seconds - current }
    lines.append(StatLine(label: "Buffer", value: StatFormat.seconds(buffered)))
    if isLive { lines.append(StatLine(label: "Latency", value: StatFormat.seconds(latency))) }
    let dropped = events.reduce(0) { $0 + max(0, $1.numberOfDroppedVideoFrames) }
    let stalls = events.reduce(0) { $0 + max(0, $1.numberOfStalls) }
    lines.append(StatLine(label: "Dropped frames", value: "\(dropped)"))
    lines.append(StatLine(label: "Stalls", value: "\(stalls)"))
    if isLive {
      lines.append(StatLine(label: "Ads", value: adState.statsText))
      lines.append(StatLine(label: "Playlists", value: "Kestrel filter"))
      lines.append(StatLine(label: "Ad blocking", value: route?.summary ?? AppSettings.shared.adBlockingSummary))
      lines.append(StatLine(label: "Account", value: TwitchAuth.shared.session?.login ?? "not signed in"))
    }
    return lines
  }

  // MARK: - Rewind (the broadcast's VOD while it's recorded)

  private func checkForArchive() {
    guard rewind == nil, !checkingArchive, Date().timeIntervalSince(lastArchiveCheck) > 180,
      case .live(let channel) = target
    else { return }
    checkingArchive = true
    lastArchiveCheck = Date()
    Task {
      defer { checkingArchive = false }
      guard let archive = await TwitchAPI.shared.liveArchive(login: channel.login), !stopped else { return }
      // Only offer it when the VOD actually plays for this account (sub-only VODs may not).
      guard let variants = try? await vodRenditions(id: archive.videoID), !stopped else {
        ActivityLog.shared.add("This broadcast's VOD exists but doesn't play for you, so rewinding is off")
        return
      }
      rewindVariants = variants.filter { !$0.isAudioOnly }
      guard !rewindVariants.isEmpty else { return }
      let source = VODPlaylists(variants: rewindVariants, http: URLSessionHTTPClient(timeout: 10), unmute: AppSettings.shared.unmuteVODs)
      _ = try? StreamProxy.shared.register(source)
      rewindSource = source
      Task.detached { await source.prefetch(0) }  // (The best: what it begins with.)
      broadcastElapsed = max(0, Date().timeIntervalSince(archive.startedAt))
      rewind = archive
      ActivityLog.shared.add("Rewind available: the VOD of this broadcast is being recorded")
      loadStoryboard(videoID: archive.videoID, known: archive.seekPreviewsURL.flatMap(URL.init(string:)), duration: nil)
    }
  }

  /// Seeks within the broadcast: the VOD while behind, the live stream at the end.
  func seekBroadcast(to seconds: Double) {
    guard rewind != nil else { return }
    scrubTarget = nil
    if seconds >= broadcastElapsed - 20 {
      returnToLive()
      return
    }
    let target = max(0, seconds)
    rewindPosition = target
    stall = nil
    // The VOD is already loaded (rewinding, or loaded while the bar was held): just seek in it.
    if let item = rewindPlayer.currentItem, item.status == .readyToPlay,
      item.duration.seconds.isFinite, target < item.duration.seconds - 10
    {
      if !isRewinding { enterRewind() }
      rewindSeeking = true
      rewindPlayer.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: Self.seekTolerance) {
        [weak self] _ in
        Task { @MainActor in
          guard let model = self, model.isRewinding else { return }
          model.rewindSeeking = false
          if !model.isPaused { model.rewindPlayer.play() }
        }
      }
      return
    }
    // Still loading (the bar was only just touched): start it there once it's ready.
    if !isRewinding, let item = rewindPlayer.currentItem, item.status == .unknown {
      enterRewind()
      rewindPendingSeek = target
      isBuffering = true
      return
    }
    if !isRewinding { enterRewind() }
    startRewindItem(at: target)
  }

  private func enterRewind() {
    if rewindLinger { endRewindLinger() }
    isRewinding = true
    isPaused = false
    rewindShowing = false
    rewindIdleSince = nil
    suspendLive()
    ActivityLog.shared.add("Rewinding: playing this broadcast's VOD")
  }

  /// The VOD loaded out of sight (when the seek bar is touched while live).
  private func preloadRewindItem() {
    // (The local server checked meanwhile, started again if iOS took it away: see
    // `reviveLocalServer`.)
    Task.detached { _ = await Self.reviveLocalServer() }
    guard !rewindVariants.isEmpty, let rewindSource, let url = url(of: rewindSource, quality: rewindQuality, adapts: rewindAdapts) else { return }
    let item = AVPlayerItem(url: url)
    item.audioTimePitchAlgorithm = .spectral
    rewindItemObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
      let status = item.status
      let message = item.error?.localizedDescription
      guard let model = self else { return }
      Task { @MainActor in model.rewindItemChanged(status, error: message) }
    }
    rewindPlayer.automaticallyWaitsToMinimizeStalling = true
    rewindPlayer.pause()
    rewindPlayer.replaceCurrentItem(with: item)
    rewindIdleSince = Date()
  }

  /// While the bar is held (live): keeps the loaded VOD near the finger, so letting go starts
  /// playing almost at once.
  func scrubRewind(to time: Double) {
    guard !isRewinding, time < broadcastElapsed - 20, let item = rewindPlayer.currentItem, item.status == .readyToPlay,
      item.duration.seconds.isFinite, time < item.duration.seconds - 10
    else { return }
    scrubTarget = time
    rewindIdleSince = Date()
    guard !scrubSeeking else { return }
    scrubSeek(to: time)
  }

  private func scrubSeek(to time: Double) {
    scrubSeeking = true
    let loose = CMTime(seconds: 4, preferredTimescale: 600)
    rewindPlayer.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: loose, toleranceAfter: loose) {
      [weak self] _ in
      Task { @MainActor in
        guard let model = self else { return }
        model.scrubSeeking = false
        // The finger moved on meanwhile: follow it (one seek at a time).
        if !model.isRewinding, let next = model.scrubTarget, abs(next - time) > 3 { model.scrubSeek(to: next) }
      }
    }
  }

  private func startRewindItem(at seconds: Double) {
    guard !rewindVariants.isEmpty, let rewindSource, let url = url(of: rewindSource, quality: rewindQuality, adapts: rewindAdapts) else { return }
    rewindPendingSeek = seconds
    rewindEndSince = nil
    let item = AVPlayerItem(url: url)
    item.audioTimePitchAlgorithm = .spectral
    rewindItemObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
      let status = item.status
      let message = item.error?.localizedDescription
      guard let model = self else { return }
      Task { @MainActor in model.rewindItemChanged(status, error: message) }
    }
    rewindPlayer.automaticallyWaitsToMinimizeStalling = true
    rewindPlayer.replaceCurrentItem(with: item)
    isBuffering = true
  }

  private func rewindItemChanged(_ status: AVPlayerItem.Status, error: String?) {
    guard isRewinding || status == .failed else { return }
    switch status {
    case .readyToPlay:
      rewindRetried = false
      guard let target = rewindPendingSeek else { return }
      rewindPendingSeek = nil
      // Loaded before more was recorded and the target is past its end: load it again.
      if let item = rewindPlayer.currentItem, item.duration.seconds.isFinite, target > item.duration.seconds - 10 {
        startRewindItem(at: target)
        return
      }
      guard target >= 1 else {
        if !isPaused { rewindPlayer.play() }
        return
      }
      rewindSeeking = true
      rewindPlayer.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: Self.seekTolerance) {
        [weak self] _ in
        Task { @MainActor in
          guard let model = self, model.isRewinding else { return }
          model.rewindSeeking = false
          if !model.isPaused { model.rewindPlayer.play() }
        }
      }
    case .failed:
      guard isRewinding else {
        rewindItemObservation = nil
        rewindPlayer.replaceCurrentItem(with: nil)
        return
      }
      // The rewind goes through the local playlist server, which iOS can take away while the app's
      // in the background (Kestrel's own live player doesn't use it, so nothing noticed): "could
      // not connect" five times in a row. Once: the server checked, started again, and the VOD
      // asked for again.
      if !rewindRetried {
        rewindRetried = true
        let position = rewindPosition
        Task { [weak self] in
          let restarted = await Self.reviveLocalServer()
          guard let self, self.isRewinding else { return }
          ActivityLog.shared.add("The VOD didn't play (\(error ?? "error"))\(restarted ? "; local server started again" : ""); trying again")
          self.startRewindItem(at: position)
        }
        return
      }
      ActivityLog.shared.add("The VOD stopped playing (\(error ?? "error")); back to live")
      returnToLive()
    default:
      break
    }
  }

  /// Back to the live stream at the live edge.
  func returnToLive() {
    guard isRewinding else { return }
    // The VOD keeps playing (picture and sound) until the live stream is playing again, so
    // there's no frozen moment while live loads.
    isRewinding = false
    rewindPendingSeek = nil
    rewindSeeking = false
    rewindItemObservation = nil
    if !rewindShowing { rewindPlayer.pause() }
    rewindLinger = rewindShowing
    lingerSince = Date()
    rewindIdleSince = Date()
    scrubTarget = nil
    isBuffering = true
    isPaused = false
    goLive()
  }

  private func stopRewindPlayback() {
    isRewinding = false
    rewindPendingSeek = nil
    rewindSeeking = false
    rewindItemObservation = nil
    rewindPlayer.pause()
    rewindPlayer.replaceCurrentItem(with: nil)
    rewindShowing = false
    rewindLinger = false
  }

  private func endRewindLinger() {
    if !isRewinding { rewindPlayer.pause() }
    rewindLinger = false
    rewindShowing = false
    lingerSince = nil
  }

  /// The live stream is playing again after a rewind: hand over from the VOD at once.
  func liveResumed() {
    guard rewindLinger, !isRewinding else { return }
    withAnimation(Motion.fade) { endRewindLinger() }
  }

  /// The seek bar was touched: get the VOD ready before it's needed.
  func prepareRewind() {
    guard rewindSource != nil else { return }
    if isRewinding { return }
    let item = rewindPlayer.currentItem
    if item == nil || item?.status == .failed { preloadRewindItem() }
    rewindIdleSince = Date()
  }

  private func suspendLive() {
    if let kestrel {
      kestrel.setPaused(true)
      return
    }
    player.pause()
  }

  /// The broadcast's VOD on Auto, and what it's playing.
  @Published private var rewindAutoLabel = "Auto"

  private func tickRewind() {
    if let item = rewindPlayer.currentItem {
      if rewindQuality == nil, !rewindAdapts, !rewindSeeking, waitedTooLong(rewindPlayer, item) {
        rewindAdapts = true
        startRewindItem(at: rewindPendingSeek ?? rewindPosition)
        return
      }
      let label = nameAuto(item, of: rewindVariants)
      if label != rewindAutoLabel { rewindAutoLabel = label }
    }
    let current = rewindPlayer.currentTime().seconds
    // Held at the target while seeking (the player reports the old spot, or 0, until it lands).
    if current.isFinite, rewindPendingSeek == nil, !rewindSeeking { rewindPosition = current }
    checkMutedPart(at: rewindPosition, in: rewindMutedParts, settling: rewindPendingSeek != nil || rewindSeeking)
    let status = rewindPlayer.timeControlStatus
    let buffering = status == .waitingToPlayAtSpecifiedRate || rewindPendingSeek != nil || rewindSeeking
    if buffering != isBuffering { isBuffering = buffering }
    if status == .playing, !rewindShowing { rewindShowing = true }
    if !buffering, rewindPlayer.currentItem?.status == .readyToPlay, isPaused != (status == .paused) {
      isPaused = status == .paused
    }
    if pictureInPictureActive != (rewindPictureInPicture?.isPictureInPictureActive ?? false) {
      pictureInPictureActive = rewindPictureInPicture?.isPictureInPictureActive ?? false
    }
    setLatency(max(0, broadcastElapsed - rewindPosition))
    // The end of what was recorded when it was loaded: more has been recorded since, so load it
    // again, or go live if that's all but caught up.
    if let item = rewindPlayer.currentItem, rewindPendingSeek == nil, !rewindSeeking, !isPaused,
      item.duration.seconds.isFinite, item.duration.seconds > 0, current >= item.duration.seconds - 1.5
    {
      if rewindEndSince == nil { rewindEndSince = Date() }
      if let since = rewindEndSince, Date().timeIntervalSince(since) > 1 {
        rewindEndSince = nil
        if broadcastElapsed - current > 90, Date().timeIntervalSince(lastRewindReload) > 20 {
          lastRewindReload = Date()
          startRewindItem(at: current)
        } else {
          ActivityLog.shared.add("Caught up with the recording: back to live")
          returnToLive()
          return
        }
      }
    } else {
      rewindEndSince = nil
    }
    watchForStall(rewindPlayer, position: current, pending: rewindPendingSeek != nil || rewindSeeking)
    if AppSettings.shared.showVideoStats, let item = rewindPlayer.currentItem {
      var lines = [StatLine(label: "Player", value: "Apple (AVPlayer), rewinding the VOD")]
      lines.append(StatLine(label: "Quality", value: rewindQuality.flatMap { $0 < rewindVariants.count ? rewindVariants[$0].label : nil } ?? rewindAutoLabel))
      let size = item.presentationSize
      if size.width > 0 { lines.append(StatLine(label: "Resolution", value: "\(Int(size.width))×\(Int(size.height))")) }
      if let event = item.accessLog()?.events.last {
        lines.append(StatLine(label: "Bitrate", value: StatFormat.mbps(event.indicatedBitrate)))
        lines.append(StatLine(label: "Bandwidth", value: StatFormat.mbps(event.observedBitrate)))
      }
      lines.append(StatLine(label: "Behind live", value: Format.duration(Int(broadcastElapsed - rewindPosition))))
      if lines != stats { stats = lines }
    } else if !stats.isEmpty {
      stats = []
    }
  }

  /// Stuck loading at the same spot for a while (a missing or broken part of a VOD): skip ahead
  /// a little instead of freezing.
  private func watchForStall(_ player: AVPlayer, position: Double, pending: Bool) {
    guard !pending, player.timeControlStatus == .waitingToPlayAtSpecifiedRate, position.isFinite else {
      stall = nil
      return
    }
    guard let current = stall, abs(current.position - position) < 0.5 else {
      stall = (position, Date())
      return
    }
    // (Longer once it's been let go lower: then it's the connection, not a broken part of the video.)
    guard Date().timeIntervalSince(current.since) > (vodAdapts || rewindAdapts ? 14 : 7) else { return }
    stall = nil
    let target = position + 8
    ActivityLog.shared.add("Playback stuck at \(Format.duration(Int(position))); skipping ahead a few seconds")
    player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: Self.seekTolerance, toleranceAfter: Self.seekTolerance) {
      _ in
      Task { @MainActor in player.play() }
    }
  }

  // MARK: - Offline: chat, and word when they go live

  /// Within seconds of them going live: Twitch's live-event socket says "stream-up" as the
  /// broadcast starts (LiveWatch), and Twitch's playlist server is asked every few seconds besides
  /// (it has the stream within seconds; Twitch's API, asked every half a minute before, listed it
  /// 40 to 50 seconds late). Once the socket has spoken, the playlist is asked every second, so
  /// "Live now" comes when the stream can actually be played.
  private func watchForLive() {
    guard !isTile, offlineWatch == nil, !stopped, case .live(let waiting) = target else { return }
    liveAgain = nil
    streamUpHeard = nil
    let channelID = (channel?.id).flatMap { $0.isEmpty ? nil : $0 } ?? waiting.id
    let watch = LiveWatch(channelIDs: [channelID]) { [weak self] _ in
      guard let self, self.streamUpHeard == nil else { return }
      self.streamUpHeard = Date()
      ActivityLog.shared.add("\(self.channel?.name ?? waiting.name) is going live (Twitch's live events); checking for the stream")
    }
    liveWatch = watch
    watch.start()
    offlineWatch = Task { [weak self] in
      var token: PlaybackToken?
      var lastProbe = Date.distantPast
      var lastPage = Date()
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        // (Not while Kestrel's in the background: nothing would show it.)
        guard !Task.isCancelled, let model = self, !model.stopped, model.phase == .offline else { return }
        guard UIApplication.shared.applicationState != .background else { continue }
        let heard = model.streamUpHeard.map { Date().timeIntervalSince($0) < 60 } ?? false
        var live = false
        if heard || Date().timeIntervalSince(lastProbe) >= 5 {
          lastProbe = Date()
          if token == nil {
            token = try? await TwitchAPI.shared.streamToken(login: waiting.login, playerType: "site", platform: "web")
          }
          if let current = token {
            switch await Self.playlistStatus(login: waiting.login, token: current) {
            case 200?: live = true
            case 403?: token = nil  // the token ran out: a new one next time
            default: break
            }
          }
        }
        // Twitch's API now and then too (should the playlist check be turned away), and once the
        // socket's said so for a while without the playlist agreeing.
        let socketLongAgo = model.streamUpHeard.map { Date().timeIntervalSince($0) > 20 } ?? false
        var page: ChannelPage?
        if !live, Date().timeIntervalSince(lastPage) >= 30 || socketLongAgo {
          lastPage = Date()
          page = try? await TwitchAPI.shared.channelPage(login: waiting.login)
          live = page?.stream != nil || socketLongAgo
        }
        guard live else { continue }
        guard !model.stopped, model.phase == .offline else { return }
        if page == nil { page = try? await TwitchAPI.shared.channelPage(login: waiting.login) }
        let channel = page?.channel ?? model.channel ?? waiting
        // (Twitch's API may not list the stream yet: what's known of it.)
        let stream =
          page?.stream
          ?? LiveStream(id: "live-\(channel.id)", title: "", viewers: 0, startedAt: Date(), channel: channel)
        model.channel = channel
        model.stream = stream
        model.liveAgain = stream
        model.liveWatch?.stop()
        model.liveWatch = nil
        ActivityLog.shared.add("\(channel.name) went live")
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        return
      }
    }
  }

  private var liveWatch: LiveWatch?
  /// When Twitch's live events said the channel went live (while waiting for it).
  private var streamUpHeard: Date?

  /// Whether Twitch's playlist server has the stream: 200 live, 404 not (yet), 403 the token's
  /// run out; nil when it couldn't be asked.
  private static func playlistStatus(login: String, token: PlaybackToken) async -> Int? {
    let url = Usher.live(login: login, token: token, codecs: "h264", lowLatency: true)
    let result = try? await URLSessionHTTPClient(timeout: 6).data(for: Usher.playlistRequest(url))
    return result?.1.statusCode
  }

  /// They're live: start the stream (the player opens back up beside chat).
  func watchLive() {
    liveAgain = nil
    expectsOffline = false
    retry()
  }

  private func refreshInfo() async {
    guard case .live(let channel) = target, let page = try? await TwitchAPI.shared.channelPage(login: channel.login) else {
      return
    }
    applyInfo(channel: page.channel, stream: page.stream)
  }

  /// The channel and its stream as Twitch has them now (published only if they changed: every
  /// view watching the player redraws on each).
  func applyInfo(channel: Channel, stream: LiveStream?) {
    if channel != self.channel { self.channel = channel }
    if stream != self.stream { self.stream = stream }
  }

}
