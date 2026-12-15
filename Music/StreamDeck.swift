import AVFoundation

/// Streams one online song for the main `Player`. The URL is resolved lazily on first play,
/// so restoring a queue at launch stays silent and makes no network request.
@MainActor final class StreamDeck {
  enum FailureKind { case network, unavailable, other }

  let track: MusicTrack
  private let resolveURL: (TrackID) async throws -> PlaybackResource
  private let player = AVPlayer()
  private var resolving: Task<Void, Never>?
  private var endObserver: NSObjectProtocol?
  private var statusObserver: NSKeyValueObservation?
  private var wantsPlay = false
  private var startAt = 0.0
  private var lastRetry: Date?
  private(set) var resource: PlaybackResource?
  private(set) var resolvedAt: Date?
  private(set) var failure: String?
  private(set) var failureKind = FailureKind.other
  private(set) var ended = false
  /// Called the moment the item plays to its end, so the next song starts without waiting
  /// for the player's clock.
  var onEnd: (() -> Void)?

  var volume: Float {
    get { player.volume }
    set { player.volume = newValue }
  }

  init(track: MusicTrack, resolve: @escaping (TrackID) async throws -> PlaybackResource) {
    self.track = track
    resolveURL = resolve
    player.automaticallyWaitsToMinimizeStalling = true
  }

  /// Ready to play the next song early, so a queue advance starts without a fresh lookup.
  func prefetch() { if resource == nil && resolving == nil { load(autoplay: false) } }

  /// Resolves the link and buffers the opening seconds, paused, so the next song can start
  /// with no audible gap.
  func preload() {
    preloading = true
    if let resource, player.currentItem == nil { attach(resource) } else { prefetch() }
  }
  private var preloading = false
  /// Asked to buffer ahead (not just to fetch the link).
  var preloadRequested: Bool { preloading }
  /// Not producing sound: paused, stopped or not started.
  var isSilent: Bool { player.rate == 0 }
  #if DEBUG
    /// Tests only: behave as if the item failed.
    func debugFail(_ kind: FailureKind) {
      player.pause()
      wantsPlay = false
      failureKind = kind
      failure = "测试注入的失败"
    }
  #endif

  /// Whether the item is open and has audio buffered, so it can start at once.
  var isReady: Bool {
    guard let item = player.currentItem, item.status == .readyToPlay else { return false }
    return item.isPlaybackLikelyToKeepUp || item.isPlaybackBufferFull
      || (item.loadedTimeRanges.first?.timeRangeValue.duration.seconds ?? 0) > 3
  }

  var buffering: Bool {
    wantsPlay
      && (player.currentItem == nil || player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
  }

  var currentTime: Double {
    guard player.currentItem != nil else { return startAt }
    let t = player.currentTime().seconds
    return t.isFinite ? max(0, t) : startAt
  }

  var duration: Double? {
    guard let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 else { return nil }
    return d
  }

  /// Signed links expire after about twenty minutes.
  private var stale: Bool {
    guard let resolvedAt, resource?.isLocal != true else { return false }
    return Date.now.timeIntervalSince(resolvedAt) > 18 * 60
  }

  func play(from seconds: Double) {
    wantsPlay = true
    ended = false
    failure = nil
    if player.currentItem != nil && !stale {
      if abs(currentTime - seconds) > 0.5 { seek(seconds) }
      player.play()
    } else {
      if stale { dropItem() }
      startAt = seconds
      load(autoplay: true)
    }
  }

  func pause() {
    wantsPlay = false
    startAt = currentTime
    player.pause()
  }

  func seek(_ seconds: Double) {
    startAt = seconds
    guard player.currentItem != nil else { return }
    player.seek(
      to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero,
      toleranceAfter: .zero)
  }

  /// Fetches a fresh link and continues from `seconds`, e.g. after the network returns.
  func reload(from seconds: Double) {
    dropItem()
    failure = nil
    startAt = seconds
    load(autoplay: true)
  }

  private func dropItem() {
    resolving?.cancel()
    resolving = nil
    if resource?.isLocal != true { resource = nil }
    player.replaceCurrentItem(with: nil)
  }

  /// Surfaces a failed item; called from the player's clock.
  func check() {
    guard player.currentItem?.status == .failed else { return }
    let error = player.currentItem?.error as NSError?
    // Signed links expire. Fetch a fresh one before giving up, at most once a minute.
    if wantsPlay && (lastRetry.map { Date.now.timeIntervalSince($0) > 60 } ?? true) {
      lastRetry = .now
      reload(from: currentTime)
      return
    }
    failureKind = Self.kind(of: error)
    let detail = error.map { "\($0.domain == AVFoundationErrorDomain ? "AV" : $0.domain) \($0.code)" }
    failure = "音频加载失败，请稍后再试。（\(detail ?? "未知错误")）"
    wantsPlay = false
  }

  func stop() {
    resolving?.cancel()
    resolving = nil
    wantsPlay = false
    player.pause()
    player.replaceCurrentItem(with: nil)
    if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    endObserver = nil
    statusObserver = nil
  }

  private func load(autoplay: Bool) {
    if autoplay { wantsPlay = true }
    guard resolving == nil else { return }
    resolving = Task { [weak self] in
      guard let self else { return }
      do {
        let media: PlaybackResource
        if let resource = self.resource {
          media = resource
        } else {
          media = try await self.resolveURL(self.track.id)
          self.resolvedAt = .now
        }
        try Task.checkCancellation()
        self.resource = media
        // Attach the item only when playback (or preloading) is wanted; a prefetch keeps the URL.
        if self.wantsPlay || self.preloading { self.attach(media) }
      } catch {
        if !Task.isCancelled {
          self.failure = Self.describe(error)
          self.failureKind = Self.kind(of: error)
          self.wantsPlay = false
        }
      }
      self.resolving = nil
    }
  }

  static func kind(of error: Error?) -> FailureKind {
    guard let error else { return .other }
    if case CloudError.noAudio = error { return .unavailable }
    let ns = error as NSError
    let networkCodes: Set<Int> = [
      NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut,
      NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed,
      NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff,
    ]
    if ns.domain == NSURLErrorDomain && networkCodes.contains(ns.code) { return .network }
    if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSURLErrorDomain,
      networkCodes.contains(underlying.code)
    {
      return .network
    }
    if !NetworkMonitor.shared.connected { return .network }
    return .other
  }

  static func describe(_ error: Error) -> String {
    switch error {
    case let issue as LoginIssue: return "暂时无法获取音源：\(issue.localizedDescription)"
    case let issue as CloudError: return issue.localizedDescription
    case ServiceError.invalidSession: return "网易云登录已过期，请重新登录。"
    case let url as URLError: return "网络连接失败，请检查网络后重试。（\(url.code.rawValue)）"
    case is DecodingError: return "网易云返回的数据无法识别。"
    default:
      let ns = error as NSError
      return "暂时无法播放这首歌。（\(ns.domain) \(ns.code)）"
    }
  }

  private func attach(_ media: PlaybackResource) {
    let item = AVPlayerItem(url: media.url)
    item.preferredForwardBufferDuration = 20
    if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    endObserver = NotificationCenter.default.addObserver(
      forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.ended = true
        self.onEnd?()
      }
    }
    player.replaceCurrentItem(with: item)
    if startAt > 0.5 { seek(startAt) }
    if wantsPlay { player.play() }
    // A paused item keeps buffering. Once it is ready, preroll so the first frames are hot.
    // (Prerolling before the item is ready raises an exception.)
    statusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
      guard item.status == .readyToPlay else { return }
      Task { @MainActor in
        guard let self, self.player.currentItem === item, self.preloading, !self.wantsPlay,
          self.player.status == .readyToPlay, self.player.rate == 0
        else { return }
        self.player.preroll(atRate: 1) { _ in }
      }
    }
    measure(item)
  }

  /// Reads the real sample rate, bit depth and channels once the stream is open.
  private func measure(_ item: AVPlayerItem) {
    Task { [weak self] in
      guard let tracks = try? await item.asset.loadTracks(withMediaType: .audio), let first = tracks.first,
        let formats = try? await first.load(.formatDescriptions), let format = formats.first,
        let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
      else { return }
      guard let self, self.player.currentItem === item, var media = self.resource else { return }
      media.sampleRate = basic.mSampleRate > 0 ? basic.mSampleRate : nil
      media.bitDepth = basic.mBitsPerChannel > 0 ? Int(basic.mBitsPerChannel) : nil
      media.channels = basic.mChannelsPerFrame > 0 ? Int(basic.mChannelsPerFrame) : nil
      self.resource = media
    }
  }
}
