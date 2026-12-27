// Volunteers' servers that hand over a stream's address from a country without Twitch's ads.
//
// Some ask Twitch themselves (the "v1" servers TTV LOL PRO lists); the relays (ReYohoho's, in Russia)
// pass on an address asked for with a guest's token of Kestrel's. Either way only the address comes from
// them: the playlists and the video always come from Twitch. They see the channel and this device's IP
// address, never the account.

import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

struct AdFreeProxy: Hashable, Sendable {
  let host: String
  /// Where Twitch thinks the viewer is.
  let country: String
  /// It passes on an address asked for with a guest's token (the others ask with their own).
  var relay = false

  /// All of them were asked, over and over, for streams with an ad on right then (December 2026). The
  /// relays came back without it nearly every time; the others are in countries Twitch has begun to
  /// show ads in, and only help now and then. The rest of TTV LOL PRO's list is gone.
  static let all: [AdFreeProxy] =
    [
      "proxy4.rte.net.ru", "proxy7.rte.net.ru", "proxy16.eventlab.dev", "proxy9.rte.net.ru", "proxy10.rte.net.ru",
      "proxy11.rte.net.ru", "proxy14.rte.net.ru", "proxy18.rte.net.ru", "proxy5.rte.net.ru", "proxy13.rte.net.ru",
    ].map { AdFreeProxy(host: $0, country: "Russia", relay: true) } + [
      AdFreeProxy(host: "eu.luminous.dev", country: "Russia"),
      AdFreeProxy(host: "twitch-al.nadeko.net", country: "Albania"),
      AdFreeProxy(host: "lb-as.cdn-perfprod.com", country: "various"),
      AdFreeProxy(host: "as.luminous.dev", country: "Kazakhstan"),
    ]

  static var relays: [String] { all.filter(\.relay).map(\.host) }

  static func isRelay(_ host: String) -> Bool { all.contains { $0.host == host && $0.relay } || extraRelays.contains(host) }

  /// (For testing without them.)
  nonisolated(unsafe) static var extraRelays: Set<String> = []

  /// The player whose copy no ad gets into, also in the middle of a broadcast, when it's asked for
  /// through a relay (55 of 55 through 28 such ads in December 2026). It only comes in 360p. Every other
  /// player's got the ad, however long it had been open: within two to six seconds when it was new and
  /// came through a relay, at once when it didn't.
  static let smallPlayer = "picture-by-picture"

  /// Whose servers an answer may lead to: Twitch's own, whatever a volunteer's server says.
  nonisolated(unsafe) static var trusted = [".ttvnw.net", ".live-video.net"]

  static func isTwitchs(_ uri: String) -> Bool {
    guard let url = URL(string: uri), url.scheme == "https", let host = url.host?.lowercased() else { return false }
    return trusted.contains { host.hasSuffix($0) }
  }

  /// Where to ask a relay for the stream `token` is for.
  static func relayURL(host: String, login: String, token: PlaybackToken, codecs: String) -> URL? {
    URL(string: "https://\(host)/" + Usher.live(login: login, token: token, codecs: codecs, lowLatency: true, everyGroup: false).absoluteString)
  }

  /// One server's copy of a stream, or the HTTP status that came instead. `token`: a guest's, to ask a
  /// relay with. What it answers only counts if it leads to Twitch's own servers.
  static func copy(from host: String, login: String, codecs: String, token: PlaybackToken?, http: HTTPClient, timeout: TimeInterval = 4)
    async -> (master: HLSMaster?, status: Int)
  {
    let address: URL?
    if isRelay(host) {
      guard let token else { return (nil, 504) }
      address = relayURL(host: host, login: login, token: token, codecs: codecs)
    } else {
      address = masterURL(host: host, login: login, codecs: codecs, lowLatency: true)
    }
    guard let url = address else { return (nil, 400) }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    request.setValue(Browser.userAgent, forHTTPHeaderField: "User-Agent")
    guard let (data, response) = try? await http.data(for: request) else {
      if !Task.isCancelled { note(host, delivered: false) }
      return (nil, 504)
    }
    var answer: (master: HLSMaster?, status: Int) = (nil, response.statusCode)
    if response.statusCode == 200 {
      answer.status = 502
      if HLS.looksLikePlaylist(data), let text = String(data: data, encoding: .utf8) {
        var master = HLSMaster.parse(text, base: response.url ?? url)
        master.variants.removeAll { !isTwitchs($0.uri) }
        if master.variants.contains(where: { !$0.isAudioOnly }) { answer = (master, 200) }
      }
    }
    // (Not finding the channel is an answer too.)
    note(host, delivered: answer.master != nil || answer.status == 404)
    return answer
  }

  /// The next relay in turn (so none of them has it all to do), one that hasn't failed lately.
  static func nextRelay(of hosts: [String]) -> String? {
    guard !hosts.isEmpty else { return nil }
    lock.lock()
    defer { lock.unlock() }
    turn &+= 1
    let up = hosts.filter { !isDown($0) }
    let from = up.isEmpty ? hosts : up
    return from[turn % from.count]
  }

  private nonisolated(unsafe) static var turn = Int.random(in: 0..<1000)
  /// Servers that failed, and when: asked last for half an hour.
  private nonisolated(unsafe) static var failed: [String: Date] = [:]
  private static func isDown(_ host: String) -> Bool { failed[host].map { Date().timeIntervalSince($0) < 1800 } ?? false }

  static func note(_ host: String, delivered: Bool) {
    lock.lock()
    defer { lock.unlock() }
    failed[host] = delivered ? nil : Date()
  }

  static func masterURL(host: String, login: String, codecs: String, lowLatency: Bool) -> URL? {
    var components = URLComponents()
    components.scheme = "https"
    components.host = host
    components.path = "/live/\(login.lowercased())"
    components.queryItems = [
      URLQueryItem(name: "allow_source", value: "true"),
      URLQueryItem(name: "allow_audio_only", value: "true"),
      URLQueryItem(name: "playlist_include_framerate", value: "true"),
      URLQueryItem(name: "platform", value: "web"),
      URLQueryItem(name: "supported_codecs", value: codecs),
      URLQueryItem(name: "player_backend", value: "mediaplayer"),
    ] + (lowLatency ? [URLQueryItem(name: "fast_bread", value: "true")] : [])
    return components.url
  }

  /// `USER-COUNTRY` from the master playlist's `#EXT-X-TWITCH-INFO` (where Twitch thinks you are).
  static func userCountry(_ master: String) -> String? {
    for line in HLS.lines(master) where line.hasPrefix("#EXT-X-TWITCH-INFO") {
      if let country = HLS.attributes(line)["USER-COUNTRY"], !country.isEmpty { return country }
    }
    return nil
  }

  /// Tries the hosts in order; returns the first master playlist one of them delivers.
  static func fetchMaster(
    login: String, codecs: String, lowLatency: Bool, hosts: [String], http: HTTPClient, tokens: PlaybackTokenProvider? = nil,
    log: ActivityLog, timeout: TimeInterval = 6, stagger: TimeInterval = 0.8
  ) async -> (text: String, url: URL, host: String)? {
    // A staggered race: the first host (the one that worked last time) is asked at once, each next
    // one if nothing has come back after another `stagger` seconds, and the first playlist wins.
    // Asked one after another, a server that didn't answer cost its whole timeout (6 s) before the
    // next was tried: the stream took that much longer to open.
    let candidates = Array(hosts.prefix(4))
    guard !candidates.isEmpty else { return nil }
    enum Outcome: Sendable {
      case playlist(String, URL, String)
      case offline(String)
      case failed
    }
    return await withTaskGroup(of: Outcome.self) { group -> (text: String, url: URL, host: String)? in
      for (index, host) in candidates.enumerated() {
        group.addTask {
          if index > 0 { try? await Task.sleep(nanoseconds: UInt64(Double(index) * stagger * 1e9)) }
          if Task.isCancelled { return .failed }
          let address: URL?
          if isRelay(host) {
            guard let token = try? await tokens?.guestToken(login: login, playerType: "site", platform: "web") else { return .failed }
            address = relayURL(host: host, login: login, token: token, codecs: codecs)
          } else {
            address = masterURL(host: host, login: login, codecs: codecs, lowLatency: lowLatency)
          }
          guard let url = address else { return .failed }
          var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
          request.setValue(Browser.userAgent, forHTTPHeaderField: "User-Agent")
          do {
            let (data, response) = try await http.data(for: request)
            if response.statusCode == 200, HLS.looksLikePlaylist(data), let text = String(data: data, encoding: .utf8),
              HLSMaster.parse(text, base: response.url ?? url).variants.contains(where: { !$0.isAudioOnly && isTwitchs($0.uri) })
            {
              note(host, delivered: true)
              return .playlist(text, response.url ?? url, host)
            }
            if response.statusCode == 404 { return .offline(host) }
            note(host, delivered: false)
            if !Task.isCancelled { log.add("Ad-free proxy \(host) answered HTTP \(response.statusCode), trying the next") }
          } catch {
            if !Task.isCancelled { note(host, delivered: false) }
            if !Task.isCancelled { log.add("Ad-free proxy \(host) didn't answer (\(error.localizedDescription)), trying the next") }
          }
          return .failed
        }
      }
      for await outcome in group {
        switch outcome {
        case .playlist(let text, let url, let host):
          group.cancelAll()
          let country = userCountry(text).map { ", Twitch sees \($0)" } ?? ""
          log.add("Ad-free proxy \(host) delivered the stream\(country)")
          lastWorkingHost = host
          return (text, url, host)
        case .offline(let host):
          // The channel is offline (or doesn't exist): no point waiting for the others.
          group.cancelAll()
          log.add("Ad-free proxy \(host): channel not live")
          return nil
        case .failed:
          continue
        }
      }
      return nil
    }
  }

  /// Remembered across streams so the next one starts with the server that worked.
  private static let lock = NSLock()
  private static var _lastWorkingHost: String? = UserDefaults.standard.string(forKey: "kestrel.lastProxyHost")
  static var lastWorkingHost: String? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _lastWorkingHost
    }
    set {
      lock.lock()
      _lastWorkingHost = newValue
      lock.unlock()
      UserDefaults.standard.set(newValue, forKey: "kestrel.lastProxyHost")
    }
  }

  /// The order they're asked in: the one that worked last time, then the rest; ones that failed
  /// lately at the end.
  static var automaticHosts: [String] {
    let last = lastWorkingHost
    lock.lock()
    defer { lock.unlock() }
    let hosts = all.map(\.host)
    let up = hosts.filter { !isDown($0) }
    return up.filter { $0 == last } + up.filter { $0 != last } + hosts.filter { isDown($0) }
  }
}
