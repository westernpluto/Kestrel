import SwiftUI

struct SettingsView: View {
  @EnvironmentObject private var settings: AppSettings
  @ObservedObject private var account = TwitchAccount.shared
  @ObservedObject private var notifier = LiveNotifier.shared
  @ObservedObject private var instantAlerts = InstantAlerts.shared
  @State private var showLogin = false
  @State private var confirmSignOut = false
  @State private var confirmReset = false
  @State private var resetting = false

  @State private var width: CGFloat = 0

  var body: some View {
    // Side by side where the window's wide enough (an iPad held sideways, a Mac): in one column half of them
    // were out of sight with the window half empty, and a switch was a long way from its name.
    Group {
      if width >= 1600 {
        columns {
          column { signedIn; live }
          column { picture; leaving; past }
          column { pages; trouble }
        }
      } else if width >= 1000 {
        columns {
          column { signedIn; live; picture }
          column { leaving; past; pages; trouble }
        }
      } else {
        Form {
          signedIn; live; picture; leaving; past; pages; trouble
          Section { MiniPlayerSpacer() }
        }
        .settingsPage()
      }
    }
    .background(
      GeometryReader { proxy in
        Color.clear.onAppear { width = proxy.size.width }.onChange(of: proxy.size.width) { width = $0 }
      }
    )
    .sectionTitle("Settings")
    .sheet(isPresented: $showLogin) { TwitchLoginView() }
    .confirmationDialog("Erase everything and start fresh?", isPresented: $confirmReset, titleVisibility: .visible) {
      Button("Erase and close Kestrel", role: .destructive) {
        resetting = true
        Task {
          await AppReset.eraseEverything()
          // Everything in memory goes too: Kestrel closes, and opens fresh next time.
          try? await Task.sleep(nanoseconds: 300_000_000)
          exit(0)
        }
      }
    } message: {
      Text(resetWarning)
    }
    .confirmationDialog("Sign out of Twitch?", isPresented: $confirmSignOut, titleVisibility: .visible) {
      Button("Sign out", role: .destructive) { account.signOut() }
    }
  }

  private func columns<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    // (Each column brings half the gap: with no margin of their own, iOS squares the cards' corners off.)
    HStack(spacing: 0, content: content).padding(.horizontal, 20 - Space.gap / 2).background(Color.black.ignoresSafeArea())
  }

  private func column<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    Form {
      content()
      Section { MiniPlayerSpacer() }
    }
    .settingsPage(column: true)
  }

  @ViewBuilder
  private var signedIn: some View {
    Section {
      if let session = account.session {
        HStack(spacing: Space.edge) {
          Image(systemName: "person.crop.circle.fill").font(.system(size: SettingsRow.icon)).foregroundColor(.accentTeal)
            .frame(width: SettingsRow.icon)
          VStack(alignment: .leading, spacing: Space.line) {
            Text(session.login).font(.body.weight(.semibold))
            Text(turboText).font(.footnote).foregroundColor(.secondary)
          }
        }
        Button { confirmSignOut = true } label: {
          SettingsRow(title: "Sign out", systemImage: "rectangle.portrait.and.arrow.right", color: .red)
        }
      } else {
        Button {
          showLogin = true
        } label: {
          SettingsRow(title: "Sign in with Twitch", systemImage: "person.fill", color: .accentTeal)
        }
      }
    } header: {
      Text("Twitch account")
    } footer: {
      if account.session == nil {
        Text("Sign in to chat as yourself and see who you follow. Your login stays on this \(Mac.deviceName) and only goes to Twitch.")
      }
    }
  }

  @ViewBuilder
  private var live: some View {
    Section {
      NavigationLink {
        AdBlockingView()
      } label: {
        SettingsRow(title: "Ads", systemImage: "hand.raised.fill", color: .red, value: settings.adBlocking.shortTitle)
      }
      Picker(selection: $settings.smoothLive) {
        Text("Lowest").tag(false)
        Text("Smooth").tag(true)
      } label: {
        SettingsRow(title: "Live delay", systemImage: "stopwatch.fill", color: .accentTeal)
      }
      Picker(selection: $settings.raidMode) {
        ForEach(RaidMode.allCases) { mode in Text(mode.title).tag(mode) }
      } label: {
        SettingsRow(title: "Raids", systemImage: "person.3.fill", color: .purple)
      }
      Stepper(value: $settings.chatFontSize, in: 12...22, step: 1) {
        SettingsRow(title: "Chat text", systemImage: "textformat.size", color: .green, value: "\(Int(settings.chatFontSize)) pt")
      }
    } header: {
      Text("Live streams")
    } footer: {
      Text("Lowest is about a second behind live. Smooth is about two, for shaky connections.")
    }
  }

  @ViewBuilder
  private var picture: some View {
    Section {
      SettingsToggle("Sharpen the picture", systemImage: "wand.and.stars", color: .blue, isOn: $settings.enhancePicture)
      SettingsToggle("Even out loud and quiet", systemImage: "waveform", color: .indigo, isOn: $settings.audioCompressor)
    } header: {
      Text("Picture and sound")
    } footer: {
      Text("Sharpening cleans up low qualities shown big, for a little more battery.")
    }
  }

  @ViewBuilder
  private var leaving: some View {
    Section {
      SettingsToggle("Keep playing in the background", systemImage: "headphones", color: .orange, isOn: $settings.backgroundAudio)
      SettingsToggle("Buttons in Picture in Picture", systemImage: "pip.fill", color: .blue, isOn: $settings.pipControls)
      SettingsToggle("All of multi-view in Picture in Picture", systemImage: "rectangle.split.2x2.fill", color: .accentTeal, isOn: $settings.multiviewPiPAll)
        .disabled(!settings.pipControls)
    } header: {
      Text("When you leave the app")
    } footer: {
      Text((Mac.running ? "" : "With the \(Mac.deviceName) locked, only the sound comes in, which saves data. ") + "Without its buttons, a stream comes back from Picture in Picture with no moment of black.")
    }
  }

  @ViewBuilder
  private var past: some View {
    Section {
      SettingsToggle("Play muted parts when possible", systemImage: "speaker.wave.2.fill", color: .green, isOn: $settings.unmuteVODs)
      SettingsToggle("Skip parts without sound", systemImage: "forward.fill", color: .purple, isOn: $settings.skipMutedParts)
    } header: {
      Text("Past broadcasts")
    } footer: {
      Text("Twitch mutes copyrighted music but keeps the original sound for a day or two.")
    }
  }

  @ViewBuilder
  private var pages: some View {
    Section {
      NavigationLink {
        NotificationSettingsView()
      } label: {
        SettingsRow(title: "Notifications", systemImage: "bell.badge.fill", color: .orange,
          value: notifier.enabled || instantAlerts.active ? "On" : "Off")
      }
      NavigationLink {
        RecordingsView()
      } label: {
        SettingsRow(title: "Recordings", systemImage: "record.circle", color: .pink)
      }
      NavigationLink {
        DropsView()
      } label: {
        SettingsRow(title: "Drops & channel points", systemImage: "gift.fill", color: .purple)
      }
    } header: {
      Text("More")
    }
  }

  @ViewBuilder
  private var trouble: some View {
    Section {
      NavigationLink {
        ActivityLogView()
      } label: {
        SettingsRow(title: "Activity log", systemImage: "list.bullet", color: .gray)
      }
      SettingsToggle("Statistics over the video", systemImage: "chart.bar.fill", color: .indigo, isOn: $settings.showVideoStats)
      Picker(selection: $settings.kestrelPlayer) {
        Text("Kestrel").tag(true)
        Text("Apple").tag(false)
      } label: {
        SettingsRow(title: "Player", systemImage: "play.fill", color: .accentTeal)
      }
      Button(role: .destructive) {
        confirmReset = true
      } label: {
        SettingsRow(title: resetting ? "Erasing…" : "Reset Kestrel", systemImage: "arrow.counterclockwise", color: .red)
      }
      .disabled(resetting)
    } header: {
      Text("If something's wrong")
    } footer: {
      Text("Apple's player is several seconds further behind live, for a stream that misbehaves in Kestrel's. Reset erases everything stored on this \(Mac.deviceName): your login, follows added in Kestrel, watch progress, history, settings, recordings and downloaded videos.\n\nKestrel \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
    }
  }

  /// What Reset deletes. Recordings and downloads can't be had again, so those come first, with how
  /// many there are (they went without a word).
  private var resetWarning: String {
    let saved = RecordingStore.shared.recordings
    let size = ByteCountFormatter.string(fromByteCount: saved.reduce(Int64(0)) { $0 + $1.bytes }, countStyle: .file)
    let videos = saved.count == 1 ? "The recording or downloaded video saved in Kestrel (\(size))" : "All \(saved.count) recordings and downloaded videos saved in Kestrel (\(size))"
    let rest = "our Twitch login, follows added in Kestrel, watch progress, search history and settings are deleted"
    return (saved.isEmpty ? "Y\(rest)." : "\(videos), y\(rest). This can't be undone.") + " Your Twitch account itself isn't changed."
  }

  private var turboText: String {
    // (Not known yet, or Twitch didn't say: signed in all the same. "Checking…" stayed there for good.)
    account.hasTurbo == true ? "Turbo: Twitch sends you no ads" : "Signed in"
  }
}

/// A row in Settings like the system's own: a coloured symbol, the title, and what it's set to.
struct SettingsRow: View {
  static let icon: CGFloat = 29
  let title: String
  let systemImage: String
  let color: Color
  var value: String? = nil

  var body: some View {
    HStack(spacing: Space.edge) {
      Image(systemName: systemImage)
        .font(.system(size: 14, weight: .semibold))
        .foregroundColor(.white)
        .frame(width: Self.icon, height: Self.icon)
        .background(color, in: RoundedRectangle(cornerRadius: Corner.picture, style: .continuous))
      // The title keeps its one line; a long value gives way ("Picture in Picture" wrapped onto
      // two lines beside "With controls" on iPhone Duo's outer screen).
      Text(title).foregroundColor(.primary).lineLimit(value == nil ? 2 : 1).layoutPriority(1)
      Spacer(minLength: Space.small)
      if let value { Text(value).foregroundColor(.secondary).lineLimit(1).minimumScaleFactor(0.85) }
    }
  }
}

/// A switch in Settings, its words in line with the other rows' (some rows had a symbol and some didn't, so
/// the words started in one place here and another there).
struct SettingsToggle: View {
  let title: String
  let systemImage: String
  let color: Color
  @Binding var isOn: Bool

  init(_ title: String, systemImage: String, color: Color, isOn: Binding<Bool>) {
    (self.title, self.systemImage, self.color, _isOn) = (title, systemImage, color, isOn)
  }

  var body: some View {
    Toggle(isOn: $isOn) { SettingsRow(title: title, systemImage: systemImage, color: color) }
  }
}

struct NotificationSettingsView: View {
  @ObservedObject private var notifier = LiveNotifier.shared
  @ObservedObject private var instantAlerts = InstantAlerts.shared

  var body: some View {
    Form {
      Section {
        Toggle("Go-live alerts", isOn: Binding(get: { notifier.enabled }, set: { on in Task { await notifier.setEnabled(on) } }))
        if notifier.enabled {
          Toggle("Keep checking in the background", isOn: $notifier.backgroundChecks)
        }
        if notifier.permission == .denied {
          Button("Allow notifications in iOS Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
          }
        }
      } footer: {
        Text("A notification when a channel you follow (or hearted) goes live; tap it to watch. Kestrel checks every minute while it runs. Keep checking in the background keeps it running after you leave by playing silence under your other audio (fine for apps you install yourself; uses some battery). Swiped away or after a restart, checks stop until Kestrel is opened.")
      }
      Section {
        NavigationLink {
          InstantAlertsView()
        } label: {
          LabeledContent("Instant alerts (ntfy)", value: instantAlerts.active ? "On" : "Off")
        }
      } footer: {
        Text("Alerts within about a minute even when Kestrel is closed, through the ntfy app.")
      }
      Section { MiniPlayerSpacer() }
    }
    .settingsPage()
    .navigationTitle("Notifications")
    .navigationBarTitleDisplayMode(.inline)
  }
}

struct AdBlockingView: View {
  @EnvironmentObject private var settings: AppSettings
  @ObservedObject private var account = TwitchAccount.shared

  var body: some View {
    Form {
      if account.session != nil {
        Section {
          Label(
            account.hasTurbo == true
              ? "You have Turbo, so Twitch shows you no ads anywhere: Kestrel plays straight from Twitch."
              : "On channels you're subscribed to, Twitch shows you no ads, so Kestrel plays those straight from Twitch. This is for everything else.",
            systemImage: "checkmark.seal.fill"
          )
          .font(.footnote)
        }
      }

      Section {
        ForEach(AdBlocking.allCases, id: \.self) { choice($0) }
      } footer: {
        Text("The other servers are volunteers', most of them in Russia. They see which channel you open and your IP address, never your Twitch account, and the video always comes from Twitch. Applies from the next stream you open.")
      }

      if settings.adBlocking == .customProxy {
        Section {
          TextField("Host", text: $settings.proxyHost)
            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
          TextField("Port", text: $settings.proxyPort).keyboardType(.numberPad)
          TextField("Username (optional)", text: $settings.proxyUsername)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
          SecureField("Password (optional)", text: $settings.proxyPassword)
          Picker("Playlists through it", selection: $settings.proxyPlaylists) {
            Text("Never").tag(AppSettings.ProxyPlaylists.never)
            Text("During ad breaks").tag(AppSettings.ProxyPlaylists.duringAds)
            Text("Always").tag(AppSettings.ProxyPlaylists.always)
          }
          ProxyTestRow(proxy: settings.playbackProxy)
        } header: {
          Text("Your proxy")
        } footer: {
          Text("Only the few small requests that open a stream always go through it; the video never does. Twitch decides about ads by where its playlists are asked for from: During ad breaks sends those through it only while there's one about.")
        }
      }
    }
    .settingsPage()
    .navigationTitle("Ads")
    .navigationBarTitleDisplayMode(.inline)
  }

  private func choice(_ value: AdBlocking) -> some View {
    Button {
      settings.adBlocking = value
    } label: {
      HStack {
        VStack(alignment: .leading, spacing: Space.line) {
          Text(value.title).foregroundColor(.primary)
          Text(value.detail).font(.caption).foregroundColor(.secondary)
        }
        Spacer()
        if settings.adBlocking == value {
          Image(systemName: "checkmark").foregroundColor(.accentTeal).accessibilityHidden(true)
        }
      }
    }
    // (VoiceOver couldn't tell which one is picked.)
    .accessibilityAddTraits(settings.adBlocking == value ? .isSelected : [])
  }
}

@MainActor
final class ActivityLogModel: ObservableObject {
  @Published var entries: [ActivityLog.Entry] = ActivityLog.shared.all.reversed()

  init() {
    ActivityLog.shared.onChange = { [weak self] in
      Task { @MainActor in self?.entries = ActivityLog.shared.all.reversed() }
    }
  }

  deinit { ActivityLog.shared.onChange = nil }
}

struct ActivityLogView: View {
  @StateObject private var model = ActivityLogModel()
  /// Just copied: the button shows a checkmark a moment.
  @State private var copied = false
  private static let formatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f
  }()

  var body: some View {
    List {
      if model.entries.isEmpty {
        Text("Nothing yet. Open a stream: ad breaks and how they were handled show up here.")
          .foregroundColor(.secondary)
      }
      ForEach(model.entries) { entry in
        VStack(alignment: .leading, spacing: Space.line) {
          Text(Self.formatter.string(from: entry.date)).font(.caption.monospacedDigit()).foregroundColor(.secondary)
          Text(entry.message).font(.footnote)
        }
      }
      if !model.entries.isEmpty {
        Section { Button("Clear log", role: .destructive) { ActivityLog.shared.clear() } }
      }
    }
    .settingsPage()
    .navigationTitle("Activity log")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .navigationBarTrailing) {
        Button {
          UIPasteboard.general.string = model.entries.reversed()
            .map { "\(Self.formatter.string(from: $0.date))  \($0.message)" }.joined(separator: "\n")
          UINotificationFeedbackGenerator().notificationOccurred(.success)
          withAnimation(Motion.fade) { copied = true }
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { withAnimation(Motion.fade) { copied = false } }
        } label: {
          Image(systemName: copied ? "checkmark" : "doc.on.doc")
        }
        .disabled(model.entries.isEmpty)
        .tint(.white)
        .accessibilityLabel(copied ? "Copied" : "Copy log")
      }
    }
  }
}

/// Checks the user's proxy: a playback token asked for through it and straight, and what Twitch
/// saw each time (the address it came from; whether it would show ads). The setting alone didn't
/// show whether anything went through it.
struct ProxyTestRow: View {
  let proxy: HTTPProxy?
  @State private var testing = false
  @State private var result: (ok: Bool, text: String)?

  var body: some View {
    Button {
      Task { await run() }
    } label: {
      HStack {
        Text(testing ? "Testing…" : "Test the proxy")
        Spacer()
        if testing { ProgressView() }
      }
    }
    .disabled(testing || proxy == nil)
    if let result {
      Label(result.text, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
        .font(.footnote)
        .foregroundColor(result.ok ? .green : .orange)
    } else if proxy == nil {
      Text("Fill in the host and port to test it.").font(.footnote).foregroundColor(.secondary)
    }
  }

  private func run() async {
    guard let proxy else { return }
    testing = true
    defer { testing = false }
    result = nil
    let viaProxy = URLSessionHTTPClient(timeout: 12, proxy: proxy)
    async let direct = try? TwitchAPI.shared.probeToken(login: "twitch", through: nil)
    let proxied: PlaybackToken
    do {
      proxied = try await TwitchAPI.shared.probeToken(login: "twitch", through: viaProxy)
    } catch {
      _ = await direct
      result = (false, "Couldn't get through \(proxy.description): \(error.localizedDescription)")
      ActivityLog.shared.add("Proxy test: couldn't get through \(proxy.description) (\(error.localizedDescription))")
      return
    }
    let straight = await direct
    let seen = proxied.info?.userIP
    let own = straight?.info?.userIP
    let ads = proxied.info.map { $0.hideAds == true || $0.showAds == false } == true ? "Twitch says no ads through it." : "Twitch may show ads through it."
    if let seen, let own, seen == own {
      result = (false, "Twitch saw your own address (\(seen)) through it: requests aren't going through the proxy.")
      ActivityLog.shared.add("Proxy test: Twitch saw the same address through \(proxy.description) as without it")
    } else if let seen {
      result = (true, "Working: Twitch sees \(seen)" + (own.map { " instead of your \($0)" } ?? "") + ". " + ads)
      ActivityLog.shared.add("Proxy test: \(proxy.description) works (Twitch sees a different address). \(ads)")
    } else {
      result = (true, "Got through \(proxy.description) (Twitch didn't say which address it saw). " + ads)
    }
  }
}
