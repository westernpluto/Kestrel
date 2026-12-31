import SwiftUI

/// One row of the video stats overlay.
struct StatLine: Identifiable, Equatable {
  var label: String
  var value: String
  var id: String { label }
}

enum StatFormat {
  static func mbps(_ bitsPerSecond: Double) -> String {
    bitsPerSecond > 0 ? String(format: "%.2f Mbps", bitsPerSecond / 1_000_000) : "–"
  }

  static func seconds(_ value: Double?) -> String {
    guard let value, value.isFinite else { return "–" }
    return String(format: "%.2f s", value)
  }

}

extension AdState {
  var statsText: String {
    switch self {
    case .none: return "none"
    case .skipped: return "client-side break, skipped"
    case .searching: return "one's on, looking for a copy without it"
    case .replaced(let copy): return "one's on, playing a copy without it (\(copy))"
    case .covering: return "one's on, waited out"
    }
  }
}

/// Twitch-style stats in the corner of the video. On a small video it switches to columns and
/// smaller type so it never covers the controls (on iPhone Duo's outer screen, a single column was
/// taller than the video and pushed the gear, where it's turned off, out of reach).
struct StatsOverlay: View {
  var lines: [StatLine]
  /// Shows a close button.
  var close: (() -> Void)? = nil

  var body: some View {
    ViewThatFits {
      panel(lines, columns: 1, size: 10)
      panel(lines, columns: 2, size: 9)
      panel(lines, columns: 2, size: 7.5)
      panel(lines, columns: 3, size: 7)
      // Not enough room for all of it: what matters most, smaller.
      panel(essentials, columns: 2, size: 7)
      panel(essentials, columns: 1, size: 6.5)
    }
  }

  /// The lines worth keeping when there's no room for the rest.
  private var essentials: [StatLine] {
    let keep: Set<String> = ["Quality", "Resolution", "Frame rate", "Bitrate", "Buffer", "Latency", "Speed", "Margin", "Frames", "Picture"]
    let picked = lines.filter { keep.contains($0.label) }
    return picked.isEmpty ? Array(lines.prefix(8)) : picked
  }

  private func panel(_ lines: [StatLine], columns: Int, size: CGFloat) -> some View {
    let perColumn = max(1, Int((Double(lines.count) / Double(columns)).rounded(.up)))
    let groups = stride(from: 0, to: lines.count, by: perColumn).map { Array(lines[$0..<min($0 + perColumn, lines.count)]) }
    return HStack(alignment: .top, spacing: 12) {
      ForEach(groups.indices, id: \.self) { index in
        VStack(alignment: .leading, spacing: 1) {
          ForEach(groups[index]) { line in
            HStack(alignment: .firstTextBaseline, spacing: Space.small) {
              Text(line.label).foregroundColor(.white.opacity(0.65))
              Text(line.value).foregroundColor(.white)
            }
          }
        }
      }
    }
    .font(.system(size: size, design: .monospaced))
    .lineLimit(1)
    .fixedSize()
    .allowsHitTesting(false)
    .padding(Space.small)
    .padding(.trailing, close == nil ? 0 : 26)
    .background(Color.black.opacity(0.62), in: RoundedRectangle(cornerRadius: Corner.picture))
    .overlay(alignment: .topTrailing) {
      if let close {
        Button(action: close) {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(.white.opacity(0.85))
            .frame(width: 32, height: 32)
            .contentShape(Rectangle().inset(by: -6))
        }
        .accessibilityLabel("Hide video stats")
      }
    }
    .padding(Space.small)
  }
}
