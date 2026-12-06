// Quality switches through Apple's decoder (macOS, VideoToolbox), the way the player switches:
// the same live stream's segments at one quality, then the next segments at another, decoded
// back to back in one go, the decoder made again when the stream's parameter sets change. Each
// way of handing over between the two decoders is tried, and the frames that don't decode are
// counted. Usage: decoder-switch [login]   (the most watched stream if none)

import CoreMedia
import Foundation
import VideoToolbox

final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  var ok = 0
  var failed: [(OSStatus, Int64)] = []
  func add(_ status: OSStatus, _ pts: CMTime) {
    lock.lock()
    if status == noErr { ok += 1 } else { failed.append((status, pts.value)) }
    lock.unlock()
  }
}

func format(_ sets: [Data]) -> CMVideoFormatDescription? {
  var out: CMVideoFormatDescription?
  let pointers = sets.map { set -> UnsafePointer<UInt8> in
    let p = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
    set.copyBytes(to: p, count: set.count)
    return UnsafePointer(p)
  }
  let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
    allocator: kCFAllocatorDefault, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sets.map(\.count),
    nalUnitHeaderLength: 4, formatDescriptionOut: &out)
  return status == noErr ? out : nil
}

func sample(_ payload: Data, format: CMVideoFormatDescription, pts: Int64, dts: Int64) -> CMSampleBuffer? {
  var block: CMBlockBuffer?
  guard CMBlockBufferCreateWithMemoryBlock(
    allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: payload.count, blockAllocator: kCFAllocatorDefault,
    customBlockSource: nil, offsetToData: 0, dataLength: payload.count, flags: 0, blockBufferOut: &block) == noErr, let block
  else { return nil }
  _ = payload.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: payload.count) }
  var timing = CMSampleTimingInfo(
    duration: CMTime(value: 1500, timescale: 90_000), presentationTimeStamp: CMTime(value: pts, timescale: 90_000),
    decodeTimeStamp: CMTime(value: dts, timescale: 90_000))
  var size = payload.count
  var out: CMSampleBuffer?
  CMSampleBufferCreateReady(
    allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
    sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &out)
  return out
}

enum Handover: String, CaseIterable {
  /// What the player did: wait for the old decoder's frames, then let it go.
  case waitThenInvalidate = "wait, then let go"
  /// Its held-back frames (kept for reordering) asked for first.
  case finishDelayedFirst = "finish delayed frames, wait, then let go"
  /// The new decoder made before the old one is let go (both briefly at once).
  case newFirst = "new decoder first, then finish and let the old one go"
}

/// Decodes the frames in order, a new decoder at each change of parameter sets.
func run(_ frames: [(VideoFrame, Int64)], handover: Handover) -> Counter {
  let counter = Counter()
  var session: VTDecompressionSession?
  var sessionFormat: CMVideoFormatDescription?
  var currentFormat: CMVideoFormatDescription?
  var currentSets = Data()
  func close(_ old: VTDecompressionSession) {
    if handover != .waitThenInvalidate { VTDecompressionSessionFinishDelayedFrames(old) }
    VTDecompressionSessionWaitForAsynchronousFrames(old)
    VTDecompressionSessionInvalidate(old)
  }
  for (frame, offset) in frames {
    let units = AnnexB.units(frame.data)
    if frame.isKeyframe, let sets = H264.parameterSetList(units) {
      let key = sets.reduce(Data(), +)
      if key != currentSets { currentFormat = format(sets); currentSets = key }
    }
    guard let fmt = currentFormat, let buffer = sample(H264.sample(units), format: fmt, pts: frame.pts + offset, dts: frame.dts + offset) else { continue }
    if sessionFormat == nil || !CMFormatDescriptionEqual(sessionFormat!, otherFormatDescription: fmt) {
      let old = session
      if let old, handover != .newFirst { close(old) }
      var made: VTDecompressionSession?
      let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
      VTDecompressionSessionCreate(
        allocator: kCFAllocatorDefault, formatDescription: fmt, decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
        outputCallback: nil, decompressionSessionOut: &made)
      if let old, handover == .newFirst { close(old) }
      session = made
      sessionFormat = fmt
    }
    guard let session else { continue }
    let status = VTDecompressionSessionDecodeFrame(
      session, sampleBuffer: buffer, flags: [._EnableAsynchronousDecompression, ._EnableTemporalProcessing], infoFlagsOut: nil
    ) { status, _, _, pts, _ in counter.add(status, pts) }
    if status != noErr { counter.add(status, CMTime(value: frame.pts + offset, timescale: 90_000)) }
  }
  if let session { close(session) }
  return counter
}

/// The frames timed as the player times them: one timeline across segments, the decode and
/// presentation times put on the frame rate's grid (see KestrelEngine.enqueue). Returns the frames
/// with their times as handed to the decoder, and how many decode times didn't go forward.
func timedAsPlayer(_ segments: [[VideoFrame]], fixed: Bool) -> (frames: [(VideoFrame, Int64)], backwards: Int, examples: [String]) {
  var timeline = StreamTimeline()
  var clock = DecodeClock()
  var grid = FrameGrid()
  var out: [(VideoFrame, Int64)] = []
  var lastDecode: Int64?
  var backwards = 0
  var examples: [String] = []
  for (index, segment) in segments.enumerated() {
    for (n, frame) in segment.enumerated() {
      if n == 0 { timeline.beginSegment(firstPTS: frame.pts, isVideo: true, discontinuity: false) }
      let mapped = timeline.map(frame.pts, isVideo: true)
      let rawDecode = frame.dts + (mapped - frame.pts)
      grid.learn(decodeTime: rawDecode)
      let time = grid.snap(mapped)
      let unclamped = min(grid.snap(rawDecode), time)
      let decodeTime = fixed ? clock.next(unclamped, presentation: time) : unclamped
      if let lastDecode, decodeTime <= lastDecode {
        backwards += 1
        if examples.count < 4 { examples.append("segment \(index) frame \(n): decode time \(decodeTime - lastDecode) after the last") }
      }
      lastDecode = decodeTime
      var timed = frame
      timed.pts = time
      timed.dts = decodeTime
      out.append((timed, 0))
    }
  }
  return (out, backwards, examples)
}

let http = URLSessionHTTPClient(timeout: 20)
func get(_ url: URL) async -> Data? {
  guard let (data, response) = try? await http.data(for: URLRequest(url: url)), response.statusCode == 200 else { return nil }
  return data
}

let done = DispatchSemaphore(value: 0)
var exitCode: Int32 = 0
Task {
  defer { done.signal() }
  var login = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""
  if login.isEmpty, let top = try? await TwitchAPI.shared.topStreams(first: 1).items.first { login = top.channel.login }
  guard let token = try? await TwitchAPI.shared.streamToken(login: login, playerType: "site", platform: "web") else { return print("no session for \(login)") }
  let masterURL = Usher.live(login: login, token: token, codecs: "h264", lowLatency: true)
  guard let masterData = await get(masterURL) else { return print("no master playlist") }
  let master = HLSMaster.parse(String(decoding: masterData, as: UTF8.self), base: masterURL)
  let videos = master.variants.filter { !$0.isAudioOnly }.sorted { $0.height > $1.height }
  guard videos.count >= 3 else { return print("only \(videos.count) renditions") }
  print("\(login): \(videos.map { "\($0.height)p\(Int($0.frameRate))" }.joined(separator: ", "))")
  // Each rendition's playlist, and the same sequence numbers from each.
  var playlists: [HLSMediaPlaylist] = []
  for variant in videos.prefix(3) {
    guard let url = URL(string: variant.uri), let data = await get(url) else { return print("no media playlist") }
    playlists.append(HLSMediaPlaylist.parse(String(decoding: data, as: UTF8.self), base: url))
  }
  var common = Set(playlists[0].regularSegments.indices.map { playlists[0].mediaSequence + $0 })
  for p in playlists.dropFirst() { common.formIntersection(p.regularSegments.indices.map { p.mediaSequence + $0 }) }
  let sequences = common.sorted().suffix(4)
  guard sequences.count == 4 else { return print("not enough segments in common") }
  func frames(_ rendition: Int, _ sequence: Int) async -> [VideoFrame] {
    let p = playlists[rendition]
    let segment = p.regularSegments[sequence - p.mediaSequence]
    guard let url = URL(string: segment.uri), let data = await get(url) else { return [] }
    var demuxer = TSDemuxer()
    return (demuxer.feed(data) + demuxer.flush()).compactMap { if case .video(let v) = $0 { return v } else { return nil } }
  }
  // Down (best, then the next), up (the third, then the best), and across, two segments each.
  let s = Array(sequences)
  let plans: [(String, [(Int, Int)])] = [
    ("down \(videos[0].height)p → \(videos[1].height)p", [(0, s[0]), (0, s[1]), (1, s[2]), (1, s[3])]),
    ("down \(videos[1].height)p → \(videos[2].height)p", [(1, s[0]), (1, s[1]), (2, s[2]), (2, s[3])]),
    ("up \(videos[2].height)p → \(videos[0].height)p", [(2, s[0]), (2, s[1]), (0, s[2]), (0, s[3])]),
  ]
  for (name, plan) in plans {
    var segments: [[VideoFrame]] = []
    for (rendition, sequence) in plan { segments.append(await frames(rendition, sequence)) }
    let all = segments.flatMap { $0 }.map { ($0, Int64(0)) }
    print("\(name): \(all.count) frames")
    // As the player times them: before the decode clock, and with it.
    for fixed in [false, true] {
      let timed = timedAsPlayer(segments, fixed: fixed)
      let timedCount = run(timed.frames, handover: .waitThenInvalidate)
      print("  as the player times them\(fixed ? " (decode times only forward)" : " (before)"): \(timedCount.ok) decoded, \(timedCount.failed.count) didn't; decode times not going forward: \(timed.backwards)"
        + (timed.examples.isEmpty ? "" : " (\(timed.examples.joined(separator: "; ")))"))
      if fixed, timed.backwards > 0 || !timedCount.failed.isEmpty { exitCode = 1 }
    }
    for handover in Handover.allCases {
      let counter = run(all, handover: handover)
      print("  \(handover.rawValue): \(counter.ok) decoded, \(counter.failed.count) didn't" + (counter.failed.isEmpty ? "" : " (\(counter.failed.prefix(4).map { "\($0.0)" }.joined(separator: ", ")))"))
    }
  }
}
done.wait()
exit(exitCode)
