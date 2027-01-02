import Foundation
import Security
import SwiftUI
import WebKit

/// Small Keychain wrapper for secrets (Twitch token, proxy password).
enum SecretStore {
  private static let service = "Kestrel"

  private static func query(_ account: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
  }

  /// Some sideloading setups sign apps without Keychain access; then the secret goes to a file
  /// the system keeps encrypted until the phone is first unlocked.
  private static func fallbackURL(_ account: String) -> URL {
    let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.appendingPathComponent("secret-\(account)")
  }

  static func set(_ data: Data?, for account: String) {
    SecItemDelete(query(account) as CFDictionary)
    try? FileManager.default.removeItem(at: fallbackURL(account))
    guard let data else { return }
    var item = query(account)
    item[kSecValueData as String] = data
    item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    if SecItemAdd(item as CFDictionary, nil) != errSecSuccess {
      try? data.write(to: fallbackURL(account), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      // (On a Mac, where that encrypts nothing: for this user's eyes only. A Mac app without a paid
      // signing identity has no Keychain.)
      try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fallbackURL(account).path)
    }
  }

  /// Everything Kestrel keeps in the Keychain (and the file fallbacks).
  static func removeAll() {
    SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as [String: Any] as CFDictionary)
    for account in ["twitch", "proxy", "cloudflare"] { try? FileManager.default.removeItem(at: fallbackURL(account)) }
  }

  static func get(_ account: String) -> Data? {
    var item = query(account)
    item[kSecReturnData as String] = true
    item[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: AnyObject?
    if SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess, let data = result as? Data { return data }
    return try? Data(contentsOf: fallbackURL(account))
  }
}

@MainActor
final class TwitchAccount: ObservableObject {
  static let shared = TwitchAccount()

  @Published private(set) var session: TwitchAuth.Session?
  /// nil while unknown.
  @Published private(set) var hasTurbo: Bool?

  private init() {
    if SampleAccount.on {
      session = SampleAccount.session
      return
    }
    if let data = SecretStore.get("twitch"), let saved = try? JSONDecoder().decode(TwitchAuth.Session.self, from: data) {
      session = saved
      TwitchAuth.shared.update(saved)
      Task {
        await renewIfNeeded()
        await refreshTurbo()
      }
      keepRenewed()
    }
  }

  // MARK: Signing in with a code

  /// Signed in with a code (see TwitchDeviceLogin).
  func signIn(_ session: TwitchAuth.Session) async {
    save(session)
    keepRenewed()
    ActivityLog.shared.add("Signed in to Twitch as \(session.login) with a code")
    await refreshTurbo()
  }

  private func save(_ session: TwitchAuth.Session) {
    SecretStore.set(try? JSONEncoder().encode(session), for: "twitch")
    TwitchAuth.shared.update(session)
    self.session = session
  }

  private var renewing: Task<Void, Never>?

  /// These tokens run out after a few hours (the website's don't): a new one before then, for as
  /// long as Kestrel is open. (Checked each minute rather than slept through: a Mac sleeps too.)
  private func keepRenewed() {
    renewing?.cancel()
    guard session?.refreshToken != nil else { return }
    renewing = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 60_000_000_000)
        guard !Task.isCancelled else { return }
        await self?.renewIfNeeded()
      }
    }
  }

  func renewIfNeeded() async {
    guard let session, session.refreshToken != nil, (session.expiresAt ?? .distantPast).timeIntervalSinceNow < 600 else { return }
    let ranOut = (session.expiresAt ?? .distantPast) < Date()
    // Run out already (Kestrel was closed, the Mac asleep): what was asked for with it came back refused.
    if await renew(), ranOut { await FollowingStore.shared.refresh(force: true) }
  }

  private var underway: Task<Bool, Never>?

  /// A new token now (Twitch turned this one down). Whether there is one.
  func renew() async -> Bool {
    // (One at a time: each new token ends the one before, and two at once ended each other's.)
    if let underway { return await underway.value }
    guard let session, session.refreshToken != nil else { return false }
    let task = Task { () -> Bool in
      let answer = await TwitchDeviceLogin.renew(session, http: URLSessionHTTPClient(timeout: 10))
      // (Signed out, or in as someone else, while Twitch was answering.)
      guard self.session == session else { return false }
      switch answer {
      case .renewed(let renewed):
        save(renewed)
        return true
      case .unknown: return false
      case .over:
        ActivityLog.shared.add("Twitch no longer accepts the saved sign-in")
        signOut()
        return false
      }
    }
    underway = task
    defer { underway = nil }
    return await task.value
  }

  func signIn(token rawToken: String, deviceID: String?) async throws {
    let token = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: " \n\t\"'")).replacingOccurrences(of: "OAuth ", with: "")
    let (login, userID) = try await TwitchAuth.validate(token: token, http: URLSessionHTTPClient(timeout: 10))
    let session = TwitchAuth.Session(token: token, login: login, userID: userID, deviceID: deviceID)
    save(session)
    renewing?.cancel()
    ActivityLog.shared.add("Signed in to Twitch as \(login)")
    await refreshTurbo()
  }

  func refreshTurbo() async {
    hasTurbo = await TwitchAPI.shared.currentUserHasTurbo()
  }

  func signOut() {
    renewing?.cancel()
    SecretStore.set(nil, for: "twitch")
    TwitchAuth.shared.update(nil)
    session = nil
    hasTurbo = nil
    // Forget the website login too, so the next sign-in starts fresh.
    let store = WKWebsiteDataStore.default()
    store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
      store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: records.filter { $0.displayName.contains("twitch") }) {}
    }
    ActivityLog.shared.add("Signed out of Twitch")
  }
}

// MARK: - Sign-in screen

struct TwitchLoginView: View {
  enum Way: String, CaseIterable, Identifiable {
    /// twitch.tv's own login page; once it sets the `auth-token` cookie, Kestrel takes it.
    case page = "Twitch's login page"
    /// A code approved in a browser where you're signed in already.
    case code = "Use a code"
    case token = "Paste a token"
    var id: String { rawValue }

    /// Not Twitch's page on a Mac: inside an app there, it says of every username that it doesn't
    /// exist. A Mac has a browser that Twitch does take a sign-in from.
    static var offered: [Way] { Mac.running ? [.code, .token] : allCases }
  }

  @Environment(\.dismiss) private var dismiss
  @ObservedObject private var account = TwitchAccount.shared
  @State private var way = Way.offered[0]
  @State private var error: String? = nil
  @State private var working = false
  @State private var pasted = ""

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        if let error {
          Text(error).font(.footnote).foregroundColor(.orange).padding(.horizontal, Space.gap).padding(.vertical, Space.small)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        switch way {
        case .page:
          TwitchLoginWebView { token, deviceID in
            Task { await submit(token, deviceID: deviceID) }
          }
          .overlay {
            if working {
              ProgressView("Signing in…").padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
          }
        case .code: TwitchCodeView { dismiss() }
        case .token: tokenForm
        }
      }
      .navigationTitle("Sign in")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .primaryAction) {
          Menu("Other ways") {
            Picker("Sign in with", selection: $way) {
              ForEach(Way.offered) { Text($0.rawValue).tag($0) }
            }
          }
        }
      }
      .onChange(of: way) { _ in error = nil }
    }
  }

  private var tokenForm: some View {
    Form {
      Section {
        SecureField("auth-token", text: $pasted)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .font(.body.monospaced())
        Button("Paste from clipboard") { pasted = UIPasteboard.general.string ?? "" }
      } footer: {
        Text("On a computer: sign in on twitch.tv, open the browser's developer tools, and copy the value of the auth-token cookie (Application → Cookies). It gives full access to your account, so only paste it here.")
      }
      Section {
        Button(working ? "Checking…" : "Sign in") { Task { await submit(pasted, deviceID: nil) } }
          .disabled(pasted.isEmpty || working)
      }
    }
  }

  private func submit(_ token: String, deviceID: String?) async {
    guard !working else { return }
    working = true
    error = nil
    defer { working = false }
    do {
      try await account.signIn(token: token, deviceID: deviceID)
      dismiss()
    } catch {
      self.error = error.plain
    }
  }
}

/// Signing in with a code: Twitch opens in the browser, where the code's given to it, and Kestrel signs
/// in by itself once it's approved there.
private struct TwitchCodeView: View {
  var done: () -> Void
  @Environment(\.openURL) private var openURL
  @StateObject private var progress = CodeProgress()
  @State private var attempt = 0
  private var code: TwitchDeviceLogin.Code? { progress.code }

  var body: some View {
    VStack(spacing: 24) {
      VStack(spacing: 8) {
        Text("Approve it in your browser").font(.title2.weight(.bold))
        Text("Sign in there if Twitch asks you to, and give it this code. Kestrel then signs in by itself.")
          .font(.subheadline).foregroundColor(.secondary)
      }
      .multilineTextAlignment(.center)
      Group {
        if let code {
          Text(code.userCode).font(.system(size: 34, weight: .bold, design: .monospaced)).tracking(4).textSelection(.enabled)
            .minimumScaleFactor(0.5).lineLimit(1)
        } else {
          ProgressView()
        }
      }
      .frame(maxWidth: .infinity, minHeight: 72)
      .background(Color.chip, in: RoundedRectangle(cornerRadius: 12))
      VStack(spacing: 12) {
        if progress.turnedDown {
          Button { attempt += 1 } label: { Text("Get a new code").frame(maxWidth: .infinity) }
            .buttonStyle(.borderedProminent)
        } else {
          Button {
            guard let code, let url = URL(string: code.verificationURI) else { return }
            // (Signed out of Twitch in the browser, its page asks for the code instead of taking it from the link.)
            progress.opened = true
            #if DEBUG
              if SampleSignIn.shared != nil { return }
            #endif
            UIPasteboard.general.string = code.userCode
            openURL(url)
          } label: {
            Text(progress.opened ? "Open Twitch again" : "Open Twitch").fontWeight(.semibold).frame(maxWidth: .infinity)
          }
          .buttonStyle(.borderedProminent).disabled(code == nil)
        }
        // (The place is kept, so nothing moves when it's opened.)
        HStack(spacing: 8) {
          if let trouble = progress.trouble {
            Text(trouble).foregroundColor(.orange)
          } else if progress.opened {
            ProgressView().controlSize(.small)
            Text("The code's copied, ready to paste. Waiting for Twitch…").foregroundColor(.secondary)
          } else {
            Text("Or enter the code at twitch.tv/activate on any device.").foregroundColor(.secondary)
          }
        }
        .font(.footnote).multilineTextAlignment(.center).frame(minHeight: 20)
      }
      .controlSize(.large)
    }
    .frame(maxWidth: 360)
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .task(id: attempt) { await run() }
    // Back from the browser: probably approved there, so Twitch is asked now rather than at its next turn.
    // (A Mac app in front again: AppKit says so.)
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in progress.cameBack() }
    .onReceive(NotificationCenter.default.publisher(for: Notification.Name("NSApplicationDidBecomeActiveNotification"))) { _ in progress.cameBack() }
  }

  private func run() async {
    let progress = progress, http = Self.http
    progress.show(nil)
    do {
      let session = try await TwitchDeviceLogin.signIn(http: http, hurry: { await progress.isBack() }) { step in
        switch step {
        case .enter(let fresh): await progress.show(fresh)
        case .trouble(let message): await progress.say(message)
        }
      }
      if let session {
        await TwitchAccount.shared.signIn(session)
        done()
      } else if progress.opened, let code = progress.code {
        // Closed after Twitch was opened: if it was approved there, that counts.
        Task {
          guard let session = await TwitchDeviceLogin.approved(code, http: http), TwitchAccount.shared.session == nil else { return }
          await TwitchAccount.shared.signIn(session)
        }
      }
    } catch {
      progress.turnDown(error.plain)
    }
  }

  private static var http: HTTPClient {
    #if DEBUG
      if let sample = SampleSignIn.shared { return sample }
    #endif
    return URLSessionHTTPClient(timeout: 15)
  }
}

/// Where signing in with a code has got to.
@MainActor
private final class CodeProgress: ObservableObject {
  @Published private(set) var code: TwitchDeviceLogin.Code?
  @Published private(set) var trouble: String?
  @Published private(set) var turnedDown = false
  /// Twitch's page was opened for this code.
  @Published var opened = false
  private var back = false

  /// A code to enter (nil: one's on its way).
  func show(_ code: TwitchDeviceLogin.Code?) { (self.code, trouble, turnedDown, opened, back) = (code, nil, false, false, false) }
  func say(_ trouble: String) { self.trouble = trouble }
  func turnDown(_ reason: String) { (code, trouble, turnedDown) = (nil, reason, true) }

  func cameBack() { if opened { back = true } }

  /// Just back from the browser (said once).
  func isBack() -> Bool {
    defer { back = false }
    return back
  }
}

struct TwitchLoginWebView: UIViewRepresentable {
  var found: (_ token: String, _ deviceID: String?) -> Void

  func makeCoordinator() -> Coordinator { Coordinator(found: found) }

  func makeUIView(context: Context) -> WKWebView {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .default()
    let view = WKWebView(frame: .zero, configuration: configuration)
    view.customUserAgent = Browser.userAgent  // the full website, not "open the app"
    view.navigationDelegate = context.coordinator
    context.coordinator.webView = view
    view.load(URLRequest(url: URL(string: "https://www.twitch.tv/login")!))
    context.coordinator.startPolling()
    return view
  }

  func updateUIView(_ view: WKWebView, context: Context) {}

  static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
    coordinator.stopPolling()
  }

  final class Coordinator: NSObject, WKNavigationDelegate {
    weak var webView: WKWebView?
    let found: (String, String?) -> Void
    private var timer: Timer?
    private var reported = false

    init(found: @escaping (String, String?) -> Void) { self.found = found }

    func startPolling() {
      timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.check() }
    }

    func stopPolling() {
      timer?.invalidate()
      timer = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { check() }

    private func check() {
      guard !reported, let store = webView?.configuration.websiteDataStore.httpCookieStore else { return }
      store.getAllCookies { [weak self] cookies in
        guard let self, !self.reported else { return }
        let twitch = cookies.filter { $0.domain.hasSuffix("twitch.tv") }
        guard let token = twitch.first(where: { $0.name == "auth-token" })?.value, !token.isEmpty else { return }
        self.reported = true
        self.stopPolling()
        let deviceID = twitch.first(where: { $0.name == "unique_id" })?.value
        DispatchQueue.main.async { self.found(token, deviceID) }
      }
    }
  }
}
