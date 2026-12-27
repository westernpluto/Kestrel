// Live soak test: Kestrel's own stream code against real Twitch channels, for minutes at a time.
// For each channel it asks Twitch for a playback session the way the app does, follows the media
// playlist as it grows, downloads every segment, and checks each one the way the player depends
// on it:
//  - it demuxes, with picture and sound, starting on a keyframe;
//  - the frames don't depend on how the bytes arrived (random chunk sizes);
//  - cut at any packet (a handover before the download closed), no half frame is kept;
//  - it follows on from the segment before (picture and sound), unless the playlist marks a jump;
//  - the playlist's ad marks agree with what the segment says about itself.
// Usage: live-soak CHANNELS SECONDS [login ...]   (CHANNELS of the most watched, plus any named)

import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

struct SoakRandom: RandomNumberGenerator {
  var state: UInt64
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

final class SoakReport: @unchecked Sendable {
  private let lock = NSLock()
  private(set) var failures: [String] = []
  private(set) var notes: [String] = []
  func fail(_ s: String) { lock.lock(); failures.append(s); lock.unlock(); print("FAIL \(s)") }
  func note(_ s: String) { lock.lock(); notes.append(s); lock.unlock(); print(s) }
}

let report = SoakReport()
let http = URLSessionHTTPClient(timeout: 15)

func get(_ url: URL) async -> Data? {
  var request = URLRequest(url: url)
  request.setValue(Browser.userAgent, forHTTPHeaderField: "User-Agent")
  guard let (data, response) = try? await http.data(for: request), response.statusCode == 200 else { return nil }
  return data
}

struct SegmentCheck {
  var firstVideo: Int64?
  var lastVideo: Int64?
  var lastAudioEnd: Int64?
  var videoFrames = 0
  var audioFrames = 0
}

func frames(of data: Data, initSegment: FMP4Init?) -> [DemuxedFrame] {
  if let initSegment {
    var demuxer = FMP4Demuxer(initSegment: initSegment)
    return demuxer.feed(data) + demuxer.flush()
  }
  var demuxer = TSDemuxer()
  return demuxer.feed(data) + demuxer.flush()
}

func soak(login: String, seconds: Double, seed: UInt64) async {
  var random = SoakRandom(state: seed)
  guard let token = try? await TwitchAPI.shared.streamToken(login: login, playerType: "site", platform: "web") else {
    return report.note("\(login): no playback session (offline?)")
  }
  let masterURL = Usher.live(login: login, token: token, codecs: "av1,h265,h264", lowLatency: true)
  guard let masterData = await get(masterURL) else { return report.note("\(login): no master playlist (offline?)") }
  let master = HLSMaster.parse(String(decoding: masterData, as: UTF8.self), base: masterURL)
  guard let variant = master.variants.filter({ !$0.isAudioOnly }).max(by: { ($0.height, $0.bandwidth) < ($1.height, $1.bandwidth) }),
    let mediaURL = URL(string: variant.uri)
  else { return report.fail("\(login): no video rendition in the master playlist") }
  let fps = variant.frameRate > 0 ? variant.frameRate : 30
  report.note("\(login): \(variant.height)p\(Int(fps)) \(variant.codecs) (\(master.variants.count) renditions)")

  var seen = Set<String>()
  var inits: [String: FMP4Init] = [:]
  var previous: (check: SegmentCheck, ad: Bool)?
  var segments = 0
  var seams = 0
  var soundGaps = 0
  var adSegments = 0
  var halfKept = 0
  var splitDiffers = 0
  var notKeyStart = 0
  var adDisagree = 0
  var lostSegments = 0
  var oddFrameCounts = 0
  // Frame pacing, as the player times frames: one timeline across segments, times on the frame
  // rate's grid. What it hands the screen should step evenly, frame after frame.
  var timeline = StreamTimeline()
  var grid = FrameGrid()
  var lastShown: Int64?
  var paced = 0
  var uneven = 0
  var skippedFrames = 0
  var unevenExamples: [String] = []
  /// Where the frame rate can change (the start, a marked jump, an ad starting or ending): the
  /// grid takes its first few frames to find the new rate.
  var rateChanges = 1
  var lastWasAd: Bool?
  var lastSequence: Int?
  let started = Date()
  while Date().timeIntervalSince(started) < seconds {
    guard let text = await get(mediaURL).map({ String(decoding: $0, as: UTF8.self) }) else {
      try? await Task.sleep(nanoseconds: 1_000_000_000)
      continue
    }
    let playlist = HLSMediaPlaylist.parse(text, base: mediaURL)
    let regular = playlist.regularSegments
    for (offset, segment) in regular.enumerated() where !seen.contains(segment.uri) {
      seen.insert(segment.uri)
      let sequence = playlist.mediaSequence + offset
      // The first playlist: only its newest segment (as a start would), then every one after.
      if lastSequence == nil, offset < regular.count - 1 { continue }
      if let last = lastSequence, sequence > last + 1 { lostSegments += sequence - last - 1 }
      lastSequence = sequence
      guard let url = URL(string: segment.uri), let data = await get(url) else {
        report.note("\(login): segment \(sequence) didn't download")
        previous = nil
        continue
      }
      var initSegment: FMP4Init?
      if let map = segment.map {
        if inits[map] == nil, let mapURL = URL(string: map), let mapData = await get(mapURL) { inits[map] = FMP4Init.parse(mapData) }
        initSegment = inits[map]
        if initSegment == nil { report.fail("\(login): segment \(sequence): its init segment didn't parse") }
      }
      segments += 1
      let all = frames(of: data, initSegment: initSegment)
      var check = SegmentCheck()
      var firstVideoKey: Bool?
      for frame in all {
        switch frame {
        case .video(let v):
          if firstVideoKey == nil { firstVideoKey = v.isKeyframe }
          check.firstVideo = min(check.firstVideo ?? v.pts, v.pts)
          check.lastVideo = max(check.lastVideo ?? v.pts, v.pts)
          check.videoFrames += 1
        case .audio(let a):
          check.audioFrames += 1
          let end = a.pts + Int64(1024 * 90_000 / max(a.config.sampleRate, 8000))
          check.lastAudioEnd = max(check.lastAudioEnd ?? end, end)
        }
      }
      if check.videoFrames == 0, check.audioFrames > 0 {
        // (The broadcast sending sound alone for a moment: the streamer's side, said, not failed.)
        report.note("\(login): segment \(sequence): sound only (\(check.audioFrames) frames)")
        previous = nil
        continue
      }
      if check.videoFrames == 0 || check.audioFrames == 0 {
        report.fail("\(login): segment \(sequence): \(check.videoFrames) picture and \(check.audioFrames) sound frames")
        previous = nil
        continue
      }
      if firstVideoKey != true { notKeyStart += 1 }
      if segment.discontinuity || (lastWasAd.map { $0 != segment.isAd } ?? false) { rateChanges += 1 }
      lastWasAd = segment.isAd
      // Pacing: the frames in decode order through the timeline and the grid (as the player
      // does), then in the order they show.
      var shownTimes: [Int64] = []
      var began = false
      for frame in all {
        guard case .video(let v) = frame else { continue }
        if !began {
          timeline.beginSegment(firstPTS: v.pts, isVideo: true, discontinuity: segment.discontinuity)
          began = true
        }
        let mapped = timeline.map(v.pts, isVideo: true)
        grid.learn(decodeTime: v.dts + (mapped - v.pts))
        shownTimes.append(grid.snap(mapped))
      }
      shownTimes.sort()
      // (Ads are hidden on screen: only the broadcast's own frames are judged.)
      if !segment.isAd, let nominal = grid.nominal {
        let step = Int64(nominal.rounded())
        var previousTime = lastShown
        for time in shownTimes {
          defer { previousTime = time }
          guard let before = previousTime else { continue }
          let gap = time - before
          paced += 1
          let frames = (Double(gap) / nominal).rounded()
          if frames >= 2, abs(Double(gap) - frames * nominal) <= 2 { skippedFrames += Int(frames) - 1; continue }
          if abs(gap - step) > 2 {
            uneven += 1
            if unevenExamples.count < 12 { unevenExamples.append("\(sequence):\(gap)/\(step)\(segment.isAd ? "ad" : "")") }
          }
        }
      }
      lastShown = shownTimes.last ?? lastShown
      // (Ads come at their own frame rate: only the broadcast's own segments are counted.)
      let expected = Int((segment.duration * fps).rounded())
      if !segment.isAd, abs(check.videoFrames - expected) > max(2, expected / 10) { oddFrameCounts += 1 }
      // What the segment says about itself against the playlist.
      let info: TwitchSegmentInfo? = initSegment == nil ? { var d = TSDemuxer(); _ = d.feed(data.prefix(8192)); return d.twitchInfo }() : nil
      if segment.isAd { adSegments += 1 }
      if let info, info.isAd != segment.isAd { adDisagree += 1 }
      // Arrival in random pieces.
      if initSegment == nil {
        var demuxer = TSDemuxer()
        var pieces: [DemuxedFrame] = []
        var at = data.startIndex
        while at < data.endIndex {
          let end = min(at + Int.random(in: 1...3000, using: &random), data.endIndex)
          pieces += demuxer.feed(data[at..<end])
          at = end
        }
        if pieces + demuxer.flush() != all { splitDiffers += 1 }
        // Cut at a dozen random packets: only whole frames kept.
        let whole = Set(all.compactMap { f -> Data? in if case .video(let v) = f { return v.data } else { return nil } })
        for _ in 0..<12 {
          let packets = data.count / 188
          guard packets > 2 else { break }
          let cut = Int.random(in: 1..<packets, using: &random) * 188
          var demuxer = TSDemuxer()
          let kept = demuxer.feed(data.prefix(cut)) + demuxer.flush(dropPartialVideo: true)
          for case .video(let v) in kept where !whole.contains(v.data) { halfKept += 1 }
        }
      }
      // Following on from the segment before (unless the playlist marks a jump, or an ad starts or ends).
      if let previous, !segment.discontinuity, previous.ad == segment.isAd, let last = previous.check.lastVideo,
        let first = check.firstVideo
      {
        let step = Int64(90_000 / fps)
        let gap = first - last - step
        if abs(gap) > step * 2 { seams += 1 }
        if let soundEnd = previous.check.lastAudioEnd, let firstAudio = all.first(where: { if case .audio = $0 { return true } else { return false } })?.pts,
          abs(firstAudio - soundEnd) > 3000
        {
          soundGaps += 1
        }
      }
      previous = (check, segment.isAd)
    }
    try? await Task.sleep(nanoseconds: UInt64(max(0.5, min(2, playlist.targetDuration / 2)) * 1_000_000_000))
  }
  let summary =
    "\(login): \(segments) segments in \(Int(seconds)) s; ads \(adSegments); unmarked jumps \(seams); sound gaps \(soundGaps); lost from the playlist \(lostSegments); frame counts off \(oddFrameCounts)"
  report.note(summary)
  if halfKept > 0 { report.fail("\(login): a half frame kept at a cut, \(halfKept) times") }
  if splitDiffers > 0 { report.fail("\(login): frames depended on how the bytes arrived, \(splitDiffers) segments") }
  if notKeyStart > 0 { report.note("\(login): \(notKeyStart) segments didn't start on a keyframe") }
  if paced > 0 {
    report.note("\(login): pacing: \(paced) frame steps, \(uneven) uneven (\(rateChanges) places the rate could change), \(skippedFrames) frames missing from the stream")
  }
  // (A few frames to find the rate after each place it can change, and one in a thousand besides.)
  if uneven > rateChanges * 8 + paced / 1000 { report.fail("\(login): uneven frame steps handed to the screen: \(uneven) of \(paced) (segment:step/frame \(unevenExamples.joined(separator: " ")))") }
  if adDisagree > 0 { report.fail("\(login): the playlist's ad mark and the segment's own disagreed, \(adDisagree) segments") }
  if segments == 0 { report.fail("\(login): no segments in \(Int(seconds)) s") }
}

/// Ad blocking as the app runs it: Kestrel's own session (Automatic: straight from Twitch, copies without
/// the ad while there's one), the playlists it serves the player followed, and every segment it hands over
/// looked at: one that says it's an ad's is a leak, and one that's been had already a step back.
final class StateLog: @unchecked Sendable {
  private let lock = NSLock()
  private(set) var states: [String] = []
  func update(_ u: LowLatencyUpdate) {
    lock.lock()
    let name = "\(u.state)"
    if states.last != name { states.append(name) }
    lock.unlock()
  }
}

func adSoak(login: String, seconds: Double) async {
  var config = LowLatencyConfig()
  config.codecs = "h264"
  config.adFreeProxies = AdFreeProxy.automaticHosts
  config.adFreeServersForAdsOnly = true
  let states = StateLog()
  let log = ActivityLog()
  let session = LowLatencySession(login: login, config: config, http: http, tokens: TwitchAPI.shared, log: log) { states.update($0) }
  guard let variants = try? await session.start(), !variants.isEmpty else { return report.note("\(login) (ad blocking): didn't start (offline?)") }
  var last: Int?
  var timeline = StreamTimeline()
  var inits: [String: FMP4Init] = [:]
  var served = 0
  var missing = 0
  var problems: [String] = []
  let begin = Date()
  while Date().timeIntervalSince(begin) < seconds {
    let news = session.news.count
    let (status, body) = await session.mediaPlaylist(0)
    guard status == 200 else {
      try? await Task.sleep(nanoseconds: 1_000_000_000)
      continue
    }
    let regular = HLSMediaPlaylist.parse(body, base: nil).regularSegments
    for segment in regular where last.map({ segment.sequence > $0 }) ?? (segment.sequence == regular.last?.sequence) {
      if let last { missing += segment.sequence - last - 1 }
      last = segment.sequence
      served += 1
      guard let url = URL(string: segment.uri), let data = await get(url) else { continue }
      var demuxer = SegmentDemuxer.ts(TSDemuxer())
      if let map = segment.map {
        if inits[map] == nil, let header = URL(string: map), let data = await get(header) { inits[map] = FMP4Init.parse(data) }
        guard let initSegment = inits[map] else { continue }
        demuxer = .mp4(FMP4Demuxer(initSegment: initSegment))
      }
      let frames = demuxer.feed(data) + demuxer.flush()
      if demuxer.twitchInfo?.isAd ?? false { problems.append("piece \(segment.sequence) is an ad's") }
      let pictures = frames.compactMap { if case .video(let frame) = $0 { return frame.pts } else { return nil } }
      guard let first = pictures.first else { continue }
      switch timeline.beginSegment(firstPTS: first, discontinuity: segment.discontinuity, live: true) {
      case .follows: break
      case .again: problems.append("piece \(segment.sequence) goes back over what's been had")
      case .joined(let off): report.note(String(format: "%@: piece %d doesn't follow on (%+.2f s)", login, segment.sequence, Double(off) / 90_000))
      }
      for pts in pictures { _ = timeline.map(pts, isVideo: true) }
    }
    let quiet = states.states.last.map { $0 == "none" || $0 == "skipped" } ?? true
    await session.news.rest(seen: news, upTo: quiet ? 0.8 : 0.3)
  }
  report.note("\(login) (ad blocking): \(served) pieces handed to the player, \(missing) left out; states \(states.states.joined(separator: " → "))")
  for line in log.messages where line.contains("d-free") || line.contains(" ad ") || line.contains("Ad ") { report.note("  \(login) log: \(line)") }
  if !problems.isEmpty { report.fail("\(login) (ad blocking): \(problems.count) problems (\(problems.prefix(3).joined(separator: ", ")))") }
}

let arguments = CommandLine.arguments
let count = arguments.count > 1 ? Int(arguments[1]) ?? 4 : 4
let seconds = arguments.count > 2 ? Double(arguments[2]) ?? 120 : 120
let named = Array(arguments.dropFirst(3))
let done = DispatchSemaphore(value: 0)
Task {
  var logins = named
  if count > 0, let top = try? await TwitchAPI.shared.topStreams(first: count) {
    logins += top.items.map(\.channel.login).filter { !logins.contains($0) }
  }
  print("Soaking \(logins.joined(separator: ", ")) for \(Int(seconds)) s each, all at once")
  await withTaskGroup(of: Void.self) { group in
    for (index, login) in logins.enumerated() {
      group.addTask { await soak(login: login, seconds: seconds, seed: UInt64(index + 1)) }
      group.addTask { await adSoak(login: login, seconds: seconds) }
    }
  }
  print("\(report.failures.count) failures")
  done.signal()
}
done.wait()
exit(report.failures.isEmpty ? 0 : 1)
