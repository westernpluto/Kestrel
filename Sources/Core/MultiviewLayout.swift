// Where each picture goes in multi-view, the way multi-stream sites (MultiTwitch, Twitch Theater,
// multistre.am) arrange them: every picture 16:9 and as big as the space allows.

import Foundation

#if canImport(CoreGraphics)
  import CoreGraphics
#endif

enum MultiviewLayout {
  /// Equal pictures in whichever grid makes them biggest (two side by side when wide, stacked when
  /// tall, 2×2 for four…), centred; a last row that isn't full is centred too.
  static func grid(count: Int, in size: CGSize, spacing: CGFloat = 2) -> [CGRect] {
    guard count > 0, size.width > 1, size.height > 1 else { return [] }
    var best = (columns: 1, rows: count, width: CGFloat(0))
    for columns in 1...count {
      let rows = (count + columns - 1) / columns
      let width = min(
        (size.width - spacing * CGFloat(columns - 1)) / CGFloat(columns),
        (size.height - spacing * CGFloat(rows - 1)) / CGFloat(rows) * 16 / 9)
      if width > best.width + 0.5 { best = (columns, rows, width) }
    }
    let width = best.width.rounded(.down)
    let height = (width * 9 / 16).rounded(.down)
    let total = CGFloat(best.rows) * height + spacing * CGFloat(best.rows - 1)
    let top = ((size.height - total) / 2).rounded()
    var rects: [CGRect] = []
    for row in 0..<best.rows {
      let first = row * best.columns
      let inRow = min(best.columns, count - first)
      let rowWidth = CGFloat(inRow) * width + spacing * CGFloat(inRow - 1)
      let left = ((size.width - rowWidth) / 2).rounded()
      for column in 0..<inRow {
        rects.append(
          CGRect(
            x: left + CGFloat(column) * (width + spacing), y: top + CGFloat(row) * (height + spacing), width: width,
            height: height))
      }
    }
    return rects
  }

  /// Three on an upright phone, chat under them: the first across the whole width, the other two side by
  /// side below it. (One above the other, equal, they had wide black bars beside them, and took a third
  /// more of the height, from chat.)
  static func lead(width: CGFloat, spacing: CGFloat = 2) -> [CGRect] {
    let half = ((width - spacing) / 2).rounded(.down)
    let top = (width * 9 / 16).rounded(.down), below = (half * 9 / 16).rounded(.down)
    return [
      CGRect(x: 0, y: 0, width: width, height: top), CGRect(x: 0, y: top + spacing, width: half, height: below),
      CGRect(x: width - half, y: top + spacing, width: half, height: below),
    ]
  }

  /// Every picture of about the same standing: equal (`grid`), or three with the first across the top
  /// (`lead`) where that shows clearly more of them. (On iPhone Duo's inner screen three equal ones went
  /// in one narrow stack, with chat over half the screen.)
  static func pictures(count: Int, in size: CGSize, spacing: CGFloat = 2) -> [CGRect] {
    let equal = grid(count: count, in: size, spacing: spacing)
    guard count == 3, size.width > 1, size.height > 1 else { return equal }
    let width = min(size.width, (size.height - spacing) * 32 / 27).rounded(.down)
    let led = lead(width: width, spacing: spacing)
    func area(_ rects: [CGRect]) -> CGFloat { rects.reduce(0) { $0 + $1.width * $1.height } }
    guard area(led) > area(equal) * 1.15, let last = led.last else { return equal }
    let left = ((size.width - width) / 2).rounded(), top = max(0, ((size.height - last.maxY) / 2).rounded())
    return led.map { $0.offsetBy(dx: left, dy: top) }
  }

  /// One big picture (`main`) with the others in a strip beside it or under it (whichever leaves
  /// the big one bigger), all centred. Same order as given. More than four others go in two lanes.
  static func focus(count: Int, main: Int, in size: CGSize, spacing: CGFloat = 2) -> [CGRect] {
    guard count > 1, main >= 0, main < count, size.width > 1, size.height > 1 else {
      return grid(count: count, in: size, spacing: spacing)
    }
    let othersCount = count - 1
    let lanes = othersCount > 4 ? 2 : 1
    let perLane = (othersCount + lanes - 1) / lanes
    let laneGaps = spacing * CGFloat(perLane - 1)
    let lanesGap = spacing * CGFloat(lanes - 1)
    // The strip's share of the space (more for two lanes).
    let share: CGFloat = lanes == 1 ? 0.3 : 0.4
    // Columns of small pictures on the right.
    let columnWidth = min(size.width * share / CGFloat(lanes), (size.height - laneGaps) / CGFloat(perLane) * 16 / 9).rounded(.down)
    let stripWidth = columnWidth * CGFloat(lanes) + lanesGap
    let besideWidth = min(size.width - stripWidth - spacing, size.height * 16 / 9).rounded(.down)
    // Rows of small pictures underneath.
    let rowHeight = min(size.height * share / CGFloat(lanes), (size.width - laneGaps) / CGFloat(perLane) * 9 / 16).rounded(.down)
    let stripHeight = rowHeight * CGFloat(lanes) + lanesGap
    let aboveWidth = min(size.width, (size.height - stripHeight - spacing) * 16 / 9).rounded(.down)
    var big: CGRect
    var small: [CGRect] = []
    if besideWidth >= aboveWidth {
      let bigHeight = (besideWidth * 9 / 16).rounded(.down)
      let smallHeight = (columnWidth * 9 / 16).rounded(.down)
      let left = ((size.width - besideWidth - spacing - stripWidth) / 2).rounded()
      big = CGRect(x: left, y: ((size.height - bigHeight) / 2).rounded(), width: besideWidth, height: bigHeight)
      for index in 0..<othersCount {
        let lane = index / perLane
        let inLane = min(perLane, othersCount - lane * perLane)
        let column = smallHeight * CGFloat(inLane) + spacing * CGFloat(inLane - 1)
        let top = ((size.height - column) / 2).rounded()
        small.append(
          CGRect(
            x: big.maxX + spacing + CGFloat(lane) * (columnWidth + spacing),
            y: top + CGFloat(index % perLane) * (smallHeight + spacing), width: columnWidth, height: smallHeight))
      }
    } else {
      let bigHeight = (aboveWidth * 9 / 16).rounded(.down)
      let smallWidth = (rowHeight * 16 / 9).rounded(.down)
      let top = ((size.height - bigHeight - spacing - stripHeight) / 2).rounded()
      big = CGRect(x: ((size.width - aboveWidth) / 2).rounded(), y: top, width: aboveWidth, height: bigHeight)
      for index in 0..<othersCount {
        let lane = index / perLane
        let inLane = min(perLane, othersCount - lane * perLane)
        let row = smallWidth * CGFloat(inLane) + spacing * CGFloat(inLane - 1)
        let left = ((size.width - row) / 2).rounded()
        small.append(
          CGRect(
            x: left + CGFloat(index % perLane) * (smallWidth + spacing),
            y: big.maxY + spacing + CGFloat(lane) * (rowHeight + spacing), width: smallWidth, height: rowHeight))
      }
    }
    var rects: [CGRect] = []
    var next = small.makeIterator()
    for index in 0..<count {
      rects.append(index == main ? big : (next.next() ?? .zero))
    }
    return rects
  }

  /// iPhone Duo partly folded, with chat showing: the pictures on one side of the fold, chat on the
  /// other (folded like a book: left and right; like a laptop: above and below). Nil when the fold
  /// doesn't leave both sides enough room. (Chat kept its usual column otherwise, and the pictures
  /// on its side of the fold got what was left: a sliver.)
  static func aroundFold(_ crease: CGRect, in size: CGSize) -> (pictures: CGRect, chat: CGRect)? {
    guard crease.width > 0, crease.height > 0 else { return nil }
    if crease.height > crease.width {
      guard crease.minX >= 240, size.width - crease.maxX >= 240 else { return nil }
      return (
        CGRect(x: 0, y: 0, width: crease.minX, height: size.height),
        CGRect(x: crease.maxX, y: 0, width: size.width - crease.maxX, height: size.height)
      )
    }
    guard crease.minY >= 200, size.height - crease.maxY >= 200 else { return nil }
    return (
      CGRect(x: 0, y: 0, width: size.width, height: crease.minY),
      CGRect(x: 0, y: crease.maxY, width: size.width, height: size.height - crease.maxY)
    )
  }

  /// The smallest of Twitch's usual picture heights that still looks sharp in a picture `points`
  /// tall (nil: any); a picture that isn't being listened to settles for a little less.
  static func heightCap(points: CGFloat, scale: CGFloat, heard: Bool) -> Int? {
    let pixels = points * scale * (heard ? 1 : 0.75)
    for height in [360, 480, 720] where CGFloat(height) >= pixels { return height }
    return nil
  }
}
