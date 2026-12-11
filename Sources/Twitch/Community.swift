// Channel points, polls and drops: Twitch's own (private) GraphQL, as twitch.tv uses it. Reading
// works with the account's token; spending, voting and claiming also want the website's integrity
// proof (`headers`, from TwitchIntegrity), as following and GIFs do.

import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

// MARK: - Channel points

struct ChannelReward: Identifiable, Equatable, Sendable {
  var id: String
  var title: String
  var cost: Int
  var prompt: String
  var needsText: Bool
  var enabled: Bool
  var paused: Bool
  var inStock: Bool
  var imageURL: String?
  var color: String?
  var cooldownEndsAt: Date?

  /// Can be redeemed now (not counting what it costs).
  var available: Bool { enabled && !paused && inStock && (cooldownEndsAt.map { $0 <= Date() } ?? true) }
}

struct ChannelPoints: Equatable, Sendable {
  var channelID: String
  /// The account's points on this channel (nil: not signed in, or points are off here).
  var balance: Int?
  /// The bonus waiting to be claimed (Twitch's chest, every 15 minutes or so of watching).
  var claimID: String?
  /// What the channel calls its points ("Channel Points" when it hasn't named them).
  var name: String
  var iconURL: String?
  var enabled: Bool
  var rewards: [ChannelReward]

  /// Reads `ChannelPointsContext`'s answer (its `data`).
  static func parse(_ data: JSONValue) -> ChannelPoints? {
    let channel = data["community"]["channel"]
    guard let id = channel["id"].string else { return nil }
    let settings = channel["communityPointsSettings"]
    let points = channel["self"]["communityPoints"]
    let rewards = settings["customRewards"].array.compactMap { r -> ChannelReward? in
      guard let id = r["id"].string, let title = r["title"].string, let cost = r["cost"].int else { return nil }
      return ChannelReward(
        id: id, title: title, cost: cost, prompt: r["prompt"].string ?? "", needsText: r["isUserInputRequired"].bool ?? false,
        enabled: r["isEnabled"].bool ?? true, paused: r["isPaused"].bool ?? false, inStock: r["isInStock"].bool ?? true,
        imageURL: r["image"]["url2x"].string ?? r["defaultImage"]["url2x"].string, color: r["backgroundColor"].string,
        cooldownEndsAt: r["cooldownExpiresAt"].string.flatMap(Community.date))
    }
    .filter(\.enabled)
    .sorted { $0.cost < $1.cost }
    return ChannelPoints(
      channelID: id, balance: points["balance"].int, claimID: points["availableClaim"]["id"].string,
      name: settings["name"].string.flatMap { $0.isEmpty ? nil : $0 } ?? "Channel Points",
      iconURL: settings["image"]["url2x"].string, enabled: settings["isEnabled"].bool ?? true, rewards: rewards)
  }
}

// MARK: - Polls

struct ChannelPoll: Equatable, Sendable {
  struct Choice: Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var votes: Int
  }
  var id: String
  var title: String
  /// "ACTIVE" while it can be voted in; ended ones are shown for a moment with their result.
  var status: String
  var endsAt: Date?
  var choices: [Choice]
  /// Extra votes for channel points, and what each costs (nil: not on).
  var pointsPerExtraVote: Int?
  /// The choices this account voted for.
  var myChoices: Set<String>
  var userID: String?

  var isActive: Bool { status == "ACTIVE" }
  var totalVotes: Int { choices.reduce(0) { $0 + $1.votes } }

  /// Reads the poll query's answer (its `data`).
  static func parse(_ data: JSONValue, now: Date = Date()) -> ChannelPoll? {
    let poll = data["user"]["viewablePoll"]
    guard let id = poll["id"].string else { return nil }
    let choices = poll["choices"].array.compactMap { c -> Choice? in
      guard let id = c["id"].string else { return nil }
      return Choice(id: id, title: c["title"].string ?? "", votes: c["votes"]["total"].int ?? c["totalVoters"].int ?? 0)
    }
    let pointsVotes = poll["settings"]["communityPointsVotes"]
    let mine = Set(poll["self"]["voter"]["choices"].array.compactMap { $0["pollChoice"]["id"].string })
    let remaining = poll["remainingDurationMilliseconds"].int
    return ChannelPoll(
      id: id, title: poll["title"].string ?? "Poll", status: poll["status"].string ?? "ACTIVE",
      endsAt: remaining.map { now.addingTimeInterval(Double($0) / 1000) }, choices: choices,
      pointsPerExtraVote: pointsVotes["isEnabled"].bool == true ? pointsVotes["cost"].int : nil, myChoices: mine,
      userID: data["currentUser"]["id"].string)
  }

  static let query = """
    query ChannelPollContext($login: String!) {
      user(login: $login) {
        viewablePoll {
          id title status remainingDurationMilliseconds
          settings { communityPointsVotes { isEnabled cost } }
          choices { id title totalVoters votes { total } }
          self { voter { choices { pollChoice { id } } } }
        }
      }
      currentUser { id }
    }
    """
}

// MARK: - Predictions

struct ChannelPrediction: Equatable, Sendable {
  struct Outcome: Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var users: Int
    var points: Int
    /// "BLUE" or "PINK" (Twitch's two colours; more outcomes are all blue).
    var color: String
  }
  var id: String
  var title: String
  /// "ACTIVE" while points can go in; "LOCKED" once the window's closed, until it's settled.
  var status: String
  var locksAt: Date?
  var outcomes: [Outcome]
  /// What this account put in, and on which outcome.
  var myOutcome: String?
  var myPoints: Int

  var isOpen: Bool { status == "ACTIVE" }
  var totalPoints: Int { outcomes.reduce(0) { $0 + $1.points } }

  /// What each point put on `outcome` would come back as, if it wins (1:2.5 shown as 2.5).
  func ratio(_ outcome: Outcome) -> Double? {
    guard outcome.points > 0 else { return nil }
    return Double(totalPoints) / Double(outcome.points)
  }

  /// Reads the prediction query's answer (its `data`): the open one, else the locked one.
  static func parse(_ data: JSONValue) -> ChannelPrediction? {
    let channel = data["channel"]
    let event = channel["activePredictionEvents"][0].isNull ? channel["lockedPredictionEvents"][0] : channel["activePredictionEvents"][0]
    guard let id = event["id"].string else { return nil }
    let outcomes = event["outcomes"].array.compactMap { o -> Outcome? in
      guard let id = o["id"].string else { return nil }
      return Outcome(id: id, title: o["title"].string ?? "", users: o["totalUsers"].int ?? 0, points: o["totalPoints"].int ?? 0, color: o["color"].string ?? "BLUE")
    }
    let created = event["createdAt"].string.flatMap(Community.date)
    let window = event["predictionWindowSeconds"].int
    let mine = event["self"]["prediction"]
    return ChannelPrediction(
      id: id, title: event["title"].string ?? "Prediction", status: event["status"].string ?? "ACTIVE",
      locksAt: created.flatMap { start in window.map { start.addingTimeInterval(Double($0)) } }, outcomes: outcomes,
      myOutcome: mine["outcome"]["id"].string, myPoints: mine["points"].int ?? 0)
  }

  private static let fields = """
    id title status predictionWindowSeconds createdAt
    outcomes { id title totalUsers totalPoints color }
    self { prediction { points outcome { id } } }
    """

  static let query = """
    query ChannelPrediction($channelLogin: String!) {
      channel(name: $channelLogin) {
        id
        activePredictionEvents { \(fields) }
        lockedPredictionEvents { \(fields) }
      }
    }
    """
}

// MARK: - Drops

struct DropCampaign: Identifiable, Equatable, Sendable {
  struct TimedDrop: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var reward: String
    var rewardImageURL: String?
    var minutesRequired: Int
    var minutesWatched: Int
    /// Set once the drop's earned and can be claimed.
    var instanceID: String?
    var claimed: Bool
    var endsAt: Date?
    /// Twitch counts its minutes (false: something before it has to be done first, such as
    /// claiming the drop before it, or linking an account).
    var counting = true

    /// Earned and not yet claimed. (Twitch can give a drop its claim ID before its minutes are all
    /// in, so the minutes count too.)
    var claimable: Bool { !claimed && instanceID != nil && (minutesRequired == 0 || minutesWatched >= minutesRequired) }
    var progress: Double { minutesRequired > 0 ? min(1, Double(minutesWatched) / Double(minutesRequired)) : 0 }
  }
  var id: String
  var name: String
  var game: String
  var imageURL: String?
  var endsAt: Date?
  var drops: [TimedDrop]

  /// Worth showing: still running, or over with an earned drop not yet claimed. (Twitch's
  /// inventory goes on listing campaigns with progress for a while after they end.)
  func isCurrent(now: Date = Date()) -> Bool {
    guard let endsAt, endsAt <= now else { return true }
    return drops.contains(where: \.claimable)
  }

  /// Reads the `Inventory` answer (its `data`): the campaigns in progress.
  static func parseInventory(_ data: JSONValue) -> [DropCampaign] {
    data["currentUser"]["inventory"]["dropCampaignsInProgress"].array.compactMap { c in
      guard let id = c["id"].string else { return nil }
      let drops = c["timeBasedDrops"].array.compactMap { d -> TimedDrop? in
        guard let dropID = d["id"].string else { return nil }
        let benefit = d["benefitEdges"][0]["benefit"]
        let mine = d["self"]
        return TimedDrop(
          id: dropID, name: d["name"].string ?? "", reward: benefit["name"].string ?? d["name"].string ?? "",
          rewardImageURL: benefit["imageAssetURL"].string, minutesRequired: d["requiredMinutesWatched"].int ?? 0,
          minutesWatched: (mine["isClaimed"].bool ?? false) ? (d["requiredMinutesWatched"].int ?? 0) : (mine["currentMinutesWatched"].int ?? 0),
          instanceID: mine["dropInstanceID"].string, claimed: mine["isClaimed"].bool ?? false, endsAt: d["endAt"].string.flatMap(Community.date),
          counting: mine["hasPreconditionsMet"].bool ?? true)
      }
      return DropCampaign(
        id: id, name: c["name"].string ?? "", game: c["game"]["displayName"].string ?? c["game"]["name"].string ?? "",
        imageURL: c["imageURL"].string ?? c["game"]["boxArtURL"].string, endsAt: c["endAt"].string.flatMap(Community.date), drops: drops)
    }
  }
}

/// An active campaign from Twitch's drops dashboard (every campaign running, started or not).
struct DropDashboardCampaign: Identifiable, Equatable, Sendable {
  var id: String
  var name: String
  var game: String
  var gameSlug: String?
  var endsAt: Date?
  /// The game account it needs is linked (false: its drops can't be earned yet).
  var accountConnected: Bool

  static func parse(_ data: JSONValue) -> [DropDashboardCampaign] {
    data["currentUser"]["dropCampaigns"].array.compactMap { c in
      guard let id = c["id"].string, (c["status"].string ?? "ACTIVE") == "ACTIVE" else { return nil }
      return DropDashboardCampaign(
        id: id, name: c["name"].string ?? "", game: c["game"]["displayName"].string ?? c["game"]["name"].string ?? "",
        gameSlug: c["game"]["slug"].string, endsAt: c["endAt"].string.flatMap(Community.date),
        accountConnected: c["self"]["isAccountConnected"].bool ?? true)
    }
  }
}

/// Where a campaign's drops can be earned: only on these channels (`allowed`, logins), or on any
/// channel streaming its game with drops on.
struct DropCampaignChannels: Equatable, Sendable {
  var game: String
  var allowed: [String]

  static func parse(_ data: JSONValue) -> DropCampaignChannels? {
    let campaign = data["user"]["dropCampaign"]
    guard !campaign.isNull else { return nil }
    let allow = campaign["allow"]
    let channels = (allow["isEnabled"].bool ?? true) ? allow["channels"].array.compactMap { $0["name"].string ?? $0["login"].string } : []
    return DropCampaignChannels(game: campaign["game"]["displayName"].string ?? campaign["game"]["name"].string ?? "", allowed: channels.map { $0.lowercased() })
  }
}

/// Which campaign to farm next: one with a drop still to earn (or not started at all), whose game
/// account is linked if it needs one, ending soonest first (so nothing runs out while another's
/// farmed). Campaigns skipped for now (no live channel, no progress) are passed over.
enum DropFarmPlan {
  struct Target: Equatable, Sendable {
    var campaignID: String
    var name: String
    var game: String
    var endsAt: Date?
  }

  /// - Parameter only: the campaigns picked to farm (nil: any).
  static func targets(
    inventory: [DropCampaign], dashboard: [DropDashboardCampaign], only: Set<String>? = nil, skipping: Set<String> = [], now: Date = Date()
  ) -> [Target] {
    var found: [String: Target] = [:]
    for campaign in inventory where !skipping.contains(campaign.id) {
      if let ends = campaign.endsAt, ends <= now { continue }
      let toEarn = campaign.drops.contains { !$0.claimed && $0.progress < 1 && ($0.endsAt.map { $0 > now } ?? true) }
      if toEarn { found[campaign.id] = Target(campaignID: campaign.id, name: campaign.name, game: campaign.game, endsAt: campaign.endsAt) }
    }
    let started = Set(inventory.map(\.id))
    for campaign in dashboard where !started.contains(campaign.id) && !skipping.contains(campaign.id) && campaign.accountConnected {
      if let ends = campaign.endsAt, ends <= now { continue }
      found[campaign.id] = Target(campaignID: campaign.id, name: campaign.name, game: campaign.game, endsAt: campaign.endsAt)
    }
    return found.values.filter { target in !target.game.isEmpty && (only?.contains(target.campaignID) ?? true) }.sorted { ($0.endsAt ?? .distantFuture, $0.name) < ($1.endsAt ?? .distantFuture, $1.name) }
  }
}

/// New drop campaigns worth telling about: running, for a game farmed before, its account
/// linked, and not seen before (`seen`: campaign ID → when first seen; 0 for the ones there when
/// this started keeping track, which are never "new").
enum DropAlerts {
  /// Campaigns first seen this long ago or less show as new.
  static let newFor: TimeInterval = 2 * 86_400

  static func fresh(dashboard: [DropDashboardCampaign], seen: [String: Double], games: Set<String>, picked: Set<String>, now: Date = Date())
    -> [DropDashboardCampaign]
  {
    let lowered = Set(games.map { $0.lowercased() })
    return dashboard.filter { campaign in
      seen[campaign.id] == nil && !picked.contains(campaign.id) && campaign.accountConnected
        && lowered.contains(campaign.game.lowercased()) && (campaign.endsAt.map { $0 > now } ?? true)
    }
  }

  /// `seen` with the dashboard's campaigns added (at `now`, or 0 the first time, so what's running
  /// when this starts isn't announced), and ones gone for a while dropped.
  static func remember(_ dashboard: [DropDashboardCampaign], in seen: [String: Double], now: Date = Date()) -> [String: Double] {
    let first = seen.isEmpty
    let stamp = first ? 0 : now.timeIntervalSince1970
    var next = seen.filter { $0.value == 0 || now.timeIntervalSince1970 - $0.value < 120 * 86_400 }
    for campaign in dashboard where next[campaign.id] == nil { next[campaign.id] = stamp }
    return next
  }

  static func isNew(_ id: String, seen: [String: Double], now: Date = Date()) -> Bool {
    guard let first = seen[id], first > 0 else { return false }
    return now.timeIntervalSince1970 - first < newFor
  }
}

/// The drop being earned on the channel being watched (`DropCurrentSessionContext`).
struct DropSession: Equatable, Sendable {
  var dropID: String
  var gameName: String
  var minutesWatched: Int
  var minutesRequired: Int

  static func parse(_ data: JSONValue) -> DropSession? {
    let session = data["currentUser"]["dropCurrentSession"]
    guard let id = session["dropID"].string else { return nil }
    return DropSession(
      dropID: id, gameName: session["game"]["displayName"].string ?? session["game"]["name"].string ?? "",
      minutesWatched: session["currentMinutesWatched"].int ?? 0, minutesRequired: session["requiredMinutesWatched"].int ?? 0)
  }
}

enum Community {
  static func date(_ string: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: string) { return date }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: string)
  }

  /// Twitch's stored queries (the hashes twitch.tv sends).
  static let channelPointsHash = "374314de591e69925fce3ddc2bcf085796f56ebb8cad67a0daa3165c03adc345"
  static let claimPointsHash = "46aaeebe02c99afdf4fc97c7c0cba964124bf6b0af229395f1f6d1feed05b3d0"
  static let redeemHash = "d56249a7adb4978898ea3412e196688d4ac3cea1c0c2dfd65561d229ea5dcc42"
  static let inventoryHash = "8337eb8541b314040b0edde0c09c5c7a2783ba1960aa9edfbf3bac16d0fec404"
  static let dropSessionHash = "4d06b702d25d652afb9ef835d2a550031f1cf762b193523a92166f40ea3d142b"
  static let claimDropHash = "a455deea71bdc9015b78eb49f4acfbce8baa7ccbedd28e549bb025bd0f751930"
  static let dashboardHash = "c16bb890cc8ce7647a96ee69cd313d423a378a3dedadf630a1017cde18975feb"
  static let campaignDetailsHash = "039277bf98f3130929262cc7c6efd9c141ca3749cb6dca442fc8ead9a53f77c1"
  static let predictHash = "b44682ecc88358817009f20e69d75081b1e58825bb40aa53d5dbadcc17c881d8"

  static func persisted(_ name: String, _ hash: String, _ variables: [String: Any]) -> [String: Any] {
    ["operationName": name, "variables": variables, "extensions": ["persistedQuery": ["version": 1, "sha256Hash": hash] as [String: Any]]]
  }

  /// A transaction ID as twitch.tv makes them (32 hex characters).
  static func transactionID() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

  /// The error code a mutation's answer carries, if any (`error { code }`, a status string, or a
  /// GraphQL error).
  static func errorCode(_ payload: JSONValue) -> String? {
    if let code = payload["error"]["code"].string, !code.isEmpty { return code }
    return nil
  }
}

enum CommunityError: Error, LocalizedError {
  case refused(String)
  case integrity
  var errorDescription: String? {
    switch self {
    case .refused(let code): return Community.describe(code)
    case .integrity: return "Twitch's security check didn't pass. Try again in a moment."
    }
  }
}

extension Community {
  /// What a refusal means, in words.
  static func describe(_ code: String) -> String {
    switch code {
    case "NOT_ENOUGH_POINTS", "INSUFFICIENT_POINTS": return "Not enough points"
    case "COOLDOWN", "GLOBAL_COOLDOWN", "PER_USER_COOLDOWN": return "On cooldown"
    case "MAX_PER_STREAM", "MAX_PER_USER_PER_STREAM": return "Redeemed as often as allowed this stream"
    case "DISABLED", "PAUSED", "NOT_FOUND": return "Not available right now"
    case "PROPERTIES_MISMATCH": return "The reward changed; try again"
    case "TOO_MANY_VOTES", "ALREADY_VOTED": return "Already voted"
    case "POLL_NOT_ACTIVE", "POLL_ENDED": return "The poll has ended"
    case "DROP_INSTANCE_ALREADY_CLAIMED": return "Already claimed"
    case "EVENT_NOT_ACTIVE", "EVENT_LOCKED": return "Predictions are closed"
    case "MAX_POINTS_PER_EVENT", "MAX_POINTS_EXCEEDED": return "That's more than allowed for one prediction"
    case "DUPLICATE_TRANSACTION": return "Already placed"
    default: return code.lowercased().replacingOccurrences(of: "_", with: " ").capitalized
    }
  }
}

extension TwitchAPI {
  /// A mutation as twitch.tv sends it: the account's token and the integrity proof (`headers`).
  private func mutate(_ body: [String: Any], headers: [String: String]) async throws -> JSONValue {
    guard TwitchAuth.shared.session != nil else { throw TwitchAPIError.gql("Not signed in") }
    var request = try request(body: body)
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    if !headers.isEmpty {
      request.setValue("https://www.twitch.tv", forHTTPHeaderField: "Origin")
      request.setValue("https://www.twitch.tv/", forHTTPHeaderField: "Referer")
    }
    do {
      return try await perform(request)
    } catch TwitchAPIError.gql(let message) where message.localizedCaseInsensitiveContains("integrity") {
      throw CommunityError.integrity
    }
  }

  // Channel points

  func channelPoints(login: String) async throws -> ChannelPoints? {
    let data = try await send(
      Community.persisted("ChannelPointsContext", Community.channelPointsHash, ["channelLogin": login.lowercased()]),
      anonymous: TwitchAuth.shared.session == nil)
    return ChannelPoints.parse(data)
  }

  /// Claims the bonus chest; the new balance if Twitch says it.
  func claimPointsBonus(channelID: String, claimID: String, headers: [String: String]) async throws -> Int? {
    let data = try await mutate(
      Community.persisted("ClaimCommunityPoints", Community.claimPointsHash, ["input": ["channelID": channelID, "claimID": claimID]]),
      headers: headers)
    let payload = data["claimCommunityPoints"]
    if let code = Community.errorCode(payload) { throw CommunityError.refused(code) }
    return payload["currentPoints"].int
  }

  /// Redeems a reward; the balance after, if Twitch says it.
  func redeem(_ reward: ChannelReward, channelID: String, text: String?, headers: [String: String]) async throws -> Int? {
    var input: [String: Any] = [
      "channelID": channelID, "cost": reward.cost, "pricingType": "POINTS", "rewardID": reward.id, "title": reward.title,
      "transactionID": Community.transactionID(), "prompt": reward.prompt.isEmpty ? NSNull() : reward.prompt,
    ]
    if let text, !text.trimmingCharacters(in: .whitespaces).isEmpty { input["textInput"] = text }
    let data = try await mutate(Community.persisted("RedeemCustomReward", Community.redeemHash, ["input": input]), headers: headers)
    let payload = data["redeemCommunityPointsCustomReward"]
    if let code = Community.errorCode(payload) { throw CommunityError.refused(code) }
    return payload["balance"].int
  }

  // Polls

  func poll(login: String) async throws -> ChannelPoll? {
    ChannelPoll.parse(try await query(ChannelPoll.query, variables: ["login": login.lowercased()], authenticated: TwitchAuth.shared.session != nil))
  }

  func vote(in poll: ChannelPoll, choice: String, extraVotes: Int = 0, headers: [String: String]) async throws {
    guard let userID = poll.userID ?? TwitchAuth.shared.session?.userID else { throw TwitchAPIError.gql("Not signed in") }
    var input: [String: Any] = ["pollID": poll.id, "choiceID": choice, "userID": userID, "voteID": UUID().uuidString.lowercased()]
    if extraVotes > 0, let cost = poll.pointsPerExtraVote { input["tokens"] = ["channelPoints": extraVotes * cost] }
    let data = try await mutate(
      [
        "query": "mutation VoteInPoll($input: VoteInPollInput!) { voteInPoll(input: $input) { error { code } } }",
        "variables": ["input": input],
      ], headers: headers)
    if let code = Community.errorCode(data["voteInPoll"]) { throw CommunityError.refused(code) }
  }

  // Predictions

  func prediction(login: String) async throws -> ChannelPrediction? {
    ChannelPrediction.parse(
      try await query(ChannelPrediction.query, variables: ["channelLogin": login.lowercased()], authenticated: TwitchAuth.shared.session != nil))
  }

  func predict(_ prediction: ChannelPrediction, outcome: String, points: Int, headers: [String: String]) async throws {
    let data = try await mutate(
      Community.persisted(
        "MakePrediction", Community.predictHash,
        ["input": ["eventID": prediction.id, "outcomeID": outcome, "points": points, "transactionID": Community.transactionID()]]),
      headers: headers)
    if let code = Community.errorCode(data["makePrediction"]) { throw CommunityError.refused(code) }
  }

  // Drops

  func dropCampaigns() async throws -> [DropCampaign] {
    guard TwitchAuth.shared.session != nil else { return [] }
    let data = try await send(Community.persisted("Inventory", Community.inventoryHash, ["fetchRewardCampaigns": false]))
    return DropCampaign.parseInventory(data)
  }

  func dropSession(channelID: String) async throws -> DropSession? {
    guard TwitchAuth.shared.session != nil else { return nil }
    let data = try await send(
      Community.persisted("DropCurrentSessionContext", Community.dropSessionHash, ["channelID": channelID, "channelLogin": ""]))
    return DropSession.parse(data)
  }

  enum DropClaim: Sendable { case claimed, alreadyClaimed }

  /// Every active campaign (the dashboard: started or not).
  func dropDashboard() async throws -> [DropDashboardCampaign] {
    guard TwitchAuth.shared.session != nil else { return [] }
    return DropDashboardCampaign.parse(try await send(Community.persisted("ViewerDropsDashboard", Community.dashboardHash, ["fetchRewardCampaigns": false])))
  }

  /// Which channels a campaign counts on.
  func dropCampaignChannels(campaignID: String) async throws -> DropCampaignChannels? {
    guard let user = TwitchAuth.shared.session?.userID else { return nil }
    return DropCampaignChannels.parse(
      try await send(Community.persisted("DropCampaignDetails", Community.campaignDetailsHash, ["channelLogin": user, "dropID": campaignID])))
  }

  /// Live channels streaming a game with drops on, most watched first (logins).
  func dropStreams(game: String, first: Int = 20) async throws -> [String] {
    let data = try await query(
      """
      query DropStreams($name: String!, $first: Int!) {
        game(name: $name) { streams(first: $first, options: { systemFilters: [DROPS_ENABLED], sort: VIEWER_COUNT }) {
          edges { node { broadcaster { login } } } } }
      }
      """, variables: ["name": game, "first": first])
    return data["game"]["streams"]["edges"].array.compactMap { $0["node"]["broadcaster"]["login"].string }
  }

  /// How a drop "watch" went.
  enum DropWatch: Equatable, Sendable {
    /// Done the way Twitch counts it, for the signed-in account.
    case watched
    /// The channel isn't live.
    case offline
    /// Not counted (why, in a few words): the token wasn't the account's, or Twitch refused.
    case notCounted(String)
  }

  /// "Watches" a channel for drops the way Twitch counts them: a signed-in token, the stream's
  /// lowest quality asked for, and every segment in its playlist touched (HEAD, nothing
  /// downloaded). As drop farmers do it; done every 20 s.
  func dropWatchPing(login: String, http client: HTTPClient) async -> DropWatch {
    let token: PlaybackToken
    do {
      token = try await signedInStreamToken(login: login)
    } catch {
      return .notCounted("Twitch wouldn't give a signed-in stream token (\(error.localizedDescription))")
    }
    if token.info?.signedIn == false { return .notCounted("Twitch gave a stream token that isn't your account's") }
    let masterURL = Usher.live(login: login, token: token, codecs: "h264", lowLatency: false)
    guard let (master, response) = try? await client.data(for: URLRequest(url: masterURL)) else { return .notCounted("no answer from Twitch") }
    guard response.statusCode == 200 else { return response.statusCode == 404 ? .offline : .notCounted("stream refused (\(response.statusCode))") }
    let variants = HLSMaster.parse(String(decoding: master, as: UTF8.self), base: masterURL).variants.filter { !$0.isAudioOnly }
    guard let lowest = variants.min(by: { $0.bandwidth < $1.bandwidth }), let mediaURL = URL(string: lowest.uri) else { return .offline }
    var mediaRequest = URLRequest(url: mediaURL)
    mediaRequest.setValue("close", forHTTPHeaderField: "Connection")
    guard let (media, mediaResponse) = try? await client.data(for: mediaRequest) else { return .notCounted("no answer from Twitch") }
    guard mediaResponse.statusCode == 200 else { return mediaResponse.statusCode == 404 ? .offline : .notCounted("playlist refused (\(mediaResponse.statusCode))") }
    let segments = HLSMediaPlaylist.parse(String(decoding: media, as: UTF8.self), base: mediaURL).regularSegments.compactMap { URL(string: $0.uri) }
    guard !segments.isEmpty else { return .offline }
    for url in segments {
      var head = URLRequest(url: url)
      head.httpMethod = "HEAD"
      guard let (_, headResponse) = try? await client.data(for: head) else { return .notCounted("no answer from Twitch") }
      guard headResponse.statusCode == 200 else { return .notCounted("segment refused (\(headResponse.statusCode))") }
    }
    return .watched
  }

  /// Claims an earned drop: claimed now, or it had been already (Twitch's list can go on saying
  /// a claimed drop isn't, for a while).
  @discardableResult
  func claimDrop(instanceID: String, headers: [String: String]) async throws -> DropClaim {
    let data = try await mutate(
      Community.persisted("DropsPage_ClaimDropRewards", Community.claimDropHash, ["input": ["dropInstanceID": instanceID]]), headers: headers)
    let payload = data["claimDropRewards"]
    if payload.isNull { throw CommunityError.refused("NOT_CLAIMED") }
    switch payload["status"].string {
    case "DROP_INSTANCE_ALREADY_CLAIMED": return .alreadyClaimed
    case "ELIGIBLE_FOR_ALL", nil: return .claimed
    case let status?: throw CommunityError.refused(status)
    }
  }
}
