// Channel points (balance, the bonus claimed by itself, rewards to redeem), polls (a banner above
// chat with a vote for each choice) and drops (campaigns in progress, claimed by themselves) in
// Kestrel. Twitch's own requests, as twitch.tv makes them (see Twitch/Community.swift).

import SwiftUI
import UserNotifications

// MARK: - A channel's points and poll, while its chat runs

@MainActor
final class CommunityModel: ObservableObject {
  let channel: Channel
  @Published private(set) var points: ChannelPoints?
  @Published private(set) var poll: ChannelPoll?
  @Published private(set) var prediction: ChannelPrediction?
  /// The drop being earned here (nil: none, or not known yet).
  @Published private(set) var dropSession: DropSession?
  /// What the channel's streaming now (drops go by game).
  @Published private(set) var gameName: String?
  /// A short word on what just happened (a redemption, a vote, a claim), shown for a moment.
  @Published var notice: String?
  @Published private(set) var busy = false

  private var loop: Task<Void, Never>?
  private var dismissedPoll: String?

  init(channel: Channel) {
    self.channel = channel
  }

  var signedIn: Bool { TwitchAuth.shared.session != nil || SampleAccount.on }

  func start() {
    guard loop == nil, !channel.login.isEmpty else { return }
    if SampleAccount.on {
      (points, poll, prediction) = (SampleAccount.points, SampleAccount.poll, SampleAccount.prediction)
      return
    }
    loop = Task { [weak self] in
      var tick = 0
      while !Task.isCancelled {
        guard let self else { return }
        // Points every minute (the bonus comes every fifteen or so), the poll every 15 s, the drop
        // being earned every five minutes.
        if tick % 4 == 0 { await self.refreshPoints() }
        await self.refreshPoll()
        await self.refreshPrediction()
        if tick % 20 == 1 { await self.refreshDropSession() }
        tick += 1
        try? await Task.sleep(nanoseconds: 15_000_000_000)
      }
    }
  }

  func stop() {
    loop?.cancel()
    loop = nil
  }

  // MARK: Points

  func refreshPoints() async {
    guard !SampleAccount.on else { return }
    guard let fresh = try? await TwitchAPI.shared.channelPoints(login: channel.login) else { return }
    points = fresh
    if let claim = fresh.claimID, signedIn, AppSettings.shared.autoClaimPoints { await claimBonus(claim) }
  }

  func claimBonus(_ claimID: String? = nil) async {
    guard let points, let claim = claimID ?? points.claimID else { return }
    do {
      let balance = try await withIntegrity { headers in
        try await TwitchAPI.shared.claimPointsBonus(channelID: points.channelID, claimID: claim, headers: headers)
      }
      let gained = balance.flatMap { new in points.balance.map { new - $0 } }
      self.points?.claimID = nil
      if let balance { self.points?.balance = balance }
      ActivityLog.shared.add("Channel points: bonus claimed on \(channel.name)" + (gained.map { " (+\($0))" } ?? ""))
    } catch {
      ActivityLog.shared.add("Channel points: bonus on \(channel.name) not claimed (\(error.localizedDescription))")
    }
  }

  func redeem(_ reward: ChannelReward, text: String?) async -> Bool {
    guard let points else { return false }
    busy = true
    defer { busy = false }
    do {
      let balance = try await withIntegrity { headers in
        try await TwitchAPI.shared.redeem(reward, channelID: points.channelID, text: text, headers: headers)
      }
      self.points?.balance = balance ?? points.balance.map { $0 - reward.cost }
      notice = "Redeemed \(reward.title)"
      Haptics.tap()
      ActivityLog.shared.add("Channel points: redeemed \"\(reward.title)\" on \(channel.name) (\(reward.cost))")
      await refreshPoints()
      return true
    } catch {
      notice = error.plain
      ActivityLog.shared.add("Channel points: \"\(reward.title)\" on \(channel.name) not redeemed (\(error.localizedDescription))")
      return false
    }
  }

  // MARK: Polls

  func refreshPoll() async {
    let fresh = try? await TwitchAPI.shared.poll(login: channel.login)
    guard !Task.isCancelled else { return }
    // An ended poll stays up for half a minute with its result, then goes.
    if let fresh, !fresh.isActive, let ends = fresh.endsAt, Date().timeIntervalSince(ends) > 30 {
      poll = nil
    } else if let fresh, fresh.id == dismissedPoll {
      poll = nil
    } else {
      poll = fresh
    }
  }

  func dismissPoll() {
    dismissedPoll = poll?.id
    poll = nil
  }

  func vote(_ choice: ChannelPoll.Choice, extraVotes: Int = 0) async {
    guard let poll else { return }
    busy = true
    defer { busy = false }
    do {
      try await withIntegrity { headers in
        try await TwitchAPI.shared.vote(in: poll, choice: choice.id, extraVotes: extraVotes, headers: headers)
      }
      self.poll?.myChoices.insert(choice.id)
      Haptics.tap()
      notice = extraVotes > 0 ? "Voted \(choice.title) (+\(extraVotes))" : "Voted \(choice.title)"
      ActivityLog.shared.add("Poll on \(channel.name): voted \"\(choice.title)\"")
      await refreshPoll()
    } catch {
      notice = error.plain
      ActivityLog.shared.add("Poll on \(channel.name): vote not counted (\(error.localizedDescription))")
    }
  }

  // MARK: Predictions

  private var dismissedPrediction: String?

  func refreshPrediction() async {
    let fresh = try? await TwitchAPI.shared.prediction(login: channel.login)
    guard !Task.isCancelled else { return }
    prediction = fresh?.id == dismissedPrediction ? nil : fresh
  }

  func dismissPrediction() {
    dismissedPrediction = prediction?.id
    prediction = nil
  }

  func predict(_ outcome: ChannelPrediction.Outcome, points amount: Int) async {
    guard let prediction else { return }
    busy = true
    defer { busy = false }
    do {
      try await withIntegrity { headers in
        try await TwitchAPI.shared.predict(prediction, outcome: outcome.id, points: amount, headers: headers)
      }
      self.prediction?.myOutcome = outcome.id
      self.prediction?.myPoints += amount
      self.points?.balance = self.points?.balance.map { $0 - amount }
      Haptics.tap()
      notice = "\(Format.points(amount)) on \(outcome.title)"
      ActivityLog.shared.add("Prediction on \(channel.name): \(amount) points on \"\(outcome.title)\"")
      await refreshPrediction()
    } catch {
      notice = error.plain
      ActivityLog.shared.add("Prediction on \(channel.name): not placed (\(error.localizedDescription))")
    }
  }

  // MARK: Drops

  func refreshDropSession() async {
    guard signedIn, !channel.id.isEmpty else { return }
    if let page = try? await TwitchAPI.shared.channelPage(login: channel.login) { gameName = page.stream?.category?.name }
    dropSession = try? await TwitchAPI.shared.dropSession(channelID: channel.id)
    // (The campaigns themselves, if not looked at for a while: the button shows drops here.)
    if DropsWatcher.shared.lastChecked.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
      await DropsWatcher.shared.refresh(claim: AppSettings.shared.autoClaimDrops)
    }
  }

  /// The campaigns in progress this channel counts toward: for the game it's streaming, or holding
  /// the drop Twitch says is being earned here.
  var dropCampaigns: [DropCampaign] {
    DropsWatcher.shared.current.filter { campaign in
      if let session = dropSession, campaign.drops.contains(where: { $0.id == session.dropID }) { return true }
      guard let game = gameName ?? dropSession?.gameName, !game.isEmpty else { return false }
      return campaign.game.caseInsensitiveCompare(game) == .orderedSame
    }
  }

  /// Runs a request with twitch.tv's integrity proof; once more with a fresh proof if it's turned down.
  private func withIntegrity<T>(_ body: ([String: String]) async throws -> T) async throws -> T {
    try await Community.withIntegrity(body)
  }
}

extension Community {
  /// Runs a request with twitch.tv's integrity proof; once more with a fresh one if it's refused.
  @MainActor
  static func withIntegrity<T>(_ body: ([String: String]) async throws -> T) async throws -> T {
    let headers = (try? await TwitchIntegrity.shared.headers()) ?? [:]
    do {
      return try await body(headers)
    } catch CommunityError.integrity {
      let fresh = try await TwitchIntegrity.shared.headers(refresh: true)
      return try await body(fresh)
    }
  }
}

// MARK: - The points button beside the message box

struct PointsButton: View {
  @ObservedObject var community: CommunityModel
  /// A narrow chat: a round bubble with just the icon (the balance is in the sheet), drops being
  /// earned as a purple dot on it.
  var compact = false
  @ObservedObject private var drops = DropsWatcher.shared
  @State private var showRewards = false

  var body: some View {
    let balance = community.points.flatMap { $0.enabled ? $0.balance : nil }
    let earning = !community.dropCampaigns.isEmpty || community.dropSession != nil
    if community.signedIn, balance != nil || earning {
      Button {
        showRewards = true
      } label: {
        if compact {
          let bonus = community.points?.claimID != nil
          Image(systemName: balance == nil ? "shippingbox.fill" : bonus ? "gift.fill" : "circle.hexagongrid.fill")
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(balance == nil ? .purple : bonus ? .yellow : .accentTeal)
            .frame(width: 36, height: 36)
            .background(Color.field, in: Circle())
            .overlay(alignment: .topTrailing) {
              if earning, balance != nil {
                Circle().fill(Color.purple).frame(width: 9, height: 9).offset(x: -1, y: 1)
              }
            }
        } else {
        HStack(spacing: 4) {
          if let balance {
            Image(systemName: community.points?.claimID != nil ? "gift.fill" : "circle.hexagongrid.fill")
              .font(.system(size: 13, weight: .semibold))
              .foregroundColor(community.points?.claimID != nil ? .yellow : .accentTeal)
            Text(Format.points(balance)).font(.caption.weight(.semibold).monospacedDigit())
          }
          // Drops being earned here: a small gift beside the points (or on its own).
          if earning {
            Image(systemName: "shippingbox.fill").font(.system(size: 12, weight: .semibold)).foregroundColor(.purple)
          }
        }
        .padding(.horizontal, Space.edge)
        .frame(height: 36)
        .background(Color.field, in: Capsule())
        .foregroundColor(.white)
        }
      }
      .buttonStyle(PressableStyle())
      .accessibilityLabel(balance.map { "\(community.points?.name ?? "Points"): \($0)" } ?? "Drops")
      .sheet(isPresented: $showRewards) { RewardsSheet(community: community) }
    }
  }
}

extension Format {
  /// Points as Twitch shows them: 950, 12.3K, 1.2M.
  static func points(_ value: Int) -> String {
    switch value {
    case ..<1000: return "\(value)"
    case ..<1_000_000: return String(format: value < 100_000 ? "%.1fK" : "%.0fK", Double(value) / 1000)
    default: return String(format: "%.1fM", Double(value) / 1_000_000)
    }
  }
}

struct RewardsSheet: View {
  @ObservedObject var community: CommunityModel
  @Environment(\.dismiss) private var dismiss
  @State private var asking: ChannelReward?
  @State private var text = ""

  var body: some View {
    NavigationStack {
      List {
        if let points = community.points {
          Section {
            // (The button under it when they don't fit side by side: at large text sizes the number
            // itself broke in two.)
            // (Not a Label: in a list, held to one line, it lost its words, the number with them.)
            let balance = HStack(spacing: Space.small) {
              Image(systemName: "circle.hexagongrid.fill").foregroundColor(.accentTeal)
              Text("\((points.balance ?? 0).formatted()) \(points.name)")
            }
            .font(.headline)
            let claim = Button("Claim bonus") { Task { await community.claimBonus() } }.buttonStyle(.borderedProminent)
            if points.claimID == nil {
              balance
            } else {
              ViewThatFits(in: .horizontal) {
                HStack {
                  balance.lineLimit(1).fixedSize()
                  Spacer()
                  claim
                }
                VStack(alignment: .leading, spacing: Space.edge) {
                  balance
                  claim
                }
              }
            }
          } footer: {
            if AppSettings.shared.autoClaimPoints { Text("The bonus is claimed by itself while you watch.") }
          }
          Section("Rewards") {
            if points.rewards.isEmpty {
              Text("No rewards on this channel right now.").foregroundColor(.secondary)
            }
            ForEach(points.rewards) { reward in
              rewardRow(reward, balance: points.balance ?? 0)
            }
          }
        } else {
          ProgressView().frame(maxWidth: .infinity)
        }
        dropsSection
      }
      .settingsPage(sheet: true)
      .navigationTitle(community.channel.name)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
      .task {
        await community.refreshPoints()
        await community.refreshDropSession()
        await drops.refresh(claim: AppSettings.shared.autoClaimDrops)
      }
      .background(
        RewardTextAlert(reward: asking, text: $text, dismiss: { asking = nil }) { reward in
          let typed = text
          Task { if await community.redeem(reward, text: reward.needsText ? typed : nil) { text = "" } }
        }
        .equatable()
      )
      .overlay(alignment: .bottom) {
        if let notice = community.notice {
          Text(notice).font(.subheadline.weight(.semibold))
            .padding(.horizontal, Space.edge).padding(.vertical, Space.small)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.bottom, Space.edge)
            .transition(.opacity)
            .task {
              try? await Task.sleep(nanoseconds: 2_500_000_000)
              community.notice = nil
            }
        }
      }
    }
  }

  @ObservedObject private var drops = DropsWatcher.shared

  /// The drops being earned on this channel: its campaigns in progress (by the game it's
  /// streaming), each drop's progress, and Claim once earned.
  @ViewBuilder private var dropsSection: some View {
    if community.signedIn {
      let campaigns = community.dropCampaigns
      Section {
        if campaigns.isEmpty {
          if let session = community.dropSession {
            Label("\(session.minutesWatched) of \(session.minutesRequired) min toward a drop (\(session.gameName))", systemImage: "gift")
              .font(.subheadline)
          } else if drops.loading {
            ProgressView().frame(maxWidth: .infinity)
          } else {
            Text(community.gameName.map { "No drops in progress for \($0) on your account." } ?? "No drops in progress here.")
              .font(.subheadline).foregroundColor(.secondary)
          }
        }
        ForEach(campaigns) { campaign in
          Text(campaign.name + (campaign.endsAt.map { " · ends \(Format.relative($0))" } ?? ""))
            .font(.caption.weight(.semibold)).foregroundColor(.secondary)
          ForEach(campaign.drops) { drop in DropRow(drop: drop) }
        }
      } header: {
        Text("Drops")
      } footer: {
        if !campaigns.isEmpty, let session = community.dropSession {
          Text("Earning now: \(session.minutesWatched) of \(session.minutesRequired) min. Drops count while you watch here, signed in.")
        }
      }
    }
  }

  private func rewardRow(_ reward: ChannelReward, balance: Int) -> some View {
    let affordable = balance >= reward.cost
    return Button {
      // (Always asked first: points spent don't come back, and a stray tap here spent them.)
      text = ""
      asking = reward
    } label: {
      HStack(spacing: Space.edge) {
        RemoteImage(url: reward.imageURL.flatMap(URL.init(string:)), contentMode: .fit)
          .frame(width: 28, height: 28)
          .padding(Space.small)
          .background(Color(hex: reward.color) ?? .accentTeal.opacity(0.3), in: RoundedRectangle(cornerRadius: Corner.picture, style: .continuous))
        VStack(alignment: .leading, spacing: Space.line) {
          Text(reward.title).font(.body.weight(.semibold)).foregroundColor(.primary)
          if !reward.prompt.isEmpty {
            Text(reward.prompt).font(.caption).foregroundColor(.secondary).lineLimit(2)
          }
          if !reward.available {
            Text(reward.paused ? "Paused" : !reward.inStock ? "Out of stock" : "On cooldown").font(.caption2).foregroundColor(.orange)
          }
        }
        Spacer()
        Text(Format.points(reward.cost)).font(.subheadline.weight(.semibold).monospacedDigit())
          .foregroundColor(affordable ? .accentTeal : .secondary)
      }
    }
    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    .disabled(!affordable || !reward.available || community.busy)
  }
}

extension Color {
  /// A colour from "#RRGGBB".
  init?(hex: String?) {
    guard var hex, hex.hasPrefix("#") else { return nil }
    hex.removeFirst()
    guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
    self.init(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
  }
}

// MARK: - The poll above chat

/// A small button on a banner over chat: easy to hit (the bare icon was a few points across), without
/// making the banner taller.
private struct BannerButton: View {
  let systemImage: String
  let label: String
  var action: () -> Void

  var body: some View {
    Button(action: action) {
      Image(systemName: systemImage).font(.caption.weight(.bold))
        .frame(width: 30, height: 20)
        .contentShape(Rectangle().inset(by: -10))
    }
    .buttonStyle(PressableStyle(scale: 0.9))
    .accessibilityLabel(label)
  }
}

/// Whether a banner over chat shows all of it: open to start with, one line while a message is being
/// written (chat has little room then). Its arrow says otherwise, for whichever of the two it was
/// tapped in.
private struct BannerOpen {
  private var choice: (open: Bool, writing: Bool)?

  func callAsFunction(writing: Bool) -> Bool {
    if let choice, choice.writing == writing { return choice.open }
    return !writing
  }

  mutating func toggle(writing: Bool) { choice = (!self(writing: writing), writing) }
}

extension View {
  /// What a poll or prediction over chat lies on.
  fileprivate func bannerCard() -> some View {
    padding(Space.edge)
      .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Corner.card, style: .continuous))
      .padding(.horizontal, Space.edge)
      .padding(.top, Space.small)
      .foregroundColor(.white)
  }
}

/// What a banner over chat is about, how long is left, and its two buttons: on one line where that
/// fits, else the words on lines of their own under the rest. (In a chat 200 points wide they were
/// squeezed into "Do / we / g…".)
private struct BannerHeader<Left: View>: View {
  let systemImage: String
  let tint: Color
  let title: String
  let expanded: Bool
  var toggle: () -> Void
  var close: () -> Void
  @ViewBuilder var left: Left

  var body: some View {
    if expanded {
      ViewThatFits(in: .horizontal) {
        row { heading.lineLimit(1) }
        // (On two lines beside its symbol and buttons, with the room for it: under them, a longer question left
        // them a line of their own.)
        row { heading.lineLimit(2).fixedSize(horizontal: false, vertical: true).frame(minWidth: 150, idealWidth: 150, maxWidth: .infinity, alignment: .leading).layoutPriority(1) }
        VStack(alignment: .leading, spacing: Space.tight) {
          row { EmptyView() }
          heading.lineLimit(3).fixedSize(horizontal: false, vertical: true)
        }
      }
    } else {
      row { heading.lineLimit(1) }
    }
  }

  private var heading: Text { Text(title).font(.subheadline.weight(.semibold)) }

  private func row<Words: View>(@ViewBuilder _ words: () -> Words) -> some View {
    HStack(spacing: Space.small) {
      Image(systemName: systemImage).foregroundColor(tint)
      words()
      Spacer(minLength: 0)
      left.fixedSize()
      BannerButton(systemImage: expanded ? "chevron.up" : "chevron.down", label: expanded ? "Show less" : "Show more") {
        withAnimation(Motion.small) { toggle() }
      }
      // (Its ✕ in line with the choices' edge under it.)
      BannerButton(systemImage: "xmark", label: "Close", action: close).padding(.trailing, -Space.small)
    }
  }
}

/// As many side by side as fit, never more than there are: every line shares out the whole width.
/// (SwiftUI's own grid leaves the columns it has no use for empty.)
struct FilledRows: Layout {
  var minWidth: CGFloat
  var spacing: CGFloat

  private func columns(_ width: CGFloat, _ count: Int) -> Int {
    max(1, min(count, Int((width + spacing) / (minWidth + spacing))))
  }

  private func place(_ subviews: Subviews, width: CGFloat, _ put: (Int, CGRect) -> Void) -> CGFloat {
    guard !subviews.isEmpty else { return 0 }
    let columns = columns(width, subviews.count)
    var y: CGFloat = 0
    for start in stride(from: 0, to: subviews.count, by: columns) {
      let row = start..<min(start + columns, subviews.count)
      // (The last line's share it out too: a third choice had an empty box beside it.)
      let each = (width - spacing * CGFloat(row.count - 1)) / CGFloat(row.count)
      let height = row.map { subviews[$0].sizeThatFits(ProposedViewSize(width: each, height: nil)).height }.max() ?? 0
      for index in row {
        put(index, CGRect(x: CGFloat(index - start) * (each + spacing), y: y, width: each, height: height))
      }
      y += height + spacing
    }
    return y - spacing
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? minWidth
    return CGSize(width: width, height: place(subviews, width: width) { _, _ in })
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    _ = place(subviews, width: bounds.width) { index, frame in
      subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
    }
  }
}

/// A banner's choices, scrolling when chat is too short for all of them (a prediction can have ten).
private struct BannerChoices<Choices: View>: View {
  /// The narrowest one may be: as many side by side as that leaves room for.
  let minWidth: CGFloat
  @ViewBuilder var choices: Choices

  var body: some View {
    let grid = FilledRows(minWidth: minWidth, spacing: Space.small) { choices }
    ViewThatFits(in: .vertical) {
      grid
      ScrollView { grid }
    }
  }
}

struct PollBanner: View {
  @ObservedObject var community: CommunityModel
  /// The keyboard or the emotes are up.
  var writing = false
  @State private var open = BannerOpen()
  private var expanded: Bool { open(writing: writing) }

  var body: some View {
    if let poll = community.poll {
      VStack(alignment: .leading, spacing: 8) {
        BannerHeader(
          systemImage: "chart.bar.fill", tint: .accentTeal, title: poll.title, expanded: expanded,
          toggle: { open.toggle(writing: writing) }, close: { community.dismissPoll() }
        ) {
          if let ends = poll.endsAt, poll.isActive {
            Text(ends, style: .timer).font(.caption.monospacedDigit()).foregroundColor(.secondary)
          } else if !poll.isActive {
            Text("Ended").font(.caption.weight(.semibold)).foregroundColor(.secondary)
          }
        }
        if expanded {
          // (Side by side where there's the width: on iPhone Duo standing up, a poll in one column
          // covered all of chat.)
          BannerChoices(minWidth: 190) {
            ForEach(poll.choices) { choice in choiceRow(choice, poll: poll) }
          }
          if poll.isActive, !community.signedIn {
            Text("Sign in to vote").font(.caption).foregroundColor(.secondary)
          } else if poll.isActive, let cost = poll.pointsPerExtraVote, !poll.myChoices.isEmpty {
            Text("Hold a choice to add a vote for \(cost) points").font(.caption2).foregroundColor(.secondary)
          }
        }
      }
      .bannerCard()
      .transition(.move(edge: .top).combined(with: .opacity))
    }
  }

  private func choiceRow(_ choice: ChannelPoll.Choice, poll: ChannelPoll) -> some View {
    let share = poll.totalVotes > 0 ? Double(choice.votes) / Double(poll.totalVotes) : 0
    let mine = poll.myChoices.contains(choice.id)
    let canVote = poll.isActive && community.signedIn && !community.busy && (poll.myChoices.isEmpty || poll.pointsPerExtraVote != nil)
    return Button {
      guard poll.myChoices.isEmpty else { return }
      Task { await community.vote(choice) }
    } label: {
      ZStack(alignment: .leading) {
        GeometryReader { proxy in
          Rectangle()
            .fill(mine ? Color.accentTeal.opacity(0.45) : Color.white.opacity(0.14))
            .frame(width: proxy.size.width * share)
        }
        HStack {
          if mine { Image(systemName: "checkmark.circle.fill").font(.caption) }
          Text(choice.title).font(.footnote.weight(.semibold)).lineLimit(1)
          Spacer()
          Text("\(Int((share * 100).rounded()))%").font(.caption.monospacedDigit())
        }
        .padding(.horizontal, Space.small)
      }
      .frame(height: 36)
      .background(Color.field, in: RoundedRectangle(cornerRadius: Corner.picture, style: .continuous))
      .clipShape(RoundedRectangle(cornerRadius: Corner.picture, style: .continuous))
      .contentShape(Rectangle().inset(by: -4))
    }
    .buttonStyle(.plain)
    .disabled(!canVote)
    .simultaneousGesture(
      LongPressGesture(minimumDuration: 0.4).onEnded { _ in
        guard poll.isActive, poll.pointsPerExtraVote != nil, !poll.myChoices.isEmpty else { return }
        Task { await community.vote(choice, extraVotes: 1) }
      })
  }
}

// MARK: - The prediction above chat

struct PredictionBanner: View {
  @ObservedObject var community: CommunityModel
  var writing = false
  @State private var open = BannerOpen()
  private var expanded: Bool { open(writing: writing) }
  @State private var choosing: PredictionAmountDialog.Offer?

  var body: some View {
    if let prediction = community.prediction {
      VStack(alignment: .leading, spacing: 8) {
        BannerHeader(
          systemImage: "sparkles", tint: .yellow, title: prediction.title, expanded: expanded,
          toggle: { open.toggle(writing: writing) }, close: { community.dismissPrediction() }
        ) {
          if prediction.isOpen, let locks = prediction.locksAt, locks > Date() {
            Text(locks, style: .timer).font(.caption.monospacedDigit()).foregroundColor(.secondary)
          } else if !prediction.isOpen {
            Text("Closed").font(.caption.weight(.semibold)).foregroundColor(.secondary)
          }
        }
        if expanded {
          BannerChoices(minWidth: 110) {
            ForEach(prediction.outcomes) { outcome in outcomeButton(outcome, prediction: prediction) }
          }
          if prediction.myPoints > 0, let mine = prediction.outcomes.first(where: { $0.id == prediction.myOutcome }) {
            Text("You put \(Format.points(prediction.myPoints)) on \(mine.title)").font(.caption).foregroundColor(.secondary)
          } else if prediction.isOpen, !community.signedIn {
            Text("Sign in to predict").font(.caption).foregroundColor(.secondary)
          }
        }
      }
      .bannerCard()
      .transition(.move(edge: .top).combined(with: .opacity))
      // (Its own view, drawn again only when what it offers changes: the banner's refreshed
      // every 15 s, and an open choice's text flashed with it.)
      .background(
        PredictionAmountDialog(offer: choosing, dismiss: { choosing = nil }) { outcome, amount in
          Task { await community.predict(outcome, points: amount) }
        }
        .equatable()
      )
    }
  }

  private var balance: Int { community.points?.balance ?? 0 }

  /// Amounts to offer: a few round ones and shares of the balance, no more than it holds (Twitch
  /// takes at most 250,000 on one prediction).
  private var amounts: [Int] {
    let cap = min(balance, 250_000)
    let picks = [10, 100, 500, 1000, 5000, cap / 4, cap / 2, cap]
    return Array(Set(picks.filter { $0 > 0 && $0 <= cap })).sorted()
  }

  private func outcomeButton(_ outcome: ChannelPrediction.Outcome, prediction: ChannelPrediction) -> some View {
    let tint: Color = outcome.color == "PINK" ? Color(red: 0.96, green: 0.27, blue: 0.62) : Color(red: 0.24, green: 0.52, blue: 1)
    let share = prediction.totalPoints > 0 ? Double(outcome.points) / Double(prediction.totalPoints) : 0
    // (Points can only go on the outcome already picked, once one is.)
    let canPick = prediction.isOpen && community.signedIn && !community.busy && balance > 0
      && (prediction.myOutcome == nil || prediction.myOutcome == outcome.id)
    return Button {
      choosing = PredictionAmountDialog.Offer(outcome: outcome, amounts: amounts, balance: balance)
    } label: {
      VStack(alignment: .leading, spacing: Space.line) {
        HStack(spacing: 4) {
          if prediction.myOutcome == outcome.id { Image(systemName: "checkmark.circle.fill").font(.caption2) }
          Text(outcome.title).font(.footnote.weight(.semibold)).lineLimit(1)
        }
        Text("\(Int((share * 100).rounded()))%  ·  " + (prediction.ratio(outcome).map { String(format: "1:%.2f", $0) } ?? "1:—"))
          .font(.caption2.monospacedDigit())
        // (Always one line, so the two stay the same height in a narrow chat.)
        HStack(spacing: Space.tight) {
          Text(Format.points(outcome.points) + " ·")
          Image(systemName: "person.fill").imageScale(.small)
          Text(Format.viewers(outcome.users))
        }
        .font(.caption2).foregroundColor(.white.opacity(0.75)).lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Format.points(outcome.points)) points from \(outcome.users) people")
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(8)
      .background(tint.opacity(prediction.myOutcome == outcome.id ? 0.55 : 0.3), in: RoundedRectangle(cornerRadius: 8))
    }
    .buttonStyle(.plain)
    .disabled(!canPick)
  }
}

/// The amounts to put on an outcome, as a choice (taken when the outcome was tapped).
struct PredictionAmountDialog: View, Equatable {
  struct Offer: Equatable {
    var outcome: ChannelPrediction.Outcome
    var amounts: [Int]
    var balance: Int
  }
  let offer: Offer?
  var dismiss: () -> Void
  var place: (ChannelPrediction.Outcome, Int) -> Void

  static func == (a: Self, b: Self) -> Bool { a.offer == b.offer }

  var body: some View {
    Color.clear.confirmationDialog(
      offer.map { "Points on \($0.outcome.title)" } ?? "", isPresented: Binding(get: { offer != nil }, set: { if !$0 { dismiss() } }),
      titleVisibility: .visible
    ) {
      if let offer {
        ForEach(offer.amounts, id: \.self) { amount in
          Button(Format.points(amount) + (amount == offer.balance ? " (all in)" : "")) {
            place(offer.outcome, amount)
            dismiss()
          }
        }
      }
      Button("Cancel", role: .cancel) { dismiss() }
    } message: {
      Text("You have \(Format.points(offer?.balance ?? 0)) points")
    }
  }
}

/// A reward's price to agree to, and its text if it takes one (its own view, drawn again only when the reward changes: the
/// sheet's points refresh every minute, and the open box flashed with it).
struct RewardTextAlert: View, Equatable {
  let reward: ChannelReward?
  let text: Binding<String>
  var dismiss: () -> Void
  var redeem: (ChannelReward) -> Void

  static func == (a: Self, b: Self) -> Bool { a.reward == b.reward }

  var body: some View {
    Color.clear.alert(reward?.title ?? "", isPresented: Binding(get: { reward != nil }, set: { if !$0 { dismiss() } })) {
      if reward?.needsText == true {
        TextField(reward.map { $0.prompt.isEmpty ? "Your message" : $0.prompt } ?? "", text: text)
      }
      Button("Redeem") {
        if let reward { redeem(reward) }
        dismiss()
      }
      Button("Cancel", role: .cancel) { dismiss() }
    } message: {
      Text(reward.map { "This spends \($0.cost.formatted()) points." } ?? "")
    }
  }
}

// MARK: - Drops

@MainActor
final class DropsWatcher: ObservableObject {
  static let shared = DropsWatcher()
  @Published private(set) var campaigns: [DropCampaign] = []
  /// The campaigns to show: ended ones left out (unless there's something in them to claim).
  var current: [DropCampaign] { campaigns.filter { $0.isCurrent() } }
  /// Every active campaign (Twitch's dashboard), started or not.
  @Published private(set) var available: [DropDashboardCampaign] = []
  /// The campaigns picked to farm (see DropFarmer), kept across launches.
  @Published private(set) var picked: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "drops.farmPicked") ?? [])

  func setPicked(_ id: String, _ on: Bool) {
    if on { picked.insert(id) } else { picked.remove(id) }
    UserDefaults.standard.set(Array(picked), forKey: "drops.farmPicked")
    // Games farmed: new campaigns for them are worth telling about.
    if on, let game = (available.first { $0.id == id }?.game ?? campaigns.first { $0.id == id }?.game), !game.isEmpty {
      farmedGames.insert(game)
      UserDefaults.standard.set(Array(farmedGames), forKey: "drops.farmedGames")
    }
    // Farming now picks up the change (moved off a campaign no longer picked, onto a new one).
    if DropFarmer.shared.farming { DropFarmer.shared.restart() }
  }
  /// Games ever picked to farm (kept across launches).
  private(set) var farmedGames: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "drops.farmedGames") ?? [])
  /// Campaigns seen, by ID: when first seen (0: there when keeping track began). See DropAlerts.
  @Published private(set) var seen: [String: Double] = UserDefaults.standard.dictionary(forKey: "drops.seen") as? [String: Double] ?? [:]

  func isNew(_ id: String) -> Bool { DropAlerts.isNew(id, seen: seen) }

  /// New campaigns for games farmed before: a notification for each (once).
  private func noteNewCampaigns(_ dashboard: [DropDashboardCampaign]) async {
    guard !dashboard.isEmpty else { return }
    let fresh = DropAlerts.fresh(dashboard: dashboard, seen: seen, games: farmedGames, picked: picked)
    seen = DropAlerts.remember(dashboard, in: seen)
    UserDefaults.standard.set(seen, forKey: "drops.seen")
    guard AppSettings.shared.newDropAlerts else { return }
    for campaign in fresh.prefix(3) {
      ActivityLog.shared.add("Drops: new campaign \(campaign.name) (\(campaign.game))")
      let content = UNMutableNotificationContent()
      content.title = "New \(campaign.game) drops"
      content.body = "\(campaign.name): turn on Farm for it in Settings › Drops & channel points."
      content.threadIdentifier = "drops"
      try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "drops-new-\(campaign.id)", content: content, trigger: nil))
    }
  }
  @Published private(set) var loading = false
  @Published private(set) var lastChecked: Date?
  /// Why the campaigns couldn't be asked for, last time (nil: they could).
  @Published private(set) var failure: String?
  @Published var notice: String?

  /// Looks at the campaigns now and then while Kestrel's open (every ten minutes at most) and claims
  /// what's earned when that's on.
  func appBecameActive() {
    guard TwitchAuth.shared.session != nil else { return }
    if let lastChecked, Date().timeIntervalSince(lastChecked) < 600 { return }
    Task { await refresh(claim: AppSettings.shared.autoClaimDrops) }
    scheduleNext()
  }

  private var next: Task<Void, Never>?
  private func scheduleNext() {
    next?.cancel()
    next = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 15 * 60 * 1_000_000_000)
      guard let self, !Task.isCancelled, UIApplication.shared.applicationState != .background else { return }
      await self.refresh(claim: AppSettings.shared.autoClaimDrops)
      self.scheduleNext()
    }
  }

  func refresh(claim: Bool) async {
    guard TwitchAuth.shared.session != nil else { return }
    loading = true
    defer { loading = false }
    var fresh: [DropCampaign]
    do {
      fresh = try await TwitchAPI.shared.dropCampaigns()
      failure = nil
    } catch {
      if !error.isCancellation { failure = error.plain }
      return
    }
    if let dashboard = try? await TwitchAPI.shared.dropDashboard() {
      available = dashboard
      await noteNewCampaigns(dashboard)
    }
    // Claimed here before: claimed, whatever Twitch's list still says (it can go on calling a
    // claimed drop unclaimed, and the same drop was claimed and announced every check).
    for c in fresh.indices {
      for d in fresh[c].drops.indices where Self.claimedBefore(fresh[c].drops[d]) { fresh[c].drops[d].claimed = true }
    }
    campaigns = fresh
    lastChecked = Date()
    guard claim else { return }
    for drop in fresh.flatMap(\.drops) where drop.claimable { await self.claim(drop, quietly: false) }
  }

  @discardableResult
  func claim(_ drop: DropCampaign.TimedDrop, quietly: Bool = true) async -> Bool {
    guard let instance = drop.instanceID, !Self.claimedBefore(drop), !claiming.contains(instance) else { return false }
    claiming.insert(instance)
    defer { claiming.remove(instance) }
    do {
      let result = try await Community.withIntegrity { headers in try await TwitchAPI.shared.claimDrop(instanceID: instance, headers: headers) }
      Self.rememberClaimed(drop)
      markClaimed(drop.id)
      guard result == .claimed else {
        ActivityLog.shared.add("Drops: \(drop.reward) was claimed already")
        return true
      }
      ActivityLog.shared.add("Drops: claimed \(drop.reward)")
      notice = "Claimed \(drop.reward)"
      if !quietly || UIApplication.shared.applicationState != .active {
        let content = UNMutableNotificationContent()
        content.title = "Drop claimed"
        content.body = drop.reward
        content.threadIdentifier = "drops"
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "drop-\(instance)", content: content, trigger: nil))
      }
      return true
    } catch {
      ActivityLog.shared.add("Drops: \(drop.reward) not claimed (\(error.localizedDescription))")
      notice = error.plain
      return false
    }
  }

  /// Claims in flight (two checks at once claimed the same drop twice).
  private var claiming: Set<String> = []

  /// Drops claimed from here, by claim ID and drop ID, kept across launches (a while: a campaign's
  /// drops are gone from Twitch's list once it ends).
  private static let claimedKey = "drops.claimed"
  private static func claimedBefore(_ drop: DropCampaign.TimedDrop) -> Bool {
    let claimed = UserDefaults.standard.dictionary(forKey: claimedKey) as? [String: Double] ?? [:]
    return claimed[drop.id] != nil || drop.instanceID.map { claimed[$0] != nil } == true
  }
  private static func rememberClaimed(_ drop: DropCampaign.TimedDrop) {
    var claimed = UserDefaults.standard.dictionary(forKey: claimedKey) as? [String: Double] ?? [:]
    let now = Date().timeIntervalSince1970
    claimed = claimed.filter { now - $0.value < 120 * 86_400 }
    claimed[drop.id] = now
    if let instance = drop.instanceID { claimed[instance] = now }
    UserDefaults.standard.set(claimed, forKey: claimedKey)
  }

  private func markClaimed(_ id: String) {
    for c in campaigns.indices {
      for d in campaigns[c].drops.indices where campaigns[c].drops[d].id == id { campaigns[c].drops[d].claimed = true }
    }
  }
}

struct DropsView: View {
  @ObservedObject private var watcher = DropsWatcher.shared
  @ObservedObject private var settings = AppSettings.shared
  @ObservedObject private var account = TwitchAccount.shared

  var body: some View {
    List {
      if account.session != nil { DropFarmSection() }
      Section {
        Toggle("Claim drops by themselves", isOn: $settings.autoClaimDrops)
        Toggle("Claim the channel points bonus", isOn: $settings.autoClaimPoints)
        Toggle("Tell me about new drops for games I've farmed", isOn: $settings.newDropAlerts)
      } footer: {
        Text(
          "Drops are earned by watching a channel taking part in a campaign while signed in, as on twitch.tv: Kestrel plays the stream with your account, which is what counts. They're checked every 15 minutes while Kestrel's open, and claimed as soon as they're earned. Channel points and the bonus chest show beside the chat box."
        )
      }
      if account.session == nil {
        Section { Text("Sign in with Twitch to see your drops.").foregroundColor(.secondary) }
      } else if items.isEmpty {
        Section {
          if watcher.loading {
            ProgressView().frame(maxWidth: .infinity)
          } else {
            // (Not known isn't none.)
            Text(watcher.failure.map { "Couldn't check the drop campaigns. \($0)" } ?? "No drop campaigns running right now.").foregroundColor(.secondary)
          }
        }
      }
      // Every running campaign, by game: what it gives and how far along, and a Farm switch.
      ForEach(games, id: \.self) { game in
        Section {
          ForEach(items.filter { $0.game == game }) { item in CampaignRow(item: item) }
        } header: {
          Text(game)
        }
      }
      Section { MiniPlayerSpacer() }
    }
    .settingsPage()
    .navigationTitle("Drops")
    .navigationBarTitleDisplayMode(.inline)
    .refreshable { await watcher.refresh(claim: settings.autoClaimDrops) }
    .task { await watcher.refresh(claim: settings.autoClaimDrops) }
  }

  /// The campaigns running (the dashboard) and the ones in progress (with their drops), merged:
  /// picked ones first within each game, then by when they end.
  private var items: [CampaignItem] {
    var byID: [String: CampaignItem] = [:]
    for c in watcher.available {
      byID[c.id] = CampaignItem(id: c.id, name: c.name, game: c.game, endsAt: c.endsAt, imageURL: nil, drops: nil, accountConnected: c.accountConnected)
    }
    for c in watcher.current {
      let linked = byID[c.id]?.accountConnected ?? true
      byID[c.id] = CampaignItem(id: c.id, name: c.name, game: c.game, endsAt: c.endsAt, imageURL: c.imageURL, drops: c.drops, accountConnected: linked)
    }
    return byID.values.sorted {
      let a = watcher.picked.contains($0.id), b = watcher.picked.contains($1.id)
      if a != b { return a }
      return ($0.endsAt ?? .distantFuture, $0.name) < ($1.endsAt ?? .distantFuture, $1.name)
    }
  }

  /// Games with picked campaigns first, then by name.
  private var games: [String] {
    let all = items
    let pickedGames = Set(all.filter { watcher.picked.contains($0.id) }.map(\.game))
    return Array(Set(all.map(\.game))).sorted {
      let a = pickedGames.contains($0), b = pickedGames.contains($1)
      if a != b { return a }
      return $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
    }
  }
}

/// A running campaign, as the Drops screen lists it.
struct CampaignItem: Identifiable, Equatable {
  var id: String
  var name: String
  var game: String
  var endsAt: Date?
  var imageURL: String?
  /// Its drops and progress (nil: not started yet: Twitch lists those once watching starts).
  var drops: [DropCampaign.TimedDrop]?
  var accountConnected: Bool
}

/// One campaign: its name, when it ends, how far along, and Farm; tap to see its drops.
struct CampaignRow: View {
  let item: CampaignItem
  @ObservedObject private var watcher = DropsWatcher.shared
  @ObservedObject private var farmer = DropFarmer.shared
  @State private var open = false

  var body: some View {
    let picked = watcher.picked.contains(item.id)
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: Space.edge) {
        Button {
          withAnimation(Motion.small) { open.toggle() }
        } label: {
          HStack(spacing: Space.edge) {
            RemoteImage(url: item.imageURL.flatMap(URL.init(string:)), contentMode: .fit)
              .frame(width: 36, height: 36).background(Color.white.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: Corner.picture, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
              HStack(spacing: Space.small) {
                Text(item.name).font(.subheadline.weight(.semibold)).foregroundColor(.primary).lineLimit(2)
                if watcher.isNew(item.id) {
                  Text("NEW").font(.system(size: 9, weight: .heavy)).foregroundColor(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2).background(Color.purple, in: Capsule())
                }
              }
              Text(summary).font(.caption).foregroundColor(.secondary)
              if !item.accountConnected {
                Text("Needs your game account linked on Twitch").font(.caption2).foregroundColor(.orange)
              } else if isFarmingThis {
                Label("Farming now", systemImage: "leaf.fill").font(.caption2.weight(.semibold)).foregroundColor(.accentTeal)
              }
            }
            Spacer(minLength: 4)
            Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption.weight(.semibold)).foregroundColor(.secondary)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        Toggle("Farm", isOn: Binding(get: { picked }, set: { watcher.setPicked(item.id, $0) }))
          .labelsHidden()
          .tint(.accentTeal)
          .disabled(!item.accountConnected)
          .accessibilityLabel("Farm \(item.name)")
      }
      if open {
        if let drops = item.drops, !drops.isEmpty {
          ForEach(drops) { drop in DropRow(drop: drop) }
        } else {
          Text("Not started yet: its drops and progress show once it's being watched or farmed.")
            .font(.caption).foregroundColor(.secondary)
        }
      }
    }
    .padding(.vertical, 2)
  }

  private var isFarmingThis: Bool {
    if case .farming(_, let campaign, _) = farmer.state { return campaign == item.name }
    return false
  }

  private var summary: String {
    var parts: [String] = []
    if let drops = item.drops, !drops.isEmpty {
      parts.append("\(drops.filter(\.claimed).count) of \(drops.count) claimed")
    } else {
      parts.append("Not started")
    }
    if let ends = item.endsAt { parts.append("ends \(Format.relative(ends))") }
    return parts.joined(separator: " · ")
  }
}

/// One drop: what it gives, how far along, and Claim once it's earned.
struct DropRow: View {
  let drop: DropCampaign.TimedDrop
  @ObservedObject private var watcher = DropsWatcher.shared

  var body: some View {
    HStack(spacing: 12) {
      RemoteImage(url: drop.rewardImageURL.flatMap(URL.init(string:)), contentMode: .fit).frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: Corner.picture, style: .continuous))
      VStack(alignment: .leading, spacing: 4) {
        Text(drop.reward).font(.subheadline.weight(.semibold))
        if drop.claimed {
          Label("Claimed", systemImage: "checkmark.circle.fill").font(.caption).foregroundColor(.green)
        } else {
          ProgressView(value: drop.progress).tint(drop.counting ? .accentTeal : .gray)
          Text("\(drop.minutesWatched) of \(drop.minutesRequired) min watched").font(.caption2).foregroundColor(.secondary)
          if !drop.counting {
            Text("Not counting yet: Twitch wants something done first (usually claiming the drop before it)")
              .font(.caption2).foregroundColor(.orange)
          }
        }
      }
      if drop.claimable {
        Button("Claim") { Task { await watcher.claim(drop) } }
          .buttonStyle(.borderedProminent)
      }
    }
  }
}

// MARK: - Farming drops

/// Earns drops without a stream open: picks a campaign with drops still to earn (soonest ending
/// first), finds a live channel it counts on, and "watches" it the way Twitch counts watching (the
/// stream's lowest quality asked for with your session, its newest segment touched, every 20 s;
/// no video downloaded). Progress is checked every 5 minutes; no progress for 15 minutes, or the
/// channel ending, moves it on. Drops are claimed as they're earned (DropsWatcher).
@MainActor
final class DropFarmer: ObservableObject {
  static let shared = DropFarmer()

  enum State: Equatable {
    case off
    case looking
    case farming(game: String, campaign: String, channel: String)
    case waiting(String)
    /// Twitch counts one channel at a time: farming steps aside while you watch another stream.
    case paused(watching: String)
  }
  @Published private(set) var state: State = .off
  /// The drop being earned on the channel farmed (as Twitch reports it).
  @Published private(set) var progress: DropSession?
  /// Why watching the channel farmed isn't counting, when it isn't.
  @Published private(set) var problem: String?

  private var loop: Task<Void, Never>?
  /// Campaigns passed over for now (no live channel, or no progress), forgotten every hour.
  private var skipping: Set<String> = []
  private var skippingSince = Date()
  private let http = URLSessionHTTPClient(timeout: 12)

  var farming: Bool { loop != nil }

  func setEnabled(_ on: Bool) {
    if on { start() } else { stop() }
  }

  func start() {
    guard loop == nil, TwitchAuth.shared.session != nil else { return }
    ActivityLog.shared.add("Drops: farming started")
    loop = Task { [weak self] in await self?.run() }
    AutoRecorder.shared.updateKeepAlive()
  }

  /// Starts over (the picks changed).
  func restart() {
    loop?.cancel()
    loop = nil
    skipping = []
    start()
  }

  func stop() {
    guard loop != nil else { return }
    loop?.cancel()
    loop = nil
    state = .off
    progress = nil
    problem = nil
    ActivityLog.shared.add("Drops: farming stopped")
    AutoRecorder.shared.updateKeepAlive()
  }

  private func run() async {
    while !Task.isCancelled {
      if Date().timeIntervalSince(skippingSince) > 3600 {
        skipping = []
        skippingSince = Date()
      }
      state = .looking
      await DropsWatcher.shared.refresh(claim: true)
      let watcher = DropsWatcher.shared
      guard !watcher.picked.isEmpty else {
        state = .waiting("Pick the campaigns to farm below")
        try? await Task.sleep(nanoseconds: 10 * 60 * 1_000_000_000)
        continue
      }
      let targets = DropFarmPlan.targets(inventory: watcher.campaigns, dashboard: watcher.available, only: watcher.picked, skipping: skipping)
      var farmedOne = false
      for target in targets where !Task.isCancelled {
        guard let channel = await channel(for: target) else {
          skipping.insert(target.campaignID)
          continue
        }
        farmedOne = true
        await farm(target, on: channel)
        break
      }
      guard !Task.isCancelled else { return }
      if !farmedOne {
        state = .waiting(targets.isEmpty ? "Your picked campaigns have nothing left to earn" : "No live channel for your picked campaigns right now")
        try? await Task.sleep(nanoseconds: 10 * 60 * 1_000_000_000)
      }
    }
  }

  /// A live channel the campaign counts on: one of its own channels if it has a list, else the
  /// most watched streaming its game with drops on.
  private func channel(for target: DropFarmPlan.Target) async -> (login: String, id: String)? {
    let details = try? await TwitchAPI.shared.dropCampaignChannels(campaignID: target.campaignID)
    let game = details?.game.isEmpty == false ? details!.game : target.game
    let live = (try? await TwitchAPI.shared.dropStreams(game: game, first: 30)) ?? []
    let allowed = details?.allowed ?? []
    var candidates = allowed.isEmpty ? live : live.filter { allowed.contains($0.lowercased()) }
    // Channels followed first: if it's watching anyway, better someone you like.
    let followed = Set(FollowingStore.shared.live.map { $0.channel.login.lowercased() })
    candidates = candidates.filter { followed.contains($0.lowercased()) } + candidates.filter { !followed.contains($0.lowercased()) }
    // (A listed channel that's live but not in the game's top 30.)
    if candidates.isEmpty, !allowed.isEmpty {
      for login in allowed.prefix(10) {
        if let page = try? await TwitchAPI.shared.channelPage(login: login), page.stream != nil { candidates.append(login) }
        if !candidates.isEmpty { break }
      }
    }
    for login in candidates.prefix(5) {
      if let page = try? await TwitchAPI.shared.channelPage(login: login), page.stream != nil { return (login, page.channel.id) }
    }
    return nil
  }

  /// The live stream being watched in the app, if any (the player, mini player included, or
  /// multi-view on screen).
  private static var watchingLive: [Channel] {
    let app = AppModel.shared
    if case .live(let channel) = app.playing { return [channel] }
    if let multiview = app.multiview, !app.multiviewMinimized { return multiview.tiles.map(\.channel) }
    return []
  }

  private func farm(_ target: DropFarmPlan.Target, on channel: (login: String, id: String)) async {
    state = .farming(game: target.game, campaign: target.name, channel: channel.login)
    ActivityLog.shared.add("Drops: farming \(target.name) (\(target.game)) on \(channel.login)")
    var lastMinutes: Int?
    var stale = 0
    var tick = 0
    while !Task.isCancelled {
      // Watching another live stream: that's the one Twitch counts now, so wait (and don't take
      // the pause for the campaign being stuck).
      let live = Self.watchingLive
      if let watching = live.first, !live.contains(where: { $0.login == channel.login }) {
        if state != .paused(watching: watching.displayName) {
          state = .paused(watching: watching.displayName)
          ActivityLog.shared.add("Drops: farming paused while \(watching.login) plays")
        }
        try? await Task.sleep(nanoseconds: 20_000_000_000)
        continue
      }
      if case .paused = state {
        state = .farming(game: target.game, campaign: target.name, channel: channel.login)
        lastMinutes = nil
        stale = 0
      }
      switch await TwitchAPI.shared.dropWatchPing(login: channel.login, http: http) {
      case .watched:
        problem = nil
      case .offline:
        ActivityLog.shared.add("Drops: \(channel.login) isn't live any more; finding another channel")
        return
      case .notCounted(let why):
        if problem != why { ActivityLog.shared.add("Drops: watching \(channel.login) isn't counting: \(why)") }
        problem = why
      }
      tick += 1
      // Every 5 minutes: is it counting, and is anything earned?
      if tick % 15 == 0 {
        let session = try? await TwitchAPI.shared.dropSession(channelID: channel.id)
        progress = session
        if let minutes = session?.minutesWatched, minutes != lastMinutes {
          lastMinutes = minutes
          stale = 0
        } else {
          stale += 1
        }
        await DropsWatcher.shared.refresh(claim: true)
        let stillToEarn = DropFarmPlan.targets(inventory: DropsWatcher.shared.campaigns, dashboard: [], only: DropsWatcher.shared.picked)
          .contains { $0.campaignID == target.campaignID }
        let started = DropsWatcher.shared.campaigns.contains { $0.id == target.campaignID }
        if started, !stillToEarn {
          ActivityLog.shared.add("Drops: \(target.name) is done")
          return
        }
        if stale >= 3 {
          ActivityLog.shared.add("Drops: no progress on \(target.name) for 15 minutes on \(channel.login); trying another")
          skipping.insert(target.campaignID)
          return
        }
      }
      try? await Task.sleep(nanoseconds: 20_000_000_000)
    }
  }
}

struct DropFarmSection: View {
  @ObservedObject private var farmer = DropFarmer.shared
  @ObservedObject private var settings = AppSettings.shared
  @ObservedObject private var auto = AutoRecorder.shared

  var body: some View {
    Section {
      Toggle("Farm drops automatically", isOn: $settings.farmDrops)
        .onChange(of: settings.farmDrops) { farmer.setEnabled($0) }
      switch farmer.state {
      case .off:
        EmptyView()
      case .looking:
        Label("Looking for a campaign and a channel…", systemImage: "magnifyingglass").font(.subheadline)
      case .waiting(let why):
        Label(why, systemImage: "clock").font(.subheadline).foregroundColor(.secondary)
      case .paused(let watching):
        Label("Paused while you watch \(watching): Twitch counts one stream at a time. Farming picks up when you close it.", systemImage: "pause.circle")
          .font(.subheadline).foregroundColor(.secondary)
      case .farming(let game, let campaign, let channel):
        VStack(alignment: .leading, spacing: 4) {
          Label("Farming \(campaign)", systemImage: "leaf.fill").font(.subheadline.weight(.semibold))
          Text("\(game) · watching \(channel) in the background").font(.caption).foregroundColor(.secondary)
          if let problem = farmer.problem {
            Text("Not counting: \(problem)").font(.caption2).foregroundColor(.orange)
          }
          if let progress = farmer.progress, progress.minutesRequired > 0 {
            ProgressView(value: Double(progress.minutesWatched), total: Double(progress.minutesRequired)).tint(.accentTeal)
            Text("\(progress.minutesWatched) of \(progress.minutesRequired) min toward the next drop").font(.caption2).foregroundColor(.secondary)
          }
        }
      }
    } header: {
      Text("Farming")
    } footer: {
      Text(
        "Turn on Farm beside the campaigns you want. Kestrel takes the picked one ending soonest that has drops left to earn, finds a live channel it counts on, and watches it in the background with your account, the way Twitch counts watching, without playing any video (a few kilobytes every 20 seconds). It moves on when the channel goes offline or the drops stop counting, and claims each drop as it's earned. It runs while Kestrel's open, and with the \(Mac.deviceName) locked when Keep going in the background is on (Recordings)\(auto.runInBackground ? "" : ": it's off now"). Twitch's rules are against automated watching: farming carries some risk to your account."
      )
    }
  }
}
