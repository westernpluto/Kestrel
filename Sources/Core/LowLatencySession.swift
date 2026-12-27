// Playlists for Kestrel's own player: the stream itself, or a copy of it while Twitch has an ad in it.
//
// Twitch stitches ads into live streams themselves. The one a visit begins with isn't in every copy: one
// of Twitch's own is asked for as a newcomer (someone who's never been to Twitch often isn't shown an ad
// to begin with), and one from a volunteers' server (unless that's switched off).
//
// One in the middle of a broadcast gets into every copy, but into a new one from a volunteers' relay only
// after some seconds, and Twitch marks it before it starts. So through the ad it's one such copy after
// another, in full quality, the next asked for when an ad is marked in the one playing. The copy for
// Twitch's small player in the corner never gets the ad: it stands by, in low quality.
//
// Whatever they come from, the pieces are numbered by what they show (see BroadcastLine), so nothing is
// played twice and nothing is left out where one takes over from another. Until there's a copy, the ad is
// left out and the player waits. (The Windows app's rules: windows/src/twitch/source.rs, measured there on
// about sixty real ads in December 2026.)

import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

struct LowLatencyConfig: Sendable {
  var codecs = "h264"
  /// A late playlist asked for a second time beside it (see `fetch`). (Off where requests are
  /// counted exactly, as in the tests.)
  var hedgePlaylists = true
  var backupStreams = true
  var allowLowQualityBackup = true
  var mainPlayerType = "popout"
  /// Twitch's players whose copies are tried, each asked for as a newcomer.
  var backupPlayerTypes = ["site", "popout"]
  /// How long a break waits for a copy as good as the stream before a lesser one plays, and how
  /// long for any at all before the first answer goes out without one.
  var patience: TimeInterval = 1.5
  var longestWait: TimeInterval = 2.5
  var backupTokenLifetime: TimeInterval = 8 * 60
  /// Volunteers' servers to ask (see AdFreeProxy); none: only Twitch is asked.
  var adFreeProxies: [String] = []
  /// Signed in: ask Twitch first and play straight from it when it shows this account no ads.
  var checkAccountFirst = false
  /// Through an ad-free server: try the playlists on Twitch's server near the viewer.
  var nearbyServers = true
  /// Play straight from Twitch (its renditions for this viewer, 1440p included, and a quick
  /// start) and use the ad-free servers only for a copy of the stream during a stitched ad.
  /// Off: the stream comes through an ad-free server throughout.
  var adFreeServersForAdsOnly = false
  /// With the media playlists going straight (`mediaHTTP`, the user's own proxy carrying only the
  /// token and the address): through the proxy (`http`) while an ad break is announced or on, and
  /// a little after. Where ads are put into the playlists by where they're asked for from, the
  /// ones during a break come from the proxy's side; the rest of the time (nearly all of it)
  /// nothing goes through it.
  var proxyPlaylistsDuringAds = false

  var relays: [String] { adFreeProxies.filter(AdFreeProxy.isRelay) }
}

struct LowLatencyUpdate: Sendable, Equatable {
  var state: AdState
  /// While an ad's on: when the break is over at the latest, by Twitch's marks.
  var adsUntil: Date? = nil
  /// Signed in and Twitch sends this account no ads on this channel (subscribed, Turbo).
  var accountAdFree = false
}

/// A copy of the stream asked for apart from it.
struct StreamCopy: Sendable {
  /// Tells it from the others (the stream itself is 0).
  let id: Int
  /// Whose it is: a player of Twitch's, or a server.
  let name: String
  /// The one no ad gets into.
  var small = false
  let master: HLSMaster
  let fetchedAt = Date()
}

/// Whether streams have been beginning with an ad lately (an account's nearly always do, a guest's now
/// and then): then a copy is asked for along with the stream itself, not once the ad shows.
enum StreamOpenings {
  private static let key = "kestrel.openings"

  static var withAds: Bool {
    let last = UserDefaults.standard.array(forKey: key) as? [Bool] ?? []
    return last.count >= 2 && last.filter { $0 }.count * 2 >= last.count
  }

  static func note(ad: Bool) {
    let last = UserDefaults.standard.array(forKey: key) as? [Bool] ?? []
    UserDefaults.standard.set(Array((last + [ad]).suffix(6)), forKey: key)
  }
}

actor LowLatencySession: PlaylistSource {
  /// When this stream's broadcast began (see `LowLatencyPlaylist.broadcastStart(_:)`).
  private(set) var broadcastStarted: Date?
  nonisolated let id: String
  nonisolated let login: String
  /// Whether the stream is still coming in (the player asks; see StreamArrival).
  nonisolated let arrival = StreamArrival()
  private let config: LowLatencyConfig
  private let http: HTTPClient
  /// For the media playlists (and video), when not `http`: with the user's own proxy, only the token
  /// and the stream's address need to go through it (where Twitch decides about ads); the
  /// playlists, asked for every second or so for as long as it plays, go straight.
  private let mediaHTTP: HTTPClient
  private let tokens: PlaybackTokenProvider
  private let log: ActivityLog
  private let onUpdate: @Sendable (LowLatencyUpdate) -> Void

  private var masterText = ""
  /// When the master playlist came from Twitch (its clock is moved on by the time since, see
  /// `LowLatencyPlaylist.advancingClock`).
  private var masterFetchedAt = Date()
  /// The ad-free proxy that delivered this stream, if any.
  private(set) var route: StreamRoute = .twitch
  /// Index i is served as `v/i.m3u8` (portrait renditions removed).
  private(set) var variants: [HLSVariant] = []
  /// Playing from Twitch's playlist server near the viewer instead of the one near the ad-free
  /// server: the ad-free server's addresses, to go back to (see `NearbyPlaylists`).
  private var farVariants: [HLSVariant]?
  /// The playlist server in use.
  private(set) var servingHost: String?
  /// Whether that's Twitch's server near the viewer, used instead of the ad-free server's.
  var servingNearby: Bool { farVariants != nil }
  private var lastServed: [Int: String] = [:]

  /// The media playlists go through the proxy until then (see `proxyPlaylistsDuringAds`).
  private var proxiedUntil = Date.distantPast
  private var proxying = false
  /// How long after the last sign of an ad break they keep going through it.
  static let proxiedAfterBreak: TimeInterval = 20

  /// Something to look at the playlist for at once (the player's loop rests on it).
  nonisolated let news = StreamNews()
  /// What's handed out, as one stream.
  private var line = BroadcastLine()
  private var ads = Ads()
  /// Copies there's been an ad in: their times run late since.
  private var spoilt: Set<Int> = []
  private var copies = 0
  /// When the player came upon an ad in what it downloaded.
  private var toldAt = Date.distantPast
  private var openedAt = Date.distantPast
  /// It's been looked at whether it began with an ad.
  private var looked = false
  /// Guests' tokens to ask relays with: for a full copy, and for the small one.
  private var guests: [Bool: (token: PlaybackToken, at: Date)] = [:]
  private var published: LowLatencyUpdate?

  init(
    id: String = UUID().uuidString, login: String, config: LowLatencyConfig, http: HTTPClient, mediaHTTP: HTTPClient? = nil,
    tokens: PlaybackTokenProvider, log: ActivityLog = .shared,
    onUpdate: @escaping @Sendable (LowLatencyUpdate) -> Void = { _ in }
  ) {
    self.id = id
    self.login = login.lowercased()
    self.config = config
    self.http = http
    self.mediaHTTP = mediaHTTP ?? http
    self.tokens = tokens
    self.log = log
    self.onUpdate = onUpdate
  }

  // MARK: - Start

  /// Fetches the master playlist. Returns Twitch's renditions (landscape and audio only).
  func start() async throws -> [HLSVariant] {
    if config.adFreeServersForAdsOnly, !config.relays.isEmpty, StreamOpenings.withAds { Task { [weak self] in await self?.askEarly() } }
    let fetched = try await MasterPlaylistFetch.fetch(
      login: login, codecs: config.codecs, lowLatency: true, proxies: config.adFreeServersForAdsOnly ? [] : config.adFreeProxies,
      checkAccountFirst: config.checkAccountFirst, playerType: config.mainPlayerType, http: http, tokens: tokens, log: log)
    masterFetchedAt = Date()
    openedAt = Date()
    route = fetched.route
    // (Said straight away: the player needs to know whether ads can come at all.)
    if case .twitchAdFree = route { publish(.none) }
    let text = fetched.text
    let base = fetched.url
    broadcastStarted = LowLatencyPlaylist.broadcastStart(text)
    var lines: [String] = []
    var pending: HLSVariant?
    var pendingLine = ""
    var found: [HLSVariant] = []
    // A channel streaming vertical video only: its upright renditions are the stream.
    let portraitOnly = HLSMaster.parse(text, base: base).portraitOnly
    for raw in HLS.lines(text) {
      let line = String(raw)
      if line.hasPrefix("#EXT-X-STREAM-INF") {
        // Parse this one rendition with the regular parser (it knows the portrait/audio rules).
        let parsed = HLSMaster.parse(line + "\nplaceholder.m3u8", base: nil)
        var single = parsed.variants.first
        // (On its own, an upright rendition reads as a vertical-only master: whether it's the
        // stream is the whole master's to say, `portraitOnly` above.)
        if parsed.portraitOnly { single?.isPortrait = true }
        pending = single
        pendingLine = line
      } else if !line.hasPrefix("#"), !HLS.trim(Substring(line)).isEmpty, var variant = pending {
        pending = nil
        if portraitOnly { variant.isPortrait = false }
        guard !variant.isPortrait else { continue }
        variant.uri = HLS.resolve(Substring(line), base: base)
        lines.append(pendingLine)
        lines.append("v/\(found.count).m3u8")
        found.append(variant)
      } else if !line.hasPrefix("#EXT-X-STREAM-INF") {
        lines.append(LowLatencyPlaylist.absolutizeTag(line, base: base))
      }
    }
    guard let first = found.firstIndex(where: { !$0.isAudioOnly }) else { throw StreamSession.StartError.noVariants }
    variants = found
    masterText = lines.joined(separator: "\n") + "\n"
    let farHost = URL(string: found[first].uri)?.host
    servingHost = farHost
    if case .adFreeServer = route, config.nearbyServers, let near = fetched.nearbyHost, let farHost, near != farHost,
      NearbyPlaylists.isTwitchPlaylistHost(farHost), NearbyPlaylists.worthTrying(near)
    {
      await tryNearby(near, far: farHost, first: first)
    }
    if warmed == nil {
      // Ask for the first rendition's playlist now, while the player is still being set up: the
      // connection to Twitch's playlist server is open by the time the player wants it, and its
      // first playlist is (nearly) ready, so the video starts sooner.
      let url = URL(string: variants[first].uri)
      warmed = (first, Task { await self.fetch(url) }, Date())
    }
    let labels = found.filter { !$0.isAudioOnly }.sorted { $0.height > $1.height }.map(\.label)
    let server = servingHost.map { " via \(Self.serverName(host: $0))" } ?? ""
    log.add("Low-latency player: \(login) (Twitch offers \(labels.joined(separator: ", "))\(server))")
    return variants
  }

  /// Tries the stream's playlists on Twitch's server near the viewer (see `NearbyPlaylists`):
  /// kept if that server hands over the first rendition's playlist, clean of ads.
  private func tryNearby(_ near: String, far: String, first: Int) async {
    let nearVariants = variants.map { variant -> HLSVariant in
      var copy = variant
      copy.uri = NearbyPlaylists.replacingHost(variant.uri, with: near)
      return copy
    }
    let started = Date()
    let probe = await fetch(URL(string: nearVariants[first].uri), timeout: 2)
    let ms = Int(Date().timeIntervalSince(started) * 1000)
    switch probe {
    case .success(let result) where result.playlist.isClean && !result.playlist.regularSegments.isEmpty:
      farVariants = variants
      variants = nearVariants
      servingHost = near
      warmed = (first, Task { probe }, Date())
      log.add(
        "Playlists from Twitch's server near you (\(Self.serverName(host: near))) instead of the ad-free server's (\(Self.serverName(host: far))), checked in \(ms) ms"
      )
    case .success:
      log.add("Twitch's server near you (\(Self.serverName(host: near))) showed an ad; staying on \(Self.serverName(host: far))")
    case .failure(let status):
      if status == 403 || status == 404 || status == 400 { NearbyPlaylists.refused(near) }
      log.add("Twitch's server near you (\(Self.serverName(host: near))) didn't take this stream (HTTP \(status)); staying on \(Self.serverName(host: far))")
    }
  }

  /// Back to the ad-free server's playlist server for the rest of the stream.
  private func leaveNearby(_ reason: String) {
    guard let far = farVariants else { return }
    variants = far
    farVariants = nil
    servingHost = far.first.flatMap { URL(string: $0.uri)?.host }
    log.add("Back to the ad-free server's playlist server (\(reason))")
  }

  /// The first rendition's playlist, asked for at the start (see `start`).
  private var warmed: (index: Int, task: Task<FetchResult, Never>, startedAt: Date)?

  /// Which of Twitch's playlist servers this is: `euc13` for `euc13.playlist.ttvnw.net`, `fra05`
  /// for `video-weaver.fra05.hls.ttvnw.net`, else the host.
  static func serverName(host: String) -> String {
    let parts = host.split(separator: ".")
    if parts.count > 2, parts[0].hasPrefix("video-weaver") { return String(parts[1]) }
    if parts.count > 3, NearbyPlaylists.isTwitchPlaylistHost(host) { return String(parts[0]) }
    return host
  }

  func masterPlaylist(only: Int?) -> String {
    LowLatencyPlaylist.advancingClock(masterText, by: Date().timeIntervalSince(masterFetchedAt))
  }

  // MARK: - Media playlists

  /// Rendition `index`'s playlist now. Whatever it comes from, the pieces are numbered as one stream,
  /// without the ads.
  func mediaPlaylist(_ index: Int) async -> (status: Int, body: String) {
    guard index >= 0, index < variants.count else { return (404, "") }
    arrival.asked()
    let target = variants[index]
    // (The copy that's playing, and whether the stream itself is back, at the same time.)
    let playing = ads.active
    async let copied = playlist(of: playing, for: target)
    let fetched = await mainPlaylist(index)
    let copyAnswer = await copied
    if let playing, case .success(let list)? = copyAnswer { note(list.playlist, of: playing) }

    let answer: (text: String, url: URL, playlist: HLSMediaPlaylist)
    switch fetched {
    case .success(let result):
      answer = result
      arrival.saw(index: index, end: result.playlist.mediaSequence + result.playlist.regularSegments.count)
    case .failure(let status):
      // Its server is having a moment: the copy plays on.
      if status >= 500, let playing, case .success(let list)? = copyAnswer, Self.playable(list.playlist) {
        return handOut(list.playlist, index, from: playing)
      }
      // A hiccup upstream: repeat the last playlist. 404/403 mean the stream or token is gone.
      if status != 404, status != 403, let last = lastServed[index] { return (200, last) }
      return (status, "")
    }

    // Ad-free for this account (Twitch says so, or subscribed): Twitch's stream as it comes,
    // nothing of the ad handling.
    if case .twitchAdFree = route {
      let body = LowLatencyPlaylist.filter(answer.text, base: answer.url)
      lastServed[index] = body
      return (200, body)
    }

    let main = answer.playlist
    let told = Date().timeIntervalSince(toldAt) < 4
    if !looked {
      looked = true
      if route == .twitch { StreamOpenings.note(ad: !main.isClean) }
    }
    // (An ad stays listed for a while after it's over: what counts is what's new.)
    if !told, main.isClean || main.adIsOver {
      endBreak()
      noteElsewhere(main)
      let marked = main.isClean && main.adMarkerActive
      // An ad may be about to be stitched in: the copies' addresses ahead of time.
      if marked, !ads.marked { search(index, warm: true) }
      ads.marked = marked
      // Only low-latency streams have an ad announced: the others have the small copy ready.
      if !(main.segments.last?.isPrefetch ?? false), Date().timeIntervalSince(openedAt) > 15 { askRelay(index, small: true) }
      return handOut(main, index)
    }

    let first = beginBreak(midway: told || main.midrollMarked)
    var current: (copy: StreamCopy, list: HLSMediaPlaylist)?
    var lost = false
    if let playing, ads.active?.id == playing.id {
      switch copyAnswer {
      case .success(let list)?:
        ads.unreachable = 0
        if list.playlist.midrollMarked { ads.midway = true }
        lost = !ads.midway && !Self.playable(list.playlist)
        current = (playing, list.playlist)
      case .failure(let status)?:
        // Couldn't be reached just now (the connection dropped, or its server a moment): asked for again
        // a few times before it's given up on.
        ads.unreachable += 1
        if status >= 500, ads.unreachable < (ads.midway ? 2 : 5), let last = lastServed[index] { return (200, last) }
        lost = true
        ads.unreachable = 0
        ads.known.removeAll { $0.id == playing.id }
      case nil: break
      }
    }
    if lost {
      log.add("The ad-free copy (\(ads.active?.name ?? "?")) stopped being one; looking for another")
      ads.active = nil
      ads.low = false
      ads.searched = nil
      ads.lost = Date()
      current = nil
    }
    if ads.midway, !config.relays.isEmpty { return await pastTheAd(index, main: main, playing: current, told: told) }

    search(index, warm: false)
    if let current {
      publish(state(of: current.copy, for: target), until: main.adsUntil)
      return handOut(current.list, index, from: current.copy)
    }
    // The first playlist of a break can wait a moment for a clean copy.
    while first, ads.active == nil {
      let seen = news.count
      let left = ads.since.addingTimeInterval(ads.fallback != nil ? config.patience : config.longestWait).timeIntervalSinceNow
      if left <= 0 { break }
      if ads.searching == 0 {
        // (Only their addresses had been asked for: now whether they're clean.)
        if ads.searched != nil { break }
        search(index, warm: false)
        if ads.searching == 0 { break }
        continue
      }
      publish(.searching, until: main.adsUntil)
      // (Woken by each copy looked at.)
      await news.rest(seen: seen, upTo: left)
    }
    if ads.active == nil, ads.searching == 0 || Date().timeIntervalSince(ads.since) >= config.patience - 0.1, let copy = ads.fallback {
      log.add("Only a low-quality copy (\(copy.name)) is ad-free so far: playing that while looking for a better one")
      play(copy, low: true)
    }
    if let copy = ads.active, case .success(let list)? = await playlist(of: copy, for: target) {
      note(list.playlist, of: copy)
      publish(state(of: copy, for: target), until: main.adsUntil)
      return handOut(list.playlist, index, from: copy)
    }
    publishWaiting(until: main.adsUntil)
    return handOut(main, index)
  }

  /// The stream's own playlist for rendition `index`, wherever it has to come from.
  private func mainPlaylist(_ index: Int) async -> FetchResult {
    let target = variants[index]
    var fetched: FetchResult
    if let warm = warmed, warm.index == index, Date().timeIntervalSince(warm.startedAt) < 1 {
      // The player's first request, while the early one is in flight or only just back.
      warmed = nil
      fetched = await warm.task.value
    } else {
      warmed = nil
      let proxied = config.proxyPlaylistsDuringAds && Date() < proxiedUntil
      if !proxied, proxying {
        proxying = false
        log.add("Ad break on \(login) over: its playlists straight to Twitch again")
      }
      fetched = await fetch(URL(string: target.uri), throughProxy: proxied)
    }
    // An ad break showing up in a playlist that came straight: through the proxy from now on (a
    // while), and this one asked for again through it at once.
    if config.proxyPlaylistsDuringAds, case .success(let seen) = fetched, seen.playlist.adMarkerActive || !seen.playlist.isClean {
      let straight = Date() >= proxiedUntil
      proxiedUntil = Date().addingTimeInterval(Self.proxiedAfterBreak)
      if straight {
        proxying = true
        log.add("Ad break on \(login): its playlists through your proxy for now")
        let again = await fetch(URL(string: target.uri), throughProxy: true)
        if case .success = again { fetched = again }
      }
    }
    // On Twitch's server near the viewer: if it turns the stream away or shows an ad, go back to
    // the ad-free server's for good.
    if servingNearby {
      var problem: String?
      switch fetched {
      case .failure(let status) where status == 403 || status == 404 || status == 400: problem = "HTTP \(status)"
      case .success(let result) where !result.playlist.isClean: problem = "it showed an ad"
      default: break
      }
      if let problem, servingNearby, index < variants.count {
        if problem.hasPrefix("HTTP"), let host = servingHost { NearbyPlaylists.refused(host) }
        leaveNearby("the one near you: \(problem)")
        fetched = await fetch(URL(string: variants[index].uri))
      }
    }
    return fetched
  }

  /// A playlist as it's handed out: the broadcast only, going on where the last one was.
  private func handOut(_ list: HLSMediaPlaylist, _ index: Int, from copy: StreamCopy? = nil) -> (status: Int, body: String) {
    var list = list
    line.number(&list, from: copy?.id ?? 0, fresh: copy.map { !spoilt.contains($0.id) } ?? true)
    if let copy, let match = copy.master.bestMatch(for: variants[index]), match.height != variants[index].height { list.height = match.height }
    let body = LowLatencyPlaylist.text(list)
    lastServed[index] = body
    return (200, body)
  }

  private static func playable(_ list: HLSMediaPlaylist) -> Bool { list.isClean && !list.segments.isEmpty }

  // MARK: - Ad breaks

  /// The relays being asked for a copy.
  private struct Asking {
    var going = 0
    var at: Date?
    /// How many in a row came to nothing.
    var failed = 0
  }

  private struct Ads {
    /// Tells one break from another.
    var id = 0
    var inBreak = false
    var since = Date.distantPast
    /// In the middle of the broadcast: past it with one fresh copy after another.
    var midway = false
    /// When the copy that was playing turned out to have an ad too: the search began anew.
    var lost = Date.distantPast
    var active: StreamCopy?
    /// The copy playing is in lower quality than the stream: a better one is still looked for.
    var low = false
    /// Copies asked for lately, clean or not (their tokens last a while).
    var known: [StreamCopy] = []
    /// A clean copy in low quality, for when nothing better turns up right away.
    var fallback: StreamCopy?
    /// Whose copies were asked for in this break: after that, whether one has become clean is all
    /// that's looked at. (Twitch's own are asked for again after a while, as another newcomer.)
    var asked: Set<String> = []
    var renewed: Date?
    var searching = 0
    var searched: Date?
    var marked = false
    /// Times in a row the clean copy in use couldn't be reached.
    var unreachable = 0
    /// Relays being asked: for a full copy (false), and for the small one.
    var asking: [Bool: Asking] = [:]
    /// The copy to go on with, its playlist and when that came.
    var next: (copy: StreamCopy, list: HLSMediaPlaylist, at: Date)?
    /// How many have played in this break, and since when the small one has, or had for how long.
    var played = 0
    var smallSince: Date?
    var smallFor: TimeInterval = 0
  }

  /// A copy found clean is looked for this often while there's none (or only a lesser one).
  private static let lookAgain: TimeInterval = 2
  /// Copies from Twitch that had an ad after all are given up for new ones this often.
  private static let renew: TimeInterval = 8
  /// Looking for longer than this: how long the ad has to go is worth saying.
  private static let lookedFor: TimeInterval = 3
  /// A relay that hasn't answered by then: another is asked beside it. (They take about a second.)
  private static let relayLate: TimeInterval = 1.3
  /// How long a fresh copy is trusted where an ad comes without being marked first.
  private static let unmarked: TimeInterval = 2.5
  /// After this many copies in a row that came to nothing, the relays are only asked now and then.
  private static let relaysFailing = 6
  /// How many of the servers are asked at a time.
  private static let atOnce = 3

  /// The player came upon an ad in what it downloaded, before the playlist said so.
  func adSeen() {
    toldAt = Date()
    news.tell()
  }

  /// Returns whether it just began.
  private func beginBreak(midway: Bool) -> Bool {
    if midway { ads.midway = true }
    guard !ads.inBreak else { return false }
    ads = Ads(id: ads.id + 1, inBreak: true, since: Date(), midway: midway, known: ads.known)
    log.add(
      midway ? "An ad in the middle of \(login)'s broadcast is coming up"
        : "Ad stitched into \(login)'s stream, looking for an ad-free copy")
    return true
  }

  private func endBreak() {
    guard ads.inBreak else { return }
    let small = ads.smallFor + (ads.smallSince.map { Date().timeIntervalSince($0) } ?? 0)
    let how = ads.midway && ads.played > 0 ? String(format: " (past it with %d copies, %.0f s of it in low quality)", ads.played, small) : ""
    log.add("Stitched ad over after \(Int(Date().timeIntervalSince(ads.since).rounded()))s\(how)")
    ads = Ads(id: ads.id + 1, known: ads.known)
    publish(.none)
  }

  /// An ad Twitch gives its own player separately: the stream itself goes on under its mark.
  private var elsewhereSince: Date?

  private func noteElsewhere(_ main: HLSMediaPlaylist) {
    let on = main.adMarkerActive && main.adIsElsewhere
    if on, elsewhereSince == nil {
      elsewhereSince = Date()
      log.add("Ad break on \(login): Twitch sends this ad to its own player, so it's skipped")
    } else if !on, let since = elsewhereSince {
      elsewhereSince = nil
      log.add("Ad break over after \(Int(Date().timeIntervalSince(since).rounded()))s (skipped)")
    }
    publish(on ? .skipped : .none)
  }

  private func publish(_ state: AdState, until: Date? = nil) {
    var update = LowLatencyUpdate(state: state, adsUntil: until)
    if case .twitchAdFree = route { update.accountAdFree = true }
    guard update != published else { return }
    published = update
    onUpdate(update)
  }

  /// What's being done while there's no copy to play. (One that was lost just now is usually made up
  /// for in a second.)
  private func publishWaiting(until: Date?) {
    let long = Date().timeIntervalSince(max(ads.since, ads.lost)) > Self.lookedFor
    publish(long ? .covering : .searching, until: until)
  }

  /// Played instead of `target`: whose it is and how sharp.
  private func state(of copy: StreamCopy, for target: HLSVariant) -> AdState {
    let label = copy.master.bestMatch(for: target)?.label ?? "?"
    return .replaced("\(AdFreeProxy.isRelay(copy.name) ? "through a relay" : copy.name) · \(label)")
  }

  /// Whether a copy's picture is clearly smaller than the stream's.
  private static func lesser(_ copy: StreamCopy, than target: HLSVariant) -> Bool {
    guard !target.isAudioOnly, let match = copy.master.bestMatch(for: target) else { return false }
    return Double(min(match.width, match.height)) < Double(min(target.width, target.height)) * 0.7
  }

  private func play(_ copy: StreamCopy, low: Bool) {
    let now = Date()
    if let since = ads.smallSince { ads.smallFor += now.timeIntervalSince(since) }
    ads.smallSince = copy.small ? now : nil
    ads.active = copy
    ads.low = low
    ads.unreachable = 0
    ads.fallback = nil
    ads.played += 1
  }

  private func note(_ list: HLSMediaPlaylist, of copy: StreamCopy) {
    if list.segments.contains(where: { $0.isAd && !$0.isPrefetch }) { spoilt.insert(copy.id) }
  }

  private func newCopy(_ name: String, small: Bool = false, master: HLSMaster) -> StreamCopy {
    copies += 1
    return StreamCopy(id: copies, name: name, small: small, master: master)
  }

  private func fresh(_ copy: StreamCopy) -> Bool { Date().timeIntervalSince(copy.fetchedAt) < config.backupTokenLifetime }

  private var smallCopy: StreamCopy? { ads.known.first { $0.small && fresh($0) } }

  /// Past an ad in the middle of the broadcast. What's playing (the stream itself, then a copy) goes on
  /// up to its ad, which is marked some seconds before; meanwhile the next copy is asked for. The small
  /// one takes over where that isn't there in time.
  private func pastTheAd(
    _ index: Int, main: HLSMediaPlaylist, playing: (copy: StreamCopy, list: HLSMediaPlaylist)?, told: Bool
  ) async -> (status: Int, body: String) {
    let target = variants[index]
    func go(on list: HLSMediaPlaylist, _ copy: StreamCopy) -> (status: Int, body: String) {
      publish(state(of: copy, for: target), until: main.adsUntil)
      return handOut(list, index, from: copy)
    }
    if let playing, !playing.copy.small, Self.playable(playing.list) {
      // (Not on a low-latency stream, an ad isn't marked ahead: the next copy in good time.)
      if !playing.list.goesOn, Date().timeIntervalSince(playing.copy.fetchedAt) > Self.unmarked { askRelay(index, small: false) }
      return go(on: playing.list, playing.copy)
    }
    askRelay(index, small: false)
    askRelay(index, small: true)
    if let next = ads.next {
      ads.next = nil
      // (Come in just now: as good as looked at again.)
      var list: HLSMediaPlaylist? = Date().timeIntervalSince(next.at) < 0.7 ? next.list : nil
      if list == nil, case .success(let again)? = await playlist(of: next.copy, for: target) {
        note(again.playlist, of: next.copy)
        list = again.playlist
      }
      if let list, !list.segments.isEmpty, list.isClean || list.goesOn {
        if ads.played == 0 {
          log.add(
            String(
              format: "Past the ad with copies through volunteers' relays (%@), %.1f s after it was marked", next.copy.name,
              Date().timeIntervalSince(ads.since)))
        }
        play(next.copy, low: false)
        return go(on: list, next.copy)
      }
    }
    // What's playing is still the broadcast for a moment.
    if let playing {
      if playing.copy.small ? Self.playable(playing.list) : playing.list.goesOn { return go(on: playing.list, playing.copy) }
    } else if main.goesOn, !told {
      return handOut(main, index)
    }
    if config.allowLowQualityBackup, let copy = smallCopy {
      if case .success(let list)? = await playlist(of: copy, for: target), Self.playable(list.playlist) {
        log.add("No full copy in time: the small one (\(copy.name)) for now")
        play(copy, low: true)
        return go(on: list.playlist, copy)
      }
      ads.known.removeAll { $0.id == copy.id }
      askRelay(index, small: true)
    }
    // Nothing yet. (Anything is told of at once.)
    if ads.active != nil {
      ads.active = nil
      ads.low = false
      ads.lost = Date()
    }
    publishWaiting(until: main.adsUntil)
    return handOut(main, index)
  }

  /// Asks a relay for a copy: a fresh one in full quality (`next`), or the small one, unless it's known.
  /// (Two at once to begin with, a second one beside one that's late.)
  private func askRelay(_ index: Int, small: Bool) {
    guard config.backupStreams, !config.relays.isEmpty, small ? smallCopy == nil : ads.next == nil else { return }
    let now = Date()
    var asking = ads.asking[small] ?? Asking()
    let since = asking.at.map { now.timeIntervalSince($0) }
    let many: Int
    switch (asking.going, since) {
    case (0, nil): many = ads.inBreak ? 2 : 1
    case (_, let since?) where !ads.inBreak && since < 60: return
    case (0, let since?) where asking.failed < Self.relaysFailing || since > 5: many = 1
    case (1, let since?) where since > Self.relayLate: many = 1
    default: return
    }
    asking.going += many
    asking.at = now
    ads.asking[small] = asking
    ads.known.removeAll { $0.small && !fresh($0) }
    let id = ads.id
    for _ in 0..<many { Task { [weak self] in await self?.askOne(index, small: small, break: id) } }
  }

  private func askOne(_ index: Int, small: Bool, break id: Int) async {
    var found: (copy: StreamCopy, list: HLSMediaPlaylist)?
    if let copy = await relayCopy(small: small), index < variants.count,
      case .success(let list)? = await playlist(of: copy, for: variants[index])
    {
      note(list.playlist, of: copy)
      if Self.playable(list.playlist) { found = (copy, list.playlist) }
    }
    if ads.id == id, var asking = ads.asking[small] {
      asking.going = max(0, asking.going - 1)
      asking.failed = found == nil ? asking.failed + 1 : 0
      ads.asking[small] = asking
    }
    if let found {
      if small {
        if smallCopy == nil { ads.known.append(found.copy) }
      } else if ads.inBreak {
        ads.next = (found.copy, found.list, Date())
      }
    }
    news.tell()
  }

  /// A copy from the next relay in turn.
  private func relayCopy(small: Bool) async -> StreamCopy? {
    let token: PlaybackToken
    if let known = guests[small], Date().timeIntervalSince(known.at) < 300 {
      token = known.token
    } else {
      guard
        let asked = try? await tokens.guestToken(login: login, playerType: small ? AdFreeProxy.smallPlayer : "site", platform: "web")
      else { return nil }
      guests[small] = (asked, Date())
      token = asked
    }
    guard let host = AdFreeProxy.nextRelay(of: config.relays),
      let master = await AdFreeProxy.copy(from: host, login: login, codecs: config.codecs, token: token, http: http).master
    else { return nil }
    return newCopy(host, small: small, master: master)
  }

  /// Streams have been beginning with ads: a relay's copy asked for along with the stream itself.
  private func askEarly() async {
    let asked = Date()
    guard let copy = await relayCopy(small: false) else { return }
    if case .twitchAdFree = route { return }
    guard !variants.isEmpty else {
      ads.known.append(copy)
      return
    }
    await consider(copy, variants.firstIndex { !$0.isAudioOnly } ?? 0, since: asked)
    news.tell()
  }

  /// Takes a copy into account: it plays if there's an ad, it's without it, and nothing better plays.
  private func consider(_ copy: StreamCopy, _ index: Int, since: Date) async {
    let target = variants[index]
    var clean = false
    if case .success(let list)? = await playlist(of: copy, for: target) {
      note(list.playlist, of: copy)
      clean = Self.playable(list.playlist)
    }
    if !ads.known.contains(where: { $0.id == copy.id }) { ads.known.append(copy) }
    // (Not one of these, once it's known that the ad gets into them.)
    guard clean, ads.inBreak, !(ads.midway && !config.relays.isEmpty) else { return }
    let low = Self.lesser(copy, than: target)
    if low, ads.active == nil {
      if config.allowLowQualityBackup { ads.fallback = copy }
    } else if !low, ads.active == nil || ads.low {
      let label = copy.master.bestMatch(for: target)?.label ?? "?"
      log.add("Switched to ad-free copy (\(copy.name), \(label)) in \(Int(Date().timeIntervalSince(since) * 1000)) ms")
      play(copy, low: false)
      if AdFreeProxy.all.contains(where: { $0.host == copy.name }) { AdFreeProxy.lastWorkingHost = copy.name }
    }
  }

  /// Looks for a clean copy: the first time in a break by asking for several at once, then by looking
  /// at those again every couple of seconds (and asking the servers not asked yet). The first clean one
  /// as good as the stream is used; a lesser one after a moment, until there's a better. `warm`: just
  /// gets their addresses ready.
  private func search(_ index: Int, warm: Bool) {
    let now = Date()
    guard config.backupStreams, ads.searching == 0, ads.active == nil || ads.low,
      ads.searched.map({ now.timeIntervalSince($0) >= Self.lookAgain }) ?? true
    else { return }
    ads.searched = warm ? nil : now
    ads.known.removeAll { !fresh($0) }
    let twitchs = config.backupPlayerTypes + (config.allowLowQualityBackup ? ["autoplay"] : [])
    if !warm, ads.renewed.map({ now.timeIntervalSince($0) > Self.renew }) ?? true {
      if ads.renewed != nil {
        ads.asked.subtract(twitchs)
        ads.known.removeAll { twitchs.contains($0.name) }
      }
      ads.renewed = now
    }
    let playing = ads.active?.name
    var wanted: [String] = []
    for copy in ads.known where !copy.small && copy.name != playing && !wanted.contains(copy.name) { wanted.append(copy.name) }
    func new(_ name: String) -> Bool { !ads.asked.contains(name) && !wanted.contains(name) && name != playing }
    wanted += (twitchs.filter(new) + config.adFreeProxies.filter(new).prefix(Self.atOnce))
    if !warm { ads.asked.formUnion(wanted) }
    ads.searching = wanted.count
    let (id, since) = (ads.id, ads.inBreak ? ads.since : now)
    for name in wanted {
      let known = ads.known.first { $0.name == name && !$0.small }
      Task { [weak self] in await self?.look(at: known, name, index, warm: warm, since: since, break: id) }
    }
  }

  private func look(at known: StreamCopy?, _ name: String, _ index: Int, warm: Bool, since: Date, break id: Int) async {
    var copy = known
    if copy == nil { copy = await self.copy(name) }
    if let copy {
      if !warm {
        await consider(copy, index, since: since)
      } else if known == nil {
        ads.known.append(copy)
      }
    }
    if ads.id == id { ads.searching = max(0, ads.searching - 1) }
    news.tell()
  }

  /// A copy from one of Twitch's players (as a newcomer) or from a server.
  private func copy(_ name: String) async -> StreamCopy? {
    if config.adFreeProxies.contains(name) {
      let relay = AdFreeProxy.isRelay(name)
      let token = relay ? try? await tokens.guestToken(login: login, playerType: "site", platform: "web") : nil
      let answer = await AdFreeProxy.copy(from: name, login: login, codecs: config.codecs, token: token, http: http)
      return answer.master.map { newCopy(name, master: $0) }
    }
    guard let token = try? await tokens.guestToken(login: login, playerType: name, platform: name == "autoplay" ? "android" : "web") else { return nil }
    let url = Usher.live(login: login, token: token, codecs: config.codecs, lowLatency: true)
    guard let (data, response) = try? await http.data(for: Usher.playlistRequest(url, timeout: 5)), response.statusCode == 200,
      HLS.looksLikePlaylist(data), let text = String(data: data, encoding: .utf8)
    else { return nil }
    return newCopy(name, master: HLSMaster.parse(text, base: response.url ?? url))
  }

  /// A copy's playlist for the rendition nearest to `target`.
  private nonisolated func playlist(of copy: StreamCopy?, for target: HLSVariant) async -> FetchResult? {
    guard let copy else { return nil }
    guard let match = copy.master.bestMatch(for: target) else { return .failure(404) }
    return await fetch(URL(string: match.uri))
  }

  // MARK: - Networking

  private enum FetchResult {
    case success((text: String, url: URL, playlist: HLSMediaPlaylist))
    case failure(Int)
  }

  /// How long this stream's playlists take to come (see `fetch`).
  private nonisolated let playlistTimes = ResponseTimer()

  /// A playlist, asked for again beside the first request if that's late, by how long this
  /// stream's playlists have been taking (about a second until known; never under a third of a
  /// second or over two). Whichever answers first is used, the other cancelled. Twitch's playlist servers usually
  /// answer in a fifth of a second; now and then one takes three or four, and no new segments were
  /// listed meanwhile: the video ran out ("slowest playlist 3.3 s" in the stats, stalls with it).
  private nonisolated func fetch(_ url: URL?, timeout: TimeInterval = 5, throughProxy: Bool = false) async -> FetchResult {
    guard let url else { return .failure(404) }
    let client = throughProxy ? http : mediaHTTP
    let times = playlistTimes
    let hedgeAfter = times.late(floor: 0.35, ceiling: 2, initial: 1)
    guard config.hedgePlaylists else { return await Self.load(url, timeout: timeout, client: client, times: times) }
    return await withTaskGroup(of: FetchResult?.self) { group in
      group.addTask { await Self.load(url, timeout: timeout, client: client, times: times) }
      group.addTask {
        try? await Task.sleep(nanoseconds: UInt64(hedgeAfter * 1e9))
        guard !Task.isCancelled else { return nil }
        return await Self.load(url, timeout: timeout, client: client, times: times)
      }
      var answered: FetchResult?
      while let result = await group.next() {
        guard let result else { continue }
        // (A network failure from one: the other may still come; anything else is the answer.)
        if case .failure(504) = result {
          answered = answered ?? result
          continue
        }
        group.cancelAll()
        return result
      }
      return answered ?? .failure(504)
    }
  }

  private static func load(_ url: URL, timeout: TimeInterval, client: HTTPClient, times: ResponseTimer) async -> FetchResult {
    do {
      let started = Date()
      let (data, response) = try await client.data(for: Usher.playlistRequest(url, timeout: timeout))
      times.add(Date().timeIntervalSince(started))
      guard response.statusCode == 200 else { return .failure(response.statusCode) }
      guard HLS.looksLikePlaylist(data), let text = String(data: data, encoding: .utf8) else { return .failure(502) }
      let base = response.url ?? url
      var playlist = HLSMediaPlaylist.parse(text, base: base)
      playlist.markAnnouncedAds()
      return .success((text, base, playlist))
    } catch {
      return .failure(504)
    }
  }
}

/// Rewriting Twitch media playlists for the low-latency player.
enum LowLatencyPlaylist {
  /// A playlist as it's handed out (see `LowLatencySession.handOut`): its pieces with their numbers,
  /// and whether it ends early because an ad comes next.
  static func text(_ list: HLSMediaPlaylist) -> String {
    var lines = [
      "#EXTM3U", "#EXT-X-VERSION:6", "#EXT-X-TARGETDURATION:\(Int(list.targetDuration.rounded(.up)))",
      "#EXT-X-MEDIA-SEQUENCE:\(list.segments.first?.sequence ?? 0)",
    ]
    var map: String?
    for segment in list.segments {
      if segment.discontinuity { lines.append("#EXT-X-DISCONTINUITY") }
      if let uri = segment.map, uri != map { lines.append("#EXT-X-MAP:URI=\"\(uri)\"") }
      map = segment.map
      if segment.isPrefetch {
        lines.append("#EXT-X-TWITCH-PREFETCH:" + segment.uri)
        continue
      }
      if let date = segment.pdt { lines.append("#EXT-X-PROGRAM-DATE-TIME:" + HLSDate.format(date)) }
      lines.append(String(format: "#EXTINF:%.3f,live", segment.duration))
      lines.append(segment.uri)
    }
    if let height = list.height { lines.append("#EXT-X-KESTREL-HEIGHT:\(height)") }
    if list.cut { lines.append(cutTag) }
    if list.isEnded { lines.append("#EXT-X-ENDLIST") }
    return lines.joined(separator: "\n") + "\n"
  }

  /// What comes next is an ad, and was left out.
  static let cutTag = "#EXT-X-KESTREL-CUT"

  /// Removes ad markers and makes every URI absolute.
  static func filter(_ text: String, base: URL?) -> String {
    var output: [String] = []
    for raw in HLS.lines(text) {
      // (Lines come without their \r: see HLS.lines.)
      let line = String(raw)
      if line.hasPrefix("#") {
        if isAdTag(line) { continue }
        if line.hasPrefix("#EXT-X-TWITCH-PREFETCH:") {
          output.append("#EXT-X-TWITCH-PREFETCH:" + HLS.resolve(line.dropFirst("#EXT-X-TWITCH-PREFETCH:".count), base: base))
          continue
        }
        output.append(absolutizeTag(line, base: base))
      } else if HLS.trim(raw).isEmpty {
        output.append(line)
      } else {
        output.append(HLS.resolve(Substring(line), base: base))
      }
    }
    return output.joined(separator: "\n") + "\n"
  }

  /// Tags that announce, describe or track ads.
  static func isAdTag(_ line: String) -> Bool {
    if line.hasPrefix("#EXT-X-CUE") || line.hasPrefix("#EXT-X-SCTE35") || line.hasPrefix("#EXT-OATCLS-SCTE35")
      || line.hasPrefix("#EXT-X-ASSET")
    {
      return true
    }
    guard line.hasPrefix("#EXT-X-DATERANGE") else { return false }
    let lower = line.lowercased()
    if lower.contains("stitched") || lower.contains("twitch-maf-ad") || lower.contains("x-tv-twitch-ad")
      || lower.contains("twitch-ad") || lower.contains("scte35")
    {
      return true
    }
    // IVS-style source switches to an ad ("live" is the broadcast itself).
    return lower.contains("live-video-net-stream-source") && !lower.contains("stream-source=\"live\"")
  }

  /// Twitch's master playlist says what its clock read when it was made (`SERVER-TIME`) and how
  /// far into the broadcast that was (`STREAM-TIME`), in `#EXT-X-TWITCH-INFO`. The player sets its
  /// idea of "now", and so the latency it reports, from them. Served later than it was fetched,
  /// they're moved on by the time since: served unchanged minutes later (to start over at the
  /// live edge), the player thought it was ahead of live and reported no latency at all.
  /// When the broadcast began, by Twitch's master playlist (`SERVER-TIME` less `STREAM-TIME`):
  /// known from a stream's first second, while Twitch's API can take a minute or two to list it.
  static func broadcastStart(_ master: String) -> Date? {
    guard let line = HLS.lines(master).first(where: { $0.hasPrefix("#EXT-X-TWITCH-INFO") }) else { return nil }
    let a = HLS.attributes(line)
    guard let server = a["SERVER-TIME"].flatMap(Double.init), let into = a["STREAM-TIME"].flatMap(Double.init), into >= 0
    else { return nil }
    return Date(timeIntervalSince1970: server - into)
  }

  static func advancingClock(_ master: String, by seconds: TimeInterval) -> String {
    guard seconds > 0.01, master.contains("#EXT-X-TWITCH-INFO") else { return master }
    var lines = master.components(separatedBy: "\n")
    for index in lines.indices where lines[index].hasPrefix("#EXT-X-TWITCH-INFO") {
      lines[index] = advance("SERVER-TIME", in: lines[index], by: seconds)
      lines[index] = advance("STREAM-TIME", in: lines[index], by: seconds)
    }
    return lines.joined(separator: "\n")
  }

  private static func advance(_ attribute: String, in line: String, by seconds: TimeInterval) -> String {
    guard let start = line.range(of: attribute + "=\""), let end = line[start.upperBound...].firstIndex(of: "\""),
      let value = Double(line[start.upperBound..<end])
    else { return line }
    let old = line[start.upperBound..<end]
    let decimals = old.firstIndex(of: ".").map { old.distance(from: $0, to: old.endIndex) - 1 } ?? 0
    let moved = String(format: "%.\(min(max(decimals, 2), 9))f", value + seconds)
    return line.replacingCharacters(in: start.upperBound..<end, with: moved)
  }

  /// `URI="…"` attributes made absolute.
  static func absolutizeTag(_ line: String, base: URL?) -> String {
    guard let range = line.range(of: "URI=\""), let end = line[range.upperBound...].firstIndex(of: "\"") else { return line }
    let uri = line[range.upperBound..<end]
    return line.replacingCharacters(in: range.upperBound..<end, with: HLS.resolve(uri, base: base))
  }
}
