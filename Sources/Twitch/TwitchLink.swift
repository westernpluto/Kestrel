import Foundation

/// Links to twitch.tv, to share.
enum TwitchLink {
  static func channel(_ login: String) -> URL? {
    login.isEmpty ? nil : URL(string: "https://www.twitch.tv/\(login.lowercased())")
  }

  /// `at`: seconds in, for someone to start there (left out near the beginning).
  static func video(_ id: String, at seconds: Double = 0) -> URL? {
    guard !id.isEmpty else { return nil }
    let whole = seconds.isFinite ? Int(seconds) : 0
    let time = whole > 30 ? "?t=\(whole / 3600)h\(whole % 3600 / 60)m\(whole % 60)s" : ""
    return URL(string: "https://www.twitch.tv/videos/\(id)\(time)")
  }
}
