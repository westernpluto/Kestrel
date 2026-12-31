// Kestrel's own player, part 1: unpacking Twitch's video as it arrives.
//
// Twitch's low-latency segments are MPEG transport streams: 188-byte packets carrying H.264 video
// (stream type 0x1B), AAC audio in ADTS frames (0x0F) and timed ID3 metadata (0x15), each
// segment starting with its own PAT/PMT and a keyframe. Video PES packets have no length (one
// frame each, ending where the next begins), with a presentation time on a 90 kHz clock and no
// decode time (no B-frames). This unpacks bytes as they come in, a few at a time from a segment
// still being made, into whole video frames and audio frames with their times, ready to hand
// to the system's decoder and renderers.

import Foundation

/// One video frame (access unit) in Annex B form (start codes before each NAL unit).
struct VideoFrame: Equatable, Sendable {
  enum Codec: Equatable, Sendable { case h264, hevc, av1 }
  var codec: Codec
  /// Presentation and decode time, 90 kHz.
  var pts: Int64
  var dts: Int64
  var data: Data
  var isKeyframe: Bool
  /// AV1 (from fragmented MP4 only): the stream's av1C configuration and picture size, for the
  /// decoder's format. Its data is the sample as stored (OBUs), not Annex B.
  var av1: AV1Config? = nil
}

/// What an AV1 decoder needs from the init segment.
struct AV1Config: Equatable, Sendable {
  /// The av1C box's contents (without its 8-byte header).
  var record: Data
  var width: Int
  var height: Int
}

/// One AAC frame (raw, its ADTS header taken off), with the stream's format.
struct AudioFrame: Equatable, Sendable {
  var pts: Int64
  var data: Data
  var config: ADTS.Config
}

enum DemuxedFrame: Equatable, Sendable {
  case video(VideoFrame)
  case audio(AudioFrame)

  var pts: Int64 {
    switch self {
    case .video(let frame): return frame.pts
    case .audio(let frame): return frame.pts
    }
  }
}

/// What a Twitch segment says about itself in its timed metadata ("segmentmetadata": a little
/// JSON in an ID3 text frame). A segment of the broadcast was ingested from the streamer's
/// encoder (`ingest_r`, when Twitch received it) and sits `stream_offset` seconds into the
/// broadcast; a stitched-in ad was never ingested (`ingest_r` and `broadc_r` 0) and starts again
/// near 0. Captured: an ad said `"ingest_r":0 ... "stream_offset":30`, the stream around it
/// `"ingest_r":1795027923252 ... "stream_offset":21130`.
struct TwitchSegmentInfo: Equatable, Sendable {
  /// Came from the streamer's encoder (not an ad Twitch stitched in).
  var ingested: Bool
  /// Seconds into the broadcast.
  var streamOffset: Double?

  /// Twitch tagged the segment as an ad outright (a second metadata frame, "content: ad").
  var markedAd = false

  /// An ad Twitch stitched in: tagged as one, or not from the streamer and only seconds into what
  /// it is (an ad's "stream offset" counts from the ad's own start: 0, 2, 4…). What Twitch shows as
  /// a stream ends isn't from the streamer either, but still says where in the broadcast it is
  /// (hours in): taken for an ad, it was covered as one.
  var isAd: Bool { markedAd || (!ingested && (streamOffset ?? 0) < Self.adOffsetLimit) }

  /// Longer than any ad break (in seconds of its own offset).
  static let adOffsetLimit: Double = 600

  /// Whether metadata bytes hold Twitch's "content: ad" tag.
  static func marksAd(_ metadata: Data) -> Bool {
    metadata.range(of: Data("content\u{0}ad".utf8)) != nil
  }

  /// From a metadata PES packet (or any bytes holding its JSON); nil without Twitch's.
  init?(metadata: Data) {
    let bytes = [UInt8](metadata)
    let marker = Array(#"{"cmd""#.utf8)
    guard bytes.count >= marker.count,
      let start = (0...(bytes.count - marker.count)).first(where: { bytes[$0..<($0 + marker.count)].elementsEqual(marker) }),
      let end = bytes[start...].firstIndex(of: UInt8(ascii: "}")),
      let object = try? JSONSerialization.jsonObject(with: Data(bytes[start...end])) as? [String: Any]
    else { return nil }
    func number(_ key: String) -> Double? { (object[key] as? NSNumber)?.doubleValue }
    guard let ingest = number("ingest_r") else { return nil }
    ingested = ingest > 0 || (number("broadc_r") ?? 0) > 0
    streamOffset = number("stream_offset")
  }
}

/// Unpacks an MPEG transport stream fed in pieces of any size.
struct TSDemuxer {
  static let packetSize = 188
  static let clock: Double = 90_000

  private enum Kind { case h264, hevc, aac, id3 }

  /// What Twitch wrote into the segment about itself (its timed ID3 metadata), once read: comes
  /// right after the PAT/PMT, ahead of the first frame.
  private(set) var twitchInfo: TwitchSegmentInfo?

  private var leftover = Data()
  private var pmtPID: Int?
  private var streams: [Int: Kind] = [:]
  /// The PES packet being put together on each elementary stream.
  private var pending: [Int: Data] = [:]
  /// The last video frame on each stream, held until the next PES: Twitch's encoders don't always
  /// line PES packets up with frames, and the first bytes of a PES (before its first start code)
  /// can be the end of the previous frame. Cut at the PES instead, frames lost their last bytes
  /// (the decoder rejected nearly all of them: a black picture on High-profile sources).
  private var heldFrames: [Int: VideoFrame] = [:]
  /// Whether each picture stream's latest packet was padded out (adaptation-field stuffing): a
  /// muxer pads the last packet of a frame so the next frame starts a packet of its own, so the
  /// frame being put together is most likely all in. A full packet means more of it is coming.
  private var videoEndsPadded: [Int: Bool] = [:]
  /// What's been unpacked so far (frames out or held): the first and newest picture times, and
  /// where the sound begins and ends.
  private var firstVideo: Int64?
  private var newestVideo: Int64?
  private var firstAudio: Int64?
  private var audioEnd: Int64?

  init() {}

  /// How far what's come in reaches so far, frames held back included: the newest picture's
  /// presentation time, and where the newest sound ends (a sound packet still coming in counts
  /// once all of it is in). With the next segment's `start`, it tells whether this one runs right
  /// up to it (nothing of it still on the way).
  func reach() -> (video: Int64?, audioEnd: Int64?) {
    var video = newestVideo
    var audio = audioEnd
    for (pid, data) in pending {
      guard let kind = streams[pid], let pts = Self.headerPTS(data) else { continue }
      switch kind {
      case .h264, .hevc: video = max(video ?? pts, pts)
      case .aac:
        guard let end = Self.audioEnd(data, pts: pts) else { continue }
        audio = max(audio ?? end, end)
      case .id3: continue
      }
    }
    return (video, audio)
  }

  /// Where its picture and sound begin (presentation times), as far as they've come in.
  func start() -> (video: Int64?, audio: Int64?) {
    var video = firstVideo
    var audio = firstAudio
    for (pid, data) in pending {
      guard let kind = streams[pid], let pts = Self.headerPTS(data) else { continue }
      switch kind {
      case .h264, .hevc: video = min(video ?? pts, pts)
      case .aac: audio = min(audio ?? pts, pts)
      case .id3: continue
      }
    }
    return (video, audio)
  }

  /// A PES packet's presentation time, once its header is in (only the header is read: this is
  /// asked as every piece of a segment comes in).
  private static func headerPTS(_ raw: Data) -> Int64? {
    guard raw.count >= 14 else { return nil }
    let d = Data(raw.prefix(14))
    guard d[0] == 0, d[1] == 0, d[2] == 1, d[7] & 0x80 != 0 else { return nil }
    return timestamp(d, 9)
  }

  /// Where a sound PES still being put together ends, once all of it (its declared length) is in.
  private static func audioEnd(_ raw: Data, pts: Int64) -> Int64? {
    let d = Data(raw)
    let declared = Int(d[4]) << 8 | Int(d[5])
    let bodyStart = 9 + Int(d[8])
    guard declared > 0, d.count >= 6 + declared, bodyStart < 6 + declared else { return nil }
    var end = pts
    for frame in ADTS.frames(in: d[bodyStart..<(6 + declared)]) {
      end += Int64((1024.0 * Self.clock / Double(frame.config.sampleRate)).rounded())
    }
    return end
  }

  /// Feeds bytes; returns the frames completed by them, in stream order.
  mutating func feed(_ bytes: Data) -> [DemuxedFrame] {
    var data = leftover
    data.append(bytes)
    var out: [DemuxedFrame] = []
    var offset = data.startIndex
    // Find the first sync byte (a stream joined mid-packet).
    while offset < data.endIndex, data[offset] != 0x47 { offset += 1 }
    while data.endIndex - offset >= Self.packetSize {
      if data[offset] != 0x47 {
        // Lost sync: look for it again.
        offset += 1
        while offset < data.endIndex, data[offset] != 0x47 { offset += 1 }
        continue
      }
      packet(data[offset..<(offset + Self.packetSize)], into: &out)
      offset += Self.packetSize
    }
    leftover = Data(data[offset...])
    return out
  }

  /// The end of the stream (a segment that's complete): the last frames on each stream.
  /// The rest, at the segment's end. `dropPartialVideo`: handed over before the download closed,
  /// so the picture frame still being put together is left out unless its last packet was padded
  /// (the frame's end).
  mutating func flush(dropPartialVideo: Bool = false) -> [DemuxedFrame] {
    var out: [DemuxedFrame] = []
    for (pid, data) in pending.sorted(by: { $0.key < $1.key }) where !data.isEmpty {
      guard let kind = streams[pid] else { continue }
      if dropPartialVideo, kind == .h264 || kind == .hevc, videoEndsPadded[pid] != true {
        finishHeldFrame(from: data, pid: pid, into: &out)
        continue
      }
      if kind == .id3 {
        readMetadata(data)
      } else {
        pes(data, kind: kind, pid: pid, into: &out)
      }
    }
    for (_, frame) in heldFrames.sorted(by: { $0.key < $1.key }) { out.append(.video(frame)) }
    heldFrames = [:]
    videoEndsPadded = [:]
    pending = [:]
    leftover = Data()
    // (In decode order: sorting by presentation time put B-frames out of order.)
    return out
  }

  private mutating func packet(_ p: Data.SubSequence, into out: inout [DemuxedFrame]) {
    let b = p.startIndex
    let unitStart = p[b + 1] & 0x40 != 0
    let pid = Int(p[b + 1] & 0x1F) << 8 | Int(p[b + 2])
    let adaptation = (p[b + 3] >> 4) & 0x3
    var start = b + 4
    if adaptation & 0x2 != 0 {
      start += 1 + Int(p[b + 4])
    }
    guard adaptation & 0x1 != 0, start < p.endIndex else { return }
    let payload = p[start...]

    if pid == 0 {
      if unitStart { parsePAT(payload) }
      return
    }
    if pid == pmtPID {
      if unitStart { parsePMT(payload) }
      return
    }
    guard let kind = streams[pid] else { return }
    if kind == .id3 {
      // Only until the segment has said it's an ad (its first metadata says where it came from; a
      // later one can tag it as an ad).
      guard twitchInfo?.markedAd != true else { return }
      if unitStart {
        pending[pid] = Data(payload)
      } else if pending[pid] != nil {
        pending[pid]!.append(contentsOf: payload)
      }
      if let data = pending[pid], data.count >= 6 {
        let declared = Int(data[data.startIndex + 4]) << 8 | Int(data[data.startIndex + 5])
        if declared == 0 || data.count >= 6 + declared {
          readMetadata(data)
          pending[pid] = nil
        }
      }
      return
    }
    if kind == .h264 || kind == .hevc {
      // (A frame's first packet carries a short adaptation field for the clock, not padding.)
      videoEndsPadded[pid] = adaptation & 0x2 != 0 && (!unitStart || Int(p[b + 4]) > 7)
    }
    if unitStart {
      if let previous = pending[pid], !previous.isEmpty { pes(previous, kind: kind, pid: pid, into: &out) }
      pending[pid] = Data(payload)
    } else if pending[pid] != nil {
      pending[pid]!.append(contentsOf: payload)
    } else {
      return
    }
    // Sound comes in PES packets that say how long they are: out as soon as one is all in, rather
    // than when the next one begins. A segment's last packet otherwise waited for the segment's
    // end, and when the player moved on to the next segment first, the packet (about a tenth of a
    // second of sound) was lost: a skip in the sound at the seam.
    if kind == .aac, let data = pending[pid], data.count >= 6 {
      let b = data.startIndex
      let declared = Int(data[b + 4]) << 8 | Int(data[b + 5])
      if declared > 0, data.count >= 6 + declared {
        pes(data, kind: kind, pid: pid, into: &out)
        pending[pid] = nil
      }
    }
  }

  private mutating func readMetadata(_ pes: Data) {
    if twitchInfo == nil { twitchInfo = TwitchSegmentInfo(metadata: pes) }
    if TwitchSegmentInfo.marksAd(pes) {
      if twitchInfo != nil { twitchInfo?.markedAd = true } else { adMarkSeen = true }
    }
    if adMarkSeen, twitchInfo != nil { twitchInfo?.markedAd = true }
  }

  /// The "content: ad" tag came before the segment's main metadata.
  private var adMarkSeen = false

  /// A PSI section's bytes, past its pointer field.
  private static func section(_ payload: Data.SubSequence) -> Data.SubSequence? {
    guard let pointer = payload.first else { return nil }
    let start = payload.startIndex + 1 + Int(pointer)
    return start < payload.endIndex ? payload[start...] : nil
  }

  private mutating func parsePAT(_ payload: Data.SubSequence) {
    guard let s = Self.section(payload), s.count >= 12 else { return }
    let b = s.startIndex
    let length = Int(s[b + 1] & 0x0F) << 8 | Int(s[b + 2])
    var i = b + 8
    let end = min(s.endIndex, b + 3 + length - 4)
    while i + 4 <= end {
      let program = Int(s[i]) << 8 | Int(s[i + 1])
      let pid = Int(s[i + 2] & 0x1F) << 8 | Int(s[i + 3])
      if program != 0 {
        pmtPID = pid
        return
      }
      i += 4
    }
  }

  private mutating func parsePMT(_ payload: Data.SubSequence) {
    guard let s = Self.section(payload), s.count >= 16 else { return }
    let b = s.startIndex
    let length = Int(s[b + 1] & 0x0F) << 8 | Int(s[b + 2])
    let infoLength = Int(s[b + 10] & 0x0F) << 8 | Int(s[b + 11])
    var i = b + 12 + infoLength
    let end = min(s.endIndex, b + 3 + length - 4)
    var found: [Int: Kind] = [:]
    while i + 5 <= end {
      let type = s[i]
      let pid = Int(s[i + 1] & 0x1F) << 8 | Int(s[i + 2])
      let esInfo = Int(s[i + 3] & 0x0F) << 8 | Int(s[i + 4])
      switch type {
      case 0x1B: found[pid] = .h264
      case 0x24: found[pid] = .hevc
      case 0x0F: found[pid] = .aac
      case 0x15: found[pid] = .id3
      default: break
      }
      i += 5 + esInfo
    }
    if !found.isEmpty { streams = found }
  }

  /// Where the first Annex B start code (00 00 01, or 00 00 00 01) begins.
  private static func firstStartCode(_ body: Data.SubSequence) -> Int? {
    var i = body.startIndex
    while i + 2 < body.endIndex {
      if body[i] == 0, body[i + 1] == 0 {
        if body[i + 2] == 1 { return i }
        if body[i + 2] == 0, i + 3 < body.endIndex, body[i + 3] == 1 { return i }
      }
      i += 1
    }
    return nil
  }

  /// Cut short with a PES packet part-way in: the frame it begins is left out, and the frame held
  /// before it goes out only if this packet shows where that one ended (its first start code). A
  /// frame can carry on into the next PES packet (Twitch's streams do, now and then: the bytes
  /// before its first start code), so without that start code the held frame may be missing its
  /// end too, and is left out as well.
  private mutating func finishHeldFrame(from raw: Data, pid: Int, into out: inout [DemuxedFrame]) {
    guard let previous = heldFrames.removeValue(forKey: pid) else { return }
    let d = Data(raw)
    guard d.count >= 9, d[0] == 0, d[1] == 0, d[2] == 1 else { return }
    let bodyStart = 9 + Int(d[8])
    guard bodyStart < d.count else { return }
    let body = d[bodyStart...]
    guard let start = Self.firstStartCode(body) else { return }
    var whole = previous
    whole.data.append(contentsOf: body[body.startIndex..<start])
    out.append(.video(whole))
  }

  /// A 33-bit PES timestamp.
  private static func timestamp(_ d: Data, _ i: Int) -> Int64 {
    Int64(d[i] >> 1 & 0x07) << 30 | Int64(d[i + 1]) << 22 | Int64(d[i + 2] >> 1) << 15 | Int64(d[i + 3]) << 7
      | Int64(d[i + 4] >> 1)
  }

  private mutating func pes(_ raw: Data, kind: Kind, pid: Int, into out: inout [DemuxedFrame]) {
    let d = Data(raw)  // zero-based
    guard d.count >= 9, d[0] == 0, d[1] == 0, d[2] == 1 else { return }
    let flags = d[7]
    let headerLength = Int(d[8])
    let bodyStart = 9 + headerLength
    guard bodyStart <= d.count, flags & 0x80 != 0, d.count >= 14 else { return }
    let pts = Self.timestamp(d, 9)
    let dts = flags & 0x40 != 0 && d.count >= 19 ? Self.timestamp(d, 14) : pts
    // A bounded PES (audio) ends at its length; an unbounded one (video) where the next began.
    let declared = Int(d[4]) << 8 | Int(d[5])
    let end = declared > 0 ? min(d.count, 6 + declared) : d.count
    guard bodyStart < end else { return }
    let body = d[bodyStart..<end]
    switch kind {
    case .h264, .hevc:
      // Bytes before the first start code finish the previous frame; it goes out now.
      let start = Self.firstStartCode(body) ?? body.endIndex
      if var previous = heldFrames[pid] {
        previous.data.append(contentsOf: body[body.startIndex..<start])
        out.append(.video(previous))
        heldFrames[pid] = nil
      }
      guard start < body.endIndex else { return }
      let data = Data(body[start...])
      let codec: VideoFrame.Codec = kind == .h264 ? .h264 : .hevc
      let key = kind == .h264 ? H264.isKeyframe(data[...]) : HEVC.isKeyframe(data[...])
      heldFrames[pid] = VideoFrame(codec: codec, pts: pts, dts: dts, data: data, isKeyframe: key)
      firstVideo = min(firstVideo ?? pts, pts)
      newestVideo = max(newestVideo ?? pts, pts)
    case .id3:
      return
    case .aac:
      var time = pts
      for frame in ADTS.frames(in: body) {
        out.append(.audio(AudioFrame(pts: time, data: frame.payload, config: frame.config)))
        time += Int64((1024.0 * Self.clock / Double(frame.config.sampleRate)).rounded())
      }
      if time > pts {
        firstAudio = min(firstAudio ?? pts, pts)
        audioEnd = max(audioEnd ?? time, time)
      }
    }
  }
}

// MARK: - H.264 / HEVC

enum AnnexB {
  /// The NAL units in Annex B data (start codes taken off).
  static func units(_ data: Data) -> [Data] {
    let base = data.startIndex
    return ranges(data).map { data.subdata(in: (base + $0.lowerBound)..<(base + $0.upperBound)) }
  }

  /// Each NAL unit's first byte (its header, which says its type), without copying the units: for
  /// telling a keyframe, asked of every frame as it's unpacked.
  static func headers(_ data: Data) -> [UInt8] {
    let base = data.startIndex
    return ranges(data).map { data[base + $0.lowerBound] }
  }

  /// Where each NAL unit is (offsets from the data's start). Read straight from memory, three bytes
  /// at a time where a start code can't begin (byte by byte through `Data`, this was most of the
  /// time unpacking a transport stream segment took, on the main thread).
  static func ranges(_ data: Data) -> [Range<Int>] {
    let count = data.count
    guard count >= 3 else { return [] }
    var found: [Range<Int>] = []
    data.withUnsafeBytes { raw in
      guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return }
      var start = -1
      var i = 0
      while i + 3 <= count {
        // A start code (00 00 01) can't begin at i, i+1 or i+2 when the byte at i+2 is above 1.
        if p[i + 2] > 1 {
          i += 3
          continue
        }
        if p[i] == 0, p[i + 1] == 0, p[i + 2] == 1 {
          if start >= 0 {
            var end = i
            if end > start, p[end - 1] == 0 { end -= 1 }  // the 4-byte form's leading zero
            if end > start { found.append(start..<end) }
          }
          i += 3
          start = i
        } else {
          i += 1
        }
      }
      if start >= 0, start < count { found.append(start..<count) }
    }
    return found
  }

  /// Each NAL unit behind a 4-byte big-endian length (what the system's decoder takes), leaving
  /// out the ones `skip` picks (parameter sets, which go in the format, and delimiters).
  /// Each unit once, in order.
  static func distinct(_ units: [Data]) -> [Data] {
    var seen = Set<Data>()
    return units.filter { seen.insert($0).inserted }
  }

  static func lengthPrefixed(_ units: [Data], skip: (Data) -> Bool) -> Data {
    var out = Data()
    for unit in units where !unit.isEmpty && !skip(unit) {
      var length = UInt32(unit.count).bigEndian
      withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
      out.append(unit)
    }
    return out
  }
}

enum H264 {
  static func type(_ unit: Data) -> UInt8 { (unit.first ?? 0) & 0x1F }

  static func isKeyframe(_ data: Data.SubSequence) -> Bool {
    AnnexB.headers(Data(data)).contains { $0 & 0x1F == 5 }
  }

  /// The sequence and picture parameter sets in a frame (a keyframe carries them).
  static func parameterSets(_ units: [Data]) -> (sps: Data, pps: Data)? {
    guard let sps = units.first(where: { type($0) == 7 }), let pps = units.first(where: { type($0) == 8 }) else { return nil }
    return (sps, pps)
  }

  /// What the decoder is given: everything but parameter sets and access unit delimiters.
  static func sample(_ units: [Data]) -> Data {
    AnnexB.lengthPrefixed(units) { [7, 8, 9].contains(type($0)) }
  }

  /// Every SPS and PPS (each once), for the decoder's format. An encoder may use more than one
  /// picture parameter set (one for keyframes, another for the frames between): given only the
  /// first, the decoder could read the keyframes and nothing in between (the picture held for a
  /// segment at a time).
  static func parameterSetList(_ units: [Data]) -> [Data]? {
    let sps = AnnexB.distinct(units.filter { type($0) == 7 })
    let pps = AnnexB.distinct(units.filter { type($0) == 8 })
    guard !sps.isEmpty, !pps.isEmpty else { return nil }
    return sps + pps
  }
}

enum HEVC {
  static func type(_ unit: Data) -> UInt8 { ((unit.first ?? 0) >> 1) & 0x3F }

  static func isKeyframe(_ data: Data.SubSequence) -> Bool {
    AnnexB.headers(Data(data)).contains { (16...21).contains(($0 >> 1) & 0x3F) }
  }

  static func parameterSets(_ units: [Data]) -> (vps: Data, sps: Data, pps: Data)? {
    guard let vps = units.first(where: { type($0) == 32 }), let sps = units.first(where: { type($0) == 33 }),
      let pps = units.first(where: { type($0) == 34 })
    else { return nil }
    return (vps, sps, pps)
  }

  static func sample(_ units: [Data]) -> Data {
    AnnexB.lengthPrefixed(units) { [32, 33, 34, 35].contains(type($0)) }
  }

  /// Every VPS, SPS and PPS (each once), for the decoder's format (see H264.parameterSetList).
  static func parameterSetList(_ units: [Data]) -> [Data]? {
    let vps = AnnexB.distinct(units.filter { type($0) == 32 })
    let sps = AnnexB.distinct(units.filter { type($0) == 33 })
    let pps = AnnexB.distinct(units.filter { type($0) == 34 })
    guard !vps.isEmpty, !sps.isEmpty, !pps.isEmpty else { return nil }
    return vps + sps + pps
  }
}

// MARK: - AAC (ADTS)

enum ADTS {
  struct Config: Equatable, Sendable {
    /// MPEG-4 audio object type (2: AAC LC).
    var objectType: Int
    var sampleRateIndex: Int
    var channels: Int

    static let sampleRates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
    var sampleRate: Int { sampleRateIndex < Self.sampleRates.count ? Self.sampleRates[sampleRateIndex] : 44100 }

    /// The AudioSpecificConfig the system's decoder wants (2 bytes).
    var audioSpecificConfig: Data {
      let value = UInt16(objectType & 0x1F) << 11 | UInt16(sampleRateIndex & 0x0F) << 7 | UInt16(channels & 0x0F) << 3
      return Data([UInt8(value >> 8), UInt8(value & 0xFF)])
    }
  }

  struct Frame: Equatable {
    var config: Config
    var payload: Data
  }

  /// The ADTS frames in a PES body.
  static func frames(in body: Data.SubSequence) -> [Frame] {
    let d = Data(body)
    var frames: [Frame] = []
    var i = 0
    while i + 7 <= d.count {
      guard d[i] == 0xFF, d[i + 1] & 0xF0 == 0xF0 else {
        i += 1
        continue
      }
      let protectionAbsent = d[i + 1] & 0x01 == 1
      let objectType = Int(d[i + 2] >> 6) + 1
      let rateIndex = Int(d[i + 2] >> 2 & 0x0F)
      let channels = Int(d[i + 2] & 0x01) << 2 | Int(d[i + 3] >> 6)
      let length = Int(d[i + 3] & 0x03) << 11 | Int(d[i + 4]) << 3 | Int(d[i + 5] >> 5)
      let header = protectionAbsent ? 7 : 9
      guard length > header, i + length <= d.count else { break }
      frames.append(
        Frame(
          config: Config(objectType: objectType, sampleRateIndex: rateIndex, channels: channels),
          payload: Data(d[(i + header)..<(i + length)])))
      i += length
    }
    return frames
  }
}

// MARK: - One timeline across segments

/// Keeps the stream's timestamps on one continuous timeline. Inside a stream they run on, but at
/// a discontinuity (an ad-free copy swapped in for an ad, a broadcaster's restart) they jump; the
/// player's clock mustn't. Each segment's times are moved by an offset chosen so it carries on
/// right where the previous one ended. The 33-bit clock's wrap (every 26.5 hours) is handled the
/// same way.
///
/// All copies of a live stream carry the same times for the same picture, in every quality, whatever the
/// playlist says about how they go together. So a segment that begins with what's been had already is
/// known by its clock, and what's been had of it can be left out (see `Join.again`).
struct StreamTimeline {
  /// How a segment's start goes with what came before it.
  enum Join: Equatable {
    case follows
    /// It begins with what's been had already.
    case again
    /// It was joined on, though it starts this much later (or, below 0, earlier).
    case joined(Int64)
  }

  private var offset: Int64 = 0
  /// The latest time handed out (on the timeline).
  private(set) var lastTime: Int64?
  /// Each track's latest time and frame length: a segment's start is checked against the same
  /// track's end (a stream's audio can sit a couple of hundred ms off its video at a segment's
  /// start, so comparing one with the other saw a jump at every segment and shifted it: a gap in
  /// the sound each time).
  private var lastVideo: Int64?
  private var previousVideo: Int64?
  private var videoSteps: [Int64] = []
  private var lastAudio: Int64?
  private var audioStep: Int64 = 1920
  /// The first segment's first time: the timeline starts there.
  private(set) var origin: Int64?
  /// Segments that didn't follow on in time without the playlist marking it, and where the last
  /// one began on the timeline: an ad stitched into the segment being made shows this way before
  /// the playlist says so (it says once the segment's done, two seconds later).
  private(set) var unmarkedSeams = 0
  private(set) var lastUnmarkedSeam: Int64?
  /// How far off a segment's start may be and still count as following on (60 ms: under four
  /// frames at 60 fps).
  static let seamTolerance: Int64 = 5400
  /// No picture came for a while, only sound: the next one's checked against the sound instead of the
  /// last picture, minutes back (that moved the whole stream by those minutes). Sound and picture can
  /// begin a few hundred ms apart, so it's given more room.
  private var pictureRested = false
  static let restedTolerance: Int64 = 63_000
  /// A live segment that starts up to this much before what's been had says the same again (12 s).
  static let againWithin: Int64 = 12 * 90_000

  init() {}

  /// A video frame's length: the smallest step between frames lately (in decode order, frames
  /// with B-frames jump about, but neighbours in time are always a frame apart somewhere).
  var videoStep: Int64 { videoSteps.min() ?? 3000 }

  /// A segment begins with a frame stamped `firstPTS` (video or audio); `discontinuity` when the
  /// playlist marks one; `live`: from a live stream or a copy of it, told by its clock.
  @discardableResult
  mutating func beginSegment(firstPTS: Int64, isVideo: Bool = true, discontinuity: Bool, live: Bool = false) -> Join {
    guard let last = lastTime else {
      origin = firstPTS
      return .follows
    }
    let mapped = firstPTS + offset
    if isVideo, pictureRested {
      pictureRested = false
      if abs(mapped - last) <= Self.restedTolerance { return .follows }
    }
    // A segment that doesn't carry on where the last one ended (by more than a few frames, either
    // way) is joined on seamlessly, marked or not. Twitch's main stream and the ad-free copy
    // swapped in for an ad are encoded separately, and their times can be a tenth of a second
    // apart: the jump at each swap played as silence and a held picture (or overlapping sound),
    // a stutter in both. Within a stream, segments follow on to the frame.
    let expected: Int64
    if isVideo, let lastVideo {
      expected = lastVideo + videoStep
    } else if !isVideo, let lastAudio {
      expected = lastAudio + audioStep
    } else {
      expected = last + videoStep
    }
    let off = mapped - expected
    if abs(off) <= Self.seamTolerance, live || !discontinuity { return .follows }
    if live, off < 0, off >= -Self.againWithin { return .again }
    if !discontinuity {
      unmarkedSeams += 1
      lastUnmarkedSeam = expected
    }
    offset = expected - firstPTS
    return .joined(off)
  }

  /// Only sound has been coming in, and the picture's about to come back (see `pictureRested`).
  mutating func restedPicture() {
    pictureRested = true
    lastVideo = nil
    previousVideo = nil
  }

  /// Where `pts` is on the timeline, without noting it.
  func place(_ pts: Int64) -> Int64 { pts + offset }

  /// Whether a frame has been had already, from another copy.
  func had(_ pts: Int64, isVideo: Bool) -> Bool {
    if isVideo { return lastVideo.map { place(pts) < $0 + videoStep / 2 } ?? false }
    return lastAudio.map { place(pts) < $0 + audioStep / 2 } ?? false
  }

  /// Whether everything in a segment this long, beginning with the picture at `start`, has been.
  func hadAll(from start: Int64, seconds: Double) -> Bool {
    lastVideo.map { place(start) + Int64(seconds * 90_000) <= $0 + 9000 } ?? false
  }

  /// A frame's time on the timeline.
  mutating func map(_ pts: Int64, isVideo: Bool) -> Int64 {
    var time = pts + offset
    // The 33-bit wrap inside a segment.
    if let last = lastTime, last - time > (1 << 32) {
      offset += 1 << 33
      time += 1 << 33
    }
    if isVideo {
      if let previous = previousVideo {
        let step = abs(time - previous)
        if step > 0, step < 9000 {
          videoSteps.append(step)
          if videoSteps.count > 60 { videoSteps.removeFirst(videoSteps.count - 60) }
        }
      }
      previousVideo = time
      if lastVideo.map({ time > $0 }) ?? true { lastVideo = time }
    } else {
      if let previous = lastAudio, time > previous, time - previous < 9000 { audioStep = time - previous }
      if lastAudio.map({ time > $0 }) ?? true { lastAudio = time }
    }
    if lastTime.map({ time > $0 }) ?? true { lastTime = time }
    return time
  }
}

/// Leaves out of a segment what's been had already (see `StreamTimeline.Join.again`). When the first
/// new picture isn't a whole one, the ones it leans on go before it, to be decoded but not shown.
struct RepeatFilter {
  private var held: [VideoFrame] = []

  init() {}

  mutating func pass(_ frame: DemuxedFrame, on timeline: StreamTimeline) -> [(frame: DemuxedFrame, hidden: Bool)] {
    switch frame {
    case .audio(let audio): return timeline.had(audio.pts, isVideo: false) ? [] : [(frame, false)]
    case .video(let video):
      if video.isKeyframe { held = [] }
      if timeline.had(video.pts, isVideo: true) {
        held.append(video)
        return []
      }
      defer { held = [] }
      return held.map { (.video($0), true) } + [(frame, false)]
    }
  }
}

/// Evens out frame times that were rounded to whole milliseconds on the way in (RTMP carries
/// milliseconds: 60 frames a second arrive 16, 17, 17 ms apart instead of 16.67). On a 120 Hz
/// screen that jitter lands some frames a refresh early or late, so one shows twice as long as
/// the next: a fast, constant judder. Once the rhythm matches a standard frame rate, each time is
/// put on that rate's exact grid (never more than a third of a frame from where it was, so
/// sound stays in step and decode order is kept).
struct FrameGrid {
  /// The exact frame length on the 90 kHz clock, once known.
  private(set) var nominal: Double?
  private var base: Int64?
  /// The current run of evenly following frames: where it began and how many since.
  private var runStart: Int64?
  private var runFrames = 0
  private var lastDecode: Int64?

  static let rates: [Double] = [24, 25, 30, 48, 50, 60, 120, 24000.0 / 1001, 30000.0 / 1001, 60000.0 / 1001]

  init() {}

  /// Learns from a frame's decode time (these come in order).
  mutating func learn(decodeTime dts: Int64) {
    defer { lastDecode = dts }
    guard let last = lastDecode, dts > last, dts - last < 9000 else {
      runStart = dts
      runFrames = 0
      return
    }
    runFrames += 1
    // The average over the whole run: millisecond rounding is worth under a millisecond in all.
    // From the sixth frame (a tenth of a second): waiting for twenty, every start and every
    // switch between an ad and the stream (each at its own rate) showed a third of a second of
    // frames 16 and 17 ms apart, a judder (found by the live soak). Close rates (60 and 59.94)
    // are told apart as the run grows, the tolerance narrowing with it.
    guard let start = runStart, runFrames >= 6 else { return }
    let average = Double(dts - start) / Double(runFrames)
    // How close counts as a match: two milliseconds of rounding over the run, so 60 and 59.94
    // (a tenth of a percent apart) are told apart once the run is a few seconds long.
    let tolerance = 0.0003 + 180 / Double(dts - start)
    // The current rate stays while it fits (no flipping between close ones).
    if let nominal, abs(nominal - average) / nominal < tolerance { return }
    let match = Self.rates.map { 90_000 / $0 }.min { abs($0 - average) < abs($1 - average) }
    if let match, abs(match - average) / match < tolerance {
      if nominal != match { base = nil }
      nominal = match
    } else if runFrames >= 60 {
      nominal = nil
      base = nil
    }
  }

  /// A time on the grid (as is, until the rate is known).
  mutating func snap(_ time: Int64) -> Int64 {
    guard let nominal else { return time }
    guard let base else {
      self.base = time
      return time
    }
    let steps = (Double(time - base) / nominal).rounded()
    let snapped = base + Int64((steps * nominal).rounded())
    if Double(abs(snapped - time)) > nominal / 3 {
      // Off the grid (a jump, a new rendition): a new grid from here.
      self.base = time
      return time
    }
    return snapped
  }

  mutating func reset() {
    self = FrameGrid()
  }
}

/// Decode times handed to the decoder only go forward. Twitch's qualities are encoded apart, and
/// how far a frame's decode time sits before its presentation time differs between them: at a
/// switch of quality (or a jump in the stream), the new segment's first frame could come with a
/// decode time at or before the last one's, and the decoder turned it down as bad data (-8969 at
/// the first keyframe of nearly every quality switch in the simulator soak). Each is kept at
/// least a tick after the last, and never after its own presentation time.
struct DecodeClock {
  private(set) var last: Int64?
  init() {}
  mutating func next(_ decodeTime: Int64, presentation: Int64) -> Int64 {
    var time = decodeTime
    if let last, time <= last { time = min(last + 1, presentation) }
    last = max(last ?? time, time)
    return time
  }
  mutating func reset() { last = nil }
}

// MARK: - Which segments to fetch

/// Decides, from each new playlist, which segments to fetch next and in what order: every
/// segment once, including the ones still being made (Twitch's prefetch hints, fetched while they
/// download in real time), and no further back than `startBack` segments when starting.
struct LiveSegmentPlanner {
  struct Planned: Equatable {
    var sequence: Int
    var uri: String
    /// Still being made (a prefetch hint): it downloads in real time.
    var live: Bool
    var discontinuity: Bool
    var programDate: Date?
    /// The fragmented MP4 initialization segment (#EXT-X-MAP) in force, if the stream has one.
    var mapURI: String? = nil
    /// How long it is (seconds).
    var duration = 2.0
  }

  /// How many complete segments before the newest to start from. (At least one where they only come
  /// whole: by the time the next is there, the newest alone would just have run out.)
  var startBack = 1
  private(set) var nextSequence: Int?
  /// A segment that turned out to be an ad's.
  private var spoilt: (sequence: Int, uri: String, since: Date)?

  init(startBack: Int = 1) {
    self.startBack = startBack
  }

  /// This one turned out to be an ad's: it and what's after it aren't asked for again until those
  /// numbers are another copy's, and then they are.
  mutating func leaveOut(sequence: Int, uri: String, now: Date = Date()) {
    nextSequence = sequence
    if spoilt == nil { spoilt = (sequence, uri, now) }
  }

  /// Those from `sequence` on are to be asked for again (at another quality).
  mutating func goBack(to sequence: Int) {
    if let next = nextSequence, sequence < next { nextSequence = sequence }
  }

  /// The segment numbered `sequence`, as this playlist has it.
  static func segment(_ sequence: Int, in text: String) -> Planned? {
    var all = LiveSegmentPlanner(startBack: 0)
    all.nextSequence = sequence
    return all.plan(text).first { $0.sequence == sequence }
  }

  /// The segments to fetch from this playlist, in order. `dry`: there's nothing left to play after an
  /// ad was waited out, so from its newest whole segment, which is there to be had now, not from where
  /// it stopped.
  mutating func plan(_ text: String, dry: Bool = false, now: Date = Date()) -> [Planned] {
    var mediaSequence = 0
    var segments: [Planned] = []
    var pendingDiscontinuity = false
    var pendingDate: Date?
    var pendingDuration = 2.0
    var prefetch: [String] = []
    var map: String?
    let cut = text.contains(LowLatencyPlaylist.cutTag)
    for raw in HLS.lines(text) {
      let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.hasPrefix("#EXT-X-MAP:") {
        map = HLS.attributes(Substring(line))["URI"]
      } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
        mediaSequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
      } else if line.hasPrefix("#EXT-X-DISCONTINUITY"), !line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
        pendingDiscontinuity = true
      } else if line.hasPrefix("#EXT-X-PROGRAM-DATE-TIME:") {
        pendingDate = HLSDate.parse(String(line.dropFirst("#EXT-X-PROGRAM-DATE-TIME:".count)))
      } else if line.hasPrefix("#EXTINF:") {
        pendingDuration = HLS.sane(Double(line.dropFirst("#EXTINF:".count).prefix { $0 != "," }), or: 2)
      } else if line.hasPrefix("#EXT-X-TWITCH-PREFETCH:") {
        prefetch.append(String(line.dropFirst("#EXT-X-TWITCH-PREFETCH:".count)))
      } else if !line.isEmpty, !line.hasPrefix("#") {
        segments.append(
          Planned(
            sequence: mediaSequence + segments.count, uri: line, live: false, discontinuity: pendingDiscontinuity,
            programDate: pendingDate, mapURI: map, duration: pendingDuration))
        pendingDiscontinuity = false
        pendingDate = nil
      }
    }
    // The prefetch hints follow the last complete segment, two seconds apart.
    let lastDate = segments.last?.programDate
    for (index, uri) in prefetch.enumerated() {
      segments.append(
        Planned(
          sequence: mediaSequence + segments.count, uri: uri, live: true, discontinuity: false,
          programDate: lastDate.map { $0.addingTimeInterval(2 * Double(index + 1)) }, mapURI: map))
    }
    var completeCount = segments.count - prefetch.count
    if let spoilt {
      if let index = segments.firstIndex(where: { $0.sequence == spoilt.sequence && $0.uri == spoilt.uri }) {
        segments.removeSubrange(index...)
        completeCount = min(completeCount, index)
      } else if let last = segments.last, last.sequence >= spoilt.sequence {
        self.spoilt = nil
      }
      if now.timeIntervalSince(spoilt.since) > 6 { self.spoilt = nil }
    }
    guard let first = segments.first, let last = segments.last else { return [] }
    // Starting: a little behind the newest complete one, then everything after it.
    let back = max(startBack, prefetch.isEmpty && !cut ? 1 : 0)
    let start = segments[min(max(0, completeCount - 1 - back), segments.count - 1)].sequence
    var next = nextSequence ?? start
    if dry, nextSequence != nil, completeCount > 0 { next = max(next, segments[completeCount - 1].sequence) }
    // Fell further behind than the playlist reaches: carry on from its start.
    next = max(next, first.sequence)
    // The numbering started over (the broadcaster came back): from the newest again.
    if last.sequence + 30 < next { next = start }
    nextSequence = next
    let wanted = segments.filter { $0.sequence >= next }
    if let last = wanted.last { nextSequence = last.sequence + 1 }
    return wanted
  }
}
