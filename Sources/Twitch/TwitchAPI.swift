// Anonymous access to Twitch's GraphQL API (the same endpoint the website uses).
// Query shapes follow Xtra (github.com/crackededed/Xtra), which uses them in production.

import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

// MARK: - Models

struct Channel: Identifiable, Hashable, Codable, Sendable {
  var id: String
  var login: String
  var displayName: String
  var profileImageURL: String?

  var name: String { displayName.isEmpty ? login : displayName }
}

struct Category: Identifiable, Hashable, Sendable {
  var id: String
  var name: String
  var slug: String?
  var boxArtURL: String?
  var viewers: Int
}

struct LiveStream: Identifiable, Hashable, Sendable {
  var id: String
  var title: String
  var viewers: Int
  var previewImageURL: String?
  var startedAt: Date?
  var category: Category?
  var channel: Channel
  /// The streamer's tags ("English", "Chill", …).
  var tags: [String] = []
}

struct Video: Identifiable, Hashable, Sendable {
  var id: String
  var title: String
  var lengthSeconds: Int
  var previewURL: String?
  var createdAt: Date?
  var viewCount: Int
  var categoryName: String?
  var owner: Channel?
  /// Where you left off on Twitch (seconds), when signed in.
  var watchedPosition: Double?
  var watchedAt: Date?
}

struct ChannelPage: Sendable {
  var channel: Channel
  var description: String?
  var followers: Int?
  var bannerURL: String?
  var lastBroadcast: Date?
  var stream: LiveStream?
}

struct Page<Item: Sendable>: Sendable {
  var items: [Item]
  var cursor: String?
  var hasNextPage: Bool
  /// There is more, but Twitch wouldn't send it (it only gives other apps a list's first page).
  var cutShort = false
}

struct ChannelSearchResult: Identifiable, Hashable, Sendable {
  var channel: Channel
  var followers: Int?
  var liveViewers: Int?
  var id: String { channel.id }
}

struct TwitchEmote: Hashable, Sendable, Codable {
  var id: String
  var token: String
  var setID: String?
  var ownerID: String?
  var type: String?

  var url: URL? { ChatMessage.twitchEmoteURL(id) }
}

struct TwitchEmoteGroup: Sendable, Codable {
  var ownerID: String?
  var ownerName: String?
  var ownerImage: String?
  var emotes: [TwitchEmote]
}

struct LiveArchive: Equatable, Sendable {
  var videoID: String
  /// When the recording (and the broadcast) started.
  var startedAt: Date
  var seekPreviewsURL: String?
}

struct Badge: Sendable {
  var setID: String
  var version: String
  var title: String
  var imageURL: String
}

enum TwitchAPIError: Error, LocalizedError {
  case gql(String)
  case http(Int)
  case decoding
  case noToken
  case listRefused

  var errorDescription: String? {
    switch self {
    case .gql(let message): return "Twitch: \(message)"
    case .http(let status): return "Twitch returned HTTP \(status)."
    case .decoding: return "Unexpected response from Twitch."
    case .noToken: return "Twitch didn't return a playback token (the channel may be offline)."
    case .listRefused: return "Twitch didn't send this list. Try again in a moment."
    }
  }
}

// MARK: - Tiny JSON helper

struct JSONValue {
  let raw: Any?
  init(_ raw: Any?) { self.raw = raw is NSNull ? nil : raw }
  subscript(key: String) -> JSONValue { JSONValue((raw as? [String: Any])?[key]) }
  subscript(index: Int) -> JSONValue {
    guard let array = raw as? [Any], index >= 0, index < array.count else { return JSONValue(nil) }
    return JSONValue(array[index])
  }
  var string: String? {
    if let s = raw as? String { return s }
    if let n = raw as? NSNumber { return n.stringValue }
    return nil
  }
  var int: Int? {
    if let n = raw as? NSNumber { return n.intValue }
    if let s = raw as? String { return Int(s) }
    return nil
  }
  var bool: Bool? { (raw as? NSNumber)?.boolValue ?? (raw as? Bool) }
  var double: Double? {
    if let n = raw as? NSNumber { return n.doubleValue }
    if let s = raw as? String { return Double(s) }
    return nil
  }
  var array: [JSONValue] { (raw as? [Any])?.map(JSONValue.init) ?? [] }
  var dictionary: [String: JSONValue] { ((raw as? [String: Any]) ?? [:]).mapValues(JSONValue.init) }
  var isNull: Bool { raw == nil }
  var date: Date? { string.flatMap(HLSDate.parse) }
}

// MARK: - API

final class TwitchAPI: PlaybackTokenProvider, @unchecked Sendable {
  static let shared = TwitchAPI(http: URLSessionHTTPClient(timeout: 12))

  static let webClientID = "kimne78kx3ncx6brgo4mv6wki5h1ko"
  static let playbackAccessTokenHash = "ed230aa1e33e07eebb8928504583da78a5173989fadfb1ac94be06a04f3cdbe9"

  let http: HTTPClient
  let deviceID: String
  private let lock = NSLock()
  private var _playbackHTTP: HTTPClient?
  private var _lastAuthFallback: String?

  /// Used for playback tokens instead of `http` (e.g. through a proxy in an ad-free country).
  var playbackHTTP: HTTPClient? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _playbackHTTP
    }
    set {
      lock.lock()
      _playbackHTTP = newValue
      lock.unlock()
    }
  }

  private func noteAuthFallback(_ message: String) {
    lock.lock()
    _lastAuthFallback = message
    lock.unlock()
  }

  /// Set when a signed-in token request failed and an anonymous one was used instead.
  var lastAuthFallback: String? {
    lock.lock()
    defer { lock.unlock() }
    return _lastAuthFallback
  }

  init(http: HTTPClient, deviceID: String? = nil) {
    self.http = http
    if let deviceID {
      self.deviceID = deviceID
    } else if let stored = UserDefaults.standard.string(forKey: "kestrel.deviceID"), stored.count == 32 {
      self.deviceID = stored
    } else {
      let generated = Self.newDevice()
      UserDefaults.standard.set(generated, forKey: "kestrel.deviceID")
      self.deviceID = generated
    }
  }

  private static func newDevice() -> String { String((0..<32).map { _ in "0123456789abcdef".randomElement()! }) }

  /// - Parameter newcomer: as someone who's never been to Twitch (a device it doesn't know).
  func request(body: [String: Any], anonymous: Bool = false, newcomer: Bool = false) throws -> URLRequest {
    var request = URLRequest(url: URL(string: "https://gql.twitch.tv/gql")!)
    request.httpMethod = "POST"
    request.timeoutInterval = 10
    let auth = anonymous ? nil : TwitchAuth.shared.session
    request.setValue(auth?.clientID ?? Self.webClientID, forHTTPHeaderField: "Client-ID")
    request.setValue(newcomer ? Self.newDevice() : auth?.deviceID ?? deviceID, forHTTPHeaderField: "X-Device-Id")
    if let auth { request.setValue("OAuth \(auth.token)", forHTTPHeaderField: "Authorization") }
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(Browser.userAgent, forHTTPHeaderField: "User-Agent")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    return request
  }

  private static func vars(_ base: [String: Any], after cursor: String?) -> [String: Any] {
    var v = base
    if let cursor { v["after"] = cursor }
    return v
  }

  /// Sends a raw query. Like Xtra, the operation is named `null`.
  /// Browsing queries go out anonymously; only account features send the sign-in token.
  func query(_ text: String, variables: [String: Any] = [:], authenticated: Bool = false) async throws -> JSONValue {
    try await send(["query": text, "variables": variables], anonymous: !authenticated)
  }

  func send(_ body: [String: Any], anonymous: Bool = false, newcomer: Bool = false, via client: HTTPClient? = nil, againAfter late: TimeInterval? = nil)
    async throws -> JSONValue
  {
    var body = body
    if !Self.tagsSupported, let text = body["query"] as? String { body["query"] = Self.withoutTags(text) }
    do {
      return try await perform(try request(body: body, anonymous: anonymous, newcomer: newcomer), via: client, againAfter: late)
    } catch TwitchAPIError.gql(let message) where message.contains("freeformTags") {
      // Twitch stopped knowing the tags field: browse without tags rather than not at all.
      Self.tagsSupported = false
      guard let text = body["query"] as? String else { throw TwitchAPIError.gql(message) }
      body["query"] = Self.withoutTags(text)
      return try await perform(try request(body: body, anonymous: anonymous), via: client)
    }
  }

  private static var tagsSupported = true
  private static func withoutTags(_ query: String) -> String {
    query.replacingOccurrences(of: Self.tagFields, with: "")
  }
  private static let tagFields = "freeformTags { name }"

  /// - Parameter late: asked again beside it when there's no answer after this long.
  func perform(_ request: URLRequest, via client: HTTPClient? = nil, againAfter late: TimeInterval? = nil) async throws -> JSONValue {
    let client = client ?? http
    let (data, response): (Data, HTTPURLResponse)
    if let late {
      (data, response) = try await client.data(for: request, againAfter: late)
    } else {
      (data, response) = try await client.data(for: request)
    }
    guard let object = try? JSONSerialization.jsonObject(with: data) else {
      throw response.statusCode == 200 ? TwitchAPIError.decoding : TwitchAPIError.http(response.statusCode)
    }
    let json = JSONValue(object)
    if json["data"].isNull, let message = json["errors"][0]["message"].string ?? json["message"].string {
      throw TwitchAPIError.gql(message)
    }
    if json["data"].isNull { throw TwitchAPIError.http(response.statusCode) }
    return json["data"]
  }

  // MARK: Parsing helpers

  static func channel(_ j: JSONValue) -> Channel? {
    guard let id = j["id"].string, let login = j["login"].string else { return nil }
    return Channel(id: id, login: login, displayName: j["displayName"].string ?? login, profileImageURL: j["profileImageURL"].string)
  }

  static func category(_ j: JSONValue) -> Category? {
    guard let id = j["id"].string else { return nil }
    return Category(
      id: id, name: j["displayName"].string ?? j["name"].string ?? "", slug: j["slug"].string,
      boxArtURL: j["boxArtURL"].string, viewers: j["viewersCount"].int ?? 0)
  }

  static func stream(_ j: JSONValue, channel fallback: Channel? = nil) -> LiveStream? {
    guard let channel = channel(j["broadcaster"]) ?? fallback else { return nil }
    let title = j["broadcaster"]["broadcastSettings"]["title"].string ?? j["title"].string ?? ""
    return LiveStream(
      id: j["id"].string ?? channel.id, title: title, viewers: j["viewersCount"].int ?? 0,
      previewImageURL: j["previewImageURL"].string, startedAt: j["createdAt"].date,
      category: category(j["game"]), channel: channel,
      tags: j["freeformTags"].array.compactMap { $0["name"].string })
  }

  static func video(_ j: JSONValue, owner: Channel? = nil) -> Video? {
    guard let id = j["id"].string else { return nil }
    return Video(
      id: id, title: j["title"].string ?? "", lengthSeconds: j["lengthSeconds"].int ?? 0,
      previewURL: j["previewThumbnailURL"].string, createdAt: j["createdAt"].date, viewCount: j["viewCount"].int ?? 0,
      categoryName: j["game"]["displayName"].string, owner: channel(j["owner"]) ?? owner,
      watchedPosition: j["self"]["viewingHistory"]["position"].int.map(Double.init),
      watchedAt: j["self"]["viewingHistory"]["updatedAt"].date)
  }

  /// - Parameter cursor: what the page was asked for after (nil: the first one).
  static func page<T>(_ connection: JSONValue, after cursor: String?, _ map: (JSONValue) -> T?) throws -> Page<T> {
    // A refusal is an empty answer with the reason beside it. It read as "nothing more" (the lists
    // stopped without a word), and as "no one is live" on a first page.
    if connection.isNull {
      guard cursor != nil else { throw TwitchAPIError.listRefused }
      return Page(items: [], cursor: nil, hasNextPage: false, cutShort: true)
    }
    let edges = connection["edges"].array
    return Page(
      items: edges.compactMap { map($0["node"]) }, cursor: edges.last?["cursor"].string,
      hasNextPage: connection["pageInfo"]["hasNextPage"].bool ?? !edges.isEmpty)
  }

  private static let streamFields = """
    broadcaster { broadcastSettings { title } displayName id login profileImageURL(width: 300) }
    createdAt game { displayName id slug } id previewImageURL viewersCount freeformTags { name }
    """

  // MARK: Browse

  /// `sort`: Twitch's StreamSort (VIEWER_COUNT, VIEWER_COUNT_ASC, RELEVANCE; RECENT in a
  /// category). `languages`: broadcast languages, upper case ("EN", "ES"…; none: all of them).
  func topStreams(
    after cursor: String? = nil, first: Int = 30, sort: String = "VIEWER_COUNT", languages: [String] = []
  ) async throws -> Page<LiveStream> {
    var variables: [String: Any] = ["sort": sort, "first": first]
    if !languages.isEmpty { variables["languages"] = languages }
    let data = try await query(
      """
      query null($sort: StreamSort, $first: Int, $after: Cursor, $languages: [Language!]) {
        streams(first: $first, after: $after, options: { sort: $sort, broadcasterLanguages: $languages }) {
          edges { cursor node { \(Self.streamFields) } }
          pageInfo { hasNextPage }
        }
      }
      """, variables: Self.vars(variables, after: cursor))
    return try Self.page(data["streams"], after: cursor) { Self.stream($0) }
  }

  func topCategories(after cursor: String? = nil, first: Int = 40) async throws -> Page<Category> {
    let data = try await query(
      """
      query null($first: Int, $after: Cursor) {
        games(first: $first, after: $after) {
          edges { cursor node { boxArtURL displayName id slug viewersCount } }
          pageInfo { hasNextPage }
        }
      }
      """, variables: Self.vars(["first": first], after: cursor))
    return try Self.page(data["games"], after: cursor) { Self.category($0) }
  }

  func categoryStreams(
    id: String, after cursor: String? = nil, first: Int = 30, sort: String = "VIEWER_COUNT", languages: [String] = []
  ) async throws -> Page<LiveStream> {
    var variables: [String: Any] = ["id": id, "sort": sort, "first": first]
    if !languages.isEmpty { variables["languages"] = languages }
    let data = try await query(
      """
      query null($id: ID, $sort: StreamSort, $first: Int, $after: Cursor, $languages: [Language!]) {
        game(id: $id) {
          streams(first: $first, after: $after, options: { sort: $sort, broadcasterLanguages: $languages }) {
            edges { cursor node { \(Self.streamFields) } }
            pageInfo { hasNextPage }
          }
        }
      }
      """, variables: Self.vars(variables, after: cursor))
    return try Self.page(data["game"]["streams"], after: cursor) { Self.stream($0) }
  }

  // MARK: Search

  func searchChannels(_ text: String, first: Int = 25) async throws -> [ChannelSearchResult] {
    let data = try await query(
      """
      query null($query: String!, $first: Int) {
        searchUsers(userQuery: $query, first: $first) {
          edges { node { displayName followers { totalCount } id login profileImageURL(width: 300) stream { viewersCount } } }
        }
      }
      """, variables: ["query": text, "first": first])
    return data["searchUsers"]["edges"].array.compactMap { edge in
      let node = edge["node"]
      guard let channel = Self.channel(node) else { return nil }
      return ChannelSearchResult(
        channel: channel, followers: node["followers"]["totalCount"].int,
        liveViewers: node["stream"].isNull ? nil : (node["stream"]["viewersCount"].int ?? 0))
    }
  }

  /// Live streams carrying a tag (Twitch's own tags, e.g. "speedrun"), most watched first.
  func tagStreams(_ tag: String, first: Int = 30) async throws -> [LiveStream] {
    let data = try await query(
      """
      query null($tags: [String!], $sort: StreamSort, $first: Int) {
        streams(first: $first, options: { sort: $sort, freeformTags: $tags }) {
          edges { node { \(Self.streamFields) } }
        }
      }
      """, variables: ["tags": [tag], "sort": "VIEWER_COUNT", "first": first])
    return data["streams"]["edges"].array.compactMap { Self.stream($0["node"]) }
  }

  func searchCategories(_ text: String, first: Int = 25) async throws -> [Category] {
    let data = try await query(
      """
      query null($query: String!, $first: Int) {
        searchCategories(query: $query, first: $first) {
          edges { node { boxArtURL displayName id slug viewersCount } }
        }
      }
      """, variables: ["query": text, "first": first])
    return data["searchCategories"]["edges"].array.compactMap { Self.category($0["node"]) }
  }

  // MARK: Channels

  /// Live status for a list of channels (used by the Following tab).
  func users(logins: [String]) async throws -> [(Channel, LiveStream?)] {
    guard !logins.isEmpty else { return [] }
    var result: [(Channel, LiveStream?)] = []
    for chunk in stride(from: 0, to: logins.count, by: 50).map({ Array(logins[$0..<min($0 + 50, logins.count)]) }) {
      let data = try await query(
        """
        query null($logins: [String!]) {
          users(logins: $logins) {
            displayName id login profileImageURL(width: 300)
            stream { broadcaster { broadcastSettings { title } } createdAt game { displayName id slug } id previewImageURL viewersCount freeformTags { name } }
          }
        }
        """, variables: ["logins": chunk])
      for user in data["users"].array {
        guard let channel = Self.channel(user) else { continue }
        let stream = user["stream"].isNull ? nil : Self.stream(user["stream"], channel: channel)
        result.append((channel, stream))
      }
    }
    return result
  }

  func channelPage(login: String) async throws -> ChannelPage? {
    let data = try await query(
      """
      query null($login: String) {
        user(login: $login, lookupType: ALL) {
          bannerImageURL description displayName followers { totalCount } id login profileImageURL(width: 300)
          lastBroadcast { startedAt }
          stream { createdAt game { displayName id slug } id previewImageURL title viewersCount freeformTags { name } }
        }
      }
      """, variables: ["login": login.lowercased()])
    let user = data["user"]
    guard let channel = Self.channel(user) else { return nil }
    return ChannelPage(
      channel: channel, description: user["description"].string, followers: user["followers"]["totalCount"].int,
      bannerURL: user["bannerImageURL"].string, lastBroadcast: user["lastBroadcast"]["startedAt"].date,
      stream: user["stream"].isNull ? nil : Self.stream(user["stream"], channel: channel))
  }

  func videos(login: String, after cursor: String? = nil, first: Int = 20) async throws -> Page<Video> {
    // Signed in: also where you left off in each one (Twitch's watch history).
    if TwitchAuth.shared.session != nil, let page = try? await videos(login: login, after: cursor, first: first, withHistory: true) {
      return page
    }
    return try await videos(login: login, after: cursor, first: first, withHistory: false)
  }

  private func videos(login: String, after cursor: String?, first: Int, withHistory: Bool) async throws -> Page<Video> {
    let history = withHistory ? " self { viewingHistory { position updatedAt } }" : ""
    let data = try await query(
      """
      query null($login: String, $sort: VideoSort, $types: [BroadcastType!], $first: Int, $after: Cursor) {
        user(login: $login, lookupType: ALL) {
          displayName id login profileImageURL(width: 300)
          videos(first: $first, after: $after, types: $types, sort: $sort) {
            edges { cursor node { broadcastType createdAt game { displayName id slug } id lengthSeconds previewThumbnailURL title viewCount\(history) } }
            pageInfo { hasNextPage }
          }
        }
      }
      """,
      variables: Self.vars(
        ["login": login.lowercased(), "sort": "TIME", "types": ["ARCHIVE", "HIGHLIGHT", "UPLOAD"], "first": first],
        after: cursor), authenticated: withHistory)
    // (No such channel: no videos, not a refusal.)
    guard let owner = Self.channel(data["user"]) else { return Page(items: [], cursor: nil, hasNextPage: false) }
    return try Self.page(data["user"]["videos"], after: cursor) { Self.video($0, owner: owner) }
  }

  // MARK: Chat badges

  private static let globalBadges = Locked<[String: Badge]?>(nil)

  /// A VOD's chapters: where its category changed (Twitch keeps those, not title changes).
  /// Empty when it has none or they couldn't be had.
  func videoChapters(id: String) async -> [BroadcastChapter] {
    guard
      let data = try? await query(
        """
        query null($id: ID) {
          video(id: $id) {
            moments(momentRequestType: VIDEO_CHAPTER_MARKERS) {
              edges { node { description positionMilliseconds details { ... on GameChangeMomentDetails { game { displayName } } } } }
            }
          }
        }
        """, variables: ["id": id])
    else { return [] }
    return Self.chapters(data["video"]["moments"]["edges"])
  }

  /// Chapters from a VOD's moments, in order.
  static func chapters(_ edges: JSONValue) -> [BroadcastChapter] {
    edges.array.compactMap { edge -> BroadcastChapter? in
      let node = edge["node"]
      guard let position = node["positionMilliseconds"].double else { return nil }
      let name = node["details"]["game"]["displayName"].string ?? node["description"].string
      return BroadcastChapter(offset: position / 1000, title: nil, category: name)
    }
    .sorted { $0.offset < $1.offset }
  }

  func badges(channelID: String?) async -> [String: Badge] {
    await badgesChecked(channelID: channelID).badges
  }

  /// The badges, and whether both lists came (Twitch's own, and the channel's: subscriber badges,
  /// its bit badges). A list that didn't come (a timeout, a slow moment) left chat without those
  /// badges for the whole session, nothing asking again.
  func badgesChecked(channelID: String?) async -> (badges: [String: Badge], complete: Bool) {
    var complete = true
    var result: [String: Badge] = [:]
    func add(_ list: [JSONValue]) {
      for b in list {
        guard let set = b["setID"].string, let version = b["version"].string, let url = b["imageURL"].string else { continue }
        result["\(set)/\(version)"] = Badge(setID: set, version: version, title: b["title"].string ?? set, imageURL: url)
      }
    }
    // The global badges once a session (they were fetched again for every chat opened).
    if let cached = Self.globalBadges.value {
      result = cached
    } else if let data = try? await query("query null { badges { imageURL(size: DOUBLE) setID title version } }") {
      add(data["badges"].array)
      if !result.isEmpty { Self.globalBadges.value = result } else { complete = false }
    } else {
      complete = false
    }
    if let channelID {
      if let data = try? await query(
        "query null($id: ID) { user(id: $id, lookupType: ALL) { broadcastBadges { imageURL(size: DOUBLE) setID title version } } }",
        variables: ["id": channelID])
      {
        add(data["user"]["broadcastBadges"].array)
      } else {
        complete = false
      }
    }
    return (result, complete)
  }

  // MARK: Playback tokens

  func streamToken(login: String, playerType: String, platform: String) async throws -> PlaybackToken {
    // The same stream opened again within a few minutes (a restart, back from another channel,
    // audio only and back): the token from a moment ago, not another round trip to Twitch before
    // the first picture. (For the same account; well before Twitch's own expiry.)
    // (Not a guest's: each one is a newcomer's, who often begins without an ad.)
    guard let account = TwitchAuth.shared.session?.login else { return try await guestToken(login: login, playerType: playerType, platform: platform) }
    let key = [login.lowercased(), playerType, platform, account, playbackHTTP == nil ? "" : "proxy"]
      .joined(separator: "|")
    if let cached = recentToken(key) { return cached }
    let token = try await playbackToken(login: login, vodID: nil, playerType: playerType, platform: platform)
    keepToken(token, key)
    return token
  }

  func guestToken(login: String, playerType: String, platform: String) async throws -> PlaybackToken {
    try await playbackToken(login: login, vodID: nil, playerType: playerType, platform: platform, anonymous: true)
  }

  private func recentToken(_ key: String) -> PlaybackToken? {
    tokenLock.lock()
    defer { tokenLock.unlock() }
    guard let cached = recentTokens[key], cached.until > Date() else { return nil }
    return cached.token
  }

  private func keepToken(_ token: PlaybackToken, _ key: String) {
    let until = min(token.expires?.addingTimeInterval(-120) ?? .distantFuture, Date().addingTimeInterval(Self.tokenReuse))
    tokenLock.lock()
    defer { tokenLock.unlock() }
    recentTokens = recentTokens.filter { $0.value.until > Date() }
    recentTokens[key] = (token, until)
  }

  /// How long a stream's token is used again for the same stream.
  static let tokenReuse: TimeInterval = 300
  private let tokenLock = NSLock()
  private var recentTokens: [String: (token: PlaybackToken, until: Date)] = [:]

  /// A signed-in token asked for straight from Twitch: never through the user's proxy (which can
  /// hand back a token that isn't the account's), never falling back to anonymous. For drops,
  /// where watching only counts for the account the token is for. Kept a few minutes.
  func signedInStreamToken(login: String) async throws -> PlaybackToken {
    guard let user = TwitchAuth.shared.session?.login else { throw TwitchAPIError.noToken }
    let key = ["drops", login.lowercased(), user].joined(separator: "|")
    if let cached = recentToken(key) { return cached }
    let token = try await playbackToken(login: login, vodID: nil, playerType: "site", platform: "web", anonymous: false, through: .some(nil))
    keepToken(token, key)
    return token
  }

  /// A token asked for anonymously through `client` (nil: straight, without the user's proxy): for
  /// checking what Twitch sees through a proxy (the address it came from, whether ads would show).
  func probeToken(login: String, through client: HTTPClient?) async throws -> PlaybackToken {
    try await playbackToken(login: login, vodID: nil, playerType: "site", platform: "web", anonymous: true, through: .some(client))
  }

  func videoToken(id: String) async throws -> PlaybackToken {
    try await playbackToken(login: nil, vodID: id, playerType: "site", platform: "web")
  }

  private func playbackToken(login: String?, vodID: String?, playerType: String, platform: String) async throws
    -> PlaybackToken
  {
    guard TwitchAuth.shared.session != nil else {
      return try await playbackToken(login: login, vodID: vodID, playerType: playerType, platform: platform, anonymous: true)
    }
    do {
      return try await playbackToken(login: login, vodID: vodID, playerType: playerType, platform: platform, anonymous: false)
    } catch {
      // Twitch sometimes demands an integrity check for signed-in requests: watch anonymously.
      let token = try await playbackToken(login: login, vodID: vodID, playerType: playerType, platform: platform, anonymous: true)
      noteAuthFallback(error.localizedDescription)
      return token
    }
  }

  private func playbackToken(
    login: String?, vodID: String?, playerType: String, platform: String, anonymous: Bool, through: HTTPClient?? = nil
  ) async throws -> PlaybackToken {
    let isLive = login != nil
    // (`through`: a client asked for, or none at all: straight.)
    let client: HTTPClient? = through ?? playbackHTTP
    let key = isLive ? "streamPlaybackAccessToken" : "videoPlaybackAccessToken"
    func parse(_ data: JSONValue) -> PlaybackToken? {
      let t = data[key]
      guard let value = t["value"].string, let signature = t["signature"].string else { return nil }
      return PlaybackToken(value: value, signature: signature)
    }
    // (A live stream as a guest: never as someone who's been there before, they begin with an ad.)
    let newcomer = anonymous && isLive
    var lastError: Error = TwitchAPIError.noToken
    // 1. Persisted query used by the website (and streamlink / Xtra).
    do {
      let persisted: [String: Any] = ["version": 1, "sha256Hash": Self.playbackAccessTokenHash]
      let variables: [String: Any] = [
        "isLive": isLive, "login": login ?? "", "isVod": !isLive, "vodID": vodID ?? "",
        "playerType": playerType, "platform": platform,
      ]
      let data = try await send(
        [
          "operationName": "PlaybackAccessToken",
          "extensions": ["persistedQuery": persisted],
          "variables": variables,
        ], anonymous: anonymous, newcomer: newcomer, via: client, againAfter: 0.5)
      if let token = parse(data) { return token }
    } catch {
      lastError = error
    }
    // 2. Raw query fallback, in case the persisted hash rotates.
    do {
      let data: JSONValue
      if isLive {
        data = try await send(
          [
            "query": """
            query null($login: String!, $platform: String!, $playerType: String!) {
              streamPlaybackAccessToken(channelName: $login, params: { platform: $platform, playerType: $playerType }) { signature value }
            }
            """,
            "variables": ["login": login ?? "", "platform": platform, "playerType": playerType],
          ], anonymous: anonymous, newcomer: newcomer, via: client, againAfter: 0.5)
      } else {
        data = try await send(
          [
            "query": """
            query null($id: ID!, $platform: String!, $playerType: String!) {
              videoPlaybackAccessToken(id: $id, params: { platform: $platform, playerType: $playerType }) { signature value }
            }
            """,
            "variables": ["id": vodID ?? "", "platform": platform, "playerType": playerType],
          ], anonymous: anonymous, newcomer: newcomer, via: client, againAfter: 0.5)
      }
      if let token = parse(data) { return token }
    } catch {
      lastError = error
    }
    throw lastError
  }

  // MARK: Account

  /// Whether the signed-in account is subscribed to the channel (nil: not signed in, or Twitch
  /// didn't say). Asked apart from the playback session, which doesn't always show it.
  func subscribed(to login: String) async -> Bool? {
    guard let session = TwitchAuth.shared.session else { return nil }
    let key = session.userID + ":" + login.lowercased()
    guard
      let data = try? await query(
        "query null($login: String!) { user(login: $login) { self { subscriptionBenefit { id } } } }",
        variables: ["login": login], authenticated: true),
      !data["user"].isNull, !data["user"]["self"].isNull
    else {
      // No answer (offline, a slow moment, the connection changing): what Twitch said in the last
      // day. A subscribed channel went through an ad-free server after a dropped connection, and
      // stayed there, because this one question timed out while the others were answered.
      return Self.knownSubscription(key)
    }
    let subscribed = !data["user"]["self"]["subscriptionBenefit"].isNull
    Self.noteSubscription(key, subscribed)
    return subscribed
  }

  private static let subscriptionsKey = "kestrel.knownSubscriptions"
  private static let subscriptionLock = NSLock()
  private static func knownSubscription(_ key: String) -> Bool? {
    subscriptionLock.lock()
    defer { subscriptionLock.unlock() }
    guard let entry = (UserDefaults.standard.dictionary(forKey: subscriptionsKey) as? [String: [Double]])?[key], entry.count == 2,
      Date().timeIntervalSince1970 - entry[1] < 86_400
    else { return nil }
    return entry[0] == 1
  }
  private static func noteSubscription(_ key: String, _ subscribed: Bool) {
    subscriptionLock.lock()
    defer { subscriptionLock.unlock() }
    var all = UserDefaults.standard.dictionary(forKey: subscriptionsKey) as? [String: [Double]] ?? [:]
    let now = Date().timeIntervalSince1970
    all = all.filter { now - ($0.value.last ?? 0) < 86_400 }
    all[key] = [subscribed ? 1 : 0, now]
    UserDefaults.standard.set(all, forKey: subscriptionsKey)
  }

  /// Whether the signed-in account has Turbo (nil if unknown).
  func currentUserHasTurbo() async -> Bool? {
    guard TwitchAuth.shared.session != nil,
      let data = try? await query("query null { currentUser { login hasTurbo } }", authenticated: true)
    else {
      return nil
    }
    return data["currentUser"]["hasTurbo"].bool
  }

  struct FollowedChannel: Identifiable, Sendable {
    var channel: Channel
    var stream: LiveStream?
    var lastLive: Date?
    var id: String { channel.id }
  }

  /// The device ID that goes with the signed-in account (the website's `unique_id`).
  var accountDeviceID: String { TwitchAuth.shared.session?.deviceID ?? deviceID }

  static let followHash = "800e7346bdf7e5278a3c1d3f21b2b56e2639928f86815677a7126b093b2fdd08"
  static let unfollowHash = "f7dae976ebf41c755ae2d758546bfd176b4eeb856656098bb40e0a672ca0d880"

  /// Follows or unfollows a channel on the signed-in account. Twitch only accepts these from its
  /// website, with an integrity token (`headers`: Client-Integrity and the matching device ID).
  func setFollow(_ follow: Bool, channelID: String, headers: [String: String]) async throws {
    guard TwitchAuth.shared.session != nil else { throw TwitchAPIError.gql("Not signed in") }
    let input: [String: Any] = follow ? ["disableNotifications": false, "targetID": channelID] : ["targetID": channelID]
    let body: [String: Any] = [
      "operationName": follow ? "FollowButton_FollowUser" : "FollowButton_UnfollowUser",
      "variables": ["input": input],
      "extensions": ["persistedQuery": ["version": 1, "sha256Hash": follow ? Self.followHash : Self.unfollowHash] as [String: Any]],
    ]
    func send(_ body: [String: Any]) async throws -> JSONValue {
      var request = try request(body: body)
      for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
      if !headers.isEmpty {
        request.setValue("https://www.twitch.tv", forHTTPHeaderField: "Origin")
        request.setValue("https://www.twitch.tv/", forHTTPHeaderField: "Referer")
      }
      return try await perform(request)
    }
    let data: JSONValue
    do {
      data = try await send(body)
    } catch TwitchAPIError.gql(let message) where message.localizedCaseInsensitiveContains("PersistedQuery") {
      // Twitch renamed its stored mutation: send it written out instead.
      let field = follow ? "followUser" : "unfollowUser"
      let type = follow ? "FollowUserInput" : "UnfollowUserInput"
      data = try await send([
        "query": "mutation($input: \(type)!) { \(field)(input: $input) { follow { user { id } } error { code } } }",
        "variables": ["input": input],
      ])
    }
    let result = data[follow ? "followUser" : "unfollowUser"]
    if let code = result["error"]["code"].string { throw TwitchAPIError.gql(Self.describeFollowError(code)) }
    if follow, result["follow"].isNull { throw TwitchAPIError.gql("Twitch didn't confirm the follow") }
  }

  // MARK: GIFs in chat

  /// Twitch's GIF keyboard in a channel (Tier 2 and 3 subs): on or off, and the GIPHY key and
  /// content rating Twitch hands out for it. GIFs Twitch accepts are ones found with this key at
  /// this rating, sent with the address GIPHY gave (it carries the key's search).
  struct GifPickerConfig: Sendable {
    var isEnabled: Bool
    var apiKey: String
    /// Twitch's rating ("G", "PG", "PG_13"…).
    var contentRating: String

    /// GIPHY's name for it.
    var giphyRating: String {
      let rating = contentRating.uppercased()
      if rating.contains("PG_13") || rating.contains("PG-13") { return "pg-13" }
      if rating == "G" { return "g" }
      return "pg"
    }
  }

  func gifPickerConfig(channelID: String) async throws -> GifPickerConfig? {
    guard TwitchAuth.shared.session != nil else { return nil }
    let data = try await query(
      """
      query getGifPickerConfig($channelID: ID!) {
        gifPickerConfig(channelID: $channelID) { isEnabled isAllowlisted apiKey contentRating }
      }
      """, variables: ["channelID": channelID], authenticated: true)
    let config = data["gifPickerConfig"]
    guard !config.isNull, let key = config["apiKey"].string, !key.isEmpty else { return nil }
    return GifPickerConfig(
      isEnabled: config["isEnabled"].bool ?? false, apiKey: key, contentRating: config["contentRating"].string ?? "PG")
  }

  /// Your sub tier in a channel (0 without one).
  func subscriptionTier(channelID: String) async -> Int {
    guard TwitchAuth.shared.session != nil,
      let data = try? await query(
        "query ownSubscriptionTier($channelID: ID!) { user(id: $channelID) { self { subscriptionBenefit { tier } } } }",
        variables: ["channelID": channelID], authenticated: true)
    else { return 0 }
    return (data["user"]["self"]["subscriptionBenefit"]["tier"].string.flatMap(Int.init) ?? 0) / 1000
  }

  struct GifSendResult: Sendable {
    var sent: Bool
    var error: String?
    var secondsUntilCanSend: Int
    /// Twitch's whole answer (shortened), for the Activity log when it says no more than "ERROR".
    var raw: String = ""
  }

  /// Sends a GIF from Twitch's GIF keyboard. `headers`: an integrity token for a website sign-in
  /// (Twitch checks it, as for following).
  func sendGif(channelID: String, gifID: String, gifURL: String, searchTerm: String, headers: [String: String]) async throws
    -> GifSendResult
  {
    var input: [String: Any] = ["channelID": channelID, "gifID": gifID, "gifURL": gifURL]
    let term = searchTerm.trimmingCharacters(in: .whitespaces)
    if !term.isEmpty { input["searchTerm"] = String(term.prefix(100)) }
    let body: [String: Any] = [
      "operationName": "sendGifMessage",
      "query":
        "mutation sendGifMessage($input: SendGifMessageInput!) { sendGifMessage(input: $input) { error secondsUntilCanSend message { id } } }",
      "variables": ["input": input],
    ]
    var request = try request(body: body)
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    if !headers.isEmpty {
      request.setValue("https://www.twitch.tv", forHTTPHeaderField: "Origin")
      request.setValue("https://www.twitch.tv/", forHTTPHeaderField: "Referer")
    }
    // Twitch answers a refusal (an integrity check, say) with the error beside an empty result,
    // not instead of one: read both (only the result was read, so the integrity retry never came
    // and the send ended as "couldn't tell").
    let (data, response) = try await http.data(for: request)
    guard let object = try? JSONSerialization.jsonObject(with: data) else {
      throw response.statusCode == 200 ? TwitchAPIError.decoding : TwitchAPIError.http(response.statusCode)
    }
    let json = JSONValue(object)
    let result = json["data"]["sendGifMessage"]
    if result.isNull {
      let code = json["errors"][0]["extensions"]["code"].string
      let message = json["errors"][0]["message"].string ?? json["message"].string ?? "Twitch sent no answer (HTTP \(response.statusCode))"
      // A refused integrity check is an answer to retry on, not a failure.
      if code == "IntegrityCheckFailed" || message.localizedCaseInsensitiveContains("integrity") {
        return GifSendResult(sent: false, error: "IntegrityCheckFailed", secondsUntilCanSend: 0, raw: String(message.prefix(400)))
      }
      throw TwitchAPIError.gql(message)
    }
    let error = result["error"].string.flatMap { $0.isEmpty ? nil : $0 }
    return GifSendResult(
      sent: error == nil && result["message"]["id"].string != nil, error: error,
      secondsUntilCanSend: result["secondsUntilCanSend"].int ?? 0,
      raw: String((String(data: data, encoding: .utf8) ?? "").prefix(400)))
  }

  static func describeFollowError(_ code: String) -> String {
    switch code {
    case "TOO_MANY_FOLLOWS": return "You follow the most channels Twitch allows"
    case "FORBIDDEN": return "Twitch didn't allow it"
    default: return code.lowercased().replacingOccurrences(of: "_", with: " ")
    }
  }

  /// The signed-in account's followed channels (up to 600), with who's live.
  func followedChannels() async throws -> [FollowedChannel] {
    guard TwitchAuth.shared.session != nil else { return [] }
    var result: [FollowedChannel] = []
    var cursor: String?
    for _ in 0..<6 {
      var variables: [String: Any] = [:]
      if let cursor { variables["after"] = cursor }
      let data = try await query(
        """
        query null($after: Cursor) {
          currentUser {
            follows(first: 100, after: $after) {
              edges {
                cursor
                node {
                  displayName id login profileImageURL(width: 300)
                  lastBroadcast { startedAt }
                  stream { createdAt game { boxArtURL displayName id slug } id previewImageURL title viewersCount freeformTags { name } }
                }
              }
              pageInfo { hasNextPage }
            }
          }
        }
        """, variables: variables, authenticated: true)
      let follows = data["currentUser"]["follows"]
      let edges = follows["edges"].array
      for edge in edges {
        let node = edge["node"]
        guard let channel = Self.channel(node) else { continue }
        let stream = node["stream"].isNull ? nil : Self.stream(node["stream"], channel: channel)
        result.append(FollowedChannel(channel: channel, stream: stream, lastLive: node["lastBroadcast"]["startedAt"].date))
      }
      guard follows["pageInfo"]["hasNextPage"].bool == true, let last = edges.last?["cursor"].string else { break }
      cursor = last
    }
    return result
  }

  // MARK: Emotes you can use

  /// The signed-in account's emotes that work in `channelID`'s chat (subs, follower emotes,
  /// Turbo/Prime sets, globals), grouped by owner.
  func availableEmotes(channelID: String?) async -> [TwitchEmoteGroup] {
    guard TwitchAuth.shared.session != nil else { return [] }
    var groups: [TwitchEmoteGroup] = []
    // 1. What the website's emote picker uses.
    if let channelID {
      var cursor: String?
      for _ in 0..<4 {
        var variables: [String: Any] = ["channelID": channelID, "pageLimit": 350, "withOwner": true]
        if let cursor { variables["cursor"] = cursor }
        guard
          let data = try? await send(
            [
              "operationName": "AvailableEmotesForChannelPaginated",
              "extensions": ["persistedQuery": ["version": 1, "sha256Hash": Self.availableEmotesHash] as [String: Any]],
              "variables": variables,
            ])
        else { break }
        let sets = data["channel"]["self"]["availableEmoteSetsPaginated"]
        for edge in sets["edges"].array {
          let node = edge["node"]
          let emotes = node["emotes"].array.compactMap(Self.twitchEmote)
          guard !emotes.isEmpty else { continue }
          let owner = node["owner"]
          groups.append(
            TwitchEmoteGroup(
              ownerID: owner["id"].string ?? emotes.first?.ownerID, ownerName: owner["displayName"].string ?? owner["login"].string,
              ownerImage: owner["profileImageURL"].string, emotes: emotes))
        }
        guard sets["pageInfo"]["hasNextPage"].bool == true, let next = sets["edges"].array.last?["cursor"].string else { break }
        cursor = next
      }
    }
    // 2. Fallback: every emote set the account owns.
    if groups.isEmpty,
      let data = try? await query(
        "query null { user { emoteSets { emotes { id owner { id } setID token type } } } }", authenticated: true)
    {
      var byOwner: [String: [TwitchEmote]] = [:]
      var order: [String] = []
      for set in data["user"]["emoteSets"].array {
        for emote in set["emotes"].array.compactMap(Self.twitchEmote) {
          // Follower emotes only work in their own channel.
          if emote.type?.uppercased() == "FOLLOWER", let owner = emote.ownerID, owner != channelID { continue }
          let key = emote.ownerID ?? "0"
          if byOwner[key] == nil { order.append(key) }
          byOwner[key, default: []].append(emote)
        }
      }
      groups = order.map { TwitchEmoteGroup(ownerID: $0, ownerName: nil, ownerImage: nil, emotes: byOwner[$0] ?? []) }
    }
    // Names and pictures for the owners the response didn't describe.
    let unnamed = groups.compactMap { $0.ownerName == nil ? $0.ownerID : nil }.filter { $0 != "0" && !$0.isEmpty }
    if !unnamed.isEmpty,
      let data = try? await query(
        "query null($ids: [ID!]) { users(ids: $ids) { id displayName login profileImageURL(width: 70) } }",
        variables: ["ids": Array(Set(unnamed)).prefix(100).map { $0 }])
    {
      var names: [String: (String, String?)] = [:]
      for user in data["users"].array {
        if let id = user["id"].string { names[id] = (user["displayName"].string ?? user["login"].string ?? id, user["profileImageURL"].string) }
      }
      for index in groups.indices {
        if groups[index].ownerName == nil, let id = groups[index].ownerID, let found = names[id] {
          groups[index].ownerName = found.0
          groups[index].ownerImage = found.1
        }
      }
    }
    return groups
  }

  static let availableEmotesHash = "6c45e0ecaa823cc7db3ecdd1502af2223c775bdcfb0f18a3a0ce9a0b7db8ef6c"

  static func twitchEmote(_ j: JSONValue) -> TwitchEmote? {
    guard let id = j["id"].string, var token = j["token"].string, !token.isEmpty else { return nil }
    let type = j["type"].string
    if type?.uppercased() == "SMILIES" {
      // Classic smileys are stored as regexes (e.g. "\\:-?\\)"): show the plain form.
      token = token.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "?", with: "")
        .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
      token = token.replacingOccurrences(of: #"\((.)\|.\)"#, with: "$1", options: .regularExpression)
      token = token.replacingOccurrences(of: #"\[(.).*?\]"#, with: "$1", options: .regularExpression)
    }
    return TwitchEmote(id: id, token: token, setID: j["setID"].string, ownerID: j["owner"]["id"].string, type: type)
  }

  // MARK: Rewinding a live stream

  /// The VOD being recorded for the live broadcast, if the channel saves VODs.
  func liveArchive(login: String) async -> LiveArchive? {
    let withStatus = try? await query(
      """
      query null($login: String) {
        user(login: $login, lookupType: ALL) {
          stream { createdAt id }
          videos(first: 1, types: [ARCHIVE], sort: TIME) { edges { node { createdAt id status seekPreviewsURL } } }
        }
      }
      """, variables: ["login": login.lowercased()])
    let data: JSONValue
    if let withStatus {
      data = withStatus
    } else if let plain = try? await query(
      """
      query null($login: String) {
        user(login: $login, lookupType: ALL) {
          stream { createdAt id }
          videos(first: 1, types: [ARCHIVE], sort: TIME) { edges { node { createdAt id } } }
        }
      }
      """, variables: ["login": login.lowercased()])
    {
      data = plain
    } else {
      return nil
    }
    let user = data["user"]
    guard !user["stream"].isNull, let streamStart = user["stream"]["createdAt"].date,
      let node = user["videos"]["edges"].array.first?["node"], let id = node["id"].string, let created = node["createdAt"].date
    else { return nil }
    if let status = node["status"].string, status.uppercased() != "RECORDING" { return nil }
    // The archive of this broadcast starts when the broadcast did.
    guard abs(created.timeIntervalSince(streamStart)) < 15 * 60 else { return nil }
    return LiveArchive(videoID: id, startedAt: created, seekPreviewsURL: node["seekPreviewsURL"].string)
  }

  /// Where a VOD's storyboard (seek preview thumbnails) is described.
  func seekPreviewsURL(videoID: String) async -> URL? {
    if let data = try? await query("query null($id: ID) { video(id: $id) { seekPreviewsURL } }", variables: ["id": videoID]),
      let url = data["video"]["seekPreviewsURL"].string.flatMap(URL.init(string:))
    {
      return url
    }
    let data = try? await send([
      "operationName": "VideoPlayer_VODSeekbarPreviewVideo",
      "extensions": ["persistedQuery": ["version": 1, "sha256Hash": "07e99e4d56c5a7c67117a154777b0baf85a5ffefa393b213f4bc712ccaf85dd6"] as [String: Any]],
      "variables": ["includePrivate": false, "videoID": videoID] as [String: Any],
    ], anonymous: true)
    return data?["video"]["seekPreviewsURL"].string.flatMap(URL.init(string:))
  }

  func storyboard(url: URL, duration: Double?) async -> Storyboard? {
    var request = URLRequest(url: url)
    request.timeoutInterval = 10
    request.setValue(Browser.userAgent, forHTTPHeaderField: "User-Agent")
    guard let (data, response) = try? await http.data(for: request), response.statusCode == 200 else { return nil }
    return Storyboard.parse(data, base: url, duration: duration)
  }

  // MARK: VOD chat

  /// A page of a VOD's chat, starting at `offset` seconds or after `cursor`.
  func videoComments(videoID: String, offset: Int?, cursor: String?) async throws -> (
    comments: [ReplayComment], cursor: String?, hasMore: Bool
  ) {
    var variables: [String: Any] = ["id": videoID]
    if let cursor { variables["after"] = cursor } else { variables["offset"] = offset ?? 0 }
    // Only the argument in use (Twitch can reject an offset and a cursor together).
    let arguments = cursor == nil ? "contentOffsetSeconds: $offset" : "after: $after"
    let declarations = cursor == nil ? "$offset: Int" : "$after: Cursor"
    do {
      let data = try await query(
        """
        query null($id: ID, \(declarations)) {
          video(id: $id) {
            comments(\(arguments)) {
              edges {
                cursor
                node {
                  commenter { displayName id login }
                  contentOffsetSeconds createdAt id
                  message { fragments { emote { emoteID } text } userBadges { setID version } userColor }
                }
              }
              pageInfo { hasNextPage }
            }
          }
        }
        """, variables: variables)
      return VODComments.parsePage(data)
    } catch {
      // The website's own query (may need Twitch's integrity check).
      var persistedVariables: [String: Any] = ["videoID": videoID]
      if let cursor { persistedVariables["cursor"] = cursor } else { persistedVariables["contentOffsetSeconds"] = offset ?? 0 }
      let data = try await send(
        [
          "operationName": "VideoCommentsByOffsetOrCursor",
          "extensions": ["persistedQuery": ["version": 1, "sha256Hash": "b70a3591ff0f4e0313d126c6a1502d79a1c02baebb288227c582044aa76adf6a"] as [String: Any]],
          "variables": persistedVariables,
        ], anonymous: true)
      return VODComments.parsePage(data)
    }
  }

  // MARK: Where you left off (synced with Twitch)

  /// Your saved position in a VOD on Twitch, in seconds.
  func viewingPosition(videoID: String) async -> (position: Double, updated: Date?)? {
    guard TwitchAuth.shared.session != nil,
      let data = try? await query(
        "query null($id: ID) { video(id: $id) { self { viewingHistory { position updatedAt } } } }",
        variables: ["id": videoID], authenticated: true),
      let position = data["video"]["self"]["viewingHistory"]["position"].int
    else { return nil }
    return (Double(position), data["video"]["self"]["viewingHistory"]["updatedAt"].date)
  }

  /// Saves your position the way Twitch's player does, so the website and apps resume there.
  func saveViewingPosition(videoID: String, position: Double, live: Bool = false) async throws {
    guard let session = TwitchAuth.shared.session else { return }
    let input: [String: Any] = [
      "userID": session.userID, "videoID": videoID, "position": Int(position), "videoType": live ? "LIVE" : "VOD",
    ]
    let data = try await send(
      [
        "operationName": "updateUserViewedVideo",
        "query": """
          mutation updateUserViewedVideo($input: UpdateUserViewedVideoInput!) {
            updateUserViewedVideo(input: $input) { __typename }
          }
          """,
        "variables": ["input": input],
      ])
    if data["updateUserViewedVideo"].isNull { throw TwitchAPIError.gql("Twitch didn't save the position") }
  }

  /// A VOD's length so far (it grows while the broadcast is recorded) and its seek previews.
  func videoProgress(videoID: String) async -> (length: Double?, previews: URL?) {
    guard
      let data = try? await query(
        "query null($id: ID) { video(id: $id) { lengthSeconds seekPreviewsURL } }", variables: ["id": videoID])
    else { return (nil, nil) }
    return (data["video"]["lengthSeconds"].int.map(Double.init), data["video"]["seekPreviewsURL"].string.flatMap(URL.init(string:)))
  }

  // MARK: Image URL helpers

  static func image(_ template: String?, width: Int, height: Int) -> URL? {
    guard var s = template, !s.isEmpty else { return nil }
    if s.contains("{width}") || s.contains("%{width}") {
      s = s.replacingOccurrences(of: "%{width}", with: "\(width)").replacingOccurrences(of: "%{height}", with: "\(height)")
      s = s.replacingOccurrences(of: "{width}", with: "\(width)").replacingOccurrences(of: "{height}", with: "\(height)")
    } else if let range = s.range(of: #"-\d+x\d+\."#, options: .regularExpression) {
      s.replaceSubrange(range, with: "-\(width)x\(height).")
    }
    return URL(string: s)
  }
}
