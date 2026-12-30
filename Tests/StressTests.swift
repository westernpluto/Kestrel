// Large tests: every way the real captured Twitch segments can arrive (split at every byte, cut
// at every packet), long simulated timelines, and every parser fed damaged input for thousands of
// rounds. Deterministic (seeded) so a failure repeats; KESTREL_STRESS sets how many random rounds
// (default 5000).

import Foundation

/// A small seeded generator (SplitMix64): the same seed, the same run.
struct SeededRandom: RandomNumberGenerator {
  var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

let stressRounds = Int(ProcessInfo.processInfo.environment["KESTREL_STRESS"] ?? "") ?? 5000

private func fixture(_ name: String) -> Data? {
  let dir = URL(fileURLWithPath: CommandLine.arguments[1]).deletingLastPathComponent()
  return try? Data(contentsOf: dir.appendingPathComponent(name))
}

private let tsFixtures = ["twitch_160p_segment.ts", "twitch_live_next.ts", "twitch_ad_tail.ts", "twitch_live_after_ad.ts", "twitch_1080p_bframes.ts"]
/// The ones captured whole (the 1080p one is cut off part-way through, on purpose).
private let wholeTSFixtures = ["twitch_160p_segment.ts", "twitch_live_next.ts", "twitch_ad_tail.ts", "twitch_live_after_ad.ts"]

private func demuxWhole(_ data: Data) -> [DemuxedFrame] {
  var demuxer = TSDemuxer()
  return demuxer.feed(data) + demuxer.flush()
}

private func demuxChunked(_ data: Data, sizes: inout some RandomNumberGenerator, maxChunk: Int) -> [DemuxedFrame] {
  var demuxer = TSDemuxer()
  var out: [DemuxedFrame] = []
  var at = data.startIndex
  while at < data.endIndex {
    let size = Int.random(in: 1...maxChunk, using: &sizes)
    let end = min(at + size, data.endIndex)
    out += demuxer.feed(data[at..<end])
    at = end
  }
  return out + demuxer.flush()
}

/// The frames a demuxer gives depend only on the bytes, never on how they were split as they came.
func testTSSplitInvariance() {
  var random = SeededRandom(seed: 1)
  for name in tsFixtures {
    guard let data = fixture(name) else {
      check(false, "missing fixture \(name)")
      continue
    }
    let whole = demuxWhole(data)
    check(!whole.isEmpty, "\(name): frames")
    // Split once at every byte of the first and last few packets, and at every packet boundary.
    var splits = Set<Int>()
    for i in 0..<min(data.count, 188 * 6) { splits.insert(i) }
    for i in max(0, data.count - 188 * 6)..<data.count { splits.insert(i) }
    for i in stride(from: 0, through: data.count, by: 188) { splits.insert(i) }
    var bad = 0
    for split in splits.sorted() {
      var demuxer = TSDemuxer()
      let frames = demuxer.feed(data.prefix(split)) + demuxer.feed(data.dropFirst(split)) + demuxer.flush()
      if frames != whole { bad += 1 }
    }
    check(bad == 0, "\(name): split at one point gives other frames (\(bad) of \(splits.count) points)")
    // Random chunk sizes: tiny (as a slow connection hands them over) and large.
    var badChunks = 0
    for round in 0..<max(20, stressRounds / 50) {
      let frames = demuxChunked(data, sizes: &random, maxChunk: round % 2 == 0 ? 7 : 4000)
      if frames != whole { badChunks += 1 }
    }
    check(badChunks == 0, "\(name): chunked feeding gives other frames (\(badChunks) runs)")
  }
}

/// Handed over before its download closed, at any packet: what's kept is always whole frames from
/// the segment (never a half frame, which doesn't decode), and at most the one frame being put
/// together is left out.
func testCutAtEveryPacket() {
  for name in tsFixtures {
    guard let data = fixture(name) else { continue }
    let whole = demuxWhole(data)
    let wholeVideo = Set(whole.compactMap { frame -> String? in
      if case .video(let v) = frame { return "\(v.pts):\(v.data.count):\(v.data.hashValue)" }
      return nil
    })
    let wholeAudio = Set(whole.compactMap { frame -> String? in
      if case .audio(let a) = frame { return "\(a.pts):\(a.data.hashValue)" }
      return nil
    })
    var halfKept = 0
    var tooMuchDropped = 0
    var badAudio = 0
    var cuts = 0
    for cut in stride(from: 188, to: data.count, by: 188) {
      cuts += 1
      var demuxer = TSDemuxer()
      let fed = demuxer.feed(data.prefix(cut))
      var plainCopy = demuxer
      let plain = fed + plainCopy.flush()
      let dropping = fed + demuxer.flush(dropPartialVideo: true)
      for frame in dropping {
        switch frame {
        case .video(let v): if !wholeVideo.contains("\(v.pts):\(v.data.count):\(v.data.hashValue)") { halfKept += 1 }
        case .audio(let a): if !wholeAudio.contains("\(a.pts):\(a.data.hashValue)") { badAudio += 1 }
        }
      }
      let plainVideo = plain.filter { if case .video = $0 { return true } else { return false } }.count
      let keptVideo = dropping.filter { if case .video = $0 { return true } else { return false } }.count
      if plainVideo - keptVideo > 1 { tooMuchDropped += 1 }
    }
    check(halfKept == 0, "\(name): a half frame kept at a cut (\(halfKept) of \(cuts) cuts)")
    check(tooMuchDropped == 0, "\(name): more than the one frame being put together left out (\(tooMuchDropped) cuts)")
    check(badAudio == 0, "\(name): a broken sound frame at a cut (\(badAudio) cuts)")
  }
  // A whole segment handed over early (its download not yet closed): nothing lost.
  for name in wholeTSFixtures {
    guard let data = fixture(name) else { continue }
    var demuxer = TSDemuxer()
    let early = demuxer.feed(data) + demuxer.flush(dropPartialVideo: true)
    check(early == demuxWhole(data), "\(name): all in, handed over early: every frame kept")
  }
}

/// Fragmented MP4 (the 1440p channels): the same frames however the segment arrives.
func testFMP4SplitInvariance() {
  guard let initData = fixture("twitch_fmp4_init.mp4"), let segment = fixture("twitch_fmp4_segment.m4s"),
    let initSegment = FMP4Init.parse(initData)
  else { return check(false, "fMP4 fixtures") }
  var wholeDemuxer = FMP4Demuxer(initSegment: initSegment)
  let whole = wholeDemuxer.feed(segment) + wholeDemuxer.flush()
  check(!whole.isEmpty, "fMP4: frames")
  var random = SeededRandom(seed: 2)
  var bad = 0
  for round in 0..<max(20, stressRounds / 50) {
    var demuxer = FMP4Demuxer(initSegment: initSegment)
    var out: [DemuxedFrame] = []
    var at = segment.startIndex
    while at < segment.endIndex {
      let end = min(at + Int.random(in: 1...(round % 2 == 0 ? 50 : 20000), using: &random), segment.endIndex)
      out += demuxer.feed(segment[at..<end])
      at = end
    }
    out += demuxer.flush()
    if out != whole { bad += 1 }
  }
  check(bad == 0, "fMP4: chunked feeding gives other frames (\(bad) runs)")
}

/// The player's one timeline across thousands of segments: jumps marked or not, 33-bit clock wraps,
/// streams' own small offsets. Video never goes backwards and each segment carries on where the
/// last ended (to the frame).
func testTimelineLongRun() {
  var random = SeededRandom(seed: 3)
  var timeline = StreamTimeline()
  let step: Int64 = 1500  // 60 fps
  var source: Int64 = Int64.random(in: 0..<(1 << 33), using: &random)
  var lastMapped: Int64?
  var backwards = 0
  var gaps = 0
  var unmarkedJumps = 0
  let segments = max(500, stressRounds)
  for _ in 0..<segments {
    // What comes next: the stream carrying on, a jump (an ad, a reconnect), marked or not.
    let roll = Int.random(in: 0..<100, using: &random)
    var discontinuity = false
    if roll < 5 {
      source = Int64.random(in: 0..<(1 << 33), using: &random)
      discontinuity = true
    } else if roll < 8 {
      source += Int64.random(in: 90_000...900_000, using: &random)
      unmarkedJumps += 1
    }
    source &= (1 << 33) - 1
    let first = source
    timeline.beginSegment(firstPTS: first, isVideo: true, discontinuity: discontinuity)
    for frame in 0..<120 {
      let pts = (first + Int64(frame) * step) & ((1 << 33) - 1)
      let mapped = timeline.map(pts, isVideo: true)
      if let last = lastMapped {
        if mapped <= last { backwards += 1 }
        if mapped - last > step * 2 { gaps += 1 }
      }
      lastMapped = mapped
    }
    source = (first + 120 * step) & ((1 << 33) - 1)
  }
  check(backwards == 0, "timeline: video went backwards \(backwards) times over \(segments) segments")
  check(gaps == 0, "timeline: a gap in the timeline \(gaps) times (jumps should be joined on)")
  check(timeline.unmarkedSeams >= unmarkedJumps, "timeline: unmarked jumps seen (\(timeline.unmarkedSeams) of \(unmarkedJumps))")
}

/// Every parser, fed damaged copies of real input for thousands of rounds: nothing crashes, and
/// the transport stream demuxer still doesn't care how damaged bytes are split.
/// (In parts, each with its own share of the rounds: it's the longest one.)
func testParsersOnDamagedInput(part: Int, of parts: Int) {
  var random = SeededRandom(seed: 4 + UInt64(part) * 1000)
  var seeds: [Data] = []
  for name in tsFixtures + ["twitch_fmp4_init.mp4", "twitch_fmp4_segment.m4s", "usher_v2_master.m3u8"] {
    if let data = fixture(name) { seeds.append(data) }
  }
  let textSeeds = [
    "@badge-info=subscriber/12;badges=subscriber/12,premium/1;color=#1E90FF;display-name=Someone;emotes=25:0-4,12-16/1902:6-10;id=abc;mod=0;room-id=1;subscriber=1;tmi-sent-ts=1700000000000;turbo=0;user-id=2;user-type= :someone!someone@someone.tmi.twitch.tv PRIVMSG #channel :Kappa Keepo Kappa",
    "@msg-id=raid;msg-param-viewerCount=1234;msg-param-displayName=Raider :tmi.twitch.tv USERNOTICE #channel",
    "PING :tmi.twitch.tv",
    "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:100\n#EXT-X-TWITCH-PREFETCH:https://x/a.ts\n#EXT-X-PROGRAM-DATE-TIME:2026-01-01T00:00:00.000Z\n#EXTINF:2.000,live\nhttps://x/1.ts\n#EXT-X-DATERANGE:ID=\"stitched-ad-1\",CLASS=\"twitch-stitched-ad\",START-DATE=\"2026-01-01T00:00:02.000Z\",DURATION=30\n#EXTINF:2.000,Amazon\nhttps://x/2.ts\n#EXT-X-DISCONTINUITY\n#EXTINF:2.000,live\nhttps://x/3.ts\n",
    "GET /u/abc.ts HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-\r\n\r\n",
    "{\"type\":\"notification\",\"notification\":{\"pubsub\":\"{\\\"type\\\":\\\"raid_update_v2\\\",\\\"raid\\\":{\\\"target_login\\\":\\\"x\\\",\\\"viewer_count\\\":5}}\"}}",
  ]
  let base = URL(string: "https://example.com/hls/")
  var splitMismatch = 0
  for round in 0..<((stressRounds + parts - 1) / parts) {
    let useText = round % 3 == 2
    var bytes = [UInt8](useText ? Data(textSeeds.randomElement(using: &random)!.utf8) : seeds.randomElement(using: &random)!)
    for _ in 0..<Int.random(in: 1...30, using: &random) where !bytes.isEmpty {
      let i = Int.random(in: 0..<bytes.count, using: &random)
      switch Int.random(in: 0..<5, using: &random) {
      case 0: bytes[i] = UInt8.random(in: 0...255, using: &random)
      case 1: bytes[i] = [0x00, 0xFF, 0x47, 0x01, 0x0A, 0x3B, 0x2C, 0x3D].randomElement(using: &random)!
      case 2: bytes.removeSubrange(i..<min(bytes.count, i + Int.random(in: 1...500, using: &random)))
      case 3: bytes.insert(contentsOf: [UInt8](repeating: UInt8.random(in: 0...255, using: &random), count: Int.random(in: 1...64, using: &random)), at: i)
      default:
        // A piece of the input repeated elsewhere (a packet or line twice).
        let length = min(bytes.count - i, Int.random(in: 1...376, using: &random))
        let piece = Array(bytes[i..<(i + length)])
        bytes.insert(contentsOf: piece, at: Int.random(in: 0...bytes.count, using: &random))
      }
    }
    let data = Data(bytes)
    let text = String(decoding: data, as: UTF8.self)
    // Transport stream: no crash, and split-invariant even on damage.
    var whole = TSDemuxer()
    let wholeFrames = whole.feed(data) + whole.flush(dropPartialVideo: round % 2 == 0)
    var split = TSDemuxer()
    let at = Int.random(in: 0...data.count, using: &random)
    let splitFrames = split.feed(data.prefix(at)) + split.feed(data.dropFirst(at)) + split.flush(dropPartialVideo: round % 2 == 0)
    if wholeFrames != splitFrames { splitMismatch += 1 }
    _ = whole.reach()
    _ = TwitchSegmentInfo(metadata: data)
    _ = TwitchSegmentInfo.marksAd(data)
    // Fragmented MP4.
    if let initSegment = FMP4Init.parse(data) {
      var mp4 = FMP4Demuxer(initSegment: initSegment)
      _ = mp4.feed(data) + mp4.flush()
    }
    if let initSegment = seeds.count > 5 ? FMP4Init.parse(seeds[5]) : nil {
      var mp4 = FMP4Demuxer(initSegment: initSegment)
      _ = mp4.feed(data.prefix(at)) + mp4.feed(data.dropFirst(at)) + mp4.flush()
    }
    // Sound and picture bitstreams.
    _ = ADTS.frames(in: data[...])
    let units = AnnexB.units(data)
    _ = H264.parameterSets(units)
    _ = HEVC.parameterSets(units)
    _ = H264.isKeyframe(data[...])
    _ = HEVC.isKeyframe(data[...])
    // Playlists.
    _ = HLSMediaPlaylist.parse(text, base: base)
    _ = HLSMaster.parse(text, base: base)
    var list = HLSMediaPlaylist.parse(text, base: base)
    list.markAnnouncedAds()
    var line = BroadcastLine()
    for from in 0..<3 {
      var next = list
      line.number(&next, from: from % 2, fresh: round % 2 == 0)
      var planner = LiveSegmentPlanner(startBack: from)
      _ = planner.plan(LowLatencyPlaylist.text(next), dry: round % 3 == 0)
    }
    _ = LowLatencyPlaylist.filter(text, base: base ?? URL(fileURLWithPath: "/"))
    // Chat, raids, the local server's requests.
    if let message = IRCMessage.parse(text) { _ = ChatMessage(irc: message) }
    _ = ChatMessage.parseEmotes(text)
    _ = ChatMessage.parseGifs(text)
    _ = LocalHTTPServer.parse(data)
    _ = Hermes.parse(text)
  }
  check(splitMismatch == 0, "damaged transport streams: split changed the frames \(splitMismatch) times in \(stressRounds) rounds")
}

/// Playlists as Twitch sends them over a long run: each one a little further on, with ad breaks
/// coming and going, discontinuities, prefetch lines. The parse keeps every segment, in order,
/// marks the ad ones, and sequence numbers follow on.
func testPlaylistLongRun() {
  var random = SeededRandom(seed: 5)
  var sequence = 1000
  var inAd = false
  var badOrder = 0
  var badAds = 0
  var badCount = 0
  let base = URL(string: "https://video-edge.example/v1/segment/")!
  for _ in 0..<max(300, stressRounds / 5) {
    if Int.random(in: 0..<20, using: &random) == 0 { inAd.toggle() }
    var lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:6", "#EXT-X-MEDIA-SEQUENCE:\(sequence)"]
    var ads: [Bool] = []
    for i in 0..<6 {
      let ad = inAd && i >= 2
      if ad, i == 2 {
        lines.append("#EXT-X-DATERANGE:ID=\"stitched-ad-\(sequence)\",CLASS=\"twitch-stitched-ad\",START-DATE=\"2026-01-01T00:00:00.000Z\",DURATION=30.000")
      }
      if i > 0, ads.last != ad { lines.append("#EXT-X-DISCONTINUITY") }
      lines.append("#EXT-X-PROGRAM-DATE-TIME:2026-01-01T00:00:\(String(format: "%02d", (i * 2) % 60)).000Z")
      lines.append("#EXTINF:2.000,\(ad ? "Amazon" : "live")")
      lines.append("\(sequence + i).ts")
      ads.append(ad)
    }
    lines.append("#EXT-X-TWITCH-PREFETCH:\(sequence + 6).ts")
    let playlist = HLSMediaPlaylist.parse(lines.joined(separator: "\n") + "\n", base: base)
    let regular = playlist.regularSegments
    if regular.count != 6 { badCount += 1 }
    if playlist.mediaSequence != sequence { badOrder += 1 }
    for (segment, ad) in zip(regular, ads) where segment.isAd != ad { badAds += 1 }
    sequence += Int.random(in: 0...3, using: &random)
  }
  check(badCount == 0, "playlists: segments lost or added (\(badCount))")
  check(badOrder == 0, "playlists: sequence numbers off (\(badOrder))")
  check(badAds == 0, "playlists: ad segments marked wrong (\(badAds))")
}

let stressTests: [() -> Void] = [
  { testTSSplitInvariance() },
  { testCutAtEveryPacket() },
  { testFMP4SplitInvariance() },
  { testTimelineLongRun() },
  { testPlaylistLongRun() },
] + (0..<8).map { part in { testParsersOnDamagedInput(part: part, of: 8) } }
