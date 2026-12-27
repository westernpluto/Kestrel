// One stream out of several. The stream itself and the copies that take over from it during an ad all
// count their pieces from elsewhere, and an ad throws the count off by however many pieces it was cut
// into. Here they're numbered by what they show, so whichever a piece comes from, the one after it is
// the one after it. (Taken by its own numbers, the stream went back two to four seconds after an ad.)
//
// Twitch says in each playlist which piece of the broadcast it begins with, and that's the same in every
// copy. Where that's no help (a short ad with pieces on both sides of it; or it isn't said) it's told by
// when they were broadcast. All copies agree on that to the millisecond, until there's been an ad in one:
// from then on its times run late, by anything up to a piece's length, as it goes on with the piece being
// broadcast when the ad ends, and dates it from the ad's end. (Both measured on nine breaks in December
// 2026: the number was right every time, and the times 0.07 to 1.7 s late.)

import Foundation

struct BroadcastLine {
  private struct Piece {
    var number: Int
    var date: Double
    var length: Double
  }

  /// Times this close are the same (seconds).
  private static let same = 0.05

  /// The pieces last handed out, and whether their times are right (otherwise they're late, by up to
  /// a piece's length).
  private var last: [Piece] = []
  private var right = false
  /// What they came from (0: the stream itself), the last of its own numbers for them, and what's
  /// added to those.
  private var from: Int?
  private var seen = 0
  private var add = 0
  /// How late that one's times run.
  private var late: Double?
  /// The numbers handed out are the broadcast's own.
  private var trueOnes = false

  init() {}

  /// Leaves only the broadcast in `list`, numbered to follow on from what was handed out before.
  /// `from`: which copy it is (0: the stream itself); `fresh`: there's never been an ad in it.
  mutating func number(_ list: inout HLSMediaPlaylist, from source: Int, fresh: Bool) {
    // (An ad that's only been announced hasn't moved anything yet.)
    let had = list.segments.contains { $0.isAd && !$0.isPrefetch }
    list.keepBroadcast()
    guard let first = list.segments.first?.sequence else { return }
    // The same stretch as last time goes on as it was counted then.
    if from != source || first > seen || first + 1000 < seen { begin(list, from: source, fresh: fresh && !had) }
    if let late, late > 0 {
      for index in list.segments.indices { list.segments[index].pdt?.addTimeInterval(-late) }
    }
    seen = list.segments.last?.sequence ?? first
    for index in list.segments.indices { list.segments[index].sequence += add }
    // (Twitch says the piece after an ad doesn't belong to the one before. It does.)
    let known = late != nil
    if known, right {
      var before: Double?
      for index in list.segments.indices {
        let segment = list.segments[index]
        let end = before ?? last.first { $0.number + 1 == segment.sequence }.map { $0.date + $0.length }
        let date = segment.pdt?.timeIntervalSince1970
        if let end, let date, abs(end - date) < 2 * Self.same { list.segments[index].discontinuity = false }
        before = date.map { $0 + segment.duration }
      }
    }
    let pieces = list.segments.compactMap { segment in
      segment.pdt.map { Piece(number: segment.sequence, date: $0.timeIntervalSince1970, length: max(0.5, segment.duration)) }
    }
    if !pieces.isEmpty { (last, right) = (pieces, known) }
  }

  /// A stretch that isn't the last one going on: from another copy, or after an ad.
  private mutating func begin(_ list: HLSMediaPlaylist, from source: Int, fresh: Bool) {
    let begun = from != nil
    from = source
    late = fresh ? 0 : nil
    let first = list.segments[0].sequence
    if let live = list.liveSequence, trueOnes || !begun {
      trueOnes = true
      add = live - first
      // The same piece, dated twice.
      for segment in list.segments where !segment.isPrefetch && right {
        guard let known = last.first(where: { $0.number == segment.sequence + add }), let date = segment.pdt else { continue }
        let off = date.timeIntervalSince1970 - known.date
        late = abs(off) < Self.same ? 0 : off
        break
      }
    } else if begun {
      let (found, off) = lineUp(list, right: fresh)
      add = found
      late = late ?? off
    }
  }

  /// What to add to `list`'s numbers for it to go on where `last` was, and how late its times turn
  /// out to be, where that can be told. (`listRight`: they aren't.)
  private func lineUp(_ list: HLSMediaPlaylist, right listRight: Bool) -> (add: Int, late: Double?) {
    // Whether a piece dated `date` can be the one we know as `known`, and how far off it is.
    func off(_ date: Double, _ known: Piece) -> Double? {
      let later = date - known.date
      let around = max(known.length / 2, 0.4)
      let range: Range<Double>
      switch (right, listRight) {
      case (true, false): range = -Self.same..<known.length
      case (false, true): range = -known.length..<Self.same
      default: range = -around..<around
      }
      return range.contains(later) ? later : nil
    }
    let finished = list.regularSegments
    for segment in finished.reversed() {
      guard let date = segment.pdt?.timeIntervalSince1970 else { continue }
      let near = last.compactMap { piece in off(date, piece).map { (piece, $0) } }.min { abs($0.1) < abs($1.1) }
      if let (known, later) = near { return (known.number - segment.sequence, right && !listRight ? max(0, later) : nil) }
    }
    // Nothing in common: counted out from the newest.
    guard let new = finished.last ?? list.segments.last, let known = last.last else { return (0, nil) }
    let apart = new.pdt.map { ($0.timeIntervalSince1970 - known.date) / known.length } ?? 0
    let pieces: Double
    switch (right, listRight) {
    case (true, false): pieces = (apart + Self.same).rounded(.down)
    case (false, true): pieces = (apart - Self.same).rounded(.up)
    default: pieces = apart.rounded()
    }
    return (known.number + Int(max(-1e9, min(1e9, pieces))) - new.sequence, nil)
  }
}
