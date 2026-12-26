import AVFoundation

/// Streams one online song for the main `Player`. The URL is resolved lazily on first play,
/// so restoring a queue at launch stays silent and makes no network request.
@MainActor final class StreamDeck {
  enum FailureKind { case stalled, network, unavailable, refused, login, other }

  let intro = MixProbe()
  let outro = MixProbe()
  private var lyricProbe: Task<Void, Never>?
  private(set) var cachedIntro: RichLyrics?
  func checkCachedIntro() {
    guard lyricProbe == nil, ListeningCache.enabled(ListeningCache.lyricsKey) else { return }
    let owner = cacheOwner
    let platform = track.id.platform
    let key = track.id.storageKey
    lyricProbe = Task { [weak self] in
      guard let data = await ListeningCache.shared.read(owner, .lyrics, key: key),
            !Task.isCancelled, owner == DownloadCenter.center(platform).cacheOwner else { return }
      self?.cachedIntro = try? JSONDecoder().decode(RichLyrics.self, from: data)
    }
  }
  func resetIntroLyrics() {
    lyricProbe?.cancel()
    lyricProbe = nil
    cachedIntro = nil
  }
  let cacheOwner: String
  let track: MusicTrack
  private let resolveURL: (TrackID) async throws -> PlaybackResource
  private var player = AVPlayer()
  private var queued: AVPlayerItem?
  private var queueObserver: NSKeyValueObservation?
  var hasSuccessor: Bool { queued != nil }
  private var resolving: Task<Void, Never>?
  private var endObserver: NSObjectProtocol?
  private var failureObserver: NSObjectProtocol?
  private var statusObserver: NSKeyValueObservation?
  private var wantsPlay = false
  private var startAt = 0.0
  private(set) var seekGeneration = 0
  var onSeekMiss: ((Double) -> Void)?
  private var seekInFlight = false
  private(set) var seeking = false
  private var lastRetry: Date?
  private var lastSample = 0.0
  private var lastAdvance = ContinuousClock.now
  private(set) var advancing = false

  func resetProgress() {
    progressWatch = ProgressWatch()
    advancing = false
    lastSample = currentTime
    lastAdvance = .now
  }
  private var progressWatch = ProgressWatch()
  struct ProgressWatch {
    private var anchor: Double?
    private var since = ContinuousClock.now
    private var previousSample: ContinuousClock.Instant?
    mutating func stalled(at seconds: Double, now: ContinuousClock.Instant = .now,
                          maximumGap: Duration? = nil, threshold: Duration = .seconds(15)) -> Bool {
      // A suspended process did not observe the intervening playback clock.
      if let maximumGap, let previousSample, previousSample.duration(to: now) > maximumGap { anchor = nil }
      previousSample = now
      if let anchor, abs(anchor - seconds) < 0.05 {
        return since.duration(to: now) >= threshold
      }
      anchor = seconds
      since = now
      return false
    }
  }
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
    cacheOwner = DownloadCenter.center(track.id.platform).cacheOwner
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
    func debugSeekMiss(at actual: Double) { finishSeek(actual: actual) }
    func debugCacheItemFailure() -> Bool {
      guard loader != nil else { return false }
      itemFailed(URLError(.badServerResponse) as NSError, lastPosition: 0)
      return nativeOnly
    }
    var debugRate: Float { player.rate }
    /// Tests only: behave as if the item failed.
    func debugFail(_ kind: FailureKind) {
      player.pause()
      wantsPlay = false
      failureKind = kind
      failure = "测试注入的失败"
    }
  #endif

  /// Whether the item is open and has audio buffered, so it can start at once.
  var readyForHandoff: Bool {
    !seeking && !stale && player.currentItem?.status == .readyToPlay
  }

  var isReady: Bool {
    guard let item = player.currentItem, item.status == .readyToPlay else { return false }
    return item.isPlaybackLikelyToKeepUp || item.isPlaybackBufferFull
      || (item.loadedTimeRanges.first?.timeRangeValue.duration.seconds ?? 0) > 3
  }

  var motion: AudioSample.Motion {
    if ended { return .ended }
    guard wantsPlay else { return .paused }
    if seeking { return .seeking }
    if player.currentItem == nil { return .resolving }
    if player.timeControlStatus == .waitingToPlayAtSpecifiedRate { return .buffering }
    return advancing ? .advancing : .stationary
  }
  var muted: Bool { player.isMuted || player.volume == 0 }
  var onStall: (() -> Void)?

  var buffering: Bool {
    wantsPlay
      && (seeking || player.currentItem == nil || player.timeControlStatus != .playing || !advancing)
  }

  var currentTime: Double {
    guard !seeking, player.currentItem != nil else { return startAt }
    let t = player.currentTime().seconds
    return t.isFinite ? max(0, t) : startAt
  }

  var duration: Double? {
    guard let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 else { return nil }
    return d
  }

  /// A streamed link close to the expiry NetEase stated (or a short default when it did not).
  private var stale: Bool {
    guard let resource, !resource.isLocal else { return false }
    if let expires = resource.expiresAt { return expires.timeIntervalSinceNow < 60 }
    guard let resolvedAt else { return false }
    return Date.now.timeIntervalSince(resolvedAt) > CloudSongURL.fallbackLifetime - 60
  }

  func restoreTempo() {
    if player.rate > 0 && player.rate != 1 { player.rate = 1 }
  }

  // Hold a trial clip silent until the player checks the other matched recording.
  private var deferPreview = false
  var awaitingPreviewDecision: Bool { deferPreview && resource?.isPreview == true }

  func play(from seconds: Double, mixRate: Double = 1, deferPreview: Bool = false) {
    self.deferPreview = deferPreview
    resetProgress()
    if player.currentItem?.status == .failed || failure != nil { dropItem() }
    wantsPlay = true
    ended = false
    failure = nil
    failureCode = nil
    if awaitingPreviewDecision && !stale {
      startAt = seconds
      return
    }
    if player.currentItem != nil && !stale {
      if abs(currentTime - seconds) > 0.001 { seek(seconds) }
      if !seeking {
        if preloading && isReady {
          if mixRate != 1 { player.currentItem?.audioTimePitchAlgorithm = .spectral }
          player.playImmediately(atRate: Float(mixRate))
        }
        else { player.play() }
      }
    } else {
      if stale { dropItem() }
      startAt = seconds
      load(autoplay: true)
    }
  }

  func setParked(_ value: Bool) { loader?.setParked(value) }

  func pause() {
    wantsPlay = false
    startAt = currentTime
    player.pause()
    advancing = false
    if resolving != nil {
      // A cancelled warm-up must become eligible again when playback resumes.
      if resource == nil { preloading = false }
      resolving?.cancel()
      resolving = nil
      loadGeneration += 1
    }
  }

  func seek(_ seconds: Double) {
    resetProgress()
    ended = false
    startAt = seconds
    seekGeneration += 1
    guard player.currentItem != nil else { return }
    seeking = true
    player.pause()
    runPendingSeek()
  }

  // AVPlayer can interrupt a previous seek. Serialize and collapse intermediate taps.
  private func runPendingSeek(retry: Bool = true) {
    guard seeking, !seekInFlight, player.currentItem?.status == .readyToPlay else { return }
    seekInFlight = true
    let token = seekGeneration
    if let duration { startAt = min(startAt, max(0, duration - 0.01)) }
    player.seek(to: CMTime(seconds: startAt, preferredTimescale: 60_000),
                toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item = player.currentItem] finished in
      Task { @MainActor in
        guard let self, let item, self.player.currentItem === item else { return }
        self.seekInFlight = false
        guard self.seekGeneration == token else {
          self.runPendingSeek()
          return
        }
        let actual = self.player.currentTime().seconds
        if retry && (!finished || !actual.isFinite || abs(actual - self.startAt) > 0.08) {
          self.runPendingSeek(retry: false)
          return
        }
        self.finishSeek(actual: actual)
      }
    }
  }

  private func finishSeek(actual: Double) {
    seeking = false
    resetProgress()
    if !actual.isFinite || abs(actual - startAt) > 0.08 {
      // Both exact seeks missed. Never leave the requested clock on a paused player.
      startAt = actual.isFinite ? max(0, actual) : max(0, lastSample)
      onSeekMiss?(startAt)
    }
    if wantsPlay { player.play() }
  }

  private func cancelSeek() {
    seekGeneration += 1
    seeking = false
    seekInFlight = false
    player.currentItem?.cancelPendingSeeks()
  }

  /// Fetches a fresh link and continues from `seconds`, e.g. after the network returns.
  func reload(from seconds: Double) {
    resetProgress()
    dropItem()
    failure = nil
    failureCode = nil
    startAt = seconds
    load(autoplay: true)
  }

  private func dropItem() {
    resolving?.cancel()
    resolving = nil
    if resource?.isLocal != true {
      if resource != nil { invalidate?() }
      resource = nil
    }
    cancelSeek()
    cancelSuccessor()
    player.replaceCurrentItem(with: nil)
    resetIntroLyrics()
    intro.cancel()
    outro.cancel()
    loader = nil
  }

  private var pathGraceEnd: ContinuousClock.Instant?
  func pathRestored() {
    guard wantsPlay, resource?.isLocal == false, player.currentItem != nil else { return }
    pathGraceEnd = ContinuousClock.now.advanced(by: .seconds(12))
  }

  /// Surfaces a failed item; called from the player's clock.
  func check(lastPosition: Double = 0) {
    checkStart()
    let sample = currentTime
    if !wantsPlay || seeking || player.timeControlStatus != .playing || sample < lastSample {
      advancing = false
    } else if sample > lastSample {
      advancing = true
      lastAdvance = .now
    } else if lastAdvance.duration(to: .now) >= .seconds(1) {
      advancing = false
    }
    lastSample = sample
    guard player.currentItem?.status == .failed else {
      let changed = pathGraceEnd.map { ContinuousClock.now < $0 } ?? false
      guard wantsPlay, !ended, player.currentItem != nil,
        progressWatch.stalled(at: sample, maximumGap: .seconds(4),
                              threshold: .seconds(changed ? 5 : 15)) else { return }
      pathGraceEnd = nil
      let at = currentTime
      onStall?()
      if lastRetry.map({ Date.now.timeIntervalSince($0) >= 60 }) ?? true {
        lastRetry = .now
        reload(from: at)
      } else {
        pause()
        failureKind = .stalled
        failure = "音频长时间未响应，轻点播放重试"
        dropItem()
      }
      return
    }
    itemFailed(player.currentItem?.error as NSError?, lastPosition: lastPosition)
  }

  private func itemFailed(_ error: NSError?, lastPosition: Double) {
    guard failure == nil else { return }
    if loader != nil, !nativeOnly, wantsPlay || preloading, let media = resource {
      nativeOnly = true
      startAt = max(startAt, currentTime > 0 ? currentTime : lastPosition)
      cancelSeek()
      resetProgress()
      attach(media)
      return
    }
    let status = player.currentItem?.errorLog()?.events.last?.errorStatusCode
    let cause: Error? = status.flatMap { [401, 403, 429].contains($0) ? LoginIssue.http($0) : nil } ?? error
    let kind = Self.kind(of: cause)
    let code = cause.flatMap { PlaybackErrors.classify($0).1 }
    PlaybackDiagnostics.shared.record(song: "-", stage: .load, Player.category(kind), code: code)
    // Signed links expire. Fetch a fresh one before giving up, at most once a minute.
    if wantsPlay, kind == .other, code != 403, resource?.isLocal != true,
       lastRetry.map({ Date.now.timeIntervalSince($0) > 60 }) ?? true {
      lastRetry = .now
      reload(from: currentTime > 0 ? currentTime : lastPosition)
      return
    }
    failureKind = kind
    failureCode = code
    if let cause, kind == .refused || kind == .login || code == 403 {
      failure = PlaybackErrors.message(cause)
    } else {
      failure = "音频加载失败，请稍后再试。" + (code.map { "（\($0)）" } ?? "")
    }
    wantsPlay = false
  }

  func stop() {
    resolving?.cancel()
    resolving = nil
    loadGeneration += 1
    wantsPlay = false
    player.pause()
    cancelSeek()
    cancelSuccessor()
    player.replaceCurrentItem(with: nil)
    resetIntroLyrics()
    intro.cancel()
    outro.cancel()
    loader = nil
    if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
    if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    failureObserver = nil
    endObserver = nil
    statusObserver = nil
  }

  private func load(autoplay: Bool) {
    if autoplay { wantsPlay = true }
    guard resolving == nil else { return }
    loadGeneration += 1
    let generation = loadGeneration
    resolving = Task { [weak self] in
      guard let self, !Task.isCancelled else { return }
      // Only this load clears `resolving`; an older cancelled one must not clear a newer one.
      defer { if self.loadGeneration == generation { self.resolving = nil } }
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
        if !self.awaitingPreviewDecision && (self.wantsPlay || self.preloading) { self.attach(media) }
      } catch {
        // A cancelled lookup (song left, account changed) is not a playback failure.
        if !Task.isCancelled && self.loadGeneration == generation {
          if PlaybackErrors.classify(error).0 == .cancelled {
            guard self.wantsPlay else { return }
            self.failureKind = .other
            self.failure = "音频加载中断，轻点播放重试"
            self.wantsPlay = false
            return
          }
          self.failure = Self.describe(error)
          self.failureKind = Self.kind(of: error)
          self.failureCode = PlaybackErrors.classify(error).1
          self.wantsPlay = false
        }
      }
    }
  }
  private var loadGeneration = 0
  /// Platform code of the last failure, for diagnostics.
  private(set) var failureCode: Int?
  /// Forgets a cached link for this song (it failed or went stale), before fetching again.
  var invalidate: (() -> Void)?

  static func kind(of error: Error?) -> FailureKind {
    guard let error else { return .other }
    switch PlaybackErrors.classify(error).0 {
    case .network: return .network
    case .unavailable, .quality: return .unavailable
    case .refused: return .refused
    case .login: return .login
    default: return .other
    }
  }

  static func describe(_ error: Error) -> String {
    if let problem = error as? QQCatalog.PlaybackFailure { return problem.message }
    if let problem = error as? QQCatalog.Failure {
      switch problem {
      case .http(let code), .rejected(let code): return "QQ 音乐暂时无法播放（\(code)）。"
      case .malformed: return "QQ 音乐未返回有效音源。"
      }
    }
    let (category, code) = PlaybackErrors.classify(error)
    if !(error is PlaybackIssue), [.login, .refused, .network].contains(category) || code == 403 {
      return PlaybackErrors.message(error)
    }
    switch error {
    case let issue as PlaybackIssue: return issue.localizedDescription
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

  // Only the active deck owns the audio queue. The successor resolves its URL without
  // opening a second stream, then takes ownership when AVFoundation changes items.
  func enableContinuousQueue() {
    guard player.currentItem == nil, !(player is AVQueuePlayer) else { return }
    let queue = AVQueuePlayer()
    queue.actionAtItemEnd = .pause
    queue.volume = player.volume
    player = queue
  }

  func enqueue(_ next: StreamDeck) -> Bool {
    guard let player = player as? AVQueuePlayer else { return false }
    guard let media = next.resource, !next.stale, !media.isPreview,
      let current = resource, !current.isPreview, next.player.currentItem == nil,
      player.currentItem?.status == .readyToPlay, wantsPlay, !seeking else { return false }
    if let queued {
      if queued.status != .failed { return true }
      // Retry a failed cache-backed successor once through AVFoundation.
      guard next.loader != nil, !next.nativeOnly else { return false }
      cancelSuccessor()
      next.nativeOnly = true
    }
    let item = next.makeItem(media)
    guard player.canInsert(item, after: player.currentItem) else { return false }
    queued = item
    player.insert(item, after: player.currentItem)
    queueObserver = player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
      Task { @MainActor in self?.checkSuccessor() }
    }
    player.actionAtItemEnd = .advance
    return true
  }

  // Keep the already buffered item when the user skips near the end of a song.
  func skipToSuccessor() -> Bool {
    guard wantsPlay, !seeking, let queue = player as? AVQueuePlayer,
      let queued, queued.status != .failed, queue.items().contains(where: { $0 === queued })
    else { return false }
    if queue.currentItem !== queued { queue.advanceToNextItem() }
    checkSuccessor()
    return true
  }

  func checkSuccessor() {
    guard let queued, player.currentItem === queued, wantsPlay else { return }
    onEnd?()
  }

  func cancelSuccessor() {
    guard let queued else { return }
    queueObserver = nil
    self.queued = nil
    player.actionAtItemEnd = .pause
    if player.currentItem === queued { player.pause() }
    (player as? AVQueuePlayer)?.remove(queued)
  }

  func transferQueue(to next: StreamDeck) -> Bool {
    guard let queued, player.currentItem === queued else { return false }
    queueObserver = nil
    self.queued = nil
    player.actionAtItemEnd = .pause
    let empty = next.player
    next.player = player
    player = empty
    next.wantsPlay = true
    next.resetProgress()
    next.observePlayback(queued)
    next.measure(queued)
    return true
  }

  private var loader: ListeningLoader? { willSet { loader?.cancel() } }
  private var nativeOnly = false
  private weak var startingItem: AVPlayerItem?

  // Only accelerate the initial, user-requested start. Leave preroll, seeks
  // and recovery from later stalls under AVPlayer's normal buffering policy.
  private func checkStart() {
    guard let item = startingItem, item === player.currentItem else { return }
    if !wantsPlay || seeking || player.timeControlStatus == .playing {
      startingItem = nil
      item.preferredForwardBufferDuration = 20
      return
    }
    guard item.status == .readyToPlay, player.reasonForWaitingToPlay == .toMinimizeStalls else { return }
    let now = item.currentTime().seconds
    let buffered = item.loadedTimeRanges.contains { value in
      let range = value.timeRangeValue
      return range.start.seconds <= now + 0.05 && range.end.seconds - now >= 0.75
    }
    guard buffered || item.isPlaybackLikelyToKeepUp else { return }
    startingItem = nil
    player.playImmediately(atRate: 1)
    item.preferredForwardBufferDuration = 20
  }

  private func makeItem(_ media: PlaybackResource) -> AVPlayerItem {
    loader = nativeOnly ? nil : ListeningLoader(media, owner: cacheOwner, track: track.id.storageKey)
    let asset = loader?.asset ?? AVURLAsset(url: media.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: media.isLocal || media.url.isFileURL || media.format?.lowercased() == "flac"])
    let item = AVPlayerItem(asset: asset)
    item.preferredForwardBufferDuration = 20
    return item
  }

  private func observePlayback(_ item: AVPlayerItem) {
    if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
    if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    failureObserver = NotificationCenter.default.addObserver(
      forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main
    ) { [weak self, weak item] note in
      MainActor.assumeIsolated {
        guard let self, let item, self.player.currentItem === item, self.wantsPlay else { return }
        self.itemFailed(note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError,
                        lastPosition: self.lastSample)
      }
    }
    endObserver = NotificationCenter.default.addObserver(
      forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
    ) { [weak self, weak item] _ in
      MainActor.assumeIsolated {
        guard let self, let item, self.queued == nil, self.player.currentItem === item, self.wantsPlay,
          !self.seeking || self.startAt >= (self.duration ?? .infinity) - 0.02 else { return }
        self.wantsPlay = false
        self.ended = true
        self.onEnd?()
      }
    }
  }

  private func attach(_ media: PlaybackResource) {
    cancelSuccessor()
    let item = makeItem(media)
    startingItem = wantsPlay && startAt == 0 && !media.isLocal ? item : nil
    if startingItem != nil { item.preferredForwardBufferDuration = 2 }
    observePlayback(item)
    player.replaceCurrentItem(with: item)
    seeking = startAt > 0
    if wantsPlay && !seeking { player.play() }
    // A paused item keeps buffering. Once it is ready, preroll so the first frames are hot.
    // (Prerolling before the item is ready raises an exception.)
    statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
      guard item.status == .readyToPlay else { return }
      Task { @MainActor in
        guard let self, self.player.currentItem === item else { return }
        if self.seeking {
          self.runPendingSeek()
          return
        }
        self.checkStart()
        guard self.preloading, !self.wantsPlay,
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
