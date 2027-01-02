// Signing in with a code, the way Twitch's TV apps do (ported from the Android app's
// TwitchDeviceLogin): Kestrel gets a short code from Twitch, you enter it at twitch.tv/activate in
// any browser where you're signed in (a phone, a computer), and Twitch hands Kestrel a token.
// Nothing of Twitch's website has to run inside Kestrel, which is what a TV needs.

import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

enum TwitchDeviceLogin {
  /// Twitch's own TV app (its tokens go with this Client-ID).
  static let clientID = "ue6666qo983tsx6so1t0vnawi233wa"

  /// Asked for first; if Twitch won't take the list, the smaller one.
  static let scopeSets = [
    "channel_read chat:read chat:edit user_blocks_edit user_blocks_read user_follows_edit user_read",
    "channel_read chat:read user_blocks_edit user_blocks_read user_follows_edit user_read",
  ]

  struct Code: Equatable, Sendable {
    var deviceCode: String
    var userCode: String
    /// Twitch's activation page with the code filled in.
    var verificationURI: String
    var interval: TimeInterval
    var expiresAt: Date
    var scopes: String
  }

  struct Grant: Equatable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var expiresIn: Int?

    /// (Twitch not saying: three hours, less than it's been. With none at all, it was renewed every minute.)
    func expiry(now: Date = Date()) -> Date { now.addingTimeInterval(TimeInterval(expiresIn ?? 3 * 3600)) }
  }

  enum Poll: Equatable, Sendable {
    case pending
    case slowDown
    case expired
    case refused(String)
    case done(Grant)
  }

  struct Failure: LocalizedError {
    var errorDescription: String?
  }

  static func form(_ url: String, _ fields: [(String, String)]) -> URLRequest {
    var request = URLRequest(url: URL(string: url)!)
    request.httpMethod = "POST"
    request.timeoutInterval = 15
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue(Browser.userAgent, forHTTPHeaderField: "User-Agent")
    request.httpBody = Data(fields.map { "\(Usher.percentEncode($0.0))=\(Usher.percentEncode($0.1))" }.joined(separator: "&").utf8)
    return request
  }

  /// What there is to show while signing in with a code.
  enum Step: Equatable, Sendable {
    case enter(Code)
    /// Couldn't get a code just now; tried again by itself.
    case trouble(String)
  }

  /// Signs in with a code: hands each code to `show` (a new one when the last ran out) and waits
  /// until it's approved. nil when cancelled; throws when Twitch turns the sign-in down.
  /// - Parameter hurry: asked while waiting; true asks Twitch right away (back from the browser, where it
  ///   was probably just approved).
  static func signIn(
    http: HTTPClient, hurry: @escaping @Sendable () async -> Bool = { false }, show: @escaping @Sendable (Step) async -> Void
  ) async throws -> TwitchAuth.Session? {
    while !Task.isCancelled {
      let code: Code
      do {
        code = try await start(http: http)
      } catch {
        if Task.isCancelled { return nil }
        await show(.trouble(error.localizedDescription))
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        continue
      }
      await show(.enter(code))
      var interval = code.interval
      waiting: while !Task.isCancelled {
        let hurried = await wait(interval, unless: hurry)
        if Task.isCancelled { return nil }
        // (Cancelled from here on, it's still seen through: Twitch hands over a sign-in once.)
        switch await Task(operation: { await poll(code, http: http) }).value {
        case .pending: if Date() > code.expiresAt { break waiting }
        case .slowDown: if !hurried { interval += 5 }
        case .expired: break waiting
        case .refused(let reason): throw Failure(errorDescription: "Twitch said: \(reason)")
        case .done(let grant): return try await Task(operation: { try await session(for: grant, http: http) }).value
        }
      }
    }
    return nil
  }

  /// Whether a code was approved after all, asked once: its window was closed before Kestrel had heard.
  static func approved(_ code: Code, http: HTTPClient) async -> TwitchAuth.Session? {
    guard case .done(let grant) = await poll(code, http: http) else { return nil }
    return try? await session(for: grant, http: http)
  }

  /// Waits that long, or until there's a hurry (true).
  private static func wait(_ seconds: TimeInterval, unless hurry: () async -> Bool) async -> Bool {
    let due = Date().addingTimeInterval(seconds)
    while !Task.isCancelled {
      let left = due.timeIntervalSinceNow
      if left <= 0 { return false }
      try? await Task.sleep(nanoseconds: UInt64(min(left, 0.3) * 1_000_000_000))
      if await hurry() { return true }
    }
    return false
  }

  /// Who the sign-in Twitch granted is for.
  private static func session(for grant: Grant, http: HTTPClient) async throws -> TwitchAuth.Session {
    var tries = 1
    while true {
      do {
        let who = try await TwitchAuth.validate(token: grant.accessToken, http: http, clientID: clientID)
        return TwitchAuth.Session(
          token: grant.accessToken, login: who.login, userID: who.userID, deviceID: nil, clientID: clientID,
          refreshToken: grant.refreshToken, expiresAt: grant.expiry())
      } catch where !(error is TwitchAuth.ValidationError) && tries < 4 {
        // (Approved: a dropped connection right now isn't a reason to have to do it all again.)
        try? await Task.sleep(nanoseconds: UInt64(tries) * 1_000_000_000)
        tries += 1
      }
    }
  }

  enum Renewal: Equatable, Sendable {
    case renewed(TwitchAuth.Session)
    /// Twitch no longer takes the sign-in.
    case over
    /// No answer (offline, say): nothing is known, so nothing changes.
    case unknown
  }

  /// A new token for a sign-in made with a code.
  static func renew(_ session: TwitchAuth.Session, http: HTTPClient) async -> Renewal {
    guard let refreshToken = session.refreshToken else { return .over }
    do {
      guard let grant = try await refresh(refreshToken, clientID: session.clientID ?? clientID, http: http) else { return .over }
      var renewed = session
      renewed.token = grant.accessToken
      renewed.refreshToken = grant.refreshToken ?? refreshToken
      renewed.expiresAt = grant.expiry()
      return .renewed(renewed)
    } catch {
      return .unknown
    }
  }

  /// At launch: the saved sign-in as it is while Twitch takes it, a new token when it doesn't.
  static func checked(_ session: TwitchAuth.Session, http: HTTPClient) async -> Renewal {
    do {
      _ = try await TwitchAuth.validate(token: session.token, http: http, clientID: session.clientID ?? TwitchAPI.webClientID)
      return .renewed(session)
    } catch is TwitchAuth.ValidationError {
      return await renew(session, http: http)
    } catch {
      return .unknown  // offline: not a reason to sign out
    }
  }

  private static func json(_ data: Data) -> JSONValue { JSONValue(try? JSONSerialization.jsonObject(with: data)) }

  /// A fresh code to enter at twitch.tv/activate.
  static func start(http: HTTPClient, now: Date = Date()) async throws -> Code {
    var lastError = "no answer"
    for scopes in scopeSets {
      let result: (Data, HTTPURLResponse)
      do {
        result = try await http.data(
          for: form("https://id.twitch.tv/oauth2/device", [("client_id", clientID), ("scopes", scopes)]))
      } catch {
        throw Failure(errorDescription: "Couldn't reach Twitch (\(error.localizedDescription)).")
      }
      if let code = parseCode(result.0, status: result.1.statusCode, scopes: scopes, now: now) { return code }
      let body = json(result.0)
      lastError = body["message"].string ?? "HTTP \(result.1.statusCode)"
    }
    throw Failure(errorDescription: "Twitch didn't give a code (\(lastError)).")
  }

  static func parseCode(_ data: Data, status: Int, scopes: String, now: Date = Date()) -> Code? {
    let body = json(data)
    guard status == 200, let device = body["device_code"].string, let user = body["user_code"].string else { return nil }
    let expiresIn = body["expires_in"].int ?? 1800
    return Code(
      deviceCode: device, userCode: user,
      verificationURI: body["verification_uri"].string ?? "https://www.twitch.tv/activate?device-code=\(user)",
      interval: TimeInterval(min(30, max(2, body["interval"].int ?? 5))),
      expiresAt: now.addingTimeInterval(TimeInterval(expiresIn)), scopes: scopes)
  }

  /// Whether the code has been approved yet.
  static func poll(_ code: Code, http: HTTPClient) async -> Poll {
    let request = form(
      "https://id.twitch.tv/oauth2/token",
      [
        ("client_id", clientID), ("scopes", code.scopes), ("device_code", code.deviceCode),
        ("grant_type", "urn:ietf:params:oauth:grant-type:device_code"),
      ])
    guard let (data, response) = try? await http.data(for: request) else { return .pending }
    return parsePoll(data, status: response.statusCode)
  }

  static func parsePoll(_ data: Data, status: Int) -> Poll {
    let body = json(data)
    if status == 200, let token = body["access_token"].string {
      return .done(Grant(accessToken: token, refreshToken: body["refresh_token"].string, expiresIn: body["expires_in"].int))
    }
    let text = body["message"].string ?? body["error"].string ?? "HTTP \(status)"
    let lower = text.lowercased()
    if lower.contains("pending") { return .pending }
    if lower.contains("slow") { return .slowDown }
    if lower.contains("invalid device code") || lower.contains("expired") { return .expired }
    if status >= 500 { return .pending }
    return .refused(text)
  }

  /// A new token for one about to run out; nil when Twitch no longer takes the refresh token.
  static func refresh(_ refreshToken: String, clientID: String = TwitchDeviceLogin.clientID, http: HTTPClient) async throws
    -> Grant?
  {
    let (data, response) = try await http.data(
      for: form(
        "https://id.twitch.tv/oauth2/token",
        [("client_id", clientID), ("grant_type", "refresh_token"), ("refresh_token", refreshToken)]))
    let body = json(data)
    if response.statusCode == 200, let token = body["access_token"].string {
      return Grant(accessToken: token, refreshToken: body["refresh_token"].string ?? refreshToken, expiresIn: body["expires_in"].int)
    }
    // (Only these say the sign-in's over. Anything else, too many requests at once, say, is for later.)
    if [400, 401, 403].contains(response.statusCode) { return nil }
    throw Failure(errorDescription: "Twitch answered HTTP \(response.statusCode)")
  }
}
