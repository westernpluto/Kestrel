import SwiftUI
import UIKit

@MainActor
final class ChannelModel: ObservableObject {
  @Published var page: ChannelPage?
  @Published var error: String?
  @Published var isLoading = false
  private(set) var loadedAt = Date.distantPast
  let videos: Paginator<Video>
  let login: String

  nonisolated init(login: String) {
    self.login = login
    videos = Paginator { try await TwitchAPI.shared.videos(login: login, after: $0, first: 100) }
  }

  func load() async {
    isLoading = true
    defer { isLoading = false }
    loadedAt = Date()
    do {
      page = try await TwitchAPI.shared.channelPage(login: login)
      error = page == nil ? "Channel not found." : nil
      // Live: its stream warmed while the page is read (playing it is the likely next step).
      if page?.stream != nil { KestrelController.warm(login) }
    } catch where error.isCancellation {
    } catch {
      self.error = error.plain
    }
    await videos.refresh()
  }
}

struct ChannelView: View {
  let channel: Channel
  @StateObject private var model: ChannelModel
  @EnvironmentObject private var favorites: FavoritesStore
  @State private var pastHeader = false

  init(channel: Channel) {
    self.channel = channel
    _model = StateObject(wrappedValue: ChannelModel(login: channel.login))
  }

  private var current: Channel { model.page?.channel ?? channel }

  var body: some View {
    FeedList(refresh: { [model] in await model.load() }) {
      ChannelTop(channel: current, page: model.page, pastHeader: $pastHeader)
      if let error = model.error { ErrorBanner(message: error) { Task { await model.load() } }.feedRow() }
      VideoRows(paginator: model.videos)
    }
    .scrolledTitle(current.name, shown: pastHeader)
    .toolbar {
      ToolbarItem(placement: .navigationBarTrailing) {
        if let link = TwitchLink.channel(channel.login) { ShareLink(item: link).tint(.white) }
      }
    }
    .task { if model.page == nil { await model.load() } }
    .reloadsWhenBack(model.error != nil) { [model] in await model.load() }
    // Back on the page after a while: whether they're live may have changed.
    .onAppear {
      if model.page != nil, Date().timeIntervalSince(model.loadedAt) > 60 { Task { await model.load() } }
    }
  }

}

/// The top of a channel's page: who they are and what they say about themselves, what you can do
/// here, and their stream if they're live. One above the other on a phone; on a wide screen the
/// stream sits beside the rest (it filled iPhone Duo's inner screen from side to side, with everything
/// else pushed out of sight).
private struct ChannelTop: View {
  let channel: Channel
  let page: ChannelPage?
  @Binding var pastHeader: Bool
  @EnvironmentObject private var app: AppModel
  @Environment(\.feedWidth) private var width
  @Environment(\.feedFoldGap) private var foldGap
  @Environment(\.pageMargins) private var margins
  @State private var wholeAbout = false

  var body: some View {
    if width >= 600, let stream = page?.stream {
      // Two halves, so iPhone Duo's fold runs between them. In a window with more columns than two, the stream
      // is as wide as one of the videos under it, or two if they're small (half of a Mac's screen left the
      // other half empty).
      let columns = CGFloat(FeedGrid.columns(width))
      let tile = (width - margins.leading - margins.trailing - Space.gap * (columns - 1)) / columns
      let span: CGFloat = tile >= 320 ? 1 : 2
      HStack(alignment: .top, spacing: max(Space.gap, foldGap)) {
        StreamCard(stream: stream)
          .frame(maxWidth: columns > 2 ? tile * span + Space.gap * (span - 1) : .infinity)
        about.frame(maxWidth: .infinity, alignment: .topLeading)
      }
      .feedRow(top: Space.tight)
      .onAppear { pastHeader = false }
      .onDisappear { pastHeader = true }
    } else {
      about.feedRow(top: Space.tight)
        .onAppear { pastHeader = false }
        .onDisappear { pastHeader = true }
      if let stream = page?.stream { StreamCard(stream: stream).feedRow() }
    }
  }

  private var about: some View {
    VStack(alignment: .leading, spacing: Space.edge) {
      HStack(spacing: Space.edge) {
        // (Live, the ring is the 72 points across, in line with everything under it.)
        let live = page?.stream != nil
        Avatar(url: channel.profileImageURL, size: live ? 63 : 72)
          .overlay(Circle().strokeBorder(live ? Color.liveRed : .clear, lineWidth: 2.5).padding(-4.5))
          .frame(width: 72, height: 72)
        VStack(alignment: .leading, spacing: Space.line) {
          Text(channel.name).font(.title2.weight(.bold)).lineLimit(1).minimumScaleFactor(0.6)
          if let facts { Text(facts).font(.subheadline).foregroundColor(.secondary).lineLimit(2) }
        }
      }
      .accessibilityElement(children: .combine)
      .accessibilityAddTraits(.isHeader)
      if let description = page?.description, !description.isEmpty {
        Text(description).font(.subheadline).foregroundColor(.white.opacity(0.75))
          .lineLimit(wholeAbout ? nil : 3)
          .onTapGesture { withAnimation(Motion.small) { wholeAbout.toggle() } }
      }
      HStack(spacing: Space.small) {
        FollowButton(channel: channel, pill: true)
        if page != nil, page?.stream == nil {
          // Their chat while they're offline; the stream's offered once they go live.
          Button { app.openChat(channel) } label: { PillLabel(title: "Chat", systemImage: "bubble.left.fill") }
            .buttonStyle(PressableStyle(scale: 0.95))
        }
        AutoRecordButton(channel: channel, pill: true)
      }
      // (Three buttons side by side: past this the last one ran off the screen.)
      .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }
  }

  private var facts: String? {
    let followers = page?.followers.map { "\(Format.viewers($0)) followers" }
    let offline = page != nil && page?.stream == nil
    let last = offline ? page?.lastBroadcast.map { "last live \(Format.relative($0))" } ?? "offline" : nil
    let all = [followers, last].compactMap { $0 }
    return all.isEmpty ? nil : all.joined(separator: " · ")
  }
}

/// A channel's videos as list rows (inside a FeedList).
struct VideoRows: View {
  @ObservedObject var paginator: Paginator<Video>

  var body: some View {
    if !paginator.items.isEmpty {
      FeedHeader(title: "Videos")
    }
    // Rows on a phone; two (or more) columns of them on a wide screen. Hold one to download it.
    // (UIKit's hold menu lifts just the video held, even with several in a list row.)
    AdaptiveFeed(items: paginator.items, reached: { paginator.loadMoreIfNeeded(current: $0) }) { VideoTile(video: $0) }
    if paginator.isLoading {
      ProgressView().frame(maxWidth: .infinity).padding().feedRow()
    } else if paginator.cutShort {
      ListEnd(message: "Twitch only lists this channel's latest \(paginator.items.count) videos here.").feedRow()
    }
  }
}

/// A VOD in a feed: a row on a phone, a card with a big picture in columns (a row squeezed into one
/// left its title and details a few letters each).
private struct VideoTile: View {
  let video: Video
  @Environment(\.feedColumns) private var columns
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    let card = columns > 1 || typeSize.isAccessibilitySize
    HoldMenuTile(cornerRadius: card ? Corner.card : Corner.picture, menu: { VideoMenu.make(video) }) { VideoRow(video: video, card: card) }
  }
}

/// A VOD in a list: tap to watch. Shows when it's downloading or saved.
struct VideoRow: View {
  let video: Video
  /// The picture above the words instead of beside them.
  var card = false
  @ObservedObject private var history = WatchHistory.shared

  var body: some View {
    Button {
      AppModel.shared.playing = .video(video)
    } label: {
      let layout = card ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.small)) : AnyLayout(HStackLayout(alignment: .top, spacing: Space.edge))
      layout {
        Color.clear
          .aspectRatio(16 / 9, contentMode: .fit)
          .frame(width: card ? nil : StreamRow.pictureWidth)
          .overlay { thumbnail }
          .overlay(alignment: .bottomTrailing) {
            // (Up from the line that shows how far you got.)
            Text(Format.duration(video.lengthSeconds)).pictureBadge()
              .padding(card ? Space.small : Space.tight)
              .padding(.bottom, history.progress(for: video) == nil ? 0 : Space.tight)
          }
          .overlay(alignment: .topLeading) { saveBadge }
          .overlay(alignment: .bottom) {
            if let progress = history.progress(for: video) { WatchProgressBar(progress: progress) }
          }
          .clipShape(RoundedRectangle(cornerRadius: card ? Corner.card : Corner.picture, style: .continuous))
        VStack(alignment: .leading, spacing: Space.line) {
          Text(video.title).font(.subheadline.weight(.semibold)).lineLimit(2).multilineTextAlignment(.leading)
          Text([video.categoryName, Format.relative(video.createdAt)].compactMap { $0 }.joined(separator: " · "))
            .font(.caption).foregroundColor(.secondary).lineLimit(1)
          Text("\(Format.viewers(video.viewCount)) views").font(.caption).foregroundColor(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        if !card { Spacer(minLength: 0) }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(PressableStyle(scale: 0.98))
  }

  /// Twitch's picture for a broadcast it hasn't made one for yet (still live, or just ended) is
  /// a grey square with a question mark: a picture of our own instead.
  private var isProcessing: Bool { video.previewURL?.contains("404_processing") ?? false || video.previewURL == nil }

  @ViewBuilder
  private var thumbnail: some View {
    if isProcessing {
      ZStack {
        LinearGradient(colors: [Color(white: 0.16), Color(white: 0.09)], startPoint: .topLeading, endPoint: .bottomTrailing)
        VStack(spacing: 4) {
          Image(systemName: "film.stack").font(.system(size: 20, weight: .semibold))
          Text("Still being made").font(.caption2.weight(.semibold))
        }
        .foregroundColor(.white.opacity(0.55))
        // (Up from its length, in the corner.)
        .padding(.bottom, card ? 0 : 14)
      }
    } else {
      RemoteImage(url: TwitchAPI.image(video.previewURL, width: card ? 640 : 320, height: card ? 360 : 180))
    }
  }

  private var saveBadge: some View { VideoSaveBadge(videoID: video.id) }
}

/// Downloading (how far) or saved. On its own, so only it watches the recordings store: that
/// changes every couple of seconds while anything records, and every video row was redrawn.
private struct VideoSaveBadge: View {
  let videoID: String
  @ObservedObject private var recordings = RecordingStore.shared

  var body: some View {
    if let active = recordings.download(of: videoID) {
      let done = recordings.downloadProgress[active.id] ?? 0
      Label("\(Int(done * 100))%", systemImage: "arrow.down.circle.fill")
        .badgeStyle()
    } else if recordings.downloaded(videoID) != nil {
      Label("Saved", systemImage: "checkmark.circle.fill")
        .badgeStyle()
    }
  }
}

private extension View {
  func badgeStyle() -> some View {
    labelStyle(.titleAndIcon)
      .pictureBadge(.accentTeal)
      .padding(Space.tight)
  }
}

/// What holding a VOD offers: watch it, or save it on the iPhone to watch offline.
enum VideoMenu {
  @MainActor
  static func make(_ video: Video) -> UIMenu {
    let app = AppModel.shared
    let store = RecordingStore.shared
    var items: [UIMenuElement] = [
      UIAction(title: "Watch", image: UIImage(systemName: "play.fill")) { _ in
        Task { @MainActor in app.playing = .video(video) }
      },
      UIAction(title: "Share", image: UIImage(systemName: "square.and.arrow.up")) { _ in
        Task { @MainActor in TwitchLink.share(TwitchLink.video(video.id)) }
      },
    ]
    let openRecordings = UIAction(title: "Open Recordings", image: UIImage(systemName: "tray.full")) { _ in
      Task { @MainActor in app.push(.recordings) }
    }
    if let active = store.download(of: video.id) {
      let done = Int((store.downloadProgress[active.id] ?? 0) * 100)
      items.append(openRecordings)
      items.append(
        UIAction(title: "Stop download (\(done)%)", image: UIImage(systemName: "stop.circle"), attributes: .destructive) { _ in
          Task { @MainActor in store.stop(active.id) }
        })
    } else {
      if store.downloaded(video.id) != nil { items.append(openRecordings) }
      let choices = VODDownloadChoice.all.map { label in
        UIAction(
          title: label, subtitle: VODDownloadChoice.size(label, seconds: video.lengthSeconds),
          image: UIImage(systemName: label == VODDownloadChoice.audio ? "waveform" : "film")
        ) { _ in
          Task { @MainActor in store.download(video, quality: label) }
        }
      }
      items.append(
        UIMenu(
          title: store.downloaded(video.id) != nil ? "Save again" : "Save to watch offline", options: .displayInline, children: choices))
    }
    return UIMenu(children: items)
  }
}
