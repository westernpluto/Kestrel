import ImageIO
import SwiftUI
import UIKit

/// Loads, decodes (including animated GIF/WebP/APNG) and caches images: avatars, thumbnails,
/// emotes, badges.
///
/// Busy chat asks for dozens of emotes at once, many of them animated (every frame decoded up
/// front, so all copies on screen can share them). Decoding runs a few at a time, and an animated
/// picture's first frame is handed out straight away while the rest decode at lower priority: every
/// emote shows up quickly and starts moving a moment later, instead of all of them waiting on the
/// biggest animations.
final class ImagePipeline: @unchecked Sendable {
  static let shared = ImagePipeline()

  private let cache = NSCache<NSString, UIImage>()
  private let lock = NSLock()
  private var waiting: [String: [(id: Int, completion: (UIImage?) -> Void)]] = [:]
  private var nextWaiter = 0
  /// Cached as a first frame, with the whole animation still decoding.
  private var upgrading: Set<String> = []
  private var failuresLogged: Set<String> = []
  /// When each host's connection was last kept warm (see `keepWarm`).
  private var warmedAt: [String: Date] = [:]
  /// Stills and first frames: what's on screen waits for these. Newest first: in busy chat,
  /// pictures for messages already scrolled away queued ahead of the ones just arriving (first in,
  /// first out), and the emotes in view could wait for seconds or not show before they'd gone.
  private var decodeStack: [(key: String, job: () -> Void)] = []
  private var decoding = 0
  private let decoders = max(2, ProcessInfo.processInfo.activeProcessorCount - 2)

  private func scheduleDecode(key: String, _ job: @escaping () -> Void) {
    lock.lock()
    // (None is ever dropped: one dropped while a picture on screen waited for it left that emote
    // blank for good. Newest first is enough to keep what's arriving in front.)
    decodeStack.append((key, job))
    lock.unlock()
    runDecodes()
  }

  private func runDecodes() {
    lock.lock()
    var jobs: [() -> Void] = []
    while decoding < decoders, let next = decodeStack.popLast() {
      decoding += 1
      jobs.append(next.job)
    }
    lock.unlock()
    for job in jobs {
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        job()
        guard let self else { return }
        self.lock.lock()
        self.decoding -= 1
        self.lock.unlock()
        self.runDecodes()
      }
    }
  }
  /// Whole animations, on their own two threads: opening the emote picker on a channel with
  /// hundreds of animated emotes used to fill every decoding thread with long animations, and the
  /// first frames of the emotes in view queued up behind them.
  private let animationQueue: OperationQueue = {
    let queue = OperationQueue()
    queue.name = "kestrel.images.animations"
    queue.qualityOfService = .utility
    queue.maxConcurrentOperationCount = 3
    return queue
  }()
  private let session: URLSession = {
    let configuration = URLSessionConfiguration.default
    configuration.urlCache = URLCache(memoryCapacity: 24 << 20, diskCapacity: 250 << 20)
    configuration.requestCachePolicy = .useProtocolCachePolicy
    configuration.httpMaximumConnectionsPerHost = 16
    configuration.timeoutIntervalForRequest = 20
    configuration.httpAdditionalHeaders = [
      "User-Agent": Browser.userAgent,
      "Accept": "image/webp,image/apng,image/png,image/gif,image/jpeg,image/*;q=0.8,*/*;q=0.5",
    ]
    return URLSession(configuration: configuration)
  }()

  init() {
    cache.totalCostLimit = Self.memoryShare(1.0 / 24, floor: 96, ceiling: 384)
  }

  /// A share of this device's memory, in bytes (megabytes floor and ceiling): decoded emotes are
  /// kept by how much the phone has (a fixed 256 MB was a lot on a 4 GB phone and little on 12).
  /// iOS still empties the caches itself when memory runs short.
  static func memoryShare(_ share: Double, floor: Int, ceiling: Int) -> Int {
    let bytes = Int(Double(ProcessInfo.processInfo.physicalMemory) * share)
    return min(ceiling << 20, max(floor << 20, bytes))
  }

  private static func key(_ url: URL, _ maxPixels: CGFloat?) -> String {
    maxPixels.map { "\(url.absoluteString)#\(Int($0))" } ?? url.absoluteString
  }

  /// The picture if it's in memory (for an animation still decoding: its first frame).
  func cached(_ url: URL, maxPixels: CGFloat? = nil) -> UIImage? {
    cache.object(forKey: Self.key(url, maxPixels) as NSString)
  }

  /// A picture's first frame, decoded ahead while chat was quiet (see `prefetch`): shown at once
  /// when the emote first appears, while the whole picture is decoded.
  func still(_ url: URL, maxPixels: CGFloat? = nil) -> UIImage? {
    stills.object(forKey: Self.key(url, maxPixels) as NSString)
  }

  private let stills: NSCache<NSString, UIImage> = {
    let cache = NSCache<NSString, UIImage>()
    cache.totalCostLimit = ImagePipeline.memoryShare(1.0 / 128, floor: 24, ceiling: 96)
    return cache
  }()
  /// First frames decoded ahead, one at a time, at background priority.
  private let stillQueue = DispatchQueue(label: "kestrel.images.stills", qos: .utility)

  /// A picture's first frame, fetched (from the disk cache when it's there) and decoded alone:
  /// for the emote picker, where a channel can have well over a thousand. Cancelled with the task
  /// (a cell scrolled past stops asking), so scrolling fast doesn't leave hundreds of downloads and
  /// whole-animation decodes queued ahead of the cells in view, as it did.
  func stillImage(_ url: URL, maxPixels: CGFloat) async -> UIImage? {
    if let full = cached(url, maxPixels: maxPixels) { return full.images?.first ?? full }
    if let still = still(url, maxPixels: maxPixels) { return still }
    // (7TV: its still picture, a couple of kilobytes, not the whole animation.)
    var data: Data?
    for address in [Self.sevenTVStill(url), url].compactMap({ $0 }) {
      var request = URLRequest(url: address)
      request.cachePolicy = .returnCacheDataElseLoad
      if let (body, response) = try? await session.data(for: request), ((response as? HTTPURLResponse)?.statusCode ?? 0) == 200 {
        data = body
        break
      }
      if Task.isCancelled { return nil }
    }
    guard let data, !Task.isCancelled else { return nil }
    let key = Self.key(url, maxPixels)
    let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
      guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
        let frame = Self.frame(source, 0, maxPixels: maxPixels)
      else { return nil }
      return UIImage(cgImage: frame, scale: 2, orientation: .up)
    }.value
    if let image { stills.setObject(image, forKey: key as NSString, cost: Self.cost(image)) }
    return image
  }

  /// Only the first frame is in memory so far; `load` hands out the whole animation when it's ready.
  func isUpgrading(_ url: URL, maxPixels: CGFloat? = nil) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return upgrading.contains(Self.key(url, maxPixels))
  }

  func clear() {
    cache.removeAllObjects()
    session.configuration.urlCache?.removeAllCachedResponses()
    lock.lock()
    failuresLogged = []
    lock.unlock()
  }

  /// Fetches a picture into the disk cache only (no decoding), so it shows at once when it's
  /// wanted: for the emote picker's channel emotes. A few at a time, on a connection of their own:
  /// hundreds queued at once on the pictures' own connection made the emotes in view wait behind
  /// them (7TV takes up to a second or more to answer each), which is slower than not fetching
  /// ahead at all.
  /// Keeps the pictures' connection to a host open (a tiny request now and then): chat's first new
  /// emote after a quiet spell waited for a fresh secure connection to 7TV on top of 7TV's own slow
  /// answer, which made emotes drag in slow chats.
  func keepWarm(_ url: URL) {
    // (Once a host in a while, whoever asks: every chat open asked for the same hosts, six times
    // over in multi-view.)
    let host = url.host ?? ""
    lock.lock()
    let recent = warmedAt[host].map { Date().timeIntervalSince($0) < 30 } ?? false
    if !recent { warmedAt[host] = Date() }
    lock.unlock()
    guard !recent else { return }
    var request = URLRequest(url: url)
    request.httpMethod = "HEAD"
    request.cachePolicy = .reloadIgnoringLocalCacheData
    session.dataTask(with: request) { _, _, _ in }.resume()
  }

  /// - Parameter stillPixels: also decode its first frame at this size ahead (see `still`).
  func prefetch(_ url: URL, stillPixels: CGFloat? = nil) {
    lock.lock()
    if let stillPixels { stillSizes[url] = stillPixels }
    prefetchQueue.append(url)
    lock.unlock()
    runPrefetches()
  }

  /// How many pictures are fetched ahead at once (the iPhone app sets it by the connection; the
  /// Apple TV app, which shares this file, keeps three).
  nonisolated(unsafe) static var prefetchLimit: @Sendable () -> Int = { 3 }

  private var prefetchQueue: [URL] = []
  private var stillSizes: [URL: CGFloat] = [:]
  private var prefetching = 0
  private lazy var prefetchSession: URLSession = {
    let configuration = URLSessionConfiguration.default
    // (The same disk cache as the pictures' own session: what's fetched here is found there.)
    configuration.urlCache = session.configuration.urlCache
    configuration.requestCachePolicy = .returnCacheDataElseLoad
    configuration.timeoutIntervalForRequest = 20
    configuration.httpAdditionalHeaders = session.configuration.httpAdditionalHeaders
    return URLSession(configuration: configuration)
  }()

  private func runPrefetches() {
    lock.lock()
    var next: [URL] = []
    // More at once on Wi-Fi (HTTP/2 carries them over one connection; 7TV's take up to a second
    // each to start coming, and three at a time took most of a minute for a channel's few
    // hundred), fewer on cellular or Low Data Mode, where the stream comes first.
    let limit = Self.prefetchLimit()
    while prefetching < limit, !prefetchQueue.isEmpty {
      prefetching += 1
      next.append(prefetchQueue.removeFirst())
    }
    lock.unlock()
    for url in next {
      // (7TV: only its still picture, a couple of kilobytes; the whole animation comes when it's
      // shown. Fetching xQc's 300 emotes ahead whole was some 15 MB, slowly, beside chat's own.)
      let address = Self.sevenTVStill(url) ?? url
      let task = prefetchSession.dataTask(with: address) { [weak self] data, response, _ in
        guard let self else { return }
        self.lock.lock()
        self.prefetching -= 1
        let pixels = self.stillSizes.removeValue(forKey: url)
        self.lock.unlock()
        self.runPrefetches()
        // Its first frame decoded ahead, so the emote's first showing doesn't wait for decoding
        // (only the frame: whole animations for hundreds of emotes would be far too much memory).
        if let pixels, let data, ((response as? HTTPURLResponse)?.statusCode ?? 0) == 200 {
          self.stillQueue.async {
            let key = Self.key(url, pixels)
            guard self.cache.object(forKey: key as NSString) == nil, self.stills.object(forKey: key as NSString) == nil,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let frame = Self.frame(source, 0, maxPixels: pixels)
            else { return }
            let image = UIImage(cgImage: frame, scale: 2, orientation: .up)
            self.stills.setObject(image, forKey: key as NSString, cost: Self.cost(image))
          }
        }
      }
      task.priority = URLSessionTask.lowPriority
      task.resume()
    }
  }

  /// - Parameters:
  ///   - maxPixels: downsample so the longer side is at most this many pixels.
  ///   - fallback: tried when `url` fails (e.g. the original size of a resized Twitch image).
  ///   - completion: called on the main queue, or straight away when it's in memory. For an
  ///     animated picture it can be called twice: with the first frame, then the animation.
  /// - Returns: a ticket to `cancel` the wait with (nil when it was in memory and handed out).
  @discardableResult
  func load(_ url: URL, maxPixels: CGFloat? = nil, fallback: URL? = nil, completion: @escaping (UIImage?) -> Void) -> Int? {
    let key = Self.key(url, maxPixels)
    lock.lock()
    let image = cache.object(forKey: key as NSString)
    if let image, !upgrading.contains(key) {
      lock.unlock()
      completion(image)
      return nil
    }
    nextWaiter += 1
    let id = nextWaiter
    if waiting[key] != nil {
      waiting[key]?.append((id, completion))
      lock.unlock()
      if let image { completion(image) }
      return id
    }
    waiting[key] = [(id, completion)]
    // Still coming from before (asked for, then not wanted for a moment: see `cancel`): this wait
    // joins it rather than starting it over.
    if running[key] != nil {
      lock.unlock()
      return id
    }
    lock.unlock()
    // (Off the main thread: whether it's on disk is a look at the disk cache.)
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self else { return }
      let (target, onDisk) = self.smaller(url)
      // A 7TV emote not on disk: its still picture (a couple of kilobytes) asked for at once, and
      // up in a moment; the animation follows. 7TV sends some 14 KB a second all told (BTTV, about
      // 2 MB): a 50 KB animation took seconds, a 300 KB one most of a minute.
      if !onDisk, let still = Self.sevenTVStill(url) {
        self.stillMeanwhile(still, maxPixels: maxPixels, key: key)
      }
      self.fetch(target, maxPixels: maxPixels, fallback: fallback, attempt: 1, key: key)
    }
    return id
  }

  /// No longer wanted by whoever asked (its chat message scrolled away, its cell was reused):
  /// once nobody wants a picture, its download is called off, or never started. In xQc's chat,
  /// downloads for messages long gone kept going, hundreds at once on 7TV's slow connection, and
  /// the emotes on screen crawled in behind them, or timed out and showed as words.
  func cancel(_ ticket: Int, _ url: URL, maxPixels: CGFloat? = nil) {
    let key = Self.key(url, maxPixels)
    lock.lock()
    waiting[key]?.removeAll { $0.id == ticket }
    var task: URLSessionTask?
    if waiting[key]?.isEmpty == true {
      waiting[key] = nil
      upgrading.remove(key)
      // Not started yet: never started. Already coming: left to finish into the cache (a few per
      // host at most, so they don't pile up). Called off part-way, an emote whose row was redrawn
      // (the keyboard coming up, rotating, a busy chat reusing rows) was asked for again from the
      // start a moment later, and a big animation over 7TV's slow connection could be restarted
      // again and again and never show.
      if let index = queued.firstIndex(where: { $0.key == key }) {
        task = queued.remove(at: index).task
      }
    }
    lock.unlock()
    task?.cancel()
  }

  // MARK: Downloads of small pictures, newest first, a few at a time
  //
  // Emotes and badges: what's just been asked for (the newest chat messages) first, and only so
  // many at once, so each comes quickly instead of all of them sharing the connection and
  // crawling. Waiting here, nothing times out.

  private var queued: [(key: String, task: URLSessionTask, host: String, at: Date)] = []
  private var running: [String: (task: URLSessionTask, host: String)] = [:]
  /// For each host (7TV's slowness doesn't hold up BTTV's, FFZ's or Twitch's pictures). Few: 7TV's
  /// whole connection is slow, so more at once only makes each slower; its stills don't wait here.
  private static let downloadsAtOnce = 5
  /// Waited this long: next, however much newer has come since (in fast chat, newer emotes kept
  /// coming, and the strip's icons under the emote picker never did).
  private static let longWait: TimeInterval = 8

  private func enqueue(_ task: URLSessionTask, key: String, host: String) {
    lock.lock()
    queued.append((key, task, host, Date()))
    lock.unlock()
    startDownloads()
  }

  private func startDownloads() {
    lock.lock()
    var next: [URLSessionTask] = []
    var busy: [String: Int] = [:]
    for item in running.values { busy[item.host, default: 0] += 1 }
    let now = Date()
    // Newest first, but one that's waited long goes ahead; each host up to its share.
    while true {
      let free = { (host: String) in busy[host, default: 0] < Self.downloadsAtOnce }
      let index =
        queued.indices.first { free(queued[$0].host) && now.timeIntervalSince(queued[$0].at) > Self.longWait }
        ?? queued.indices.last { free(queued[$0].host) }
      guard let index else { break }
      let item = queued.remove(at: index)
      // (Its key may already be downloading, from an earlier format or retry: started anyway, the
      // last one wins the slot.)
      running[item.key] = (item.task, item.host)
      busy[item.host, default: 0] += 1
      next.append(item.task)
    }
    lock.unlock()
    next.forEach { $0.resume() }
  }

  /// A download ended (came, failed or called off): the next one starts.
  private func downloadEnded(_ key: String, _ task: URLSessionTask) {
    lock.lock()
    if running[key]?.task === task { running[key] = nil }
    lock.unlock()
    startDownloads()
  }

  // MARK: 7TV's emotes, smaller
  //
  // 7TV sends each emote slowly (a 220 KB animation took 16 s to come on a test, a few kilobytes
  // a second), and xQc's 969 emotes, 667 of them animated, are 50 KB each in the middle and over
  // 300 KB for the biggest tenth as WebP: busy chat sat on blanks. The same animation as AVIF is
  // about a quarter of the size, and every emote has a still picture of a couple of kilobytes.

  /// AVIF is read here (iOS 17 and later, until one fails to decode a few times). Remembered for
  /// this version of iOS: a device that can't read them had a few emotes fetched twice, slowly,
  /// at every launch, finding out again.
  private var avifFailures =
    UserDefaults.standard.string(forKey: ImagePipeline.avifUnreadableKey) == UIDevice.current.systemVersion ? 3 : 0
  private static let avifUnreadableKey = "images.avifUnreadableOn"
  private var avifReadable: Bool {
    guard #available(iOS 17, tvOS 17, *) else { return false }
    lock.lock()
    defer { lock.unlock() }
    return avifFailures < 3
  }

  /// What's fetched for a 7TV emote: as AVIF, unless the WebP is on disk already; and whether
  /// what's fetched is on disk. (Each look at the disk cache reads the file: one or two, not
  /// three, for each emote.) Other pictures: as they are (not looked up).
  private func smaller(_ url: URL) -> (URL, onDisk: Bool) {
    guard url.host == "cdn.7tv.app", !url.lastPathComponent.contains("static"), let cache = session.configuration.urlCache else {
      return (url, true)
    }
    if cache.cachedResponse(for: URLRequest(url: url)) != nil { return (url, true) }
    guard url.pathExtension == "webp", avifReadable else { return (url, false) }
    let avif = url.deletingPathExtension().appendingPathExtension("avif")
    return (avif, cache.cachedResponse(for: URLRequest(url: avif)) != nil)
  }

  /// A 7TV emote's still picture (its first frame on its own).
  static func sevenTVStill(_ url: URL) -> URL? {
    guard url.host == "cdn.7tv.app", ["webp", "avif", "gif"].contains(url.pathExtension),
      !url.lastPathComponent.contains("static")
    else { return nil }
    let name = url.deletingPathExtension().lastPathComponent
    return url.deletingLastPathComponent().appendingPathComponent("\(name)_static.webp")
  }

  /// The still picture, if the emote is still being waited for and nothing of it is shown yet.
  private func stillMeanwhile(_ still: URL, maxPixels: CGFloat?, key: String) {
    lock.lock()
    let wanted = waiting[key] != nil && cache.object(forKey: key as NSString) == nil
    lock.unlock()
    guard wanted else { return }
    var request = URLRequest(url: still)
    request.cachePolicy = .returnCacheDataElseLoad
    let task = session.dataTask(with: request) { [weak self] data, response, _ in
      guard let self, let data, ((response as? HTTPURLResponse)?.statusCode ?? 0) == 200,
        let image = Self.decode(data, maxPixels: maxPixels)
      else { return }
      self.lock.lock()
      let stillWanted = self.waiting[key] != nil && self.cache.object(forKey: key as NSString) == nil
      self.lock.unlock()
      if stillWanted { self.deliver(key, image, final: false) }
    }
    task.priority = URLSessionTask.highPriority
    task.resume()
  }

  /// An animated AVIF ("avis" among its brands, in the file's first box).
  static func isAVIFSequence(_ data: Data) -> Bool {
    guard data.count >= 16 else { return false }
    let head = [UInt8](data.prefix(min(data.count, 64)))
    guard head[4] == UInt8(ascii: "f"), head[5] == UInt8(ascii: "t"), head[6] == UInt8(ascii: "y"), head[7] == UInt8(ascii: "p") else {
      return false
    }
    let size = min(head.count, Int(head[0]) << 24 | Int(head[1]) << 16 | Int(head[2]) << 8 | Int(head[3]))
    let brand = Array("avis".utf8)
    var i = 8
    while i + 4 <= size {
      if Array(head[i..<(i + 4)]) == brand { return true }
      i += 4
    }
    return false
  }

  /// An AVIF that couldn't be read: noted (after a few, 7TV's WebP is fetched from the start).
  private func noteAVIFFailure(_ url: URL) {
    guard url.pathExtension == "avif" else { return }
    lock.lock()
    avifFailures += 1
    let count = avifFailures
    lock.unlock()
    if count == 3 {
      ActivityLog.shared.add("Images: this device couldn't read 7TV's AVIF emotes; using WebP")
      UserDefaults.standard.set(UIDevice.current.systemVersion, forKey: Self.avifUnreadableKey)
    }
  }

  /// Hands a picture to everyone waiting for it: `final` ends the wait (else it's a first frame,
  /// with the whole animation to come).
  /// Pictures that couldn't be had at all (every retry and format tried): chat shows the emote's
  /// name in their place rather than a blank.
  private var failedKeys: Set<String> = []

  func hasFailed(_ url: URL, maxPixels: CGFloat? = nil) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return failedKeys.contains(Self.key(url, maxPixels))
  }

  private func deliver(_ key: String, _ image: UIImage?, final: Bool, permanent: Bool = true) {
    lock.lock()
    if final, permanent, image == nil, cache.object(forKey: key as NSString) == nil { failedKeys.insert(key) }
    if image != nil { failedKeys.remove(key) }
    var picture = image
    if let image {
      cache.setObject(image, forKey: key as NSString, cost: Self.cost(image))
    } else if final {
      // The animation didn't decode: keep the first frame if there is one.
      picture = cache.object(forKey: key as NSString)
    }
    let callbacks: [(UIImage?) -> Void]
    if final {
      callbacks = (waiting.removeValue(forKey: key) ?? []).map(\.completion)
      upgrading.remove(key)
    } else {
      callbacks = (waiting[key] ?? []).map(\.completion)
      if waiting[key] != nil { upgrading.insert(key) }
    }
    lock.unlock()
    DispatchQueue.main.async { callbacks.forEach { $0(picture) } }
  }

  /// An emote's or badge's picture never changes for the same address: the copy on disk is used
  /// however old. (Twitch's and FFZ's say to check again after a day, and then every emote waited
  /// on a round trip to be told it hadn't changed, the first time it showed each day.)
  static func isUnchanging(_ url: URL) -> Bool {
    switch url.host {
    case "cdn.7tv.app", "cdn.betterttv.net", "cdn.frankerfacez.com": return true
    case "static-cdn.jtvnw.net": return url.path.hasPrefix("/emoticons/") || url.path.hasPrefix("/badges/")
    default: return false
    }
  }

  private func fetch(_ url: URL, maxPixels: CGFloat?, fallback: URL?, attempt: Int, key: String) {
    // (Nobody wants it any more: not fetched, nor tried again.)
    lock.lock()
    let wanted = waiting[key] != nil
    lock.unlock()
    guard wanted else { return }
    let small = (maxPixels ?? .infinity) <= 160
    var request = URLRequest(url: url)
    if Self.isUnchanging(url) { request.cachePolicy = .returnCacheDataElseLoad }
    // (Set before the task starts, read once it ends: the slot it held in the queue.)
    let made = MadeTask()
    let task = session.dataTask(with: request) { [weak self] data, response, error in
      guard let self else { return }
      if small, let started = made.task { self.downloadEnded(key, started) }
      if (error as? URLError)?.code == .cancelled { return }
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      if let data, (200..<300).contains(status) {
        self.decode(data, maxPixels: maxPixels, key: key, url: url, mimeType: response?.mimeType)
        return
      }
      // Network trouble (a timeout while six streams' video fills the connection, say): tried again
      // a few times, waiting longer each time (once wasn't enough in multi-view, and the emote
      // stayed blank); then the fallback address.
      if status == 0 || status >= 500 || status == 429, attempt < 5 {
        let wait = min(8, 0.8 * pow(2, Double(attempt - 1)))
        DispatchQueue.global().asyncAfter(deadline: .now() + wait) {
          self.fetch(url, maxPixels: maxPixels, fallback: fallback, attempt: attempt + 1, key: key)
        }
        return
      }
      if let fallback, fallback != url {
        self.fetch(fallback, maxPixels: maxPixels, fallback: nil, attempt: 1, key: key)
        return
      }
      if let other = Self.otherFormat(url) {
        self.fetch(other, maxPixels: maxPixels, fallback: nil, attempt: 1, key: key)
        return
      }
      self.logFailure(url, status == 0 ? (error?.localizedDescription ?? "no response") : "HTTP \(status)")
      // (The network giving up isn't the picture missing: blank for now, asked for again the next
      // time it shows, not its name for the rest of the session.)
      self.deliver(key, nil, final: true, permanent: status != 0 && status != 429 && status < 500)
    }
    made.task = task
    // Small pictures (emotes, badges) first: they're what chat is waiting on.
    if small {
      task.priority = URLSessionTask.highPriority
      enqueue(task, key: key, host: url.host ?? "")
    } else {
      task.resume()
    }
  }

  private func decode(_ data: Data, maxPixels: CGFloat?, key: String, url: URL, mimeType: String?) {
    scheduleDecode(key: key) { [weak self] in
      guard let self else { return }
      // An animated AVIF read as one picture (a system that can't play them): the WebP instead,
      // rather than an emote that stopped moving.
      if url.pathExtension == "avif", Self.isAVIFSequence(data),
        CGImageSourceCreateWithData(data as CFData, nil).map({ CGImageSourceGetCount($0) }) ?? 0 <= 1,
        let other = Self.otherFormat(url)
      {
        self.noteAVIFFailure(url)
        self.fetch(other, maxPixels: maxPixels, fallback: nil, attempt: 1, key: key)
        return
      }
      guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
        CGImageSourceGetCount(source) > 1
      else {
        let image = Self.decode(data, maxPixels: maxPixels)
        if image == nil { self.noteAVIFFailure(url) }
        if image == nil, let other = Self.otherFormat(url) {
          // (A WebP this iPhone can't read: the same emote as a GIF or PNG.)
          self.fetch(other, maxPixels: maxPixels, fallback: nil, attempt: 1, key: key)
          return
        }
        if image == nil { self.logFailure(url, "couldn't decode \(data.count) bytes (\(mimeType ?? "?"))") }
        self.deliver(key, image, final: true)
        return
      }
      // Animated: its first frame now, the whole animation once the frames are decoded.
      if let frame = Self.frame(source, 0, maxPixels: maxPixels) {
        self.deliver(key, UIImage(cgImage: frame, scale: 2, orientation: .up), final: false)
      }
      let rest = BlockOperation { [weak self] in
        guard let self else { return }
        let animation = Self.decode(data, maxPixels: maxPixels)
        if animation == nil { self.noteAVIFFailure(url) }
        // (An AVIF whose animation couldn't be read: the WebP, though its first frame is up.)
        if animation == nil, self.cached(url, maxPixels: maxPixels) == nil || url.pathExtension == "avif", let other = Self.otherFormat(url) {
          self.fetch(other, maxPixels: maxPixels, fallback: nil, attempt: 1, key: key)
          return
        }
        self.deliver(key, animation, final: true)
      }
      self.animationQueue.addOperation(rest)
    }
  }

  /// One activity-log line per host, so a broken image source is visible without flooding.
  /// The same emote in another format, when one didn't come or couldn't be read: 7TV has each as
  /// WebP, GIF (animated ones) and PNG; BTTV's address without a format gives its original.
  static func otherFormat(_ url: URL) -> URL? {
    let address = url.absoluteString
    if url.host == "cdn.7tv.app" {
      if address.hasSuffix(".avif") { return URL(string: String(address.dropLast(5)) + ".webp") }
      if address.hasSuffix(".webp") { return URL(string: String(address.dropLast(5)) + ".gif") }
      if address.hasSuffix(".gif") { return URL(string: String(address.dropLast(4)) + ".png") }
    }
    if url.host == "cdn.betterttv.net", address.hasSuffix(".webp") { return URL(string: String(address.dropLast(5))) }
    return nil
  }

  /// Every picture that couldn't be shown, with why (up to 40 a session: one per host hid all but
  /// the first).
  private func logFailure(_ url: URL, _ reason: String) {
    lock.lock()
    let first = failuresLogged.count < 40 && failuresLogged.insert(url.absoluteString).inserted
    lock.unlock()
    if first { ActivityLog.shared.add("Image didn't load: \(reason) (\(url.absoluteString))") }
  }

  private static func cost(_ image: UIImage) -> Int {
    let frames = Set((image.images ?? [image]).map(ObjectIdentifier.init)).count
    return Int(image.size.width * image.size.height * image.scale * image.scale * 4) * max(1, frames)
  }

  private static func thumbnailOptions(_ maxPixels: CGFloat?) -> CFDictionary {
    [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixels ?? 2048,
    ] as CFDictionary
  }

  private static func frame(_ source: CGImageSource, _ index: Int, maxPixels: CGFloat?) -> CGImage? {
    CGImageSourceCreateThumbnailAtIndex(source, index, thumbnailOptions(maxPixels))
      ?? CGImageSourceCreateImageAtIndex(source, index, nil)
  }

  /// Decodes still and animated images with ImageIO.
  static func decode(_ data: Data, maxPixels: CGFloat?) -> UIImage? {
    // (Cached while it's worked through: each frame of an animation builds on the one before.)
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: true] as CFDictionary) else {
      return UIImage(data: data)
    }
    let count = CGImageSourceGetCount(source)
    guard count > 1 else {
      return frame(source, 0, maxPixels: maxPixels).map { UIImage(cgImage: $0, scale: 2, orientation: .up) } ?? UIImage(data: data)
    }
    // Animated: lay frames on a 20 ms grid so each keeps its own delay. Long animations keep
    // every second (or third…) frame, holding each for the ones skipped: at emote size that
    // looks the same and decodes several times faster.
    let limit = min(count, 400)
    // (At most 60 different frames: each is a whole picture in memory, and busy chat's animated
    // emotes pushed each other out of the cache, to be fetched and decoded again and again.)
    let step = max(1, Int((Double(limit) / 60).rounded(.up)))
    var frames: [UIImage] = []
    var total: Double = 0
    // Frames decoded in order, at full size, and scaled down here: an animated WebP (most 7TV and
    // BTTV emotes) stores each frame as a change to the one before, and asking ImageIO for a
    // scaled copy of each frame made it decode the animation again from the start for every one,
    // which slowed long animations to a crawl in busy chat. In order, each frame builds on the
    // last.
    let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
    for index in stride(from: 0, to: limit, by: step) {
      guard let full = CGImageSourceCreateImageAtIndex(source, index, options) else { continue }
      let image = scaled(full, maxPixels: maxPixels)
      var delay = 0.0
      for skipped in index..<min(index + step, limit) { delay += frameDelay(source, skipped) }
      total += delay
      let still = UIImage(cgImage: image, scale: 2, orientation: .up)
      for _ in 0..<min(max(1, Int((delay / 0.02).rounded())), max(1, 1501 - frames.count)) { frames.append(still) }
      if frames.count > 1500 { break }
    }
    guard !frames.isEmpty else { return UIImage(data: data) }
    return UIImage.animatedImage(with: frames, duration: total > 0 ? total : Double(frames.count) * 0.05)
  }

  /// A frame no bigger than `maxPixels` on its longer side (as is if it already fits).
  private static func scaled(_ image: CGImage, maxPixels: CGFloat?) -> CGImage {
    guard let maxPixels, CGFloat(max(image.width, image.height)) > maxPixels else { return image }
    let scale = maxPixels / CGFloat(max(image.width, image.height))
    let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
    let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return image }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage() ?? image
  }

  private static func frameDelay(_ source: CGImageSource, _ index: Int) -> Double {
    guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else { return 0.1 }
    let dictionaries: [(CFString, CFString, CFString)] = [
      (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
      (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
      ("{WebP}" as CFString, "UnclampedDelayTime" as CFString, "DelayTime" as CFString),
      // (AVIF: 7TV's emotes are fetched as AVIF now; without its timings every frame was held
      // 0.1 s, and a 30-frames-a-second emote played at a third of its speed.)
      (kCGImagePropertyAVISDictionary, "UnclampedDelayTime" as CFString, "DelayTime" as CFString),
      (kCGImagePropertyHEICSDictionary, kCGImagePropertyHEICSUnclampedDelayTime, kCGImagePropertyHEICSDelayTime),
    ]
    for (dictionaryKey, unclamped, clamped) in dictionaries {
      guard let dictionary = properties[dictionaryKey] as? [CFString: Any] else { continue }
      let value = (dictionary[unclamped] as? NSNumber)?.doubleValue ?? (dictionary[clamped] as? NSNumber)?.doubleValue ?? 0.1
      // Browsers treat tiny delays as 100 ms; a long one is kept to 5 s (each 20 ms of it is a
      // frame here: an emote asking for minutes built millions of them and froze chat).
      return value < 0.02 || !value.isFinite ? 0.1 : min(value, 5)
    }
    return 0.1
  }
}

/// UIImageView-backed image for SwiftUI (so animated images play). It never takes touches: a
/// picture inside a button used to swallow the tap, so only the badges on it opened anything.
struct CachedImage: View {
  let url: URL?
  var maxPixels: CGFloat? = nil
  var fallback: URL? = nil
  var contentMode: UIView.ContentMode = .scaleAspectFill
  var placeholder: UIColor? = UIColor(white: 0.14, alpha: 1)

  var body: some View {
    CachedImageView(url: url, maxPixels: maxPixels, fallback: fallback, contentMode: contentMode, placeholder: placeholder)
      .allowsHitTesting(false)
  }
}

struct CachedImageView: UIViewRepresentable {
  let url: URL?
  var maxPixels: CGFloat? = nil
  var fallback: URL? = nil
  var contentMode: UIView.ContentMode = .scaleAspectFill
  var placeholder: UIColor? = UIColor(white: 0.14, alpha: 1)

  func makeUIView(context: Context) -> LoadingImageView {
    let view = LoadingImageView()
    view.isUserInteractionEnabled = false
    view.contentMode = contentMode
    view.clipsToBounds = true
    view.backgroundColor = placeholder
    for axis in [NSLayoutConstraint.Axis.horizontal, .vertical] {
      view.setContentHuggingPriority(.defaultLow, for: axis)
      view.setContentCompressionResistancePriority(.defaultLow, for: axis)
    }
    return view
  }

  func updateUIView(_ view: LoadingImageView, context: Context) {
    view.contentMode = contentMode
    view.load(url, maxPixels: maxPixels, fallback: fallback)
  }
}

final class LoadingImageView: UIImageView {
  private var current: URL?
  /// An animated picture plays on this layer, driven by Core Animation itself: UIImageView only
  /// started an animated image if animations happened to be on when it was set, which they
  /// weren't for chat rows added in a burst, so in busy chats emotes often sat still.
  private var framesLayer: CALayer?
  private var animatedPicture: UIImage?
  private static let framesKey = "kestrel.frames"

  override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric) }

  override var contentMode: UIView.ContentMode {
    didSet { framesLayer?.contentsGravity = Self.gravity(contentMode) }
  }

  /// What this view is waiting for (called off when it wants something else, or goes).
  private var ticket: (id: Int, url: URL, maxPixels: CGFloat?)?

  private func callOff() {
    guard let ticket else { return }
    self.ticket = nil
    ImagePipeline.shared.cancel(ticket.id, ticket.url, maxPixels: ticket.maxPixels)
  }

  deinit {
    if let ticket { ImagePipeline.shared.cancel(ticket.id, ticket.url, maxPixels: ticket.maxPixels) }
  }

  func load(_ url: URL?, maxPixels: CGFloat?, fallback: URL?) {
    // (The same picture again: left as it is, unless it was given up on, blank: then asked for
    // again. Left blank, an emote whose download failed stayed missing in that message for good,
    // every redraw of chat, as when the keyboard came up, passing it by.)
    guard url != current || (gaveUp && shownPicture == nil) else { return }
    gaveUp = false
    callOff()
    current = url
    showingStill = false
    guard let url else {
      show(nil)
      return
    }
    if let cached = ImagePipeline.shared.cached(url, maxPixels: maxPixels) {
      show(cached)
      // Only its first frame so far: the animation follows.
      guard ImagePipeline.shared.isUpgrading(url, maxPixels: maxPixels) else { return }
      let id = ImagePipeline.shared.load(url, maxPixels: maxPixels, fallback: fallback) { [weak self] image in
        guard let self, self.current == url, let image, image !== self.shownPicture else { return }
        self.show(image)
      }
      if let id { ticket = (id, url, maxPixels) }
      return
    }
    // A first frame decoded ahead: up at once while the whole picture comes.
    if let still = ImagePipeline.shared.still(url, maxPixels: maxPixels) {
      show(still)
      showingStill = true
    } else {
      show(nil)
    }
    request(url, maxPixels: maxPixels, fallback: fallback, attempt: 1)
  }

  /// What's shown is only a first frame decoded ahead (the picture itself is still to come).
  private var showingStill = false
  /// Every try for the current picture came to nothing (see `load`).
  private var gaveUp = false

  /// Asks for the picture; if nothing came (the network gave up), asks again a little later while
  /// it's still the one wanted here, rather than staying blank.
  private func request(_ url: URL, maxPixels: CGFloat?, fallback: URL?, attempt: Int) {
    let id = ImagePipeline.shared.load(url, maxPixels: maxPixels, fallback: fallback) { [weak self] image in
      guard let self, self.current == url else { return }
      if image == nil, attempt >= 4, self.shownPicture == nil { self.gaveUp = true }
      if image == nil, self.shownPicture == nil || self.showingStill, attempt < 4 {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5 * Double(attempt)) { [weak self] in
          guard let self, self.current == url, self.shownPicture == nil || self.showingStill else { return }
          self.request(url, maxPixels: maxPixels, fallback: fallback, attempt: attempt + 1)
        }
        return
      }
      guard image == nil || image !== self.shownPicture else { return }
      if image != nil { self.showingStill = false }
      if self.shownPicture == nil {
        UIView.transition(with: self, duration: 0.15, options: .transitionCrossDissolve) { self.show(image) }
      } else if let image {
        // The animation taking over from its first frame: no fade (it starts on the same frame).
        self.show(image)
      }
    }
    if let id { ticket = (id, url, maxPixels) }
  }

  /// What's on screen (the first frame of an animation until the animation arrives).
  private(set) var shownPicture: UIImage?

  /// Shows a picture; an animated one plays by itself for as long as it's on screen.
  private func show(_ picture: UIImage?) {
    shownPicture = picture
    guard let picture, let frames = picture.images, frames.count > 1 else {
      animatedPicture = nil
      if let framesLayer {
        framesLayer.removeAnimation(forKey: Self.framesKey)
        framesLayer.contents = nil
        framesLayer.isHidden = true
      }
      image = picture
      return
    }
    image = nil
    animatedPicture = picture
    let frameLayer = framesLayer ?? makeFramesLayer()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    frameLayer.isHidden = false
    frameLayer.frame = bounds
    frameLayer.contentsScale = picture.scale
    frameLayer.contents = frames.first?.cgImage
    CATransaction.commit()
    startFrames()
  }

  private func makeFramesLayer() -> CALayer {
    let frameLayer = CALayer()
    frameLayer.contentsGravity = Self.gravity(contentMode)
    frameLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
    layer.addSublayer(frameLayer)
    framesLayer = frameLayer
    return frameLayer
  }

  /// (Re)starts the animation, in step with every other copy of the same picture on screen (as
  /// browsers do), only while the view is in a window.
  private func startFrames() {
    guard let frameLayer = framesLayer, let picture = animatedPicture else { return }
    frameLayer.removeAnimation(forKey: Self.framesKey)
    guard window != nil, let animation = Self.frameAnimation(for: picture) else { return }
    let now = CACurrentMediaTime()
    animation.beginTime = frameLayer.convertTime(now, from: nil) - now.truncatingRemainder(dividingBy: animation.duration)
    frameLayer.add(animation, forKey: Self.framesKey)
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil {
      framesLayer?.removeAnimation(forKey: Self.framesKey)
    } else if animatedPicture != nil, framesLayer?.animation(forKey: Self.framesKey) == nil {
      startFrames()
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard let framesLayer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    framesLayer.frame = bounds
    CATransaction.commit()
  }

  private static func gravity(_ mode: UIView.ContentMode) -> CALayerContentsGravity {
    switch mode {
    case .scaleAspectFit: return .resizeAspect
    case .scaleAspectFill: return .resizeAspectFill
    case .scaleToFill: return .resize
    default: return .center
    }
  }

  private static let templateKey = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)

  /// The frames of an animated picture as a Core Animation keyframe animation: each frame held
  /// for its own delay (repeats from decoding are merged), looping forever. Made once per picture.
  static func frameAnimation(for picture: UIImage) -> CAKeyframeAnimation? {
    if let made = objc_getAssociatedObject(picture, templateKey) as? CAKeyframeAnimation {
      return made.copy() as? CAKeyframeAnimation
    }
    guard let frames = picture.images, frames.count > 1, picture.duration > 0 else { return nil }
    var values: [CGImage] = []
    var keyTimes: [NSNumber] = []
    var previous: UIImage?
    for (index, frame) in frames.enumerated() {
      if let previous, previous === frame { continue }
      previous = frame
      guard let cgImage = frame.cgImage else { continue }
      values.append(cgImage)
      keyTimes.append(NSNumber(value: Double(index) / Double(frames.count)))
    }
    guard values.count > 1 else { return nil }
    keyTimes[0] = 0
    keyTimes.append(1)
    let animation = CAKeyframeAnimation(keyPath: "contents")
    animation.values = values
    animation.keyTimes = keyTimes
    animation.calculationMode = .discrete
    animation.duration = picture.duration
    animation.repeatCount = .infinity
    // Kept through the app going to the background and back.
    animation.isRemovedOnCompletion = false
    objc_setAssociatedObject(picture, templateKey, animation, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    return animation.copy() as? CAKeyframeAnimation
  }
}

/// Kept for screens that only need a still picture.
struct RemoteImage: View {
  let url: URL?
  var contentMode: ContentMode = .fill
  var maxPixels: CGFloat? = nil

  var body: some View {
    CachedImage(url: url, maxPixels: maxPixels, contentMode: contentMode == .fill ? .scaleAspectFill : .scaleAspectFit)
  }
}

struct Avatar: View {
  let url: String?
  var size: CGFloat = 36

  var body: some View {
    // Profile pictures exist in a few fixed sizes; if the resized one is missing, use the original.
    CachedImage(
      url: TwitchAPI.image(url, width: 150, height: 150), maxPixels: size * 3,
      fallback: url.flatMap(URL.init(string:)))
      .frame(width: size, height: size)
      .clipShape(Circle())
      // (Whose it is is written beside it: VoiceOver read each out as "image".)
      .accessibilityHidden(true)
  }
}

/// An emote in the picker: its first frame, fetched only while its cell is on screen, then the
/// moving picture once it's stayed in view a moment (or straight away where chat already has it).
struct PickerEmoteImage: View {
  let url: URL
  @State private var still: UIImage?
  /// The whole animation is in the cache (decoded once this emote had been on screen a moment).
  @State private var animated = false
  /// The picture couldn't be had (no tile left standing for it).
  @State private var failed = false

  var body: some View {
    if animated || isAnimatedInCache {
      CachedImage(url: url, maxPixels: 112, contentMode: .scaleAspectFit, placeholder: nil)
    } else {
      Group {
        if let still {
          Image(uiImage: still).resizable().interpolation(.high).scaledToFit()
            .transition(.opacity)
        } else if failed {
          Color.clear
        } else {
          // Still coming: a faint tile, so a slow connection doesn't look like an empty menu.
          RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.06))
        }
      }
      .task(id: url) {
        if still == nil {
          let image = await ImagePipeline.shared.stillImage(url, maxPixels: 112)
          withAnimation(.easeOut(duration: 0.15)) { still = image }
          if image == nil, !Task.isCancelled { failed = true }
        }
        // Animated emotes play in the menu too: the animation's decoded once the emote has stayed
        // in view a moment (not for every one flicked past; the grid lets go of those out of view,
        // and the cache drops the oldest within its budget). Before, only ones already playing in
        // chat moved, so Twitch's own animated emotes sat still.
        try? await Task.sleep(nanoseconds: 350_000_000)
        guard !Task.isCancelled else { return }
        ImagePipeline.shared.load(url, maxPixels: 112) { image in
          if (image?.images?.count ?? 0) > 1 { animated = true }
        }
      }
    }
  }

  private var isAnimatedInCache: Bool {
    guard let full = ImagePipeline.shared.cached(url, maxPixels: 112), !ImagePipeline.shared.isUpgrading(url, maxPixels: 112) else { return false }
    return (full.images?.count ?? 0) > 1
  }
}

/// A download task, known to its own completion (see `fetch`).
private final class MadeTask: @unchecked Sendable {
  var task: URLSessionTask?
}
