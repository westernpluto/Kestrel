// Kestrel's own player, part 2: playing what TSDemuxer unpacks.
//
// Twitch's own player keeps its streams about a second behind live by downloading each segment
// while it's still being made (Twitch lists those ahead of time, as prefetch hints) and showing
// its frames as they arrive. The Apple player can't: it only plays finished segments, so it
// stays several seconds back. This does what Twitch's does, with the system's own pieces:
//
//   playlist (from the ad-free session)  →  LiveSegmentPlanner: which segments, in order
//   each segment streamed over HTTP       →  TSDemuxer: video and audio frames, as bytes arrive
//   frames                                →  sample buffers on one timeline (StreamTimeline)
//   pictures: AVSampleBufferDisplayLayer, on a clock kept on the sound
//   sound: decoded here, through AVAudioEngine with a time-pitch unit (AudioOutput)
//
// and steers the speed with the same LiveCatchUp as the low-latency player, so it
// stays close to live and rides out hiccups the same way. It starts already near the live edge:
// the frames before its starting point are decoded but not shown. It runs on iPhone and Apple TV.

import AVFoundation
import CoreMedia
import Foundation
import UIKit
import VideoToolbox

@MainActor
final class KestrelEngine: NSObject {
  enum State: Equatable {
    case starting
    case playing
    /// Ran out of video: waiting for more.
    case stalled
    case failed(String)
  }

  /// The picture on screen (replaced by a fresh one when the app comes back: see `catchUpScreen`).
  private(set) var displayLayer = AVSampleBufferDisplayLayer()
  /// The one it replaced, left showing underneath until the new one has a picture.
  private(set) var retiringLayer: AVSampleBufferDisplayLayer?
  /// Back from the background: the old layer's last frame, held over it until the new one draws.
  private(set) var coverLayer: CALayer?
  /// Coming back from Picture in Picture: a still of the frame the window showed, over the picture
  /// until it's drawing again in the app (iOS hands the layer back with a few black frames).
  private(set) var handbackCover: CALayer?
  /// The screen's layer is in the Picture in Picture window (the kind with controls: iOS takes the
  /// layer itself, no copy). It goes on being fed in the background, and caught up in place.
  var screenInPictureInPicture = false {
    didSet {
      if screenInPictureInPicture {
        leaveRescueDecoding("Picture in Picture opening")
      } else {
        resumeRemembered("back from Picture in Picture")
      }
    }
  }
  /// The layer iOS has in the window, once the app has a picture of its own again: fed (decoding by
  /// itself) until the window's gone.
  private(set) var windowLayer: AVSampleBufferDisplayLayer?
  /// It missed something: nothing goes in before a keyframe.
  private var windowWaits = false
  /// The window opened as the app was left: the last picture, over the card iOS lays on the player
  /// meanwhile (dark, "This video is playing in picture in picture"), which was all there was to see of
  /// it in the app switcher and until the app was back in front.
  private(set) var awayStill: CALayer?

  /// The window's opening as the app is left (before anything on the layer changes).
  func coverWindowSpot() {
    guard onScreenLayers != nil, windowLayer == nil, let still = makeCover(of: displayLayer) else { return }
    awayStill = still
    onScreenLayers?()
  }

  /// On the way back in: the frame the window shows now, not the one from before.
  private func refreshAwayStill() {
    guard let awayStill, windowLayer == nil, let still = makeCover(of: displayLayer) else { return }
    awayStill.contents = still.contents
  }

  private func dropAwayStill() {
    guard awayStill != nil else { return }
    awayStill = nil
    onScreenLayers?()
  }
  /// Shrinks what the window lands on to a small spot (set by the view).
  var pinWindowSpot: (() -> Void)?

  /// Back in the app with the window still up: the app has its own picture again from now, on a fresh
  /// layer over the window's. Handed back the window's layer, the picture's whole place in the app was
  /// black as the window landed: iOS empties the window about five frames before it takes it away, and
  /// its card ("This video is playing in picture in picture") then fades off the layer for a third of a
  /// second. True if there's a picture of the app's own.
  @discardableResult
  func takePictureHome() -> Bool {
    if windowLayer != nil { return true }
    guard running, screenInPictureInPicture, !audioOnly, onScreenLayers != nil, group.first?.keyframe == true,
      UIApplication.shared.applicationState != .background
    else { return false }
    let fresh = AVSampleBufferDisplayLayer()
    fresh.videoGravity = displayLayer.videoGravity
    fresh.controlTimebase = videoClock
    windowLayer = displayLayer
    windowWaits = false
    displayLayer = fresh
    onScreenLayers?()
    // (Decoded here again from now, caught up to the frame playing: see `resumeRemembered`.)
    screenInPictureInPicture = false
    if decodeInLayer {
      let showing = now
      for earlier in group {
        if let sample = earlier.sample(hidden: earlier.pts < showing - frameLength) { fresh.enqueue(sample) }
      }
    }
    screenNote("the app's own picture, over the window's")
    return true
  }

  /// Once the app's own picture is on screen (or after `limit` seconds): `then`.
  func whenPictureIsHome(within limit: TimeInterval, _ then: @escaping @MainActor () -> Void) {
    let started = Date()
    @MainActor func check() {
      if screenDrawing || Date().timeIntervalSince(started) > limit { return then() }
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { MainActor.assumeIsolated { check() } }
    }
    check()
  }

  private func feedWindow(_ entry: GroupFrame, hidden: Bool) {
    guard let layer = windowLayer else { return }
    if layer.status == .failed || layer.requiresFlushToResumeDecoding {
      layer.flush()
      windowWaits = true
    }
    if entry.keyframe { windowWaits = false }
    if !windowWaits, let sample = entry.sample(hidden: hidden) { layer.enqueue(sample) }
  }

  /// When the Picture in Picture window last went (see `holdScreenLayer`).
  private var pictureInPictureEndedAt = Date.distantPast
  /// The screen's layer is kept, not replaced, when it needs catching up: while it's in the window,
  /// under the still on the way back, and for 3 s after. Swapped for a fresh layer just after the
  /// window came back, the old one went black for a frame and an old still showed until the new
  /// one drew (and the window's controller was made again on top of that).
  /// Kept too while the app isn't active (coming back, or on its way out): Picture in Picture can
  /// start from there at any moment, and it starts on the layer its controller was made for.
  /// Swapped then, the window opened on the old layer, no longer fed, and its picture stood still
  /// until the app came back (it came back and left again a moment later, the catch-up in
  /// between).
  private var holdScreenLayer: Bool {
    screenInPictureInPicture || handbackCover != nil || Date().timeIntervalSince(pictureInPictureEndedAt) < 3
      || UIApplication.shared.applicationState != .active
  }

  /// The window's gone and the picture is back in the app.
  func pictureInPictureEnded() {
    pictureInPictureEndedAt = Date()
    awayStill = nil
    if let old = windowLayer {
      // (The app has had its own picture since before: the window's layer just goes.)
      windowLayer = nil
      onScreenLayers?()
      old.flushAndRemoveImage()
      return
    }
    screenInPictureInPicture = false
    // (The picture isn't forced to the player's size here: iOS animates it back into place, and
    // snapping it there over the next second cut that animation short.)
    dropHandbackCoverWhenDrawing()
  }
  /// Told when the screen's layer is replaced by a fresh one (see `catchUpScreen`): the Picture in
  /// Picture controller is made again on the new one.
  var onScreenLayerReplaced: (() -> Void)?
  private var retiringSince = Date.distantPast
  private var caughtUpAt = Date.distantPast
  /// Since when the new screen layer has had a frame on screen (see `retireOldLayer`).
  private var drawingSince: Date?
  /// Told when the screen's layers change (the view puts the new one on top of the retiring one).
  /// Without it, the layer is caught up in place (flushed: black until it has a picture again).
  var onScreenLayers: (() -> Void)?
  /// Picture in Picture's window is up (the old picture isn't taken away before it's gone).
  var windowUp = false
  /// The screen's own layers are in the Picture in Picture window (the kind without controls):
  /// they go on being fed in the background.
  var screenInWindow = false
  /// The view the screen's layers are in (set by it), and who wants to know when it's there.
  weak var screenView: UIView? {
    didSet { if let screenView, screenView !== oldValue { onScreenView?(screenView) } }
  }
  var onScreenView: ((UIView) -> Void)?
  /// The screen's layer has a frame on screen and is caught up (nothing hidden).
  var screenDrawing: Bool {
    guard !screenBehind, !inBackground, !displayLayer.isHidden, displayLayer.status == .rendering,
      !displayLayer.requiresFlushToResumeDecoding
    else { return false }
    if #available(iOS 17.4, tvOS 17.4, *) { return displayLayer.sampleBufferRenderer.displayedPixelBuffer() != nil }
    return true
  }
  /// The picture's shape (width to height), once known.
  var videoAspect: CGSize? {
    guard let videoFormat else { return nil }
    let size = CMVideoFormatDescriptionGetPresentationDimensions(videoFormat, usePixelAspectRatio: true, useCleanAperture: true)
    return size.width > 0 && size.height > 0 ? size : nil
  }

  /// Where the picture is, for the log (set by the view).
  var describeScreen: (() -> String)?
  /// Puts the screen's layers back to the view's size, at once (set by the view): iOS hands the
  /// layer back from Picture in Picture at the size it had in the window (the whole screen), and it
  /// showed over chat that big for half a second, then shrank into place.
  var refitScreen: (() -> Void)?
  /// The sound, decoded here and played through AVAudioEngine; it's also the clock (see `syncClock`).
  let audio = AudioOutput()
  /// The picture's clock: on the host clock, kept on the sound's (every screen layer runs on it).
  let videoClock: CMTimebase
  /// The speed playing at (0 when held).
  private(set) var speed: Float = 0

  /// The rendition playing (an index into the session's renditions).
  private(set) var rendition: Int
  private(set) var state: State = .starting {
    didSet { if state != oldValue { onState?(state) } }
  }
  var onState: ((State) -> Void)?

  /// A rendition's media playlist, or nil when it couldn't be had.
  private let playlist: @Sendable (Int) async -> String?
  /// From the newest complete segment (it starts with a keyframe): the frames from there up to
  /// the starting point are decoded without being shown (see `startIfReady`).
  private var planner = LiveSegmentPlanner(startBack: 0)
  private var timeline = StreamTimeline()
  private(set) var catchUp: LiveCatchUp
  private var loads: [SegmentLoad] = []
  private lazy var urlSession: URLSession = makeSession()
  private(set) var reconnects = 0

  private func makeSession() -> URLSession { Self.makeSegmentSession(delegate: self) }

  /// The video downloads' session: live video (iOS gives it the Wi-Fi's video priority), nothing
  /// kept on disk (each segment is played once; they went into the app's web cache), no cookies.
  static func makeSegmentSession(delegate: URLSessionDataDelegate) -> URLSession {
    let configuration = URLSessionConfiguration.default
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.networkServiceType = .responsiveAV
    configuration.timeoutIntervalForRequest = 10
    configuration.httpMaximumConnectionsPerHost = 6
    return URLSession(configuration: configuration, delegate: delegate, delegateQueue: .main)
  }

  /// The main player's downloads go over connections kept open from one stream to the next (see
  /// SegmentConnections): a new stream, a channel switch, a restart, didn't pay for new ones
  /// (name lookup, TCP, TLS) before its first video. Set by whoever made the player; multi-view's
  /// tiles keep their own.
  var sharesConnections = false
  private var pollTask: Task<Void, Never>?
  private var ticker: Timer?
  private var running = false

  private var videoFormat: CMVideoFormatDescription?
  private var parameterSets: Data?
  private var audioFormat: CMAudioFormatDescription?
  private var audioConfig: ADTS.Config?
  /// The decoder needs a keyframe first (at the start, and after a gap).
  private var waitingForKeyframe = true
  /// The frames since the last keyframe (see `feedScreen`).
  private var group: [GroupFrame] = []
  /// The screen's layer missed frames in the background and needs bringing up to date.
  private var screenBehind = false
  /// The app's in the background (from the notifications: the application state lags behind
  /// them, and still read "background" while the app was already coming back).
  private var inBackground = UIApplication.shared.applicationState == .background
  private var lifecycleTokens: [NSObjectProtocol] = []
  /// The last few seconds of sound handed over (to refill after an automatic flush).
  private var audioHistory: [(AudioFrame, Int64)] = []
  private var lastAudioTime: Int64?
  private(set) var audioAutoFlushes = 0
  /// Times the sound was put back on the picture (see `syncClock`).
  private(set) var audioResyncs = 0
  /// How far the sound is ahead of the picture (seconds, evened out), while both play.
  private(set) var syncOffset: Double?
  private var lastAudioResync = Date.distantPast
  private var lastHeard: Int64?
  private var playingSince: Date?
  private var startSkipDone = false
  /// Started but not yet shown (see `startIfReady`).
  private(set) var settling = false
  /// The segment being made, before the start: when its frames came in (see `backlogIn`).
  private var liveArrivals: [(at: Date, newest: Int64)] = []
  private var liveSince: Date?
  private var delivery = KestrelEngine.deliveryDelay
  /// When the picture last moved (Picture in Picture opening or closing, the app leaving or coming
  /// back): a stall just after is the move's, not the connection's.
  private var lastScreenChange = Date.distantPast
  private var lastPaceNote = Date.distantPast
  /// The newest video's delay on the way (seconds, learned from the stream's clock).
  var arrivalDelay: Double { delivery }
  /// How long each playlist took to come back, over the last minute.
  private var playlistTimes: [(at: Date, took: Double)] = []
  /// The slowest playlist in the last minute (seconds).
  var slowestPlaylist: Double { playlistTimes.map(\.took).max() ?? 0 }
  /// Latency has been high since then (see `noteIfStuckBehind`), and whether that was logged.
  private var highLatencySince: Date?
  private var highLatencyNoted = false
  private var lastHeardMoved = Date()
  private(set) var lateAudio = 0
  private(set) var audioGaps = 0
  private var lastAudioGapNoted = Date.distantPast
  private(set) var largestAudioGap = 0.0
  private(set) var audioOverlaps = 0
  private var inAudioOverlap = false
  private var lastAudioJumpNote = Date.distantPast
  private var firstVideoTime: Int64?
  private var lastVideoTime: Int64?
  /// The newest sound in hand (nil while the stream has shown none).
  private var newestAudio: Int64?
  private var lastDecodeTime: Int64?
  /// Frame times put on an even rhythm (see FrameGrid).
  private var grid = FrameGrid()
  private var frameLength: Int64 = 3000
  /// Before the clock starts: the frames so far, held until where to start is known (then the
  /// ones before it are decoded but not shown).
  private var heldVideo: [(frame: VideoFrame, pts: Int64, dts: Int64)] = []
  private var heldAudio: [(frame: AudioFrame, pts: Int64)] = []
  /// Playing (the clock runs).
  private(set) var clockRunning = false
  private var stalledSince: Date?
  /// A frame time on the timeline and when it was captured (from the playlist's dates).
  private var anchor: (time: Int64, date: Date)?
  private var paused = false
  private var startedLoading = Date()
  private(set) var stalls = 0
  private(set) var segmentsLoaded = 0
  /// Fragmented MP4 initialization segments, by address (and the ones being fetched).
  private var inits: [String: FMP4Init] = [:]
  private var fetchingInits: Set<String> = []
  // For the stats (what to look at when a stream won't play).
  private(set) var container = "–"
  private(set) var videoFramesQueued = 0
  private(set) var videoFramesHidden = 0
  private(set) var audioFramesQueued = 0
  private(set) var decoderFailures = 0
  private(set) var lastDecoderError: String?
  /// Where it started, behind the newest frame it had (seconds).
  private(set) var startedBehind: Double?
  /// Video is decoded here (VideoToolbox) and the display layer is handed finished pictures, in
  /// the order they're shown. Handing it compressed frames left the picture black on streams with
  /// B-frames (High profile sources), with the layer reporting all was well; decoding ourselves
  /// puts frames in display order and tells us about every frame.
  private var decoder: VTDecompressionSession?
  private var decoderFormat: CMVideoFormatDescription?
  /// Decoded pictures earlier than this aren't shown (they're decoded so later ones can be).
  private var showFrom: Int64 = .min
  private(set) var framesDecoded = 0
  private(set) var framesShown = 0
  private(set) var decodeErrors = 0
  private(set) var lastDecodeStatus: OSStatus = noErr
  private var muted = false
  /// Compressed frames go to the display layer, which decodes them itself: that keeps decoding in
  /// Picture in Picture and the background, where our own decoding session is shut down. If the
  /// layer keeps failing on a stream, decoding moves here (VideoToolbox) for the rest of it.
  private(set) var decodeInLayer = true
  /// Decoding here by request (see `setDecodeHere`), not because the layer kept failing.
  private var decodingHereByRequest = false
  /// Decoding here because the picture held (see `watchPicture`): only until the app leaves.
  private var decodingHereForRescue = false

  /// Back to the layer's own decoding, caught up to the frame playing now: our decoding session
  /// is shut down in the background, and the Picture in Picture window shows the screen's layer
  /// (left decoding here, the window's picture froze).
  private func leaveRescueDecoding(_ why: String) {
    guard decodingHereForRescue, decodingHereByRequest else { return }
    decodingHereForRescue = false
    decodingHereByRequest = false
    decodeInLayer = true
    // (Its pictures still on their way would land on the layer between the layer's own.)
    closeDecoder()
    waitingForKeyframe = false
    screenBehind = true
    ActivityLog.shared.add("Kestrel player: back to the layer's decoding (\(why))")
  }
  /// The channel playing (set by whoever made the player), to remember a layer that held the
  /// picture on it.
  var channelKey: String? {
    didSet { resumeRemembered("as before on this channel") }
  }

  /// Each rendition's height (lines), by variant index (set by whoever made the player), to say
  /// which quality a shared segment is (see SegmentShare).
  var renditionHeights: [Int: Int] = [:]

  /// Channels whose picture the layer held (showing keyframes only) in this run of the app.
  private static var layerHeldOn: Set<String> = []

  /// In the app, every frame is decoded here with VideoToolbox, in order, and the pictures handed
  /// to the screen's layer: the layer's own decoding, left to itself, held the picture (keyframes
  /// only) after a skip in the broadcast or a return from Picture in Picture, and it was only seen
  /// and worked around once frozen. Here a frame that can't be decoded is known at once (and the
  /// next keyframe starts it again). Only Picture in Picture and the background, where the system
  /// lets only the layer decode, go back to the layer's decoding. Set by whoever made the player
  /// (the main player; multi-view's tiles leave it to the layer).
  var decodesHereInApp = false {
    didSet { resumeRemembered("in the app") }
  }

  /// On a channel where the layer has held the picture before, decoding goes back to VideoToolbox
  /// as soon as it can (in the app, not in Picture in Picture or the background, where only the
  /// layer decodes) instead of waiting for the picture to hold again. Handed back to the layer
  /// for Picture in Picture and left there, the picture held again a minute or a few later, every
  /// time (caseoh_, 1080p60: three times in an evening, each after coming back from the window).
  private func resumeRemembered(_ why: String) {
    guard decodeInLayer, let channelKey, decodesHereInApp || Self.layerHeldOn.contains(channelKey), !inBackground,
      !screenInPictureInPicture, UIApplication.shared.applicationState == .active
    else { return }
    setDecodeHere(true)
    // (Only while it's here for this: Picture in Picture and the background hand it back.)
    decodingHereForRescue = decodingHereByRequest
    catchUpHere()
    if decodingHereForRescue {
      ActivityLog.shared.add(
        "Kestrel player: decoding with VideoToolbox (\(why)\(decodesHereInApp ? "" : ": the layer held the picture on this channel earlier"))")
    }
  }

  /// Every decoded picture and when it's shown, while decoding here (multi-view's Picture in
  /// Picture with controls draws all the streams into one picture from these).
  var onPicture: ((CVImageBuffer, CMTime) -> Void)?

  /// Decodes with VideoToolbox here (pictures handed to the screen's layer and `onPicture`)
  /// instead of in the layer, or back. From the next keyframe.
  func setDecodeHere(_ on: Bool) {
    if on, decodeInLayer {
      decodeInLayer = false
      decodingHereByRequest = true
      waitingForKeyframe = true
    } else if !on, decodingHereByRequest {
      decodingHereByRequest = false
      decodingHereForRescue = false
      decodeInLayer = true
      displayLayer.flush()
      waitingForKeyframe = true
    }
  }

  /// The picture on screen now (iOS 17.4 and later), for the picture enhancer to draw from.
  func displayedFrame() -> CVPixelBuffer? {
    guard #available(iOS 17.4, tvOS 17.4, *) else { return nil }
    return displayLayer.sampleBufferRenderer.displayedPixelBuffer()
  }

  /// The stream's clock: what's showing now.
  var clockTime: CMTime { CMTimebaseGetTime(videoClock) }
  private var layerFailures: [Date] = []

  // Quality: the best that plays smoothly (ConnectionFit), unless one is picked by hand.
  /// The renditions, best first.
  let renditions: [Int]
  private var fit: ConnectionFit
  /// Steps down after stalls and back up later (at the start and with Auto); off for a quality
  /// picked by hand.
  private(set) var autoQuality = true
  /// Playing the audio-only rendition: its sound frames stand in for the picture's in the timing
  /// (what's in hand, the start, the live edge), and the picture showing stays as it was.
  private(set) var audioOnly = false

  /// Out of sight, only the sound is coming in (see `restPicture`).
  private(set) var pictureResting = false
  /// The rendition the picture goes back to.
  private var restedRendition = 0
  /// The rendition that's playing, or that the picture goes back to.
  var pictureRendition: Int { pictureResting ? restedRendition : rendition }
  /// Coming back: the segment that's playing (sound only), wanted with its picture.
  private var pictureWanted: Int?
  private var pictureLoad: SegmentLoad?
  /// When it came back in sight, until the picture's there (said in the log).
  private var wokenAt: Date?

  // How the video arrives (for the stats, and to tell bursts from hiccups).
  private var lastArrival: Date?
  private var arrivalGaps: [(at: Date, gap: Double)] = []
  /// The longest wait between pieces of a segment still being made, in the last minute.
  var longestArrivalGap: Double {
    arrivalGaps.filter { Date().timeIntervalSince($0.at) < 60 }.map(\.gap).max() ?? 0
  }
  /// The longest wait at a segment's end, in the last minute (its frames all in, the download
  /// not yet closed, the next one's frames waiting).
  private var handoffWaits: [(at: Date, wait: Double)] = []
  var longestHandoffWait: Double {
    handoffWaits.filter { Date().timeIntervalSince($0.at) < 60 }.map(\.wait).max() ?? 0
  }

  /// The main thread held up (this player's network, unpacking and timing all run on it): ticks
  /// due every quarter second that came late, and by how much.
  private var holdUps: [(at: Date, length: Double)] = []
  var longestHoldUp: Double {
    holdUps.filter { Date().timeIntervalSince($0.at) < 60 }.map(\.length).max() ?? 0
  }
  private var lastTick = Date()
  /// When the app was last not active (Control Center, a notification pulled down, an alert).
  private var lastInactive = Date.distantPast
  /// When the app last went to or came back from the background (Picture in Picture included).
  private var lifecycleChangedAt = Date.distantPast

  static let clock: Int32 = 90_000
  /// The fastest it plays (the sound pitch-corrected).
  static let maxRate: Float = 1.2

  /// - Parameters:
  ///   - renditions: the session's video renditions, best first (for stepping down and up).
  ///   - auto: steps down when the connection can't keep up (off: `rendition` stays).
  init(
    rendition: Int, renditions: [Int], auto: Bool = true, startMargin: Double? = nil,
    playlist: @escaping @Sendable (Int) async -> String?
  ) {
    self.rendition = rendition
    self.renditions = renditions
    self.playlist = playlist
    autoQuality = auto
    fit = ConnectionFit(count: renditions.count)
    // Video arrives over HTTP in bursts, so the buffer reading dips a few tenths between them:
    // those aren't hiccups to keep a margin for (counted, they raised it to over a second).
    catchUp = LiveCatchUp(targetBuffer: startMargin, noise: 0.35)
    var timebase: CMTimebase?
    CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase)
    videoClock = timebase!
    super.init()
    let center = NotificationCenter.default
    lifecycleTokens.append(
      center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.inBackground = true
          self?.leaveRescueDecoding("app in the background")
          self?.lastScreenChange = Date()
          self?.lifecycleChangedAt = Date()
        }
      })
    lifecycleTokens.append(
      center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.enteringForeground() }
      })
    lifecycleTokens.append(
      center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.lastInactive = Date() }
      })
    lifecycleTokens.append(
      center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        // (Back from Control Center or the like: the timer's gap meanwhile isn't a hold-up.)
        MainActor.assumeIsolated { self?.lastInactive = Date() }
      })
    lifecycleTokens.append(
      center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        // Decoding is allowed again from here: catch up now if it couldn't before.
        MainActor.assumeIsolated {
          self?.enteringForeground()
          self?.resumeRemembered("back in the app")
        }
      })
    displayLayer.videoGravity = .resizeAspect
    displayLayer.controlTimebase = videoClock
    CMTimebaseSetRate(videoClock, rate: 0)
    // The system stopped the sound and it started again: what's still to come goes back in.
    audio.onReset = { [weak self] in self?.refillAudio() }
  }

  // MARK: Lifecycle

  func start() {
    guard !running else { return }
    running = true
    paused = false
    state = .starting
    startedLoading = Date()
    pollTask = Task { [weak self] in await self?.poll() }
    ticker = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
  }

  /// - Parameter keepPicture: the frame showing stays up (a pause, a restart): only queued frames
  ///   go. Emptied, a pause turned the player black instead of holding the paused frame, and every
  ///   restart showed black until the new start's first frame.
  func stop(keepPicture: Bool = false) {
    running = false
    pollTask?.cancel()
    pollTask = nil
    ticker?.invalidate()
    ticker = nil
    for load in loads { load.task?.cancel() }
    loads = []
    dropPictureLoad()
    setSpeed(0)
    if keepPicture {
      displayLayer.flush()
    } else {
      displayLayer.flushAndRemoveImage()
    }
    windowLayer?.flush()
    windowWaits = true
    if !keepPicture { dropAwayStill() }
    retireOldLayer(force: true)
    group = []
    audio.flush()
    audioHistory = []
    lastAudioTime = nil
    inAudioOverlap = false
    closeDecoder()
  }

  /// For good: the downloads' session is let go (it holds its delegate, this engine, until then).
  func shutDown() {
    stop()
    lifecycleTokens.forEach(NotificationCenter.default.removeObserver)
    lifecycleTokens = []
    if handbackCover != nil {
      handbackCover = nil
      onScreenLayers?()
    }
    if let transfer { VTPixelTransferSessionInvalidate(transfer) }
    transfer = nil
    if !sharesConnections { urlSession.invalidateAndCancel() }
    describeScreen = nil
    refitScreen = nil
    pinWindowSpot = nil
    onScreenLayers = nil
    onScreenLayerReplaced = nil
  }

  /// Starts over at the live edge (after a pause, a long dropout, a failure).
  func restart() {
    stop(keepPicture: true)
    // (A start needs the picture: it's rested again after.)
    if pictureResting {
      pictureResting = false
      rendition = restedRendition
    }
    // (Whole segments: one more back, to have a segment's worth on top of the margin.)
    planner = LiveSegmentPlanner(startBack: wholeSegments ? 1 : 0)
    aheadHistory = []
    paceHistory = []
    slowSince = nil
    timeline = StreamTimeline()
    heldVideo = []
    heldAudio = []
    liveArrivals = []
    liveSince = nil
    startSkipDone = false
    leastAhead = .infinity
    settling = false
    lastDecodeTime = nil
    grid.reset()
    decodeClock.reset()
    videoFormat = nil
    parameterSets = nil
    audioFormat = nil
    audioConfig = nil
    waitingForKeyframe = true
    firstVideoTime = nil
    lastVideoTime = nil
    newestAudio = nil
    clockRunning = false
    stalledSince = nil
    anchor = nil
    catchUp.restart()
    start()
  }

  func setPaused(_ pause: Bool) {
    guard pause != paused else { return }
    if pause {
      paused = true
      stop(keepPicture: true)
    } else {
      // A live stream resumes at live.
      restart()
    }
  }

  /// Another rendition: from the next segment on (Twitch's renditions share their timeline).
  /// Picked by hand, it stays (no stepping down). `forSize`: lower because the picture is small
  /// (the mini player, a multi-view tile), not because the connection couldn't carry it: what the
  /// stream taught about its hiccups is kept. (Forgotten, every trip to the mini player and back
  /// put the margin back to the least, and the switch back up then stalled.)
  func setRendition(_ index: Int, byHand: Bool = true, forSize: Bool = false) {
    if byHand { autoQuality = false }
    if pictureResting {
      restedRendition = index
      return
    }
    guard index != rendition else { return }
    // (Best first: further along the list is lower.)
    let lowered = (renditions.firstIndex(of: index) ?? 0) > (renditions.firstIndex(of: rendition) ?? 0)
    rendition = index
    catchUp.qualityChanged(lowered: lowered && !forSize)
  }

  /// The best Auto may play, as a place in `renditions` (multi-view: no sharper than the picture
  /// is shown). Auto's own steps stay at or below it (they used to step straight past it: six
  /// tiles each "trying the better quality again" at 1080p flooded the connection).
  private var capPosition: Int?

  func setCap(_ rendition: Int?) {
    let newCap = rendition.flatMap { renditions.firstIndex(of: $0) }
    // What Auto had learned before the first cap comes back when the cap goes (the mini player
    // opened full size again). Left at the cap's step, with no try at better for good, Auto stayed
    // at 480p after the mini player for the rest of the stream on a good connection.
    if capPosition == nil, newCap != nil { fitBeforeCap = fit }
    capPosition = newCap
    // Auto's steps count from the cap (a step down from above it would change nothing; a cap
    // raised for a bigger picture is taken at once).
    if let capPosition {
      fit.start(at: capPosition, tryAfter: 1e9)
    } else if let saved = fitBeforeCap {
      fit = saved
      fitBeforeCap = nil
    }
    if autoQuality { applyFit() }
  }

  /// Auto as it was before the cap (see `setCap`).
  private var fitBeforeCap: ConnectionFit?

  /// Plays what Auto has settled on, within the cap.
  private func applyFit() {
    guard !renditions.isEmpty else { return }
    let position = min(renditions.count - 1, max(fit.step, capPosition ?? 0))
    setRendition(renditions[position], byHand: false)
  }

  /// What's being done about an ad (see LowLatencySession): while one's on, nothing is learned from how
  /// the stream arrives, and its playlists don't count toward "not low latency".
  private(set) var ads: AdState = .none
  private var inAdBreak: Bool { ads != .none && ads != .skipped }
  /// When an ad was last about: what's listed ended at one, or one was found.
  private var adNear = Date.distantPast
  /// Woken by it, the playlist is looked at at once (the session's: a copy came in).
  var news: StreamNews?
  /// Told when a segment says it's an ad's before the playlist does.
  var onAdSeen: (() -> Void)?
  /// Twitch sends this account no ads here: what a segment says about itself isn't gone by.
  var ignoresAds = false

  func setAds(_ state: AdState) {
    guard state != ads else { return }
    let (before, was) = (ads, inAdBreak)
    ads = state
    // The video now comes from elsewhere (a copy standing in, or back from it): for a few seconds, a
    // stall isn't the connection's (no lower quality, no bigger margin).
    func replaced(_ state: AdState) -> Bool { if case .replaced = state { return true } else { return false } }
    if replaced(before) != replaced(state) {
      sourceChangedAt = Date()
      catchUp.quiet(for: Self.sourceChangeGrace)
    }
    audio.staysOn = inAdBreak
    guard inAdBreak != was else { return }
    if inAdBreak {
      catchUp.pauseLearning()
      playlistsWithoutPrefetch = 0
    } else {
      catchUp.resumeLearning()
      // (The surplus shows once Twitch's own segments are coming in: looked for for a few seconds.)
      jumpAfterAdUntil = Date().addingTimeInterval(12)
    }
  }

  private var sourceChangedAt = Date.distantPast
  static let sourceChangeGrace: TimeInterval = 10

  /// The least to keep in hand on this connection (cellular: more, see NetworkWatch).
  func setMarginFloor(_ value: Double) {
    catchUp.setFloor(value)
  }

  /// Auto, starting `steps` qualities down from the best (on cellular), trying better once it's
  /// played smoothly a while.
  func startLower(steps: Int) {
    guard autoQuality, steps > 0, !renditions.isEmpty else { return }
    fit.start(at: steps)
    applyFit()
  }

  /// Auto: the best quality that plays smoothly.
  /// The sound alone, from the audio-only rendition (`index`): a fresh start at live with it, the
  /// last picture left up. (Auto never steps into or out of it.)
  func playAudioOnly(rendition index: Int) {
    guard !audioOnly || index != rendition else { return }
    audioOnly = true
    autoQuality = false
    rendition = index
    restart()
  }

  /// Back to the picture, at `index` (nil: Auto), from a fresh start at live.
  func leaveAudioOnly(rendition index: Int?) {
    guard audioOnly else { return }
    audioOnly = false
    if let index {
      autoQuality = false
      rendition = index
    } else {
      autoQuality = true
      applyFit()
    }
    restart()
  }

  /// Out of sight (the phone locked, the app away with no window): from the next segment on, only the
  /// sound comes in, from the audio-only rendition (`audio`). All of the video was still fetched, about
  /// 3 GB an hour, for nobody. Every rendition carries the same sound at the same times, so it plays
  /// straight on.
  func restPicture(on audio: Int) {
    guard running, clockRunning, !settling, stalledSince == nil, !audioOnly, !pictureResting, !inAdBreak else { return }
    pictureResting = true
    restedRendition = rendition
    rendition = audio
    catchUp.quiet(for: 10)
    ActivityLog.shared.add("Kestrel player: out of sight, so only the sound comes in")
  }

  /// Back in sight: the picture again. The segments not begun yet are asked for again with it, and the
  /// one playing (sound only) is fetched once more for its picture: waiting for the next one left the
  /// screen without one for up to two segments.
  func wakePicture() {
    guard pictureResting else { return }
    pictureResting = false
    rendition = restedRendition
    guard running else { return }
    wokenAt = Date()
    catchUp.quiet(for: 10)
    waitingForKeyframe = true
    group = []
    timeline.restedPicture()
    pictureWanted = loads.first { $0.soundOnly && $0.received > 0 }?.planned.sequence
    if let index = loads.firstIndex(where: { $0.soundOnly && $0.received == 0 }) {
      planner.goBack(to: loads[index].planned.sequence)
      for load in loads[index...] { load.task?.cancel() }
      loads.removeSubrange(index...)
    }
    news?.tell()
  }

  private func dropPictureLoad() {
    pictureLoad?.task?.cancel()
    pictureLoad = nil
    pictureWanted = nil
  }

  /// The picture of the segment playing, as it comes in: what's past is decoded out of sight.
  private func handPicture() {
    guard let load = pictureLoad else { return }
    for frame in load.takeFrames() {
      guard clockRunning, case .video(let video) = frame else { continue }
      hand(frame, from: load, hidden: timeline.place(video.pts) < now - frameLength)
    }
  }

  func setAuto() {
    autoQuality = true
    fit = ConnectionFit(count: renditions.count)
    if capPosition != nil { fitBeforeCap = fit }
    if let capPosition { fit.start(at: capPosition, tryAfter: 1e9) }
    applyFit()
  }

  func setMuted(_ mute: Bool) {
    muted = mute
    audio.setMuted(mute || settling)
  }

  func setVolume(_ volume: Float) {
    audio.setVolume(volume)
  }

  // MARK: Readings

  /// Where playback is, on the timeline (90 kHz).
  private var now: Int64 { Int64(CMTimebaseGetTime(videoClock).convertScale(Self.clock, method: .default).value) }

  /// Seconds of video in hand ahead of what's showing.
  var bufferAhead: Double? {
    guard let playable = newestPlayable else { return nil }
    let ahead = clockRunning ? Double(playable - now) : Double(playable - (firstVideoTime ?? playable))
    return max(0, ahead / Double(Self.clock))
  }

  /// The end of what can play: picture and sound both in hand. In fragmented MP4 a chunk's sound
  /// can come in well after its picture; counting the picture alone, playback ran into sound that
  /// hadn't arrived (silence, then a stall), and started too close to it.
  private var newestPlayable: Int64? {
    guard let last = lastVideoTime else { return nil }
    let video = last + frameLength
    // (Sound that's stopped coming altogether, seconds behind, isn't waited for.)
    guard let audio = newestAudio, video - audio < 4 * Int64(Self.clock) else { return video }
    return min(video, audio)
  }

  /// Seconds behind live: now, less when the frame showing was captured.
  /// How far from live it plays: what's in hand ahead of the picture (on average: video comes in
  /// pieces) plus how long the newest video takes to get here. Both measured here; the stream's
  /// own clock (some channels have it seconds off) only nudges the second, within sense.
  var latency: Double? {
    guard clockRunning, let ahead = bufferAhead else { return nil }
    // (Whole segments: steered by the low point, so half a segment more is in hand on average.)
    return (catchUp.level ?? ahead) + (deliversWhole ? Self.segmentLength / 2 : 0) + delivery
  }

  /// By the stream's own clock, unclamped (a channel whose clock runs ahead reads below zero).
  private var streamClockLatency: Double? {
    guard clockRunning, let anchor else { return nil }
    let shown = anchor.date.addingTimeInterval(Double(now - anchor.time) / Double(Self.clock))
    let value = Date().timeIntervalSince(shown)
    return value.isFinite ? value : nil
  }


  /// How far the stream's timestamps are off, when they're clearly off: checked once a few
  /// seconds in, against what's in hand (the player is never much further behind live than that
  /// plus a second or two on the way).
  /// The newest video's delay on the way, learned slowly from the stream's clock where it makes
  /// sense (0.2 to 4 s), else left at the usual.
  private func learnDelivery(ahead: Double) {
    // (Not during an ad break: the stream comes another way then, and its delay isn't this one's.)
    guard !inAdBreak, let raw = streamClockLatency, let since = playingSince, Date().timeIntervalSince(since) > 2 else { return }
    let seen = raw - ahead
    guard seen > 0.2, seen < 4 else { return }
    delivery += (seen - delivery) * 0.03
  }

  /// Latency stuck high (3 s or more for half a minute, playing, outside ad breaks): one line in
  /// the activity log saying which part it is. Reopening a stream stuck like that brought it back
  /// to 1–2 s; what was behind (the video held here, or the video arriving late, and the
  /// playlists) wasn't known, so nothing's done about it yet.
  private func noteIfStuckBehind(ahead: Double) {
    guard let latency, !inAdBreak, stalledSince == nil else {
      highLatencySince = nil
      return
    }
    if latency < 2.5 {
      highLatencySince = nil
      highLatencyNoted = false
      return
    }
    guard latency >= 3 else { return }
    let since = highLatencySince ?? Date()
    highLatencySince = since
    guard !highLatencyNoted, Date().timeIntervalSince(since) > 30 else { return }
    highLatencyNoted = true
    ActivityLog.shared.add(
      String(
        format: "Kestrel player: %.1f s behind for half a minute: %.2f s in hand (margin %.1f s, speed %.2f×), video arriving %.1f s late, slowest playlist %.1f s, %@%@",
        latency, ahead, catchUp.targetBuffer, speed, delivery, slowestPlaylist,
        latestHasPrefetch ? "segments as they're made" : "whole segments", wholeSegments ? " (not low latency)" : ""))
  }

  /// How far behind the broadcast the newest video usually arrives (Twitch low latency).
  static let deliveryDelay = 0.8

  var rate: Float { speed }

  // MARK: Playlist

  /// The stream's video comes in whole segments (see `poll`): what's in hand jumps up by a
  /// segment each time one is listed and runs down in between. Steered by the low point of that
  /// (`trough`), not the reading of the moment: steered by the moment, every run-down looked like
  /// a hiccup, the margin kept growing and the stream drifted further and further behind.
  private(set) var wholeSegments = false
  /// Video is coming in whole segments right now: a channel not on low latency, or a low-latency one
  /// during an ad break (its prefetch hints are held back then, so an ad can't flash on screen).
  /// Steered for that meanwhile: a segment's worth more in hand, by the low point (it stalled
  /// between segments and learned a bigger margin, every break).
  private var deliversWhole: Bool { wholeSegments || (inAdBreak && !latestHasPrefetch) }
  private var latestHasPrefetch = true

  /// This stream has shown prefetch hints (it's on low latency), and playlists in a row without.
  private var prefetchSeen = false
  private var playlistsWithoutPrefetch = 0
  /// One segment's worth (Twitch's are two seconds).
  static let segmentLength = 2.0

  /// When new segments last showed up in the playlist, and how far apart they come (learned).
  private var lastNewSegmentAt: Date?
  private var segmentInterval: Double?

  private func noteNewSegments() {
    let now = Date()
    if let last = lastNewSegmentAt {
      let gap = now.timeIntervalSince(last)
      // (Not across a pause: an ad break, the app away.)
      if gap > 0.3, gap < 8 { segmentInterval = segmentInterval.map { $0 * 0.8 + gap * 0.2 } ?? gap }
    }
    lastNewSegmentAt = now
  }

  /// How long until the playlist is asked for again. With Twitch's low latency the next two
  /// segments are listed ahead, so the playlist only needs reading about three times a segment.
  /// Without it (a channel not on low latency, or Twitch leaving the hints out around an ad), a
  /// new segment can only be started once it's listed: then it's asked for again just before the
  /// next one is due, by how far apart they've been coming, and often once it's overdue (a fixed
  /// 0.7 s found each one up to 0.7 s late, video the player then didn't have).
  private func nextPollDelay() -> Double {
    let interval = segmentInterval ?? Self.segmentLength
    guard wholeSegments || !latestHasPrefetch, let last = lastNewSegmentAt else {
      return min(1, max(0.4, interval / 3))
    }
    let due = interval - Date().timeIntervalSince(last)
    return due > 0.6 ? min(1, due - 0.3) : 0.25
  }
  private var aheadHistory: [(at: Date, ahead: Double)] = []

  /// The least in hand over the last few seconds (longer than the gap between segments).
  private func trough(_ ahead: Double) -> Double {
    let now = Date()
    aheadHistory.append((now, ahead))
    aheadHistory.removeAll { now.timeIntervalSince($0.at) > 3 }
    return aheadHistory.map(\.ahead).min() ?? ahead
  }

  private func poll() async {
    while running, !Task.isCancelled {
      let seen = news?.count ?? 0
      let asked = Date()
      let resting = pictureResting
      let fetched = await playlist(rendition)
      // (Asked for before the picture was rested, or woken: it's the wrong one's now.)
      if resting != pictureResting { continue }
      if fetched != nil {
        playlistTimes.append((Date(), Date().timeIntervalSince(asked)))
        playlistTimes.removeAll { Date().timeIntervalSince($0.at) > 60 }
      }
      if let text = fetched, running {
        // No prefetch hints: a channel not on Twitch's low latency. Its video comes two seconds at
        // a time, once each segment is finished. A low-latency channel's playlist can lack them
        // too, for a while (an ad break, served without them on purpose; a moment of Twitch's):
        // judged by one playlist, a low-latency stream was taken for one that isn't and started
        // further back, keeping more in hand. So only a channel that hasn't shown any in this
        // session, over four playlists in a row (about three seconds), counts as not low latency.
        // (Where an ad begins, what's listed ends early: that says nothing about the channel.)
        let cut = text.holds(LowLatencyPlaylist.cutTag)
        let prefetch = text.holds("#EXT-X-TWITCH-PREFETCH:")
        if cut || inAdBreak { adNear = Date() }
        if text.holds("#EXTINF"), !cut { latestHasPrefetch = prefetch }
        if prefetch {
          prefetchSeen = true
          playlistsWithoutPrefetch = 0
          wholeSegments = false
        } else if text.holds("#EXTINF"), !inAdBreak, !cut {
          playlistsWithoutPrefetch += 1
          if !prefetchSeen, playlistsWithoutPrefetch >= 4 { wholeSegments = true }
        }
        let dry = (!clockRunning || stalledSince != nil) && loads.isEmpty && Date().timeIntervalSince(adNear) < 10
        let planned = planner.plan(text, dry: dry)
        for segment in planned { begin(segment) }
        if !planned.isEmpty { noteNewSegments() }
        if let wanted = pictureWanted {
          pictureWanted = nil
          if loads.contains(where: { $0.soundOnly && $0.planned.sequence == wanted }), let found = LiveSegmentPlanner.segment(wanted, in: text) {
            let load = SegmentLoad(planned: found)
            load.rendition = rendition
            load.timed = true
            pictureLoad = load
            request(load)
          }
        }
      }
      // (Sooner while there's an ad about, and at once when a copy without it has come in.)
      let wait = Date().timeIntervalSince(adNear) < 0.5 ? 0.3 : nextPollDelay()
      if let news { await news.rest(seen: seen, upTo: wait) } else { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
    }
  }

  private func begin(_ planned: LiveSegmentPlanner.Planned) {
    guard URL(string: planned.uri) != nil else { return }
    let load = SegmentLoad(planned: planned)
    load.rendition = rendition
    load.soundOnly = pictureResting
    // (A recording of this channel can take it instead of downloading it again.)
    if planned.mapURI == nil, !load.soundOnly, let channelKey, SegmentShare.shared.wants(channelKey) { load.shareBytes = Data() }
    loads.append(load)
    request(load)
  }

  private func request(_ load: SegmentLoad) {
    guard let url = URL(string: load.planned.uri) else { return }
    var request = URLRequest(url: url)
    request.setValue(Browser.userAgent, forHTTPHeaderField: "User-Agent")
    // Part-way in already: just the rest.
    if load.received > 0 {
      request.setValue("bytes=\(load.received)-", forHTTPHeaderField: "Range")
      load.skip = load.received
    }
    let task = sharesConnections ? SegmentConnections.shared.dataTask(request, for: self) : urlSession.dataTask(with: request)
    // (First on the connection: before a recording downloading at the same time, say.)
    task.priority = URLSessionTask.highPriority
    load.task = task
    load.requestedAt = Date()
    task.resume()
  }

  /// The segment due next stuck (nothing from it for two seconds) while the ones after it come in,
  /// with the video about to run out: asked for again (the rest of it, if part came in), and after
  /// two tries, gone on without. It waited out the full time limit before, ten seconds with the
  /// picture frozen, then the segments that had piled up behind it were skipped through.
  private func refetchStuckFront() {
    guard loads.count > 1, let front = loads.first, !front.finished, !front.handedOver, let asked = front.requestedAt else { return }
    let now = Date()
    let frontLast = max(front.lastArrival ?? asked, asked)
    // (Stuck: quiet for longer than nearly any pause between pieces on this connection; two
    // seconds until that's known.)
    guard now.timeIntervalSince(frontLast) > chunkGaps.late(floor: 1, ceiling: 3, initial: 2),
      loads.dropFirst().contains(where: { ($0.lastArrival ?? .distantPast) > frontLast }),
      stalledSince != nil || (clockRunning && (bufferAhead ?? 0) < 0.6)
    else { return }
    if front.retries >= 2 {
      front.task?.cancel()
      front.task = nil
      // (Its end never came: the frame part-way in is left out, as at any cut.)
      front.add(front.demuxer?.flush(dropPartialVideo: true) ?? [])
      front.failed = true
      front.finished = true
      ActivityLog.shared.add("Kestrel player: segment \(front.planned.sequence) still stuck; going on without the rest of it")
      pump()
      return
    }
    front.retries += 1
    let stale = front.task
    request(front)
    stale?.cancel()
    ActivityLog.shared.add(
      String(
        format: "Kestrel player: segment %d stuck (%@) while the next ones came in; asked for it again",
        front.planned.sequence, front.received > 0 ? "\(front.received / 1024) KB in" : "nothing in"))
  }

  private var lastReconnect = Date.distantPast
  /// The pauses between pieces of a download as they come (see `refetchStuckFront`,
  /// `reconnectIfStuck`): what counts as stuck is learned from this connection, not fixed.
  private let chunkGaps = ResponseTimer()

  /// The phone moved to another connection (Wi-Fi to cellular, onto another network): the
  /// connections to Twitch's video server went with the old one, so new ones at once, and what's
  /// still coming asked for again on them (the rest of it, for one part-way in). It waited for
  /// them to go quiet for a few seconds first, the picture frozen meanwhile.
  func connectionMoved() {
    guard running else { return }
    var old: URLSession?
    if sharesConnections {
      SegmentConnections.shared.renew()
    } else {
      old = urlSession
      urlSession = makeSession()
    }
    let unfinished = loads.filter { !$0.finished && !$0.handedOver }
    for load in unfinished {
      let stale = load.task
      request(load)
      stale?.cancel()
    }
    old?.invalidateAndCancel()
    lastReconnect = Date()
    if !unfinished.isEmpty {
      ActivityLog.shared.add("Kestrel player: connection changed; \(unfinished.count) downloads moved onto new connections")
    }
  }

  /// The downloads share a few connections to Twitch's video server, and one can go dead without
  /// closing (the Wi-Fi dropping packets for a moment, a router forgetting it): every segment on it
  /// then waits out the full time limit, and they failed together ten or more seconds later (20
  /// at once in one log, the picture frozen meanwhile). Once nothing has come in on any of them
  /// for a few seconds while a segment that's due waits, the ones not started are asked for again
  /// on fresh connections.
  private func reconnectIfStuck() {
    let now = Date()
    guard now.timeIntervalSince(lastReconnect) > 8, let first = loads.first, !first.finished,
      let asked = first.requestedAt, now.timeIntervalSince(asked) > 3
    else { return }
    let quietFor = now.timeIntervalSince(max(lastArrival ?? asked, asked))
    // (Not while the margin holds: the segment being made is meant to trickle.)
    let due = !clockRunning || (bufferAhead ?? 0) < 0.4
    let waiting = loads.filter { !$0.finished && $0.received == 0 }
    guard quietFor > chunkGaps.late(floor: 2, ceiling: 5, initial: 3), due, !waiting.isEmpty else { return }
    lastReconnect = now
    reconnects += 1
    // (Shared: the shared ones are made again; the old close once what's on them is done.)
    var old: URLSession?
    if sharesConnections {
      SegmentConnections.shared.renew()
    } else {
      old = urlSession
      urlSession = makeSession()
    }
    for load in waiting {
      // Not started yet: asked for again on the new connections.
      let stale = load.task
      request(load)
      stale?.cancel()
    }
    // One part-way in carries on where it is (the stream itself may have paused: dropping it would
    // lose the rest); the old connections close once it's done.
    old?.finishTasksAndInvalidate()
    ActivityLog.shared.add(String(format: "Kestrel player: nothing came in for %.0f s; new connection (%d segments asked for again)", quietFor, waiting.count))
    pump()
  }

  // MARK: Frames, in segment order

  /// Hands over the frames that can go now: all of the first segment's so far, then the next
  /// segment's once the first is complete (a later segment's frames wait their turn).
  private func pump() {
    lookForAds()
    if !clockRunning { skipToLiveSegment() }
    while let first = loads.first {
      for frame in first.takeFrames() { enqueue(frame, from: first) }
      if !first.finished, first.repeats != nil, !first.planned.live, let start = first.demuxer?.transportStart?.video,
        timeline.hadAll(from: start, seconds: first.planned.duration)
      {
        // All of it's been played already, from another copy: no need to wait for the rest.
        first.finished = true
        first.handedOver = true
        first.task?.cancel()
      }
      if !first.finished, loads.count > 1, readyToHandOver(first, to: loads[1]) {
        // Its frames are all in (it's gone quiet and the next one's frames have started): go on
        // without waiting for its download to close, which can come a while later.
        if let quiet = first.lastArrival {
          handoffWaits.append((Date(), Date().timeIntervalSince(quiet)))
          if handoffWaits.count > 200 { handoffWaits.removeFirst(100) }
        }
        let joined = first.demuxer?.transportReach.flatMap { reach in
          loads[1].demuxer?.transportStart.flatMap { SegmentDemuxer.joins(end: reach, next: $0, frame: frameLength) }
        } ?? false
        // Even joining up, the last frame can still be on its way (its start in, the rest not:
        // -12909 after a handover with everything else in order); kept only if its last packet
        // says it's the frame's end.
        first.add(first.demuxer?.flush(dropPartialVideo: true) ?? [])
        if !joined { loads[1].followsCut = true }
        for frame in first.takeFrames() { enqueue(frame, from: first) }
        first.handedOver = true
        first.finished = true
        first.task?.cancel()
      }
      guard first.finished else { break }
      loads.removeFirst()
      segmentsLoaded += 1
      if first.failed {
        // A gap: the decoder starts again from the next keyframe.
        waitingForKeyframe = true
      }
    }
    startIfReady()
  }

  /// A segment that says it's an ad's (Twitch's own label in it), before the playlist does: it and what's
  /// after it are left out before any of it is shown, and those same ones asked for again as soon as
  /// there's a copy that has something else there.
  private func lookForAds() {
    guard !ignoresAds, let index = loads.firstIndex(where: { $0.demuxer?.twitchInfo?.isAd ?? false }) else { return }
    let found = loads[index].planned
    for load in loads[index...] { load.task?.cancel() }
    loads.removeSubrange(index...)
    planner.leaveOut(sequence: found.sequence, uri: found.uri)
    if Date().timeIntervalSince(adNear) > 1 { ActivityLog.shared.add("Kestrel player: left out an ad's segment (by its own label)") }
    adNear = Date()
    onAdSeen?()
  }

  /// Before the start: once the segment being made already holds the margin's worth of video (from
  /// its keyframe), start from it and drop the complete segment before it. That one was only
  /// there for a start just as a new segment began, and waiting for all of it (two seconds of
  /// video, often from a server in Europe through the ad-free route) held up every start.
  private func skipToLiveSegment() {
    guard let liveIndex = loads.firstIndex(where: { $0.planned.live }), liveIndex > 0 else { return }
    var firstKey: Int64?
    var newest: Int64?
    for frame in loads[liveIndex].frames {
      guard case .video(let video) = frame else { continue }
      if firstKey == nil, video.isKeyframe { firstKey = video.pts }
      if firstKey != nil { newest = max(newest ?? video.pts, video.pts) }
    }
    guard let firstKey, let newest else { return }
    let margin = max(catchUp.targetBuffer, 0.5)
    guard Double(newest - firstKey) / Double(Self.clock) >= margin + 0.1 else { return }
    for load in loads[..<liveIndex] { load.task?.cancel() }
    loads.removeFirst(liveIndex)
    // (The jump to it is this skip, not the broadcast's.)
    loads.first?.followsSkip = true
    heldVideo = []
    heldAudio = []
    firstVideoTime = nil
    lastVideoTime = nil
    newestAudio = nil
    ActivityLog.shared.add("Kestrel player: starting from the segment being made (it already had enough video)")
  }

  /// The front segment is complete and the next one's frames are coming in. For MPEG-TS that's
  /// told from the frames themselves: its picture and sound run right up to where the next one's
  /// begin (handed over at once). Handed over after a quarter of a second's quiet alone, the end
  /// of a segment still on its way over a slow or bursty route was dropped when it came: a skip of
  /// 60 to 100 ms in the sound (three to five of its frames) and in the picture, every minute or
  /// two. Not joining up, it's given longer for the rest to come in.
  /// Only the segment being made: a finished one downloading slowly (a weak connection, sharing it
  /// with the next) goes quiet too, with more to come, and going on then cut it off part-way, the
  /// last frame half in: the picture smeared into blocks.
  private func readyToHandOver(_ first: SegmentLoad, to next: SegmentLoad) -> Bool {
    guard first.planned.live, let demuxer = first.demuxer, first.received > 0, let quiet = first.lastArrival, !next.frames.isEmpty else { return false }
    let idle = Date().timeIntervalSince(quiet)
    // (Every quality and every copy carries the same times: joining up says so whichever it's from.)
    let joined = demuxer.transportReach.flatMap { reach in
      next.demuxer?.transportStart.flatMap { SegmentDemuxer.joins(end: reach, next: $0, frame: frameLength) }
    }
    if joined == true { return idle > 0.05 }
    // The next one at another quality: its frames coming in says nothing about this one's end.
    // Twitch's own quality (the source) is made before the others (transcoded from it, half a
    // second or so behind), so after a switch up the next segment's frames came in while this
    // one still had half a second to come, and it was cut short: a skip in the picture and sound
    // at every step up (and a frame or two that didn't decode, in the simulator soak). Its end is
    // waited for unless it goes quiet for a long while or the picture is about to run out.
    if next.rendition != first.rendition {
      let inHand = clockRunning ? (bufferAhead ?? 0) : 0
      return idle > 2 || (idle > 0.25 && inHand < Self.handOverReserve)
    }
    // (Only when it's stuck while the next one comes in. With nothing coming in at all, it's the
    // connection having a moment, and the rest of it is on its way.)
    let alone = idle > 0.9 || (next.lastArrival.map { $0.timeIntervalSince(quiet) > 0.2 } ?? false)
    // (A jump in the timeline between them: they can't join up.)
    if joined == nil || next.planned.discontinuity { return idle > 0.25 && alone }
    // Not joining up: waited for while there's plenty in hand, never into a stall. (The next
    // segment's frames don't count toward what's in hand until it's handed over: waiting the full
    // 0.8 s with about a second in hand ran it dry.) A small skip beats a stall.
    let inHand = clockRunning ? (bufferAhead ?? 0) : 0
    return idle > handOverWait || (idle > 0.25 && inHand < Self.handOverReserve && alone)
  }

  /// The longest a segment that doesn't yet join up with the next one is waited for (its end may
  /// never come: a dropped connection, a gap in the stream itself): the usual quiet between pieces
  /// of video on this connection, with room for its spread. A fixed 0.8 s cut the end off the
  /// segment being made on a route whose pieces come a second apart: a skip in the picture and
  /// sound, and a half-received last frame that didn't decode, every few seconds.
  /// (The pieces of a single download come milliseconds apart, so the connection's gaps alone
  /// learned 0.6 s; the segment being made pauses for longer between its frames: its longest
  /// pause lately counts too.)
  private var handOverWait: TimeInterval {
    min(max(chunkGaps.late(floor: 0.6, ceiling: 1.6, initial: 0.8), longestArrivalGap * 1.2), 1.6)
  }
  /// The least kept in hand while waiting.
  static let handOverReserve: Double = 0.5

  private func enqueue(_ frame: DemuxedFrame, from load: SegmentLoad) {
    if !load.timed {
      load.timed = true
      load.startPTS = frame.pts
      // (It has its own picture, from its keyframe on: what's left of the one before isn't needed.)
      if !load.soundOnly, pictureLoad != nil {
        if pictureLoad?.finished != true { waitingForKeyframe = true }
        dropPictureLoad()
      }
      let isVideo: Bool
      if case .video = frame { isVideo = true } else { isVideo = false }
      let seamsBefore = timeline.unmarkedSeams
      let join = timeline.beginSegment(firstPTS: frame.pts, isVideo: isVideo, discontinuity: load.planned.discontinuity, live: true)
      switch join {
      case .follows: break
      case .again:
        load.repeats = RepeatFilter()
        ActivityLog.shared.add("Kestrel player: segment \(load.planned.sequence) begins with what's been played already; that's left out")
      case .joined(let off):
        waitingForKeyframe = true
        // (A jump in the live stream the playlist didn't mark.)
        if load.followsSkip {
          // The start's own skip to the segment being made: nothing to say.
        } else if load.followsCut {
          // The jump is the end of the segment before, cut short here (it didn't all come in
          // time), not the broadcast: said now and then, and not counted against the streamer.
          cutsSinceSaid += 1
          if Date().timeIntervalSince(cutSaidAt) > 60 {
            ActivityLog.shared.add(
              "Kestrel player: the end of the segment being made didn't come in time, went on without it (\(cutsSinceSaid) since last noted here; waits up to \(String(format: "%.1f", handOverWait)) s)")
            cutSaidAt = Date()
            cutsSinceSaid = 0
          }
        } else {
          ActivityLog.shared.add(
            String(format: "Kestrel player: segment %d doesn't follow on (%+.2f s); joined on", load.planned.sequence, Double(off) / Double(Self.clock)))
          if timeline.unmarkedSeams > seamsBefore, load.planned.live, Date().timeIntervalSince(adNear) > 10 { streamSkipped() }
        }
      }
    }
    guard load.repeats != nil else {
      hand(frame, from: load)
      return
    }
    for (kept, hidden) in load.repeats!.pass(frame, on: timeline) { hand(kept, from: load, hidden: hidden) }
  }

  /// When a frame `pts` into a segment was broadcast.
  private func broadcastDate(of pts: Int64, in load: SegmentLoad) -> Date? {
    load.planned.programDate?.addingTimeInterval(max(0, min(Double(pts - (load.startPTS ?? pts)) / Double(Self.clock), 10)))
  }

  private func hand(_ frame: DemuxedFrame, from load: SegmentLoad, hidden: Bool = false) {
    switch frame {
    case .video(let video):
      // (Audio only: a picture frame from before the switch isn't shown.)
      if audioOnly { return }
      // After a cut: the frames shown before this segment's first keyframe but decoded after it
      // lean on the end that never came (-12909, a frame of smeared picture): left out.
      // (And anything of it before that keyframe: a segment that doesn't begin on one leans on
      // the missing end just the same.)
      if load.followsCut {
        if load.firstKeyPTS == nil, video.isKeyframe { load.firstKeyPTS = video.pts }
        guard let key = load.firstKeyPTS else { return }
        if !video.isKeyframe, video.pts < key { return }
      }
      let mapped = timeline.map(video.pts, isVideo: true)
      // The decode time moves with it (streams with B-frames decode in another order than they
      // show: each frame has both times, and the decoder needs the decode one).
      let rawDecode = video.dts + (mapped - video.pts)
      // Both on an even rhythm: millisecond-rounded times made frames judder on 120 Hz screens.
      grid.learn(decodeTime: rawDecode)
      let time = grid.snap(mapped)
      // (Only ever forward: see DecodeClock.)
      let decodeTime = decodeClock.next(min(grid.snap(rawDecode), time), presentation: time)
      if !load.dated, let date = broadcastDate(of: video.pts, in: load) {
        load.dated = true
        anchor = (time, date)
      }
      if clockRunning {
        noteFrameContext(video, from: load)
        enqueueVideo(video, pts: time, dts: decodeTime, hidden: hidden)
      } else if video.isKeyframe || !heldVideo.isEmpty {
        heldVideo.append((video, time, decodeTime))
        if firstVideoTime == nil { firstVideoTime = time }
        if lastVideoTime.map({ time > $0 }) ?? true { lastVideoTime = time }
        if load.planned.live, let newest = lastVideoTime {
          // How fast the segment being made comes in (see `backlogIn`).
          let at = Date()
          liveArrivals.append((at, newest))
          liveArrivals.removeAll { at.timeIntervalSince($0.at) > 1.5 }
          if liveSince == nil { liveSince = at }
        }
      }
    case .audio(let audio):
      let time = timeline.map(audio.pts, isVideo: false)
      let length = Int64(1024 * 90_000 / max(audio.config.sampleRate, 8000))
      if newestAudio.map({ time + length > $0 }) ?? true { newestAudio = time + length }
      if audioOnly || load.soundOnly {
        // The sound is all there is: it marks what's in hand and when it was broadcast.
        if !load.dated, let date = broadcastDate(of: audio.pts, in: load) {
          load.dated = true
          anchor = (time, date)
        }
        if firstVideoTime == nil { firstVideoTime = time }
        if lastVideoTime.map({ time > $0 }) ?? true { lastVideoTime = time }
        if !clockRunning, load.planned.live {
          let at = Date()
          liveArrivals.append((at, time))
          liveArrivals.removeAll { at.timeIntervalSince($0.at) > 1.5 }
          if liveSince == nil { liveSince = at }
        }
      }
      if clockRunning {
        // (The first sound after a segment cut short here: its gap is that cut, not the broadcast.)
        let afterOwnCut = (load.followsCut || load.followsSkip) && !load.soundJoined
        load.soundJoined = true
        enqueueAudio(audio, time: time, afterOwnCut: afterOwnCut)
      } else {
        heldAudio.append((audio, time))
      }
    }
  }

  // MARK: Where a frame that didn't decode came from

  /// The frame being handed to the decoder: its segment and what happened around it, said in the
  /// log if it doesn't decode (which segment, which quality, how far after its keyframe, and
  /// whether the segment followed a cut, was asked for again, or began a new quality).
  private var frameContext = ""
  /// Decode times as handed over, only ever forward (see DecodeClock).
  private var decodeClock = DecodeClock()
  private var framesSinceKey = 0
  private var lastContextRendition: Int?
  private var lastContextSequence: Int?
  /// By presentation time, for the decoder's answer (it comes later, on its own).
  private var decodeContexts: [Int64: String] = [:]

  private func noteFrameContext(_ video: VideoFrame, from load: SegmentLoad) {
    framesSinceKey = video.isKeyframe ? 0 : framesSinceKey + 1
    let sequence = load.planned.sequence
    var notes: [String] = []
    if load.followsCut { notes.append("after a segment cut short") }
    if load.followsSkip { notes.append("after the start's skip") }
    if load.retries > 0 { notes.append("asked for again \(load.retries)×") }
    if load.planned.discontinuity { notes.append("marked jump") }
    if let last = lastContextRendition, last != load.rendition, sequence != lastContextSequence { notes.append("first of a new quality") }
    if sequence != lastContextSequence {
      lastContextRendition = load.rendition
      lastContextSequence = sequence
    }
    let quality = renditionHeights[load.rendition].map { "\($0)p" } ?? "rendition \(load.rendition)"
    frameContext = "segment \(sequence) at \(quality), \(video.isKeyframe ? "a keyframe" : "\(framesSinceKey) frames after its keyframe")"
      + (notes.isEmpty ? "" : "; " + notes.joined(separator: ", "))
  }

  private func enqueueVideo(_ frame: VideoFrame, pts time: Int64, dts: Int64, hidden: Bool) {
    // Every frame that arrived counts toward what's in hand, decodable or not: a frame skipped
    // while the picture waits for a keyframe (after the background, a decoder hiccup) isn't the
    // stream running dry. Counted as that, it stalled playback and taught the margin a "hiccup"
    // (2.3 s seen after coming back from Picture in Picture).
    defer {
      if firstVideoTime == nil { firstVideoTime = time }
      if lastVideoTime.map({ time > $0 }) ?? true { lastVideoTime = time }
    }
    if frame.isKeyframe { switchHereIfSkipped() }
    if waitingForKeyframe, !frame.isKeyframe {
      // A frame left out: what's kept since the last keyframe no longer leads up to the frames
      // that follow, so nothing is caught up from it (that decoded the rest of the segment as
      // errors, the picture held up to two seconds): the next keyframe starts it again.
      group = []
      return
    }
    let units = frame.codec == .av1 ? [] : AnnexB.units(frame.data)
    let payload: Data
    switch frame.codec {
    case .av1:
      if let config = frame.av1 {
        let key = config.record + Data([UInt8(config.width >> 8), UInt8(config.width & 0xFF), UInt8(config.height >> 8), UInt8(config.height & 0xFF)])
        if key != parameterSets || videoFormat == nil {
          videoFormat = Self.av1Format(config)
          parameterSets = key
        }
      }
      payload = frame.data
    case .h264:
      // Every parameter set the keyframe carries, not just the first of each (see
      // H264.parameterSetList).
      if frame.isKeyframe, let sets = H264.parameterSetList(units) {
        let key = sets.reduce(Data(), +)
        if key != parameterSets || videoFormat == nil {
          videoFormat = Self.h264Format(sets: sets)
          parameterSets = key
        }
      }
      payload = H264.sample(units)
    case .hevc:
      if frame.isKeyframe, let sets = HEVC.parameterSetList(units) {
        let key = sets.reduce(Data(), +)
        if key != parameterSets || videoFormat == nil {
          videoFormat = Self.hevcFormat(sets: sets)
          parameterSets = key
        }
      }
      payload = HEVC.sample(units)
    }
    guard let format = videoFormat else { return }
    if let last = lastDecodeTime, dts > last, dts - last < 9000 { frameLength = dts - last }
    lastDecodeTime = dts
    let entry = GroupFrame(payload: payload, format: format, pts: time, dts: dts, duration: frameLength, keyframe: frame.isKeyframe)
    feedWindow(entry, hidden: hidden)
    if decodeInLayer {
      // The picture on screen (left alone in the background: it can't decode there, and is
      // brought back up to the frame showing when the app returns).
      let inWindow = screenInWindow || screenInPictureInPicture
      if (inBackground && !inWindow)
        || (UIApplication.shared.applicationState != .active && displayLayer.requiresFlushToResumeDecoding && !inWindow)
      {
        // Not while the app is still coming back and can't decode yet either: catching up then
        // reset the screen with every frame; it catches up once the app is active (see
        // `enteringForeground`).
        waitingForKeyframe = false
        screenBehind = true
      } else if !feedScreen(entry, hidden: hidden) {
        // (Left out: see the top.)
        group = []
        waitingForKeyframe = true
        return
      }
    } else {
      guard let session = decoderSession(for: format), let sample = entry.sample(hidden: false) else {
        waitingForKeyframe = true
        group = []
        if decodingHereByRequest {
          // (VideoToolbox can't take this stream here, e.g. AV1: back to the layer.)
          decodingHereByRequest = false
          decodeInLayer = true
          ActivityLog.shared.add("Kestrel player: can't decode this stream here; left to the layer")
        }
        return
      }
      waitingForKeyframe = false
      if hidden { showFrom = max(showFrom, time + 1) }
      decode(sample, in: session)
    }
    // Everything since the last keyframe, to bring the screen back up to date in one go.
    if frame.isKeyframe { group = [] }
    if group.count < 600 { group.append(entry) }
    videoFramesQueued += 1
    if hidden { videoFramesHidden += 1 }
  }

  /// A frame as handed to the decoder, kept to hand it again.
  struct GroupFrame {
    let payload: Data
    let format: CMVideoFormatDescription
    let pts: Int64
    let dts: Int64
    let duration: Int64
    let keyframe: Bool

    @MainActor func sample(hidden: Bool) -> CMSampleBuffer? {
      KestrelEngine.videoSample(payload, format: format, pts: pts, dts: dts, duration: duration, keyframe: keyframe, hidden: hidden)
    }
  }

  /// The screen's layer: false when the frame can't go (it's waiting for a keyframe).
  private func feedScreen(_ entry: GroupFrame, hidden: Bool) -> Bool {
    let layer = displayLayer
    // Interrupted (AVFoundationErrorDomain -11847: the app went to the background mid-decode)
    // isn't a frame it couldn't decode: brought back up to date like any return from the
    // background, and not counted toward giving up on the layer.
    if layer.status == .failed, (layer.error as NSError?)?.code == AVError.operationInterrupted.rawValue {
      screenBehind = true
    }
    if layer.status == .failed, !screenBehind {
      // A frame it couldn't decode.
      decoderFailures += 1
      let error = layer.error as NSError?
      lastDecoderError = error.map { "layer \($0.domain) \($0.code)" } ?? "layer failed"
      layerFailures = layerFailures.filter { Date().timeIntervalSince($0) < 30 } + [Date()]
      if layerFailures.count >= 3 {
        // It keeps failing on this stream: decode here instead.
        decodeInLayer = false
        ActivityLog.shared.add("Kestrel player: the display layer kept failing (\(lastDecoderError ?? "?")); decoding with VideoToolbox")
      }
      layer.flush()
      screenBehind = false
      waitingForKeyframe = true
      guard entry.keyframe else { return false }
    } else if layer.requiresFlushToResumeDecoding || screenBehind {
      // Back from the background: decode what came since the last keyframe out of sight, so the
      // picture is the one playing now straight away (not the one from before, or nothing until
      // the next keyframe up to two seconds later).
      if !entry.keyframe {
        guard catchUpScreen() else {
          waitingForKeyframe = true
          return false
        }
      } else {
        layer.flush()
        screenBehind = false
      }
    }
    if waitingForKeyframe {
      guard entry.keyframe else { return false }
      waitingForKeyframe = false
    }
    guard let sample = entry.sample(hidden: hidden) else { return false }
    layer.enqueue(sample)
    return true
  }

  /// Brings the screen's layer up to the frame playing now from the frames since the last
  /// keyframe (decoded out of sight up to now): false if there's no keyframe to start from.
  @discardableResult
  private func catchUpScreen() -> Bool {
    screenBehind = false
    guard group.first?.keyframe == true else {
      displayLayer.flush()
      return false
    }
    if onScreenLayers != nil, !holdScreenLayer {
      // A fresh layer on top: empty, it's see-through, so whatever picture is up stays until the
      // new one has the frame playing now. A layer on screen is never flushed (that went black
      // for a moment): the one showing a picture stays underneath, an empty one is let go.
      let current = displayLayer
      var currentShows = current.status != .failed
      if #available(iOS 17.4, tvOS 17.4, *) { currentShows = currentShows && current.sampleBufferRenderer.displayedPixelBuffer() != nil }
      if retiringLayer == nil || currentShows {
        if let previous = retiringLayer { previous.flushAndRemoveImage() }
        retiringLayer = current
      } else {
        current.flushAndRemoveImage()
      }
      retiringSince = Date()
      let fresh = AVSampleBufferDisplayLayer()
      fresh.videoGravity = current.videoGravity
      fresh.controlTimebase = videoClock
      displayLayer = fresh
      if coverLayer == nil, currentShows {
        coverLayer = makeCover(of: current)
      }
      onScreenLayers?()
      screenNote("caught up on a fresh layer")
    } else {
      // Around Picture in Picture the layer is caught up where it is, under a still of what it
      // showed (in the window the window's own, short blank is all there is).
      if onScreenLayers != nil, !screenInPictureInPicture, handbackCover == nil, let still = makeCover(of: displayLayer) {
        handbackCover = still
        onScreenLayers?()
        dropHandbackCoverWhenDrawing()
      }
      displayLayer.flush()
      screenNote("caught up in place")
    }
    caughtUpAt = Date()
    drawingSince = nil
    let layer = displayLayer
    let showing = now
    for earlier in group {
      if let sample = earlier.sample(hidden: earlier.pts < showing - frameLength) { layer.enqueue(sample) }
    }
    return true
  }

  /// Decoding here from now, at once: the frames since the last keyframe decoded out of sight up
  /// to the one playing now, so the picture moves again straight away instead of waiting up to a
  /// segment for the next keyframe (the picture stayed held that long each time the layer gave out).
  private func catchUpHere() {
    guard !decodeInLayer, let first = group.first, first.keyframe, let session = decoderSession(for: first.format) else { return }
    let showing = now
    var fed = 0
    for earlier in group {
      guard let sample = earlier.sample(hidden: false) else { continue }
      if earlier.pts < showing - frameLength { showFrom = max(showFrom, earlier.pts + 1) }
      decode(sample, in: session)
      fed += 1
    }
    if fed > 0 { waitingForKeyframe = false }
  }

  /// A still of the frame a layer is showing.
  private func makeCover(of layer: AVSampleBufferDisplayLayer) -> CALayer? {
    let gravity = layer.videoGravity
    guard #available(iOS 17.4, tvOS 17.4, *), let buffer = layer.sampleBufferRenderer.displayedPixelBuffer()
    else { return nil }
    var image: CGImage?
    VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
    guard let image else { return nil }
    let cover = CALayer()
    cover.contents = image
    cover.contentsGravity = gravity == .resizeAspectFill ? .resizeAspectFill : .resizeAspect
    cover.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    return cover
  }

  /// The old layer goes once the new one is drawing.
  private func retireOldLayer(force: Bool = false) {
    guard let old = retiringLayer else { return }
    // "Rendering" isn't enough: the new layer said so while the app was still coming back and not
    // yet allowed to decode, and taking the old picture away then showed black for a few frames.
    // It goes once the new layer has a frame on screen, and has kept drawing for a moment.
    var drawing = displayLayer.status == .rendering && !displayLayer.requiresFlushToResumeDecoding && !inBackground
    if drawing, #available(iOS 17.4, tvOS 17.4, *) { drawing = displayLayer.sampleBufferRenderer.displayedPixelBuffer() != nil }
    if !drawing { drawingSince = nil } else if drawingSince == nil { drawingSince = Date() }
    let settled = drawingSince.map { Date().timeIntervalSince($0) > 0.4 } ?? false
      && Date().timeIntervalSince(caughtUpAt) > 0.6 && Date().timeIntervalSince(retiringSince) > 0.6
    guard force || (settled && !windowUp) else { return }
    if !force { screenNote("old picture taken away") }
    drawingSince = nil
    retiringLayer = nil
    coverLayer = nil
    old.flushAndRemoveImage()
    onScreenLayers?()
    // Picture in Picture moves to the new layer once the old one is gone (made again sooner, while
    // the old one still showed, could clear it).
    onScreenLayerReplaced?()
  }

  /// The app is back and active (decoding allowed again): the screen catches up at once, onto a
  /// fresh layer, the picture that was up staying underneath until it draws.
  /// A line in the Activity log about the screen's layers around Picture in Picture, timed to the
  /// millisecond (to find the moment the picture goes black on the way back).
  func screenNote(_ text: String) {
    // (Each of these is the picture moving: into or out of Picture in Picture, the app leaving or
    // coming back. See `lastScreenChange`.)
    lastScreenChange = Date()
    let ms = Int(Date().timeIntervalSince1970 * 1000) % 100_000
    var showing = "?"
    if #available(iOS 17.4, tvOS 17.4, *) { showing = displayLayer.sampleBufferRenderer.displayedPixelBuffer() != nil ? "frame" : "empty" }
    ActivityLog.shared.add(
      "PiP screen \(ms): \(text) [screen \(showing)\(displayLayer.isHidden ? " hidden" : ""), old \(retiringLayer == nil ? "none" : "kept"), cover \(coverLayer == nil ? "none" : "up"), app \(UIApplication.shared.applicationState.rawValue)]")
  }

  private func enteringForeground() {
    screenNote("app back")
    refreshAwayStill()
    inBackground = false
    lifecycleChangedAt = Date()
    // Decoding comes back with the app being active: catching up before that only reset the screen.
    guard UIApplication.shared.applicationState == .active else { return }
    guard running, decodeInLayer, screenBehind || displayLayer.requiresFlushToResumeDecoding else { return }
    if !catchUpScreen() { waitingForKeyframe = true }
  }

  /// The window's gone: the still comes off once the picture has been drawing a while, and not
  /// before 0.5 s (at most 2.5 s). iOS blanks the picture's part of the app for a few frames right
  /// as the window goes (the still is over the whole window now, out of reach of that).
  func dropHandbackCoverWhenDrawing() {
    guard handbackCover != nil else { return }
    let started = Date()
    var drawingSince: Date?
    @MainActor func check() {
      guard let cover = handbackCover else { return }
      let waited = Date().timeIntervalSince(started)
      if screenDrawing, !screenInPictureInPicture { drawingSince = drawingSince ?? Date() } else { drawingSince = nil }
      refitScreen?()
      let settled = waited >= 0.5 && (drawingSince.map { Date().timeIntervalSince($0) > 0.3 } ?? false)
      if waited > 2.5 || settled {
        if handbackCover === cover { handbackCover = nil }
        onScreenLayers?()
        refitScreen?()
        screenNote(waited > 2.5 ? "still taken off (picture not back in time)" : "still taken off")
      } else {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30) { MainActor.assumeIsolated { check() } }
      }
    }
    check()
  }

  // MARK: Decoding (VideoToolbox)

  /// The decompression session for this format (a new one when the format changes).
  private func decoderSession(for format: CMVideoFormatDescription) -> VTDecompressionSession? {
    if let decoder, let decoderFormat, CMFormatDescriptionEqual(decoderFormat, otherFormatDescription: format) { return decoder }
    closeDecoder()
    let attributes: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
    ]
    var session: VTDecompressionSession?
    let status = VTDecompressionSessionCreate(
      allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: nil,
      imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &session)
    guard status == noErr, let session else {
      lastDecodeStatus = status
      decodeErrors += 1
      lastDecoderError = "couldn't start the decoder (\(status))"
      ActivityLog.shared.add("Kestrel player: couldn't start the video decoder (\(status))")
      return nil
    }
    decoder = session
    decoderFormat = format
    return session
  }

  private func closeDecoder() {
    if let decoder {
      VTDecompressionSessionWaitForAsynchronousFrames(decoder)
      VTDecompressionSessionInvalidate(decoder)
    }
    decoder = nil
    decoderFormat = nil
    pictureFormat = nil
    showFrom = .min
    failedRun = 0
    failedRunSince = nil
  }

  private func decode(_ sample: CMSampleBuffer, in session: VTDecompressionSession) {
    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
    let key = Int64(pts.convertScale(Self.clock, method: .default).value)
    decodeContexts[key] = frameContext
    if decodeContexts.count > 400 { decodeContexts = decodeContexts.filter { $0.key >= key - Int64(Self.clock) * 4 } }
    // Temporal processing: pictures come out in the order they're shown, not decoded.
    let flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression, ._EnableTemporalProcessing]
    let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: flags, infoFlagsOut: nil) {
      [weak self] status, _, image, pts, duration in
      let picture = image.map { PictureBox($0) }
      DispatchQueue.main.async {
        MainActor.assumeIsolated { self?.decoded(status, picture?.image, pts: pts, duration: duration) }
      }
    }
    if status != noErr { decodeFailed(status, context: frameContext) }
  }

  private func decoded(_ status: OSStatus, _ image: CVImageBuffer?, pts: CMTime, duration: CMTime) {
    // (Not once decoding is back in the layer: pictures still on their way are dropped.)
    guard running, !decodeInLayer else { return }
    guard status == noErr, let image else {
      if status != noErr {
        let key = Int64(pts.convertScale(Self.clock, method: .default).value)
        decodeFailed(status, context: pts.isValid ? decodeContexts[key] : nil)
      }
      return
    }
    framesDecoded += 1
    if failedRun > 0 {
      ActivityLog.shared.add(
        String(format: "Kestrel player: picture moving again after %d frames that didn't decode (%.1f s, last %d)", failedRun,
          Date().timeIntervalSince(failedRunSince ?? Date()), Int(lastDecodeStatus)))
      failedRun = 0
      failedRunSince = nil
    }
    let time = Int64(pts.convertScale(Self.clock, method: .default).value)
    guard time >= showFrom else { return }
    // (The same description for every picture until the size or kind changes: made sixty times
    // a second otherwise.)
    // (Told by the picture's size and layout. The decoder is made again when the stream's own format
    // changes, and this with it. Asking the system to compare everything, for every frame, cost most of
    // what showing one does.)
    let shape = (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image), CVPixelBufferGetPixelFormatType(image))
    if pictureFormat == nil || shape != pictureShape {
      pictureShape = shape
      var made: CMVideoFormatDescription?
      CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &made)
      pictureFormat = made
    }
    guard let format = pictureFormat else { return }
    var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(
      allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
    guard let sample else { return }
    onPicture?(image, pts)
    // (A picture layer that stopped in the background just needs flushing.)
    if !inBackground || screenInPictureInPicture || screenInWindow {
      if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding { displayLayer.flush() }
      displayLayer.enqueue(sample)
    }
    framesShown += 1
    if let from = wokenAt, time >= now - frameLength {
      wokenAt = nil
      ActivityLog.shared.add(String(format: "Kestrel player: back in sight; the picture was there %.1f s later", Date().timeIntervalSince(from)))
    }
  }

  /// The description of the decoded pictures (see `decoded`).
  private var pictureFormat: CMVideoFormatDescription?
  private var pictureShape: (Int, Int, OSType) = (0, 0, 0)

  /// Frames in a row that didn't decode, and since when (said in the log once the picture moves).
  private var failedRun = 0
  private var failedRunSince: Date?

  private func decodeFailed(_ status: OSStatus, context: String? = nil) {
    decodeErrors += 1
    failedRun += 1
    if failedRunSince == nil { failedRunSince = Date() }
    if failedRun == 1 || status != lastDecodeStatus {
      ActivityLog.shared.add("Kestrel player: a video frame didn't decode (\(status))" + (context.map { ": \($0)" } ?? ""))
    }
    lastDecodeStatus = status
    lastDecoderError = "decode \(status)"
    if status == kVTInvalidSessionErr {
      // The session is gone (the app was in the background): a new one from the next keyframe.
      decoder = nil
      decoderFormat = nil
      waitingForKeyframe = true
    }
  }

  /// `afterOwnCut`: the first sound after a segment this player cut short (its end didn't come in
  /// time): a gap there is that cut, and isn't counted as the broadcast skipping (counted, a slow
  /// connection's cuts read as an unsteady broadcast, and the quality wasn't stepped down for the
  /// stalls that followed).
  private func enqueueAudio(_ frame: AudioFrame, time: Int64, refill: Bool = false, afterOwnCut: Bool = false) {
    if !refill {
      // What the stats show about the sound: arriving after its time, or not following on. Sound
      // past its time is left out (it would only push the sound behind the picture).
      if clockRunning, time + 1920 < now {
        // (Not while settling: the skip to the margin after a start passes over sound still coming
        // in, unheard, which isn't a gap anyone hears.)
        if !settling { lateAudio += 1 }
        lastAudioTime = time
        return
      }
      if let last = lastAudioTime {
        let step = Int64(1024 * 90_000 / max(frame.config.sampleRate, 8000))
        let off = time - last - step
        // Sound stamped at or before what's already queued (two encodes' sound overlapping at a
        // seam): the same moment twice, heard as a stutter and the picture stepping back. Left out
        // until it follows on.
        if off < -180, time <= last {
          if !inAudioOverlap {
            inAudioOverlap = true
            audioOverlaps += 1
            if !afterOwnCut {
              noteAudioJump(ms: Double(off) / 90)
              streamSkipped()
            }
          }
          return
        }
        inAudioOverlap = false
        if off > 180 {
          audioGaps += 1
          largestAudioGap = max(largestAudioGap, Double(off) / 90)
          if !afterOwnCut {
            noteAudioJump(ms: Double(off) / 90)
            streamSkipped()
          }
        }
      }
      lastAudioTime = time
      audioHistory.append((frame, time))
      if audioHistory.count > 250 { audioHistory.removeFirst(audioHistory.count - 250) }
    }
    audio.enqueue(frame, pts: time)
    audioFramesQueued += 1
  }

  /// The broadcast itself skipped (the streamer's upload dropped frames or reconnected): the frames
  /// after it can lean on ones that never came, and the display layer then holds the picture,
  /// showing keyframes only, until it's noticed a second or two later (caseoh_: each hold came 2 to
  /// 3 s after such a skip). So decoding moves here from the next keyframe, before the skip is on
  /// screen: VideoToolbox decodes every frame it can and goes on normally after.
  private var decodeHereAtKeyframe = false

  /// When the broadcast itself skipped lately (see `broadcastUnsteady`).
  private var skips: [Date] = []
  private var unsteadyNoted = Date.distantPast

  /// The broadcast is breaking up on its way to Twitch (the streamer's upload, or Twitch's own
  /// servers): several skips in the stream itself within a minute, whatever this connection does.
  /// Stalls then aren't this connection's, and a lower quality doesn't help.
  var broadcastUnsteady: Bool { recentSkips >= 3 }
  var recentSkips: Int { skips.filter { Date().timeIntervalSince($0) < 60 }.count }

  private func streamSkipped() {
    let now = Date()
    skips.append(now)
    skips.removeAll { now.timeIntervalSince($0) > 60 }
    if broadcastUnsteady, now.timeIntervalSince(unsteadyNoted) > 120 {
      unsteadyNoted = now
      ActivityLog.shared.add(
        "Kestrel player: the broadcast itself is unsteady (\(recentSkips) skips in the last minute): the streamer's side or Twitch's, not your connection; the quality stays")
    }
    guard decodeInLayer, !decodingHereByRequest else { return }
    decodeHereAtKeyframe = true
  }

  /// At a keyframe after the broadcast skipped (see `streamSkipped`).
  private func switchHereIfSkipped() {
    guard decodeHereAtKeyframe else { return }
    decodeHereAtKeyframe = false
    guard decodeInLayer, !inBackground, !screenInPictureInPicture, UIApplication.shared.applicationState == .active else { return }
    if let channelKey { Self.layerHeldOn.insert(channelKey) }
    setDecodeHere(true)
    // (Only while in the app, as when the picture held: Picture in Picture and the background hand it back.)
    decodingHereForRescue = decodingHereByRequest
    ActivityLog.shared.add("Kestrel player: the broadcast skipped; decoding with VideoToolbox from the next keyframe (the layer held the picture after skips)")
  }

  /// A jump in the sound's times, in the activity log (a few a minute at most) with what was
  /// going on, so a pattern shows: the sound itself plays straight on.
  private func noteAudioJump(ms: Double) {
    guard Date().timeIntervalSince(lastAudioJumpNote) > 20 else { return }
    lastAudioJumpNote = Date()
    let what = ms > 0 ? String(format: "skipped %.0f ms of sound the stream didn't have", ms)
      : String(format: "left out %.0f ms of sound sent twice", -ms)
    ActivityLog.shared.add("Kestrel player: \(what) (played straight on)")
  }

  /// The system stopped the sound and it was started again: what's kept from now on goes back in.
  private func refillAudio() {
    audioAutoFlushes += 1
    let from = now
    for (frame, time) in audioHistory where time >= from { enqueueAudio(frame, time: time, refill: true) }
  }

  /// The speed for the picture's clock and the sound together (0 holds both where they are).
  private func setSpeed(_ rate: Float) {
    speed = rate
    CMTimebaseSetRate(videoClock, rate: Float64(rate))
    if rate == 0 {
      audio.pause()
    } else {
      audio.setSpeed(rate)
      if clockRunning, !audio.isPlaying { audio.play() }
    }
  }

  /// Keeps the picture on the sound: the sound is what's heard, and its device's clock runs a
  /// little apart from the host clock the picture runs on. Small differences are taken up by
  /// running the picture's clock a touch faster or slower (unseen); a big one (a gap in the
  /// sound, a restart of it) moves it straight there.
  private func syncClock() {
    guard clockRunning, speed > 0, audio.isPlaying, let heard = audio.position else { return }
    // Sound that stops moving while it should be playing is stuck (it ran dry, or the system held it).
    if heard != lastHeard {
      lastHeard = heard
      lastHeardMoved = Date()
    }
    let stuck = Date().timeIntervalSince(lastHeardMoved) > 0.6
    let drift = Double(heard - now) / Double(Self.clock)
    // (For the stats: how far the picture is from the sound, evened out over a few looks.)
    if !stuck { syncOffset = syncOffset.map { $0 * 0.8 + drift * 0.2 } ?? drift }
    if !stuck, abs(drift) <= 0.08 {
      let trim = max(-0.02, min(0.02, drift * 0.5))
      CMTimebaseSetRate(videoClock, rate: Float64(speed) * (1 + trim))
      return
    }
    // Just started (a resume above all, the sound waking up a moment after the picture's clock;
    // more so just after the sound's route changed, headphones out): the picture goes back to the
    // sound, unseen while it's settling, rather than the sound being cut to meet it (a second or
    // more off every resume, heard as a gap).
    let opening = settling || playingSince.map { Date().timeIntervalSince($0) < 3 } ?? false
    if !stuck, abs(drift) <= (opening ? 3 : 1) {
      // A jump in the sound's times: the picture moves to it (a gap in the sound is worse).
      CMTimebaseSetTime(videoClock, time: CMTime(value: heard, timescale: Self.clock))
      CMTimebaseSetRate(videoClock, rate: Float64(speed))
      return
    }
    // Stuck, or far off: the picture leads and the sound is put back on it.
    CMTimebaseSetRate(videoClock, rate: Float64(speed))
    guard Date().timeIntervalSince(lastAudioResync) > 2 else { return }
    lastHeardMoved = Date()
    lastAudioResync = Date()
    audioResyncs += 1
    ActivityLog.shared.add(String(format: "Kestrel player: the sound was %.2f s off the picture; put back on it", drift))
    audio.flush()
    let from = now
    for (frame, time) in audioHistory where time >= from { enqueueAudio(frame, time: time, refill: true) }
    audio.play()
  }

  /// Starts the clock once there's video: just behind the newest frame in hand (the stream's
  /// margin), so it opens close to live instead of at the start of the first segment.
  /// Right after the start, video still comes in fast for a moment (Twitch first sends all of the
  /// segment being made so far), so there's more in hand than the margin. Catching that up at
  /// 1.1x took a few seconds on every start; instead, once, about a second in, the playhead moves
  /// straight to the margin (a fraction of a second, as the picture has only just come up).
  private func skipStartSurplus(ahead: Double) -> Bool {
    guard !startSkipDone, let since = playingSince else { return false }
    let elapsed = Date().timeIntervalSince(since)
    leastAhead = elapsed < 0.3 ? ahead : min(leastAhead, ahead)
    guard elapsed >= 0.7 else { return false }
    startSkipDone = true
    // (Whole segments: a segment's worth on top, to last until the next one is listed. By the least
    // there's been since the start: it comes in bursts, and skipping on one ran it dry.)
    let surplus = leastAhead - catchUp.targetBuffer - (deliversWhole ? Self.segmentLength : 0)
    guard surplus > 0.12, surplus < 4 else { return false }
    jump(by: surplus)
    ActivityLog.shared.add(String(format: "Kestrel player: skipped %.2f s ahead after the start (no catching up)", surplus))
    return true
  }

  /// The least in hand since the start (see `skipStartSurplus`).
  private var leastAhead = Double.infinity

  /// Moves the playhead straight ahead (picture and sound together), instead of catching up by
  /// playing faster.
  private func jump(by seconds: Double) {
    let to = now + Int64(seconds * Double(Self.clock))
    CMTimebaseSetTime(videoClock, time: CMTime(value: to, timescale: Self.clock))
    audio.flush()
    for (frame, time) in audioHistory where time >= to { enqueueAudio(frame, time: time, refill: true) }
    if speed > 0 { audio.play() }
    catchUp.hold(for: 2)
  }

  /// During an ad break and for a little while after it, falling behind isn't caught up by playing
  /// faster: the playhead jumps straight back to the margin. The ad-free copy played during a
  /// blocked ad comes from a server far away and falls further behind as it goes (it reached six
  /// seconds), and Twitch's own stream after it is ahead again; the break's video is a cut anyway.
  /// At most one jump every few seconds.
  private var jumpAfterAdUntil: Date?
  private var lastAdJump = Date.distantPast
  /// Segments started after the one before was cut short, and when that was last said.
  private var cutsSinceSaid = 0
  private var cutSaidAt = Date.distantPast

  private func jumpAfterAd(ahead: Double) {
    let now = Date()
    let after = jumpAfterAdUntil.map { now < $0 } ?? false
    guard inAdBreak || after else {
      jumpAfterAdUntil = nil
      return
    }
    guard now.timeIntervalSince(lastAdJump) >= 3 else { return }
    // Not just after a switch to or from an ad-free copy: its video comes in a rush and then a
    // lull, and jumping on the rush left nothing for the lull (a stall of two seconds or more
    // after nearly every switch in a long break).
    guard now.timeIntervalSince(sourceChangedAt) > 4 else { return }
    // During a break, two seconds more kept in hand than the usual margin: another switch can
    // come at any moment, with a gap of about that much before its video arrives.
    // And as much again as the video's longest pause lately: jumping on what came in a rush ran
    // it dry in the pause after (three jumps after a break, each followed by a stall).
    let cushion = (inAdBreak ? 2.0 : 0) + longestArrivalGap
    let surplus = ahead - catchUp.targetBuffer - cushion - (deliversWhole ? Self.segmentLength : 0)
    // (A few seconds are made up for by playing a little faster, which isn't noticed: a jump is a
    // visible hitch in the picture and the sound.)
    guard surplus > 4, surplus < 20 else { return }
    lastAdJump = now
    // Back from the break: one jump, the rest caught up by playing a little faster.
    if !inAdBreak { jumpAfterAdUntil = nil }
    jump(by: surplus)
    ActivityLog.shared.add(
      String(format: "Kestrel player: %@, skipped %.2f s ahead to live (no catching up)", inAdBreak ? "ad break" : "back from the ad", surplus))
  }

  /// The segment being made has sent what it already had: its video now comes in at about the
  /// pace it's made. Asked for mid-way, the server first sends all of it made so far in one
  /// rush; starting during that rush put the start behind live by however much was still to
  /// come, and the player then had to catch up on every start.
  private var backlogIn: Bool {
    guard let since = liveSince else { return false }
    let now = Date()
    if now.timeIntervalSince(since) > 3 { return true }
    let window = liveArrivals.filter { now.timeIntervalSince($0.at) <= 1.0 }
    guard let first = window.first, let last = window.last, now.timeIntervalSince(since) >= 0.6 else { return false }
    let wall = max(now.timeIntervalSince(first.at), 0.6)
    let media = Double(last.newest - first.newest) / Double(Self.clock)
    return media / wall < 1.4
  }

  private func startIfReady() {
    guard !clockRunning, !paused, let first = audioOnly ? heldAudio.first?.pts : heldVideo.first?.pts, let last = newestPlayable
    else { return }
    // Whole segments: a segment's worth more, to last until the next one is listed (started at
    // the margin alone, it ran dry before the next one came, every start).
    let margin = Int64((max(catchUp.targetBuffer, 0.5) + (deliversWhole ? Self.segmentLength : 0)) * Double(Self.clock))
    // Only once what's being unpacked is the segment still being made (everything before it is
    // in): starting earlier put the start seconds back, with all of that to catch up. (A stream
    // in whole segments has none being made: it starts once the newest is in.)
    let atLive = loads.first?.planned.live ?? true
    if deliversWhole, loads.contains(where: { !$0.downloaded }) { return }
    let waited = Date().timeIntervalSince(startedLoading)
    guard atLive || deliversWhole || waited > 6, last - first >= Int64(0.3 * Double(Self.clock)) else { return }
    let start = max(first, last - margin)
    // From the last keyframe at or before the start; frames before the start are decoded (later
    // ones need them) but not shown, so it opens on a clean picture at the start.
    let keyframe = heldVideo.lastIndex { $0.frame.isKeyframe && $0.pts <= start } ?? 0
    for held in heldVideo[keyframe...] { enqueueVideo(held.frame, pts: held.pts, dts: held.dts, hidden: held.pts < start) }
    for held in heldAudio where held.pts >= start { enqueueAudio(held.frame, time: held.pts) }
    heldVideo = []
    heldAudio = []
    startedBehind = Double(last - start) / Double(Self.clock)
    ActivityLog.shared.add(
      String(format: "Kestrel player: started %.2f s behind the newest frame, %.1f s after asking (%@, %d frames decoded ahead of it)", startedBehind ?? 0, Date().timeIntervalSince(startedLoading), container, videoFramesHidden))
    CMTimebaseSetTime(videoClock, time: CMTime(value: start, timescale: Self.clock))
    clockRunning = true
    playingSince = Date()
    setSpeed(1)
    catchUp.restart()
    // Settling: running, but not shown or heard yet (the app keeps its preview up) until the rest
    // of the opening rush is in and any surplus is skipped (see `skipStartSurplus`): then it
    // fades in already at the margin, with nothing to skip or catch up in view.
    settling = true
    audio.setMuted(true)
  }

  // MARK: Ticking: margin, stalls

  /// The newest video in hand over the last while (how fast it's coming in).
  private var paceHistory: [(at: Date, newest: Int64)] = []
  /// Since when it's come in slower than it plays.
  private var slowSince: Date?

  /// Video coming in slower than it plays for several seconds while what's in hand runs down: the
  /// connection can't carry this quality (a weak cellular signal, underground): one lower now,
  /// before it runs dry. (Only stalls stepped it down before, two of them: on a train that was
  /// stall after stall first.)
  private func checkPace(ahead: Double) {
    guard !audioOnly, !pictureResting, let newest = newestPlayable, speed > 0 else { return }
    let at = Date()
    // Just after the video switched to or from an ad-free copy (or during an ad break, when Twitch
    // sends whole segments): the gap at the switch isn't the connection's. Judged across it, a
    // switch to a copy stepped the quality down ("70% of real time") on a connection that was fine.
    // (Nor while the broadcast itself is breaking up: its gaps aren't the connection's.)
    if inAdBreak || broadcastUnsteady || at.timeIntervalSince(sourceChangedAt) < Self.sourceChangeGrace {
      paceHistory = []
      slowSince = nil
      return
    }
    paceHistory.append((at, newest))
    paceHistory.removeAll { at.timeIntervalSince($0.at) > 8 }
    guard let first = paceHistory.first, at.timeIntervalSince(first.at) >= 6 else { return }
    let pace = Double(newest - first.newest) / Double(Self.clock) / at.timeIntervalSince(first.at)
    // (Whole segments come two seconds at a time: judged over the whole window, that evens out.)
    if pace < 0.8, ahead < catchUp.targetBuffer + (deliversWhole ? Self.segmentLength : 0.5) {
      if slowSince == nil { slowSince = at }
    } else {
      slowSince = nil
    }
    guard let since = slowSince, at.timeIntervalSince(since) >= 3 else { return }
    guard autoQuality else {
      // A quality picked by hand stays; the log says why it stalls (once a minute at most).
      if at.timeIntervalSince(lastPaceNote) > 60 {
        lastPaceNote = at
        ActivityLog.shared.add(
          String(format: "Kestrel player: video coming in at %.0f%% of real time at the picked quality; Auto or a lower one would keep up", pace * 100))
      }
      slowSince = nil
      return
    }
    guard fit.tooSlow(), fit.step < renditions.count else { return }
    slowSince = nil
    paceHistory = []
    applyFit()
    ActivityLog.shared.add(String(format: "Kestrel player: video coming in at %.0f%% of real time; one quality lower", pace * 100))
  }

  // MARK: Faults on purpose (the simulator soak only)

  /// Set by the soak job's launch argument (-KestrelFault switch,stall), never otherwise: the
  /// player switches quality and has a download stall every so often, so what follows those
  /// (decode errors above all) shows in the soak's log.
  static let faults = Set((UserDefaults.standard.string(forKey: "KestrelFault") ?? "").split(separator: ",").map(String.init))
  private var lastFaultSwitch = Date()
  private var lastFaultStall = Date()

  private func injectFaults(at now: Date) {
    guard !Self.faults.isEmpty, clockRunning else { return }
    if Self.faults.contains("switch"), now.timeIntervalSince(lastFaultSwitch) > 25, renditions.count > 1 {
      lastFaultSwitch = now
      let options = Array(renditions.prefix(3))
      let next = options[((options.firstIndex(of: rendition) ?? 0) + 1) % options.count]
      ActivityLog.shared.add("Fault on purpose: quality switch to \(renditionHeights[next].map { "\($0)p" } ?? "\(next)")")
      setRendition(next, byHand: true)
    }
    if Self.faults.contains("stall"), now.timeIntervalSince(lastFaultStall) > 40,
      let load = loads.first(where: { !$0.finished && !$0.handedOver && $0.received > 0 }), let task = load.task
    {
      lastFaultStall = now
      ActivityLog.shared.add("Fault on purpose: segment \(load.planned.sequence)'s download held for 3.5 s (\(load.received / 1024) KB in)")
      task.suspend()
      DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { task.resume() }
    }
  }

  private func tick() {
    guard running else { return }
    let tickedAt = Date()
    injectFaults(at: tickedAt)
    if UIApplication.shared.applicationState != .active { lastInactive = tickedAt }
    let late = tickedAt.timeIntervalSince(lastTick) - 0.25
    lastTick = tickedAt
    // (Only in front and settled: iOS slows or stops the timer in the background, in Picture in
    // Picture and under Control Center, and the gap read as the main thread held up for seconds.)
    if late > 0.3, !inBackground, UIApplication.shared.applicationState == .active,
      tickedAt.timeIntervalSince(lifecycleChangedAt) > 2, tickedAt.timeIntervalSince(lastInactive) > 2
    {
      holdUps.append((tickedAt, late))
      if holdUps.count > 200 { holdUps.removeFirst(100) }
    }
    retireOldLayer()
    // A segment whose frames are all in can hand over to the next before its download closes.
    pump()
    reconnectIfStuck()
    refetchStuckFront()
    guard clockRunning else { return }
    let ahead = bufferAhead ?? 0
    if stalledSince == nil, ahead < 0.03 {
      // Ran dry: hold the clock until there's the margin again.
      stalledSince = Date()
      stalls += 1
      // Why, in the activity log (the stats only counted them).
      var why: [String] = []
      if inAdBreak { why.append(latestHasPrefetch ? "during an ad break" : "during an ad break, Twitch sending whole segments") }
      else if wholeSegments { why.append("the stream sends whole segments") }
      else if prefetchSeen && !latestHasPrefetch { why.append("Twitch sending whole segments for now") }
      if let last = lastArrival { why.append(String(format: "nothing in for %.1f s", Date().timeIntervalSince(last))) }
      why.append(String(format: "margin %.1f s", catchUp.targetBuffer))
      setSpeed(0)
      state = .stalled
      // A low-latency stream that's just now sending whole segments (Twitch leaves out the
      // segment being made around ad breaks, sometimes for a while after one ends): it ran dry
      // waiting for a whole segment, which no margin the connection needs would cover. Learned,
      // one such stall put 0.4 s on the latency for the next ten minutes.
      let twitchsDoing = inAdBreak || Date().timeIntervalSince(adNear) < 5 || (prefetchSeen && !latestHasPrefetch)
      // (What comes in now is needed: not skipped as more than the margin, if a skip led here.)
      if Date().timeIntervalSince(lastAdJump) < 5 { jumpAfterAdUntil = nil }
      // Just after Picture in Picture opened or closed, or the app went away or came back: that
      // move held things up for a moment. Learned, one put 0.7 s on the margin (3.9 s behind).
      let screenMoved = Date().timeIntervalSince(lastScreenChange) < 5
      if screenMoved { why.append("just after Picture in Picture or switching apps") }
      // Whether the main thread (where this player's network and unpacking run) was just held
      // up, the app was going to or coming back from the background, or the video's source just
      // changed (to or from an ad-free copy).
      let sinceArrival = lastArrival.map { Date().timeIntervalSince($0) }
      let heldUp = late > 0.3 ? late : 0
      let atLifecycle = Date().timeIntervalSince(lifecycleChangedAt) < 4
      let atSwitch = Date().timeIntervalSince(sourceChangedAt) < Self.sourceChangeGrace
      if heldUp > 0 { why.append(String(format: "main thread held up %.2f s", heldUp)) }
      if atLifecycle, !screenMoved { why.append(inBackground ? "app just went to the background" : "app just came back") }
      if atSwitch { why.append("video just switched to or from an ad-free copy") }
      // Not the connection's in any of those (the arrivals wait for the main thread too, so a
      // hold-up's own length doesn't count): no lower quality, no bigger margin. Otherwise, twice
      // in a few minutes: the connection can't carry this quality, one lower from the next segment.
      let quietBefore = (sinceArrival ?? 0) - heldUp
      let excused = twitchsDoing || screenMoved || atSwitch || ((heldUp > 0 || atLifecycle) && quietBefore < 1.0)
      if excused { why.append("not learned") }
      // (The broadcast itself breaking up: a bigger margin rides that out, a lower quality doesn't.)
      if broadcastUnsteady { why.append("the broadcast itself unsteady") }
      ActivityLog.shared.add("Kestrel player: ran out of video (\(why.joined(separator: ", ")))")
      catchUp.stalled(learn: !excused)
      if !excused, !broadcastUnsteady, autoQuality, fit.stalled(), fit.step < renditions.count {
        applyFit()
        ActivityLog.shared.add("Kestrel player: stalling at this quality; one lower for now (trying again in a few minutes)")
      }
      return
    }
    if let since = stalledSince {
      // (Whole segments: enough to last until the next one is listed, or it runs dry again.)
      // In an ad break (Twitch leaving out the segment being made for a while): on as soon as one
      // segment's in. Waiting for the full whole-segment margin there held the picture for two
      // segments, a few seconds, for something that's over in half a minute.
      let resumeAt: Double
      if wholeSegments {
        resumeAt = min(3.5, catchUp.targetBuffer + Self.segmentLength)
      } else if deliversWhole {
        resumeAt = max(1.2, min(2.0, catchUp.targetBuffer + 0.8))
      } else {
        resumeAt = max(0.4, min(catchUp.targetBuffer, 1.5))
      }
      if ahead >= resumeAt {
        ActivityLog.shared.add(String(format: "Kestrel player: playing again after %.1f s", Date().timeIntervalSince(since)))
        stalledSince = nil
        setSpeed(1)
        state = .playing
      } else if !inAdBreak, Date().timeIntervalSince(max(since, adNear)) > 12 {
        // Nothing for a long while: start over at live.
        ActivityLog.shared.add("Kestrel player: stalled over 12 s; starting again at live")
        restart()
      }
      return
    }
    learnDelivery(ahead: ahead)
    noteIfStuckBehind(ahead: ahead)
    checkPace(ahead: ahead)
    let skipped = skipStartSurplus(ahead: ahead)
    if !skipped, startSkipDone { jumpAfterAd(ahead: ahead) }
    if settling, startSkipDone {
      settling = false
      audio.setMuted(muted)
      state = .playing
    }
    if skipped { return }
    // Far behind (a long dropout, the background): start over at live. Judged by what's in hand
    // (judged by the stream's timestamps, a channel with them half a minute off started over
    // every quarter second and never got going).
    if ahead > 15 {
      ActivityLog.shared.add(String(format: "Kestrel player: %.0f s in hand (far behind live); starting again at live", ahead))
      restart()
      return
    }
    // Steered by what's in hand alone, measured here, never by the stream's own clock (which some
    // channels have off by seconds either way): how far from live it plays is what's in hand plus
    // the video's delay on the way, and only the first part is the player's to change. The
    // latency shown still comes from the clock (corrected when it's clearly off).
    let steering = deliversWhole ? trough(ahead) : ahead
    if !deliversWhole { aheadHistory = [] }
    let rate = catchUp.update(
      buffer: steering, latency: steering + Self.deliveryDelay, playing: true, position: Double(now) / Double(Self.clock),
      maxRate: Self.maxRate)
    if speed != rate { setSpeed(rate) }
    // A better quality again once the wait is over, but only from steady playback: not mid-stall,
    // not while slowed down to rebuild the margin or catching up, not while coming in slowly
    // (see LiveCatchUp.readyForBetterQuality). Otherwise it waits.
    // (Never past the cap: at it, there's nothing better to try.)
    if autoQuality, !pictureResting, fit.step > (capPosition ?? 0), !settling, slowSince == nil, catchUp.readyForBetterQuality, fit.tick(), fit.step < renditions.count {
      applyFit()
      ActivityLog.shared.add("Kestrel player: trying the better quality again")
    }
    watchPicture()
    syncClock()
  }

  // MARK: The picture's own watch

  /// The picture on screen, and since when it's been that one.
  private var shownPicture: CVPixelBuffer?
  /// What the picture showing looks like (a few of its pixels), to tell a held picture by: the
  /// renderer can hand back a new buffer each time for the same picture, and compared by identity
  /// the hold was never seen (a picture changing only at keyframes, every two seconds, went on
  /// until the stream was opened again).
  private var shownFingerprint: UInt64?
  private var shownSince = Date()
  private var videoFramesAtShown = 0
  /// Since when the layer has had nothing to show (nil: it shows something).
  private var emptySince: Date?
  private var lastPictureRescue = Date.distantPast
  private var pictureRescues = 0

  /// Playing, frames going in, yet the picture on screen hasn't changed: the display layer is
  /// showing keyframes only (it drops the frames between when it can't decode them in time, or at
  /// all). Seen on a 1440p60 HEVC stream: the picture held for each two-second segment while the
  /// sound played on. Each time it's seen, one step: the Picture in Picture copy stops decoding (if
  /// it's going without a window), then decoding moves to VideoToolbox here (every frame decoded
  /// in order, and any it can't read goes in the log), then (Auto) a quality lower.
  private func watchPicture() {
    guard #available(iOS 17.4, tvOS 17.4, *) else { return }
    let now = Date()
    guard clockRunning, speed > 0, stalledSince == nil, !settling, !inBackground,
      UIApplication.shared.applicationState == .active, !screenInPictureInPicture, !displayLayer.isHidden,
      retiringLayer == nil, now.timeIntervalSince(caughtUpAt) > 2, now.timeIntervalSince(lastScreenChange) > 3,
      let since = playingSince, now.timeIntervalSince(since) > 4
    else {
      shownPicture = nil
      emptySince = nil
      return
    }
    // (Twice a second is enough to see a hold of most of a second; each look copies the picture.)
    guard now.timeIntervalSince(lastPictureLook) >= 0.5 else { return }
    lastPictureLook = now
    let current = displayLayer.sampleBufferRenderer.displayedPixelBuffer()
    // (Decoding here, each picture is a new buffer of ours: one that stays the same object is held,
    // no need to shrink and hash it twice a second. The layer's own decoding can hand back a new
    // buffer for the same picture, so there it's told by its pixels.)
    let printed = decodeInLayer ? current.flatMap { self.fingerprint($0) } : nil
    let identical = current != nil && shownPicture != nil && current! === shownPicture!
    let same = identical || (current != nil && printed != nil && printed == shownFingerprint)
    // No picture at all, though frames have been going in for seconds: the layer never drew one and
    // never says so (its status stays "rendering", no error). Told only by a picture that stays the
    // same, that was never seen, and a multi-view tile stayed black for as long as it was open.
    // (Only while it's really on screen: tucked into the dock, there's no picture to have.)
    let empty = current == nil && decodeInLayer && (displayLayer.superlayer?.delegate as? UIView)?.window != nil
    if empty, shownPicture == nil, emptySince != nil {
      guard let from = emptySince, now.timeIntervalSince(from) > 1.5, videoFramesQueued - videoFramesAtShown >= 30,
        now.timeIntervalSince(lastPictureRescue) > 4
      else { return }
      emptySince = nil
      moveDecodingHere("no picture came though frames did")
      return
    }
    emptySince = empty ? now : nil
    if !same {
      shownPicture = current
      shownFingerprint = printed
      shownSince = now
      videoFramesAtShown = videoFramesQueued
      return
    }
    // The same picture for most of a second while a second's worth of frames went in.
    guard now.timeIntervalSince(shownSince) > 0.75, videoFramesQueued - videoFramesAtShown >= 20,
      now.timeIntervalSince(lastPictureRescue) > 4
    else { return }
    // (Told only by its pixels, it could be a picture that really is still, a "be right back"
    // screen: decoding here instead is harmless, a lower quality isn't.)
    guard identical || decodeInLayer else { return }
    if decodeInLayer {
      moveDecodingHere("the picture held while frames came in, keyframes only")
      return
    }
    lastPictureRescue = now
    shownPicture = nil
    pictureRescues += 1
    if autoQuality, fit.tooSlow(), fit.step < renditions.count {
      applyFit()
      ActivityLog.shared.add("Kestrel player: the picture still held (decoded \(framesDecoded), shown \(framesShown), \(decodeErrors) errors); one quality lower")
    } else {
      ActivityLog.shared.add("Kestrel player: the picture still held (decoded \(framesDecoded), shown \(framesShown), \(decodeErrors) errors)")
    }
  }

  /// The layer isn't showing what it's given: decoding moves to VideoToolbox here, and this channel
  /// is remembered (see `resumeRemembered`).
  private func moveDecodingHere(_ why: String) {
    lastPictureRescue = Date()
    shownPicture = nil
    pictureRescues += 1
    if let channelKey { Self.layerHeldOn.insert(channelKey) }
    setDecodeHere(true)
    decodingHereForRescue = decodingHereByRequest
    catchUpHere()
    ActivityLog.shared.add("Kestrel player: \(why); decoding with VideoToolbox from here")
  }

  /// A picture, made tiny (16 by 16) by VideoToolbox into a buffer of our own, hashed: the same
  /// picture gives the same number.
  ///
  /// Never read straight from the screen's own picture: its memory often isn't laid out as it says
  /// (compressed layouts), and reading it as rows of pixels read past it and crashed the app a few
  /// seconds into streams. The transfer handles every layout.
  private func fingerprint(_ buffer: CVPixelBuffer) -> UInt64? {
    if transfer == nil {
      var session: VTPixelTransferSession?
      guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session) == noErr else { return nil }
      transfer = session
    }
    if tiny == nil {
      var made: CVPixelBuffer?
      let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
      guard CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attributes, &made) == kCVReturnSuccess else { return nil }
      tiny = made
    }
    guard let transfer, let tiny, VTPixelTransferSessionTransferImage(transfer, from: buffer, to: tiny) == noErr else { return nil }
    guard CVPixelBufferLockBaseAddress(tiny, .readOnly) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(tiny, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(tiny) else { return nil }
    let row = CVPixelBufferGetBytesPerRow(tiny)
    let bytes = base.assumingMemoryBound(to: UInt8.self)
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for y in 0..<16 {
      for x in 0..<16 {
        // (Green: brightness enough.)
        hash = (hash ^ UInt64(bytes[y * row + x * 4 + 1])) &* 0x100_0000_01b3
      }
    }
    return hash
  }

  private var lastPictureLook = Date.distantPast

  /// For `fingerprint` (made once).
  private var transfer: VTPixelTransferSession?
  private var tiny: CVPixelBuffer?

  // MARK: Sample buffers

  private static func block(_ data: Data) -> CMBlockBuffer? {
    var block: CMBlockBuffer?
    guard
      CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count, blockAllocator: kCFAllocatorDefault,
        customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag,
        blockBufferOut: &block) == kCMBlockBufferNoErr, let block
    else { return nil }
    let status = data.withUnsafeBytes { bytes in
      CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
    }
    return status == kCMBlockBufferNoErr ? block : nil
  }

  /// Several parameter sets' bytes where Core Media can read them (pointers and sizes).
  private static func withParameterSets<T>(_ sets: [Data], _ body: ([UnsafePointer<UInt8>], [Int]) -> T) -> T {
    let buffers = sets.map { set -> UnsafeMutablePointer<UInt8> in
      let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, set.count))
      set.copyBytes(to: pointer, count: set.count)
      return pointer
    }
    defer { buffers.forEach { $0.deallocate() } }
    return body(buffers.map { UnsafePointer($0) }, sets.map(\.count))
  }

  /// H.264 from all of its SPSs and PPSs.
  static func h264Format(sets: [Data]) -> CMVideoFormatDescription? {
    var format: CMVideoFormatDescription?
    let status = withParameterSets(sets) { pointers, sizes in
      CMVideoFormatDescriptionCreateFromH264ParameterSets(
        allocator: kCFAllocatorDefault, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
        nalUnitHeaderLength: 4, formatDescriptionOut: &format)
    }
    return status == noErr ? format : nil
  }

  /// HEVC from all of its VPSs, SPSs and PPSs.
  static func hevcFormat(sets: [Data]) -> CMVideoFormatDescription? {
    var format: CMVideoFormatDescription?
    let status = withParameterSets(sets) { pointers, sizes in
      CMVideoFormatDescriptionCreateFromHEVCParameterSets(
        allocator: kCFAllocatorDefault, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
        nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
    }
    return status == noErr ? format : nil
  }

  static func h264Format(sps: Data, pps: Data) -> CMVideoFormatDescription? {
    var format: CMVideoFormatDescription?
    let status = sps.withUnsafeBytes { spsBytes in
      pps.withUnsafeBytes { ppsBytes -> OSStatus in
        let pointers = [
          spsBytes.bindMemory(to: UInt8.self).baseAddress!, ppsBytes.bindMemory(to: UInt8.self).baseAddress!,
        ]
        let sizes = [sps.count, pps.count]
        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
          allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers, parameterSetSizes: sizes,
          nalUnitHeaderLength: 4, formatDescriptionOut: &format)
      }
    }
    return status == noErr ? format : nil
  }

  /// AV1: the av1C record goes in as a sample description atom, as in an MP4 file.
  static func av1Format(_ config: AV1Config) -> CMVideoFormatDescription? {
    var format: CMVideoFormatDescription?
    let extensions: [CFString: Any] = [
      kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["av1C": config.record] as CFDictionary
    ]
    let status = CMVideoFormatDescriptionCreate(
      allocator: kCFAllocatorDefault, codecType: CMVideoCodecType(0x6176_3031), width: Int32(config.width),
      height: Int32(config.height), extensions: extensions as CFDictionary, formatDescriptionOut: &format)
    return status == noErr ? format : nil
  }

  static func hevcFormat(vps: Data, sps: Data, pps: Data) -> CMVideoFormatDescription? {
    var format: CMVideoFormatDescription?
    let status = vps.withUnsafeBytes { v in
      sps.withUnsafeBytes { s in
        pps.withUnsafeBytes { p -> OSStatus in
          let pointers = [
            v.bindMemory(to: UInt8.self).baseAddress!, s.bindMemory(to: UInt8.self).baseAddress!,
            p.bindMemory(to: UInt8.self).baseAddress!,
          ]
          let sizes = [vps.count, sps.count, pps.count]
          return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault, parameterSetCount: 3, parameterSetPointers: pointers, parameterSetSizes: sizes,
            nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
        }
      }
    }
    return status == noErr ? format : nil
  }

  static func videoSample(
    _ data: Data, format: CMVideoFormatDescription, pts: Int64, dts: Int64, duration: Int64, keyframe: Bool, hidden: Bool
  ) -> CMSampleBuffer? {
    guard !data.isEmpty, let block = block(data) else { return nil }
    var timing = CMSampleTimingInfo(
      duration: CMTime(value: duration, timescale: clock), presentationTimeStamp: CMTime(value: pts, timescale: clock),
      decodeTimeStamp: CMTime(value: dts, timescale: clock))
    var size = data.count
    var sample: CMSampleBuffer?
    guard
      CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
        sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
      let sample
    else { return nil }
    if !keyframe || hidden, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
      CFArrayGetCount(attachments) > 0
    {
      let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: NSMutableDictionary.self)
      if !keyframe { dictionary[kCMSampleAttachmentKey_NotSync as String] = true }
      if hidden { dictionary[kCMSampleAttachmentKey_DoNotDisplay as String] = true }
    }
    return sample
  }

  /// The AAC format, with the decoder's configuration in an MPEG-4 elementary stream descriptor
  /// (the "magic cookie" Core Audio expects for AAC).
  static func aacFormat(_ config: ADTS.Config) -> CMAudioFormatDescription? {
    var description = AudioStreamBasicDescription(
      mSampleRate: Float64(config.sampleRate), mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
      mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: UInt32(config.channels), mBitsPerChannel: 0, mReserved: 0)
    let cookie = esds(config.audioSpecificConfig)
    var format: CMAudioFormatDescription?
    let status = cookie.withUnsafeBytes { bytes in
      CMAudioFormatDescriptionCreate(
        allocator: kCFAllocatorDefault, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: cookie.count,
        magicCookie: bytes.baseAddress, extensions: nil, formatDescriptionOut: &format)
    }
    return status == noErr ? format : nil
  }

  /// An MPEG-4 ES_Descriptor wrapping the AudioSpecificConfig.
  static func esds(_ audioSpecificConfig: Data) -> Data {
    let specific = Data([0x05, UInt8(audioSpecificConfig.count)]) + audioSpecificConfig
    var decoderConfig = Data([0x04, UInt8(13 + specific.count), 0x40, 0x15])
    decoderConfig += Data(repeating: 0, count: 11)  // buffer size, max and average bitrate
    decoderConfig += specific
    let sl = Data([0x06, 0x01, 0x02])
    return Data([0x03, UInt8(3 + decoderConfig.count + sl.count), 0x00, 0x00, 0x00]) + decoderConfig + sl
  }

  static func audioSample(_ data: Data, format: CMAudioFormatDescription, pts: Int64) -> CMSampleBuffer? {
    guard !data.isEmpty, let block = block(data) else { return nil }
    var packet = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(data.count))
    var sample: CMSampleBuffer?
    guard
      CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
        presentationTimeStamp: CMTime(value: pts, timescale: clock), packetDescriptions: &packet, sampleBufferOut: &sample)
        == noErr
    else { return nil }
    return sample
  }
}

/// Carries a decoded picture to the main queue.
private final class PictureBox: @unchecked Sendable {
  let image: CVImageBuffer
  init(_ image: CVImageBuffer) { self.image = image }
}

// MARK: - Downloads

extension KestrelEngine {
  /// Unpacks a segment's bytes with the demuxer its first bytes call for: MPEG-TS, or fragmented
  /// MP4 once its init segment is in (bytes before that wait).
  fileprivate func feed(_ load: SegmentLoad, _ data: Data) {
    if load.demuxer != nil {
      load.add(load.demuxer!.feed(data))
      return
    }
    load.raw.append(data)
    guard !load.raw.isEmpty else { return }
    if SegmentDemuxer.isTransportStream(load.raw) {
      load.demuxer = .ts(TSDemuxer())
      container = "MPEG-TS"
    } else if let uri = load.planned.mapURI {
      guard let initSegment = inits[uri] else {
        fetchInit(uri)
        return
      }
      load.demuxer = .mp4(FMP4Demuxer(initSegment: initSegment))
      container = "fragmented MP4"
    } else {
      // Neither: nothing to do with it.
      load.task?.cancel()
      load.failed = true
      load.finished = true
      return
    }
    let pending = load.raw
    load.raw = Data()
    load.add(load.demuxer!.feed(pending))
  }

  private func fetchInit(_ uri: String) {
    guard !fetchingInits.contains(uri), let url = URL(string: uri) else { return }
    fetchingInits.insert(uri)
    Task { [weak self] in
      var request = URLRequest(url: url)
      request.setValue(Browser.userAgent, forHTTPHeaderField: "User-Agent")
      let fetched = try? await URLSession.shared.data(for: request)
      guard let self else { return }
      self.fetchingInits.remove(uri)
      let parsed = fetched.flatMap { FMP4Init.parse($0.0) }
      if let parsed { self.inits[uri] = parsed } else {
        ActivityLog.shared.add("Kestrel player: couldn't read the stream's init segment")
      }
      for load in self.loads where load.demuxer == nil && load.planned.mapURI == uri {
        if parsed == nil {
          load.task?.cancel()
          load.failed = true
          load.finished = true
          continue
        }
        self.feed(load, Data())
        if load.downloaded {
          load.add(load.demuxer?.flush() ?? [])
          load.finished = true
        }
      }
      self.pump()
    }
  }
}

/// One segment being downloaded and unpacked.
@MainActor
final class SegmentLoad {
  let planned: LiveSegmentPlanner.Planned
  var task: URLSessionDataTask?
  /// Chosen from the first bytes (see KestrelEngine.feed).
  var demuxer: SegmentDemuxer?
  /// Bytes that came before the demuxer could be made (waiting for an init segment).
  var raw = Data()
  /// Downloaded completely (it may still wait for its init segment).
  var downloaded = false
  /// When its last bytes came in.
  var lastArrival: Date?
  /// When it was (last) asked for.
  var requestedAt: Date?
  /// Asked for again after getting stuck (see KestrelEngine.refetchStuckFront).
  var retries = 0
  /// Asked for again part-way in: bytes at the start of the answer that are already in (when the
  /// server sends the whole file instead of the rest).
  var skip = 0
  /// Handed over to the next segment before its download closed (its end is ignored).
  var handedOver = false
  /// The segment before this one was cut short (its end didn't come in time).
  var followsCut = false
  /// That segment's first keyframe's time (see `followsCut`).
  var firstKeyPTS: Int64?
  /// The segments before this one were skipped at the start (to begin from the one being made).
  var followsSkip = false
  /// Its first sound has been handed over (see `enqueueAudio(afterOwnCut:)`).
  var soundJoined = false
  /// Unpacked, not yet handed to the renderers.
  private(set) var frames: [DemuxedFrame] = []

  func add(_ more: [DemuxedFrame]) { frames += more }

  func takeFrames() -> [DemuxedFrame] {
    defer { frames = [] }
    return frames
  }
  var received = 0
  var finished = false
  var failed = false
  var timed = false
  var dated = false
  /// Its first frame's time, as sent.
  var startPTS: Int64?
  /// It begins with what's been played already, from another copy: that's left out.
  var repeats: RepeatFilter?

  /// The rendition it's of (a variant's index).
  var rendition = 0
  /// It's the audio-only rendition's (see `KestrelEngine.restPicture`).
  var soundOnly = false
  /// Its whole bytes, kept while a recording of the channel could use them (see SegmentShare).
  var shareBytes: Data?

  init(planned: LiveSegmentPlanner.Planned) {
    self.planned = planned
  }
}

extension KestrelEngine: URLSessionDataDelegate {
  // (The session's delegate queue is the main queue.)
  nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    MainActor.assumeIsolated {
      if let load = pictureLoad, load.task === dataTask {
        guard (dataTask.response as? HTTPURLResponse)?.statusCode ?? 0 < 300 else { return }
        load.received += data.count
        feed(load, data)
        handPicture()
        return
      }
      guard let load = loads.first(where: { $0.task === dataTask }), !load.handedOver else { return }
      // (An error's page isn't video.)
      if let code = (dataTask.response as? HTTPURLResponse)?.statusCode, code >= 300 { return }
      let now = Date()
      if load.planned.live, let last = load.lastArrival {
        let gap = now.timeIntervalSince(last)
        if gap > 0.15 {
          arrivalGaps.append((now, gap))
          if arrivalGaps.count > 200 { arrivalGaps.removeFirst(100) }
        }
      }
      if let last = load.lastArrival { chunkGaps.add(now.timeIntervalSince(last)) }
      load.lastArrival = now
      lastArrival = now
      var data = data
      if load.skip > 0 {
        // Asked for the rest: a server that sent all of it anyway has its start (already in) left out.
        if (dataTask.response as? HTTPURLResponse)?.statusCode == 206 {
          load.skip = 0
        } else {
          let drop = min(load.skip, data.count)
          load.skip -= drop
          data = data.dropFirst(drop)
          guard !data.isEmpty else { return }
          data = Data(data)
        }
      }
      load.received += data.count
      load.shareBytes?.append(data)
      feed(load, data)
      pump()
    }
  }

  nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    MainActor.assumeIsolated {
      if let load = pictureLoad, load.task === task {
        if error == nil { load.add(load.demuxer?.flush() ?? []) }
        handPicture()
        load.finished = true
        return
      }
      guard let load = loads.first(where: { $0.task === task }), !load.handedOver else { return }
      var status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
      // The rest of one asked for again (206), or nothing was left of it (416: it was all in).
      if status == 206 || (status == 416 && load.received > 0) { status = 200 }
      if error != nil || status != 200 {
        load.failed = true
        if (error as? URLError)?.code != .cancelled {
          ActivityLog.shared.add("Kestrel player: segment \(load.planned.sequence) failed (\(error?.localizedDescription ?? "HTTP \(status)"))")
        }
      } else if load.demuxer == nil, !load.raw.isEmpty {
        // Downloaded, but its init segment isn't in yet: finished when it is.
        load.downloaded = true
        return
      } else {
        load.add(load.demuxer?.flush() ?? [])
        // A recording of this channel at this quality takes it from here (see SegmentShare).
        if let bytes = load.shareBytes, bytes.first == 0x47, let date = load.planned.programDate, let channelKey,
          let height = renditionHeights[load.rendition]
        {
          SegmentShare.shared.offer(login: channelKey, date: date, height: height, data: bytes)
        }
        load.shareBytes = nil
      }
      load.finished = true
      pump()
    }
  }
}

/// Connections to Twitch's video servers kept open for the main player from one stream to the
/// next (see `KestrelEngine.sharesConnections`): each download is handed to the player that asked
/// for it.
final class SegmentConnections: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  @MainActor static let shared = SegmentConnections()

  private final class Owner {
    weak var engine: KestrelEngine?
    init(_ engine: KestrelEngine) { self.engine = engine }
  }

  // (All on the main thread: the session's delegate queue is the main queue.)
  @MainActor private var owners: [ObjectIdentifier: Owner] = [:]
  @MainActor private lazy var session: URLSession = KestrelEngine.makeSegmentSession(delegate: self)

  @MainActor func dataTask(_ request: URLRequest, for engine: KestrelEngine) -> URLSessionDataTask {
    let task = session.dataTask(with: request)
    owners[ObjectIdentifier(task)] = Owner(engine)
    return task
  }

  /// New connections (the old ones went quiet): the old close once what's on them is done.
  @MainActor func renew() {
    let old = session
    session = KestrelEngine.makeSegmentSession(delegate: self)
    old.finishTasksAndInvalidate()
  }

  nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    MainActor.assumeIsolated {
      owners[ObjectIdentifier(dataTask)]?.engine?.urlSession(session, dataTask: dataTask, didReceive: data)
    }
  }

  nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    MainActor.assumeIsolated {
      let owner = owners.removeValue(forKey: ObjectIdentifier(task))
      owner?.engine?.urlSession(session, task: task, didCompleteWithError: error)
    }
  }
}
