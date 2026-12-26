import AVFoundation
import SwiftUI

struct Song: Identifiable, Hashable {
  let id: Int
  let title: String
  let artist: String
  let platform: MusicPlatform
  // Only automatic selections carry an alternate. It is queue context, not song identity.
  var alternateID: Int? = nil
  static func == (lhs: Song, rhs: Song) -> Bool {
    lhs.id == rhs.id && lhs.platform == rhs.platform && lhs.title == rhs.title && lhs.artist == rhs.artist
  }
  func hash(into hasher: inout Hasher) { hasher.combine(id) }
  var source: String { platform.displayName }
  /// Stands in before anything has been played. Never shown: the mini player waits for a real song.
  static let idle = Song(id: 0, title: "未在播放", artist: "", platform: .cloud)
  var sampleLength: String {
    guard let ms = remote?.durationMS, ms > 0 else { return "–:––" }
    return String(format: "%d:%02d", ms / 60000, ms / 1000 % 60)
  }
}

@MainActor @Observable final class ListeningActivity {
  private let prefs = UserDefaults.musicPreferences
  /// History and searches belong to one account; signed out uses its own shelf.
  private(set) var owner = "guest"
  private var played: [Int] {
    didSet { prefs.set(played, forKey: key("playedIDs")) }
  }
  private(set) var searches: [String] {
    didSet { prefs.set(searches, forKey: key("searchTerms")) }
  }
  /// How many songs the local history keeps.
  static let limit = 500
  init() {
    played = UserDefaults.musicPreferences.array(forKey: "playedIDs") as? [Int] ?? []
    searches = UserDefaults.musicPreferences.stringArray(forKey: "searchTerms") ?? []
  }
  private func key(_ base: String) -> String { owner == "guest" ? base : base + "." + owner }
  // Keep the existing NetEase history when both accounts are connected.
  // QQ-only sessions must never write their searches or plays to the guest shelf.
  @ObservationIgnored private var cloudOwner: String?
  @ObservationIgnored private var qqOwner: String?
  func use(account: String?) {
    cloudOwner = account
    switchHistory()
  }
  func useQQ(account: String?) {
    qqOwner = account
    switchHistory()
  }
  private func switchHistory() {
    let next = cloudOwner ?? qqOwner.map { "qq." + $0 } ?? "guest"
    guard next != owner else { return }
    flushStats()
    owner = next
    played = prefs.array(forKey: key("playedIDs")) as? [Int] ?? []
    searches = prefs.stringArray(forKey: key("searchTerms")) ?? []
    stats = Self.loadStats(prefs, key("stats.v1"))
    lastHeard = nil
  }
  /// Listening time and play counts on this device, per account.
  private(set) var stats = ListeningActivity.loadStats(.musicPreferences, "stats.v1")
  @ObservationIgnored private var lastHeard: Date?
  @ObservationIgnored private var statsDirty = false
  @ObservationIgnored private var statsSaved = Date.distantPast
  static func loadStats(_ prefs: UserDefaults, _ key: String) -> ListeningStats {
    prefs.data(forKey: key).flatMap { try? JSONDecoder().decode(ListeningStats.self, from: $0) } ?? ListeningStats()
  }
  /// Called on each playback tick while audio is actually playing.
  func heard(at now: Date = .now) {
    defer { lastHeard = now }
    guard let last = lastHeard else { return }
    let gap = now.timeIntervalSince(last)
    // A long gap means playback stopped in between; it is not listening time.
    guard gap > 0, gap < 3 else { return }
    stats.add(seconds: gap, at: now)
    statsDirty = true
    if now.timeIntervalSince(statsSaved) > 30 { flushStats(now) }
  }
  func pausedListening() {
    lastHeard = nil
    flushStats()
  }
  /// Writes stats at most every 30 seconds, off the hot path.
  func flushStats(_ now: Date = .now) {
    guard statsDirty, let data = try? JSONEncoder().encode(stats) else { return }
    prefs.set(data, forKey: key("stats.v1"))
    statsDirty = false
    statsSaved = now
  }
  var recent: [Song] { LibrarySongs.mergedRecordings(played.compactMap { Song.find($0) }, preferPlayable:false) }
  var recentIDs: [Int] { played }
  func listen(_ song: Song) {
    guard played.first != song.id, !UserDefaults.standard.bool(forKey: "silentPreview") else {
      return
    }
    let peer = song.recordingPeer
    played = [song.id] + played.filter { $0 != song.id && $0 != peer?.id }.prefix(Self.limit - 1)
    if let track = song.remote {
      let key = track.id.storageKey
      if let prior = peer?.remote?.id.storageKey, prior != key,
         let count = stats.songPlays.removeValue(forKey:prior) {
        stats.songPlays[key, default:0] += count
        stats.titles[prior] = nil
      }
      stats.play(id:key, title:song.title, artist:song.artist)
      statsDirty = true
    }
  }
  func forget(_ song: Song) {
    let peer = song.recordingPeer?.id
    played.removeAll { $0 == song.id || $0 == peer }
  }
  func clearPlays() { played = [] }
  func search(_ input: String) {
    let term = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty, term != searches.first else { return }
    searches =
      [term] + searches.filter { $0.caseInsensitiveCompare(term) != .orderedSame }.prefix(11)
  }
  func removeSearch(_ term: String) { searches.removeAll { $0 == term } }
  func clearSearches() { searches = [] }
}

extension StreamDeck {
  /// Hands the end of the song to the player.
  fileprivate func wired(to player: Player) -> StreamDeck {
    onEnd = { [weak player, weak self] in
      guard let player, let self else { return }
      player.deckEnded(self)
    }
    onSeekMiss = { [weak player, weak self] actual in
      guard let player, let self else { return }
      player.seekMissed(self, at: actual)
    }
    onStall = { [weak player, weak self] in
      guard let player, let self else { return }
      player.observeAudio(.stalled, stage: .load, source: self)
    }
    return self
  }
}

/// How the queue continues after a song ends.
enum PlayMode: Int, CaseIterable, Codable {
  case sequence, repeatAll, repeatOne, shuffle
  var title: String {
    switch self {
    case .sequence: "顺序播放"
    case .repeatAll: "列表循环"
    case .repeatOne: "单曲循环"
    case .shuffle: "随机播放"
    }
  }
  var icon: String {
    switch self {
    case .sequence: "arrow.right"
    case .repeatAll: "repeat"
    case .repeatOne: "repeat.1"
    case .shuffle: "shuffle"
    }
  }
  var next: PlayMode { PlayMode(rawValue: (rawValue + 1) % PlayMode.allCases.count) ?? .sequence }
}

enum Shuffle {
  /// A fresh random order that does not start with any of the `recent` songs, so a new pass
  /// never repeats what was just heard.
  static func order(_ songs: [Song], avoiding recent: [Int]) -> [Song] {
    let mixed = songs.shuffled()
    let window = Set(recent.prefix(max(1, min(10, songs.count / 2))))
    return mixed.filter { !window.contains($0.id) } + mixed.filter { window.contains($0.id) }
  }
}

/// The page or list a queue came from, shown in the queue panel.
private struct QueueSourceKey: EnvironmentKey { static let defaultValue: String? = nil }
extension EnvironmentValues {
  var queueSource: String? {
    get { self[QueueSourceKey.self] }
    set { self[QueueSourceKey.self] = newValue }
  }
}

@MainActor @Observable final class Player {
  let activity = ListeningActivity()
  let cloud = CloudConnection(cacheRoot: URL.applicationSupportDirectory.appendingPathComponent("Home.v1"))
  @ObservationIgnored let remote = RemoteControl()
  /// Plays online tracks through the shared queue, history and player.
  func stream(_ song: MusicTrack, in tracks: [MusicTrack]) {
    let songs = OnlineCatalog.shared.songs(for: tracks)
    guard let selected = OnlineCatalog.shared.song(for: song) else { return }
    select(selected, in: songs.contains(selected) ? songs : [selected])
  }
  private var deck: StreamDeck? {
    willSet {
      if deck !== newValue {
        remote.stopScan()
        cancelAlternate()
        cancelQualityChange()
      }
    }
  }
  @ObservationIgnored private var qualityTask: Task<Void, Never>?
  private(set) var pendingLevel: String?
  private var nextDeck: StreamDeck?
  /// Waiting for an online song's audio to arrive.
  private(set) var buffering = false {
    didSet { if buffering != oldValue { remote.refresh(self) } }
  }
  var advancing: Bool { playing && !buffering && deck?.advancing == true }
  private(set) var lyrics = [String]()
  private(set) var lyricTimes: [Double]?
  private(set) var streamMedia: PlaybackResource?
  @ObservationIgnored private var detailTask: Task<Void,Never>?
  @ObservationIgnored private var lyricTask: Task<Void, Never>?
  /// What the current source actually delivers, for the quality badge.
  var qualityLabel: String {
    guard current.isOnline else { return "" }
    guard let media = streamMedia else { return "在线音源" }
    if media.isPreview { return "试听片段" }
    if media.isLocal { return "已下载 · " + (media.level.map(QualityLevel.label) ?? "本地") }
    if let level = media.level { return QualityLevel.label(level) + (media.bitrate.map { " \($0 / 1000)k" } ?? "") }
    switch media.quality {
    case .lossless: return "无损 FLAC"
    case .hiRes: return "Hi-Res"
    case .high: return "极高 320k"
    case .standard: return "标准音质"
    default: return "在线音源"
    }
  }
  /// Quality chosen by hand for the current song; cleared when the song changes.
  private(set) var manualLevel: String?
  /// Every audio link goes through here: merged, capped, cached per account, cooled down on refusal.
  @ObservationIgnored weak var musicAccounts: MusicAccounts?
  @ObservationIgnored private(set) lazy var qqCatalog = QQCatalog(login: { [weak self] in self?.musicAccounts?.qqSession })
  @ObservationIgnored private(set) lazy var trackServices = TrackServices([cloud.service, qqCatalog])

  private(set) var qqLibrary = QQLibraryState()

  var usesQQRadio: Bool {
    roaming && (queueSource == "QQ 音乐漫游" || queueSource == "双平台漫游")
  }

  func sessionChanged(for platform: MusicPlatform) {
    // A pending handoff spans both accounts. Do not restart it under a new identity.
    if alternate != nil { pauseIfPlaying() }
    resolver.sessionChanged(for: platform)
    guard platform == .qq else { return }
    if usesQQRadio { restoreQueue(resume:false) }
    let qqUser = musicAccounts?.qqSession?.user
    activity.useQQ(account:qqUser)
    if current.platform == .qq { lyricTask?.cancel(); detailTask?.cancel() }
    for slot in richOrder where OnlineCatalog.shared.track(slot)?.id.platform == .qq {
      richCache[slot] = nil
    }
    richOrder.removeAll { richCache[$0] == nil }
    DownloadCenter.qq.use(account:qqUser, offlineOnly:qqUser == nil)
    qqLibrary = QQLibraryState(owner:qqUser,prefs:prefs)
    if musicAccounts?.qqSession?.encryptedUser != nil {
      let state = qqLibrary
      Task {
        guard state === qqLibrary else { return }
        await state.sync(.liked,catalog:qqCatalog)
        if state === qqLibrary { remote.refresh(self) }
      }
    }
    for entry in recent where entry.song.platform == .qq { entry.deck.stop() }
    recent.removeAll { $0.song.platform == .qq }
    scheduleEviction()
    if nextDeck?.track.id.platform == .qq || current.platform == .qq {
      deck?.cancelSuccessor()
      finishTransition(promote: false)
      nextDeck?.stop()
      nextDeck = nil
    }
    if current.platform == .qq, deck != nil {
      cancelQualityChange()
      cancelRecovery()
      deck?.stop()
      deck = makeDeck(current)
      loadLyrics(current)
      manualLevel = nil
      playing = false
      buffering = false
      streamMedia = nil
      applyVolume()
      remote.refresh(self)
    }
  }
  @ObservationIgnored private(set) lazy var resolver: PlaybackResolver = {
    let service = trackServices
    return PlaybackResolver { id, ladder in
      #if DEBUG
        if let debug = Player.debugResolver { return try await debug(id) }
      #endif
      return try await service.playback(for: id, levels: ladder)
    }
  }()
  private func makeDeck(_ song: Song, level: String? = nil) -> StreamDeck? {
    guard let track = song.remote else { return nil }
    let resolver = resolver
    let deck = StreamDeck(track: track) { [weak self] id in
      // A download plays first, unless the listener asked for a different quality by hand
      // and the network is there to stream it.
      if let local = DownloadCenter.center(id.platform).localResource(for: id),
        level == nil || local.level == level || !NetworkMonitor.shared.connected
      {
        PlaybackDiagnostics.shared.record(song: id.storageKey, stage: .resolve, .local, level: local.level)
        return local
      }
      let now = self?.current.remote?.id == id
      // A deck can outlive several network changes, including a stall and reload.
      let ladder = QualityPolicy.current.levels(manual: level)
      return try await resolver.resolve(track, levels: ladder, priority: now ? .current : .prefetch)
    }
    // A mixed-in song may lead into an album. Network policy can also change mid-song.
    if TransitionSettings.current.mode != .off { deck.enableContinuousQueue() }
    deck.invalidate = { [weak resolver] in resolver?.invalidate(track.id) }
    return deck.wired(to: self)
  }
  fileprivate func deckEnded(_ deck: StreamDeck) {
    guard playing, deck === self.deck else { return }
    if let next = nextDeck, let song = upcoming, next.track.id == song.remote?.id,
      deck.transferQueue(to: next) {
      #if DEBUG
        debugQueueTransfers += 1
      #endif
      promoteIncoming(next, song: song)
      applyVolume()
      return
    }
    // The outgoing song ended mid-crossfade: the incoming one simply carries on.
    if transition != nil { return finishTransition(promote: true) }
    advance()
  }
  /// Search hits can arrive without a cover. Fetch details once so artwork follows.
  private func fillDetails(_ song: Song) {
    detailTask?.cancel()
    guard let track = song.remote, track.artwork == nil || (track.id.platform == .cloud && track.albumID == nil) || (track.id.platform == .qq && track.qqAlbumMID == nil) else { return }
    let service = trackServices
    let token = ownerRevision
    detailTask = Task(priority:.utility) { [weak self] in
      // A quick skip should spend the available connection on the new audio link.
      do { try await Task.sleep(for:.milliseconds(180)) } catch { return }
      guard self?.ownerRevision == token, self?.current.id == song.id,
            let full = try? await service.detail(track.id),
            !Task.isCancelled, let self, token == ownerRevision, current.id == song.id else { return }
      _ = OnlineCatalog.shared.song(for: full)
      remote.refresh(self, artwork:true)
    }
  }
  /// Word timing, translation, romaji and credits for the current song, when NetEase has them.
  private(set) var richLyrics: RichLyrics?
  /// The lyric request for the current song failed; the lyric panel says so instead of "暂无歌词".
  private(set) var lyricsFailed = false
  private(set) var loadingLyrics = false

  func retryLyrics() {
    guard current.isOnline, lyricsFailed, !loadingLyrics else { return }
    loadLyrics(current)
  }
  @ObservationIgnored private var richCache = [Int: RichLyrics]()
  @ObservationIgnored private var richOrder = [Int]()
  /// The lyric clock: playback time moved by the listener's offset.
  private(set) var audioOutput: AudioSample.Output = .none
  var bluetoothOutput: Bool { audioOutput == .bluetooth }
  private(set) var songOffset = 0.0
  var lyricOffset: Double { LyricSettings.offset(bluetooth: bluetoothOutput, airPlay: audioOutput == .airplay) + songOffset }
  private func calibrationKey(_ song: Song) -> String {
    "lyrics.track.\(shelf ?? DownloadCenter.shared.owner).\(song.platform.rawValue).\(song.id)"
  }
  func calibrateSong(_ value: Double) {
    guard current.isOnline, value.isFinite else { return }
    songOffset = min(5, max(-5, (value * 20).rounded() / 20))
    if songOffset == 0 { prefs.removeObject(forKey: calibrationKey(current)) }
    else { prefs.set(songOffset, forKey: calibrationKey(current)) }
  }
  var lyricTime: Double { playbackTime + lyricOffset }
  /// The line being sung now, for sharing.
  var currentLyricLine: String? {
    guard !lyrics.isEmpty else { return nil }
    let timing = LyricTiming(times: lyricTimes, count: lyrics.count,
                             interval: duration / Double(lyrics.count), duration: duration)
    let index = timing.focus(at: lyricTime)
    return index >= 0 ? lyrics[index] : nil
  }
  private func apply(_ rich: RichLyrics) {
    richLyrics = rich
    lyrics = rich.lines.map(\.text)
    lyricTimes = rich.lines.map(\.time)
  }
  private func loadLyrics(_ song: Song) {
    lyricTask?.cancel()
    loadingLyrics = false
    songOffset = song.isOnline ? prefs.double(forKey: calibrationKey(song)) : 0
    lyricsFailed = false
    if let rich = richCache[song.id] { return apply(rich) }
    // Saved with the download: lyrics work offline too.
    if let id = song.remote?.id, let saved = DownloadCenter.center(id.platform).record(for: id)?.lyrics { return apply(saved) }
    richLyrics = nil
    lyrics = song.lyricLines
    lyricTimes = song.isOnline ? OnlineCatalog.shared.cachedLyricTimes(song.id) : nil
    guard song.isOnline, let track = song.remote else { return }
    let service = trackServices
    let fallback = cloud.service
    loadingLyrics = true
    lyricTask = Task { [weak self] in
      defer {
        if !Task.isCancelled, self?.current == song { self?.loadingLyrics = false }
      }
      do {
        let rich = try await service.cachedLyrics(for: track.id, owner: DownloadCenter.center(track.id.platform).cacheOwner)
        guard !Task.isCancelled, let self else { return }
        self.richCache[song.id] = rich
        self.richOrder.append(song.id)
        if self.richOrder.count > 40 { self.richCache[self.richOrder.removeFirst()] = nil }
        if self.current == song { self.apply(rich) }
      } catch {
        // Fall back to the plain lyric route; report only if that fails too.
        guard !Task.isCancelled, OnlineCatalog.shared.cachedLyrics(song.id) == nil else { return }
        do {
          guard track.id.platform == .cloud else { throw ServiceError.unavailable }
          let lines = try await fallback.lyrics(for: track.id)
          guard !Task.isCancelled else { return }
          OnlineCatalog.shared.store(rawLyrics: lines, for: song.id)
          if let self, self.current == song {
            self.lyrics = song.lyricLines
            self.lyricTimes = OnlineCatalog.shared.cachedLyricTimes(song.id)
          }
        } catch {
          if !Task.isCancelled, let self, self.current == song { self.lyricsFailed = true }
        }
      }
    }
  }
  private struct Snapshot: Codable {
    let ids: [Int]
    let current: Int
    let seconds: Double
    let volume: Float
    var mode: PlayMode? = nil
    var source: String? = nil
    var original: [Int]? = nil
    var alternates: [Int:Int]? = nil
    func song(_ id: Int) -> Song? {
      guard var song = Song.find(id) else { return nil }
      song.alternateID = alternates?[id]
      return song
    }
  }
  // One in-memory edit per account. Never rewind a song that kept playing.
  private var queueUndo: (title: String, snapshot: Snapshot)?
  var queueUndoTitle: String? { roaming ? nil : queueUndo?.title }
  var canRestoreClearedQueue: Bool { queueUndoTitle != nil }

  private func rememberQueue(_ title: String = "撤销清空") {
    guard !roaming, current.isOnline, !queue.isEmpty else { return }
    queueUndo = (title, Snapshot(ids: queue.map(\.id), current: current.id, seconds: playbackTime,
      volume: volume, mode: mode, source: queueSource, original: originalOrder?.map(\.id), alternates: alternateSlots(queue)))
  }

  func undoClear() { undoQueueEdit() }

  func undoQueueEdit() {
    guard !roaming, let saved = queueUndo?.snapshot else { return }
    let songs = saved.ids.compactMap(saved.song)
    guard songs.count == saved.ids.count, let song = songs.first(where: { $0.id == saved.current }) else {
      queueUndo = nil
      show("原队列已不可用")
      return
    }
    let stopped = queue.isEmpty
    if stopped {
      guard prepare(song) else { return }
      seek(saved.seconds, persist: false)
    } else if !songs.contains(current) { return }
    queue = songs
    let ids = Set(saved.ids)
    originalOrder = saved.original?.filter { ids.contains($0) }.compactMap(saved.song)
    queueSource = saved.source
    mode = saved.mode ?? .sequence
    queueUndo = nil
    invalidateNext()
    save()
    show(stopped ? "队列已恢复，轻点播放继续" : "已恢复播放队列")
  }
  private var outputVolume: Float {
    #if DEBUG
      if ProcessInfo.processInfo.environment["MUSIC_TEST_SUITE"] != nil
        || UserDefaults.standard.bool(forKey: "silentPreview")
      {
        return 0
      }
    #endif
    return volume
  }
  var volume: Float = 0.6 {
    didSet { applyVolume() }
  }
  private(set) var queue: [Song] = []
  private(set) var current = Song.idle {
    didSet { replacedSourceID = nil }
  }
  private(set) var replacedSourceID: Int?
  /// Where the queue came from (歌单名、每日推荐…).
  private(set) var queueSource: String?
  /// The queue before shuffling, so turning shuffle off restores the original order.
  private var originalOrder: [Song]?
  private(set) var mode: PlayMode = .sequence
  // Until account restoration finishes we neither read nor write any user's shelf.
  private let prefs: UserDefaults
  private var shelf: String?
  private var ownerRevision = 0
  /// Short, non-blocking messages such as a skipped song. Cleared after a few seconds.
  private(set) var notice: String?
  @ObservationIgnored private var noticeTask: Task<Void, Never>?
  /// Waiting for the network to come back before resuming.
  private(set) var waitingForNetwork = false
  var playbackRequested: Bool { playing || waitingForNetwork }
  @ObservationIgnored private var recoveryDeadline: ContinuousClock.Instant?
  @ObservationIgnored private var recovery: Task<Void, Never>?
  @ObservationIgnored private var retriedAt: Date?
  @ObservationIgnored private var continuationTask: Task<Void, Never>?
  private func cancelRecovery() {
    wasPlayingBeforeInterruption = false
    advanceWhenFed = nil
    continuationTask?.cancel()
    continuationTask = nil
    recovery?.cancel()
    recovery = nil
    recoveryDeadline = nil
    waitingForNetwork = false
  }
  @ObservationIgnored private var failedInRow = 0
  @ObservationIgnored private var wasPlayingBeforeInterruption = false
  /// The app is in the background: the clock ticks slower to save power.
  var background = false {
    didSet { if background != oldValue && playing { observeAudio(); remote.refresh(self) } }
  }
  @ObservationIgnored private var audioState = AudioSample.Session.unknown
  @ObservationIgnored private var lastAudioSample: AudioSample?
  @ObservationIgnored private var nextSample = ContinuousClock.now
  @ObservationIgnored private var heartbeat = ContinuousClock.now
  @ObservationIgnored var outputState: () -> (AudioSample.Output, Bool) = {
    let session = AVAudioSession.sharedInstance()
    return (AudioSample.Output(session.currentRoute.outputs.first?.portType), session.outputVolume == 0)
  }

  @ObservationIgnored private var missingOutputSince: ContinuousClock.Instant?
  @ObservationIgnored private var lastOutputAttempt: ContinuousClock.Instant?

  // Require consecutive observations. A brief handoff, mute or suspended app is not an outage.
  func checkOutput(now: ContinuousClock.Instant = .now) {
    guard playing, advancing, audioState == .activated, volume > 0,
      transition == nil, let deck else { missingOutputSince = nil; return }
    let (route, muted) = outputState()
    guard !muted else { missingOutputSince = nil; return }
    if route != .none {
      missingOutputSince = nil
      if deck.volume == 0 && appliedLoudness > 0 { applyVolume() }
      return
    }
    guard let since = missingOutputSince, since.duration(to: now) < .seconds(8) else {
      missingOutputSince = now
      return
    }
    guard since.duration(to: now) >= .seconds(3) else { return }
    missingOutputSince = nil
    if lastOutputAttempt.map({ $0.duration(to: now) >= .seconds(60) }) ?? true {
      lastOutputAttempt = now
      if activateAudio(), outputState().0 != .none {
        observeAudio(.audio, stage: .session)
        return
      }
    }
    pauseIfPlaying()
    show("未检测到音频输出，已暂停。请检查耳机或播放设备后继续")
  }

  fileprivate func observeAudio(_ event: PlaybackCategory? = nil, stage: PlaybackStage = .play,
                                code: Int? = nil, source: StreamDeck? = nil) {
    let source = source ?? deck
    let (output, zero) = outputState()
    if audioOutput != output { audioOutput = output }
    let media = source?.resource
    let level = media?.level ?? media.map { resource in
      switch resource.quality {
      case .high: return "exhigh"
      case .hiRes: return "hires"
      default: return resource.quality.rawValue
      }
    }
    let sample = AudioSample(motion: source?.motion ?? .paused, output: output,
      volume: zero ? .systemZero : source?.muted == true ? .playerZero : .nonzero,
      session: audioState, network: NetworkMonitor.shared.link,
      phase: background ? .background : .foreground,
      quality: level.flatMap(AudioSample.Quality.init(rawValue:)) ?? .unknown,
      format: media?.format.map { AudioSample.Format(rawValue: $0.lowercased()) ?? .other } ?? .unknown)
    nextSample = .now.advanced(by: .seconds(2))
    guard event != nil || sample != lastAudioSample || ContinuousClock.now >= heartbeat else { return }
    lastAudioSample = sample
    heartbeat = .now.advanced(by: .seconds(60))
    PlaybackDiagnostics.shared.record(song: "-", stage: stage, event ?? sample.category, code: code, sample: sample)
  }
  @ObservationIgnored private var clock: Task<Void, Never>?
  private(set) var playing = false {
    didSet {
      guard playing != oldValue else { return }
      clock?.cancel()
      remote.refresh(self)
      guard playing else {
        clock = nil
        cancelAlternate()
        activity.pausedListening()
        missingOutputSince = nil
        return
      }
      observeAudio()
      clock = Task { [weak self] in
        var checkpoint = ContinuousClock.now
        while !Task.isCancelled {
          let interval = self?.tickInterval ?? .milliseconds(200)
          do { try await Task.sleep(for: interval) } catch { return }
          guard let self, self.playing else { return }
          self.tick()
          if !Task.isCancelled, !self.roaming, self.advancing, checkpoint.duration(to: .now) >= .seconds(5) {
            self.save()
            checkpoint = .now
          }
        }
      }
    }
  }
  /// Fast while a crossfade runs, slow in the background, normal otherwise.
  private var tickInterval: Duration {
    if transition != nil || adjustingLoudness { return .milliseconds(40) }
    if duration > 0, duration - position <= 13, nextDeck != nil, deck?.hasSuccessor == false {
      let settings = TransitionSettings.current
      if settings.mode == .autoMix, duration - position <= settings.seconds + 0.5 {
        return .milliseconds(25)
      }
    }
    // Sample more often during the lead-in, even with the screen off.
    if background, duration > 0, duration - position <= 14 {
      let fade = TransitionSettings.current.fade
      if fade > 0, duration - position <= fade + 1.5 { return .milliseconds(100) }
    }
    return background ? .seconds(1) : .milliseconds(200)
  }
  var position = 0.0
  var playbackTime: Double {
    playing ? (deck?.currentTime ?? position) : position
  }
  var duration = 0.0
  func remainingSeconds(at elapsed: Double) -> Int? {
    guard duration > 0 else { return nil }
    return max(playing ? 1 : 0, Int(ceil(duration - elapsed)))
  }
  var favorites = Set<Int>() {
    didSet {
      if let shelf { prefs.set(Array(favorites), forKey: "liked." + shelf) }
      let slot = current.platform == .qq ? current.recordingPeer?.id : current.id
      if let slot, oldValue.contains(slot) != favorites.contains(slot) { remote.refresh(self) }
    }
  }
  var favorite: Bool { isLiked(current) }
  private var savingCloudLikes = Set<Int>()
  func savingLike(_ song:Song) -> Bool {
    [song,song.recordingPeer].compactMap { $0 }.contains { match in
      if match.platform == .cloud { return savingCloudLikes.contains(match.id) }
      return match.remote.map { qqLibrary.pending.contains($0.id) } ?? false
    }
  }
  func likedSources(_ song:Song) -> [Song] {
    [song, song.recordingPeer].compactMap { $0 }.filter { directlyLiked($0) }
  }
  func isLiked(_ song:Song) -> Bool {
    directlyLiked(song) || song.recordingPeer.map(directlyLiked) == true
  }
  private func directlyLiked(_ song: Song) -> Bool {
    if song.platform == .qq { return song.remote.map { qqLibrary.liked.contains($0.id) } ?? false }
    return favorites.contains(song.id)
  }
  var problem: String?

  init(prefs: UserDefaults = .musicPreferences) {
    self.prefs = prefs
    audioOutput = outputState().0
    cloud.onOfflineOwner = { [weak self] id in
      guard let self else { return }
      let center = DownloadCenter.shared
      center.use(account: id, offlineOnly: true)
      guard self.shelf != center.owner else { return }
      self.accountChanged()
      self.activity.use(account: id)
    }
    cloud.onOwner = { [weak self] id in
      guard let self else { return }
      let center = DownloadCenter.shared
      let continuingOffline = center.offlineOnly && self.shelf == DownloadCenter.folderName(for: id) && id != nil
      center.use(account: id)
      if continuingOffline { return }
      self.accountChanged()
      self.activity.use(account: id)
    }
    cloud.onLikes = { [weak self] slots in
      guard let self, let owner = self.cloud.account?.userID,
            self.shelf == DownloadCenter.folderName(for: owner) else { return }
      // Likes mirror the NetEase account.
      self.favorites = slots
    }
    remote.attach(self)
    // Songs in use are never dropped from the catalog to make room.
    OnlineCatalog.shared.protected = { [weak self] in
      guard let self else { return [] }
      var keep = Set(self.queue.map(\.id)).union(self.favorites).union(self.activity.recentIDs)
      keep.insert(self.current.id)
      keep.formUnion(self.queue.compactMap(\.alternateID))
      if let saved = self.previous { keep.formUnion(saved.queue.compactMap(\.alternateID)) }
      if let undo = self.queueUndo {
        keep.formUnion(undo.snapshot.ids)
        if let slots = undo.snapshot.alternates { keep.formUnion(slots.values) }
      }
      keep.formUnion(self.cloud.liked.map(\.id))
      keep.formUnion(self.cloud.daily.map(\.id))
      keep.formUnion(self.qqLibrary.favorites.map(\.id))
      keep.formUnion(self.qqLibrary.dailySongs.map(\.id))
      for r in DownloadCenter.currentRecords {
        if let slot = OnlineCatalog.shared.slot(of: r.track.id) { keep.insert(slot) }
      }
      return keep
    }
    NetworkMonitor.shared.onCostChange = { [weak self] in
      if NetworkMonitor.shared.connected { self?.networkPolicyChanged(.current) }
      DownloadCenter.pumpAll()
    }
    NetworkMonitor.shared.onRestore = { [weak self] in
      self?.pathRestored()
      self?.cloud.pathRestored()
      if let accounts = self?.musicAccounts, accounts.qqSession == nil, accounts.savedQQOwner() != nil {
        Task { await accounts.restoreQQ() }
      }
      DownloadCenter.pumpAll()
    }
    let service = trackServices
    DownloadCenter.shared.resolve = { [weak self] id in
      guard id.platform == .cloud else { throw ServiceError.unavailable }
      let choice = UserDefaults.musicPreferences.string(forKey: "quality.download") ?? "lossless"
      guard let self, let slot = OnlineCatalog.shared.slot(of: id), let track = OnlineCatalog.shared.track(slot)
      else { return try await service.playback(for: id, levels: QualityPolicy.ladder(from: choice)) }
      // Downloads share the player's merging, cap and refusal cooldown.
      return try await self.resolver.resolve(track, levels: QualityPolicy.ladder(from: choice), priority: .prefetch)
    }
    DownloadCenter.shared.lyrics = { id in try await service.richLyrics(for: id) }
    DownloadCenter.qq.lyrics = DownloadCenter.shared.lyrics
    DownloadCenter.qq.resolve = { [weak self] id in
      guard let self, self.musicAccounts?.qqSession != nil else { throw ServiceError.invalidSession }
      let choice = UserDefaults.musicPreferences.string(forKey:"quality.download") ?? "lossless"
      return try await self.qqCatalog.download(id, levels:QualityPolicy.ladder(from:choice))
    }
  }

  private func restorePlayback(_ owner: String) {
    // Legacy playback.v1, song, time, playMode and liked have no provable owner.
    favorites = Set(prefs.array(forKey: "liked." + owner) as? [Int] ?? [])
    guard let data = prefs.data(forKey: "playback.v1." + owner),
          let state = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
    mode = state.mode ?? .sequence
    volume = min(1, max(0, state.volume))
    var seen = Set<Int>()
    let restored = state.ids.compactMap(state.song).filter { seen.insert($0.id).inserted }
    guard let song = restored.first(where: { $0.id == state.current }), prepare(song) else { return }
    queue = restored
    queueSource = state.source
    originalOrder = state.original?.compactMap(state.song).filter { seen.contains($0.id) }
    seek(state.seconds, persist: false)
    remote.refresh(self)
    #if DEBUG
      if let fraction = UserDefaults.standard.object(forKey: "previewFraction") as? String,
         let value = Double(fraction) { seek(duration * value, persist: false) }
    #endif
  }

  private func prepare(_ song: Song, level: String? = nil, ready: StreamDeck? = nil) -> Bool {
    guard song.isOnline else { return false }
    // A prepared deck is reused only when it is for this song, at the default quality, and healthy.
    let reuse = level == nil && nextDeck?.track.id == song.remote?.id && nextDeck?.failure == nil ? nextDeck : nil
    // Going back to the song just left reuses its paused deck (link and buffered audio).
    let back = ready == nil && level == nil && reuse == nil ? takeRecent(song) : nil
    guard let next = ready ?? reuse ?? back ?? makeDeck(song, level: level) else {
      problem = "找不到这首歌的信息"
      return false
    }
    if reuse != nil, let id = song.remote?.id { resolver.promote(id) }
    finishTransition(promote: false)
    deck?.cancelSuccessor()
    if let old = deck, old !== next {
      // The same song at another quality is not kept: only the song being left is.
      if current == song { old.stop() } else { keepRecent(old, song: current) }
    }
    if nextDeck !== next { nextDeck?.stop() }
    nextDeck = nil
    if current != song {
      manualLevel = level
      crossfadeBlocked = nil
    }
    pendingHistory = true
    current = song
    deck = next
    applyVolume()
    let ms = song.remote?.durationMS ?? 0
    duration = next.duration ?? max(0, Double(ms) / 1000)
    position = 0
    buffering = false
    streamMedia = next.resource
    playing = false
    cancelRecovery()
    retriedAt = nil
    loadLyrics(song)
    fillDetails(song)
    remote.refresh(self, artwork: true)
    return true
  }

  private func alternateSlots(_ songs: [Song]) -> [Int:Int]? {
    var slots = [Int:Int]()
    for song in songs where song.alternateID != nil { slots[song.id] = song.alternateID }
    return slots.isEmpty ? nil : slots
  }

  func save() {
    guard let shelf else { return }
    #if DEBUG
      if UserDefaults.standard.bool(forKey: "silentPreview")
        || UserDefaults.standard.object(forKey: "previewFraction") != nil
      {
        return
      }
    #endif
    let snapshot = Snapshot(
      ids: (previous?.queue ?? queue).map(\.id),
      current: previous?.song.id ?? current.id, seconds: previous?.time ?? playbackTime,
      volume: volume, mode: mode, source: previous == nil ? queueSource : previous?.source,
      original: (previous == nil ? originalOrder : previous?.original)?.map(\.id),
      alternates: alternateSlots(previous?.queue ?? queue))
    if let data = try? JSONEncoder().encode(snapshot) {
      prefs.set(data, forKey: "playback.v1." + shelf)
    }
  }

  // MARK: Roaming

  private var previous: (queue: [Song], song: Song, time: Double, playing: Bool, source: String?, original: [Song]?)?
  var roaming: Bool { previous != nil }
  /// A roaming refill failed; the roam screen offers a retry.
  private(set) var roamFeedFailed = false

  func startRoaming(_ song: Song, in songs: [Song], source: String = "漫游", autoplay: Bool = true, feed: (@MainActor () async -> [Song])? = nil) {
    let saved = previous ?? (queue, current, playbackTime, playing, queueSource, originalOrder)
    guard songs.contains(song), prepare(song) else { return }
    queueUndo = nil
    previous = saved
    queueSource = source
    queue = songs
    originalOrder = nil
    cancelFeed()
    roamFeed = feed
    roamFeedFailed = false
    remote.refresh(self)
    if autoplay { toggle() }
    topUpRoaming()
  }
  /// Supplies more songs while roaming an endless channel such as the personal radio.
  private var roamFeed: (@MainActor () async -> [Song])?
  private var feedTask: Task<Void, Never>?
  /// Advance once the next batch arrives (the queue ran out while it was loading).
  private struct FeedAction {
    var remove = false
    var ended = false
    var autoplay = true
  }
  @ObservationIgnored private var advanceWhenFed: FeedAction?
  /// Songs heard while roaming, so a refill never brings them straight back.
  @ObservationIgnored private var roamHeard = Set<Int>()
  private func cancelFeed() {
    feedTask?.cancel()
    feedTask = nil
    roamFeed = nil
    advanceWhenFed = nil
  }
  /// Refills the roaming queue three songs before it runs out, deduplicated, with retries.
  func topUpRoaming(force: Bool = false) {
    guard roaming, let feed = roamFeed, feedTask == nil, let i = queue.firstIndex(of: current),
      force || i >= queue.count - 3
    else { return }
    feedTask = Task { @MainActor in
      var fresh = [Song]()
      for attempt in 0..<3 {
        if attempt > 0 {
          do { try await Task.sleep(for: .seconds(Double(attempt) * 1.5)) } catch { return }
        }
        let more = await feed()
        guard !Task.isCancelled else { return }
        var ids = Set(queue.map(\.id)).union(roamHeard)
        fresh = more.filter { ids.insert($0.id).inserted }
        if !fresh.isEmpty { break }
      }
      feedTask = nil
      guard roaming, roamFeed != nil else { return }
      guard !fresh.isEmpty else {
        roamFeedFailed = true
        if let action = advanceWhenFed {
          advanceWhenFed = nil
          if action.ended { finish() }
          show("暂时没有更多推荐，可在漫游页重试")
        }
        return
      }
      roamFeedFailed = false
      queue.append(contentsOf: fresh)
      trimRoamingQueue()
      remote.refresh(self)
      if let action = advanceWhenFed {
        advanceWhenFed = nil
        if action.remove { skipRoaming(current) } else { move(1, autoplay: action.autoplay) }
      }
      save()
    }
  }
  /// Long sessions keep only the last 30 heard songs in the roaming queue.
  private func trimRoamingQueue() {
    guard let i = queue.firstIndex(of: current), i > 30 else { return }
    let dropped = queue.prefix(i - 30)
    roamHeard.formUnion(dropped.map(\.id))
    queue.removeFirst(i - 30)
  }
  /// Drops a song from the roaming queue and moves on if it was playing.
  func skipRoaming(_ song: Song) {
    guard roaming, queue.contains(song) else { return }
    if song == current {
      if queue.last == song, roamFeed != nil {
        advanceWhenFed = FeedAction(remove: true, ended: advanceWhenFed?.ended == true)
        topUpRoaming(force: true)
        return
      }
      guard queue.count > 1 else { return }
      move(1)
      guard current != song else { return }
    }
    roamHeard.insert(song.id)
    queue.removeAll { $0 == song }
    invalidateNext()
    topUpRoaming()
  }

  func restoreQueue(resume:Bool = true) {
    guard let saved = previous else { return }
    previous = nil
    roamHeard = []
    cancelFeed()
    // Roaming started before anything else had played: go back to that idle state.
    guard saved.song.isOnline, prepare(saved.song) else {
      stopAll()
      return
    }
    queue = saved.queue
    originalOrder = saved.original
    queueSource = saved.source
    seek(saved.time)
    if resume && saved.playing { toggle() }
  }

  private func stopAll() {
    detailTask?.cancel()
    cancelRecovery()
    dropRecent()
    finishTransition(promote: false)
    deck?.stop()
    deck = nil
    nextDeck?.stop()
    nextDeck = nil
    playing = false
    buffering = false
    queue = []
    originalOrder = nil
    current = .idle
    streamMedia = nil
    manualLevel = nil
    duration = 0
    loadLyrics(current)
    position = 0
    remote.clear()
    save()
  }

  // MARK: Queue

  func select(_ song: Song, in songs: [Song], from source: String? = nil) {
    guard songs.contains(song), prepare(song) else { return }
    queueUndo = nil
    previous = nil
    roamHeard = []
    cancelFeed()
    queueSource = source
    if mode == .shuffle {
      originalOrder = songs
      queue = [song] + Shuffle.order(songs.filter { $0 != song }, avoiding: activity.recentIDs)
    } else {
      originalOrder = nil
      queue = songs
    }
    failedInRow = 0
    toggle()
    if !playing { remote.refresh(self) }
  }

  /// Plays a list in a fresh random order and turns shuffle on.
  func shuffle(_ songs: [Song], from source: String? = nil) {
    guard !songs.isEmpty else { return }
    if mode != .shuffle { mode = .shuffle }
    let order = Shuffle.order(songs, avoiding: activity.recentIDs)
    select(order[0], in: songs, from: source)
  }

  func setMode(_ next: PlayMode) {
    guard next != mode else { return }
    if !queue.isEmpty { queueUndo = nil }
    let wasShuffle = mode == .shuffle
    mode = next
    guard !roaming else { return }
    if next == .shuffle && !wasShuffle && !queue.isEmpty {
      originalOrder = queue
      let rest = queue.filter { $0 != current }
      queue = (queue.contains(current) ? [current] : []) + Shuffle.order(rest, avoiding: activity.recentIDs)
    } else if wasShuffle && next != .shuffle, let original = originalOrder {
      let kept = original.filter { queue.contains($0) }
      queue = kept + queue.filter { !kept.contains($0) }
      originalOrder = nil
    }
    invalidateNext()
    save()
  }

  func requestPlay() {
    guard !playing else { return }
    cancelRecovery()
    toggle()
  }

  func pauseIfPlaying() {
    remote.stopScan()
    cancelRecovery()
    if playing { toggle() }
  }

  func toggle() {
    remote.stopScan()
    if waitingForNetwork { return pauseIfPlaying() }
    cancelRecovery()
    retriedAt = nil
    deck?.checkSuccessor()
    guard let deck else { return }
    if playing {
      position = deck.currentTime
      deck.pause()
      observeAudio()
      nextDeck?.pause()
      finishTransition(promote: false)
      playing = false
      buffering = false
    } else {
      guard activateAudio() else { return }
      if TransitionSettings.current.mode != .off { deck.enableContinuousQueue() }
      applyVolume()
      deck.play(from: position, deferPreview:pendingHistory && current.alternateID != nil && manualLevel == nil)
      buffering = deck.buffering
      playing = true
    }
    save()
  }

  func reorder(_ offsets: IndexSet, to destination: Int) {
    guard !offsets.isEmpty, offsets.allSatisfy(queue.indices.contains),
      (0...queue.count).contains(destination)
    else { return }
    var reordered = queue
    reordered.move(fromOffsets: offsets, toOffset: destination)
    guard reordered != queue else { return }
    rememberQueue("撤销排序")
    queue = reordered
    invalidateNext()
    save()
  }

  /// Puts songs right after the current one, moving them if already queued.
  func playNext(_ song: Song) {
    playNext([song])
  }

  func playNext(_ songs: [Song]) {
    var ids = Set<Int>()
    let next = songs.filter { $0.isOnline && $0.id != current.id && ids.insert($0.id).inserted }
    guard let first = next.first else { return }
    guard current.isOnline, queue.contains(current) else {
      select(first, in: next)
      return
    }
    var reordered = queue.filter { !ids.contains($0.id) }
    guard let index = reordered.firstIndex(of: current) else { return }
    reordered.insert(contentsOf: next, at: index + 1)
    guard reordered != queue else { show("已在接下来的播放顺序中"); return }
    if reordered.count == queue.count { rememberQueue("撤销排序") } else { queueUndo = nil }
    queue = reordered
    if let original = originalOrder {
      let existing = Set(original.map(\.id))
      originalOrder = original + next.filter { !existing.contains($0.id) }
    }
    invalidateNext()
    show(next.count == 1 ? "将在下一首播放《\(first.title)》" : "已安排接下来播放的 \(next.count) 首歌")
    save()
  }

  /// Adds songs to the end of the queue, skipping ones already in it.
  func enqueue(_ songs: [Song]) {
    var seen = Set(queue.map(\.id))
    let fresh = songs.filter { $0.isOnline && seen.insert($0.id).inserted }
    guard !fresh.isEmpty else {
      if !songs.isEmpty { show("歌曲已在队列中") }
      return
    }
    guard current.isOnline, !queue.isEmpty else {
      select(fresh[0], in: fresh)
      return
    }
    queueUndo = nil
    queue.append(contentsOf: fresh)
    originalOrder?.append(contentsOf: fresh)
    invalidateNext()
    show(fresh.count == 1 ? "已添加到队列末尾" : "已添加 \(fresh.count) 首到队列末尾")
    save()
  }

  /// Moving an existing selection keeps its queue order, even when tapped in reverse.
  func moveToEnd(_ ids: Set<Int>) {
    let offsets = IndexSet(queue.indices.filter { queue[$0] != current && ids.contains(queue[$0].id) })
    reorder(offsets, to: queue.count)
  }

  func remove(_ ids: Set<Int>) {
    guard !ids.isEmpty else { return }
    let remaining = queue.filter { !ids.contains($0.id) }
    guard remaining.count != queue.count else { return }
    guard !remaining.isEmpty else { clearQueue(); return }
    let priorUndo = queueUndo
    rememberQueue("撤销移除")
    if ids.contains(current.id), let i = queue.firstIndex(of: current) {
      let after = queue[(i + 1)...].first { !ids.contains($0.id) } ?? remaining[0]
      let resume = playbackRequested
      guard prepare(after) else { queueUndo = priorUndo; return }
      queue = remaining
      if resume { toggle() }
    } else {
      queue = remaining
    }
    originalOrder?.removeAll { ids.contains($0.id) }
    invalidateNext()
    save()
  }

  /// Keeps the playing song and drops everything after it.
  func clearUpcoming() {
    guard let i = queue.firstIndex(of: current) else { return }
    guard i + 1 < queue.count else { return }
    rememberQueue()
    queue = Array(queue.prefix(through: i))
    let kept = Set(queue.map(\.id))
    originalOrder = originalOrder?.filter { kept.contains($0.id) }
    invalidateNext()
    save()
  }

  /// Stops playback and empties the queue.
  func clearQueue() {
    rememberQueue()
    previous = nil
    cancelFeed()
    queueSource = nil
    stopAll()
  }

  /// Drops a prepared next song when the queue order changes under it.
  private func invalidateNext() {
    defer { remote.refresh(self) }
    guard let next = nextDeck else { return }
    // Editing the tail must not throw away audio for an unchanged successor.
    if upcoming?.remote?.id == next.track.id {
      if !prefersContinuousQueue(.current) { deck?.cancelSuccessor() }
      return
    }
    deck?.cancelSuccessor()
    finishTransition(promote: false)
    next.stop()
    nextDeck = nil
  }

  /// The song that plays after the current one, if any.
  var upcoming: Song? {
    guard let i = queue.firstIndex(of: current) else { return nil }
    if mode == .repeatOne && !roaming { return nil }
    if i + 1 < queue.count { return queue[i + 1] }
    return mode == .repeatAll && !roaming && queue.count > 1 ? queue[0] : nil
  }

  /// Starts roaming from a song: it plays first, then songs NetEase finds similar.
  func roamSimilar(to song: Song) {
    guard song.platform == .cloud, let track = song.remote else { return }
    let service = cloud.service
    var seed = track.id
    startRoaming(song, in: [song]) {
      let more = (try? await service.similarSongs(seed)) ?? []
      let songs = OnlineCatalog.shared.songs(for: more)
      if let last = songs.last?.remote?.id { seed = last }
      return songs
    }
    queueSource = "相似漫游 · " + song.title
  }

  /// Heart mode starting from one song: it plays first, then songs like it from the liked list.
  func heartMode(from song: Song) {
    guard song.platform == .cloud, let track = song.remote, let liked = cloud.lists.first(where: \.isLikedList)?.id else {
      show("心动模式需要登录并同步「我喜欢的音乐」")
      return
    }
    let service = cloud.service
    var seed = track.id
    startRoaming(song, in: [song]) {
      let more = (try? await service.heartMode(from: seed, likedList: liked)) ?? []
      let songs = OnlineCatalog.shared.songs(for: more)
      if let last = songs.last?.remote?.id { seed = last }
      return songs
    }
    queueSource = "心动模式 · " + song.title
  }

  func jump(to song: Song) {
    guard let index = queue.firstIndex(of: song), let origin = queue.firstIndex(of: current) else {
      return
    }
    move(index - origin)
  }

  /// Skips by hand. Wraps around at either end.
  func move(_ delta: Int, autoplay: Bool = true) {
    guard !queue.isEmpty, let index = queue.firstIndex(of: current) else { return }
    // Skipping forward mid-crossfade lands on the song already fading in.
    if delta == 1, let fade = transition, upcoming == fade.song { return finishTransition(promote: true) }
    if delta == 1, playing, let next = nextDeck, next.track.id == upcoming?.remote?.id,
      deck?.skipToSuccessor() == true { return }
    if roaming, roamFeed != nil, delta > 0, index + delta >= queue.count {
      if advanceWhenFed == nil { advanceWhenFed = FeedAction(autoplay: autoplay) }
      topUpRoaming(force: true)
      return
    }
    let target = (index + delta + queue.count) % queue.count
    if roaming { roamHeard.insert(current.id) }
    guard prepare(queue[target]) else { return }
    if autoplay { toggle() } else { save() }
    topUpRoaming()
  }

  /// Previous: restarts the song if more than three seconds in, otherwise goes back one.
  func previousTrack(autoplay: Bool = true) {
    if playbackTime > 3 {
      seek(0)
    } else {
      move(-1, autoplay: autoplay)
    }
  }

  /// A song ended on its own: continue as the play mode says.
  private func advance() {
    failedInRow = 0
    if mode == .repeatOne && !roaming {
      seek(0, persist: false)
      deck?.play(from: 0)
      playing = true
      return
    }
    guard let i = queue.firstIndex(of: current) else {
      finish()
      return
    }
    if i + 1 < queue.count {
      if roaming { roamHeard.insert(current.id) }
      if prepare(queue[i + 1]) { toggle() }
      topUpRoaming()
      return
    }
    if roaming {
      if roamFeed != nil {
        advanceWhenFed = FeedAction(remove: advanceWhenFed?.remove == true, ended: true)
        topUpRoaming(force: true)
      } else {
        finish()
      }
      return
    }
    switch mode {
    case .repeatAll where queue.count > 1:
      if prepare(queue[0]) { toggle() }
    case .shuffle where queue.count > 1:
      queue = Shuffle.order(queue, avoiding: activity.recentIDs)
      if prepare(queue[0]) { toggle() }
    default:
      if UserDefaults.musicPreferences.bool(forKey: "autoRecommend") && current.isOnline {
        continueWithSimilar()
      } else {
        finish()
      }
    }
  }

  /// The queue ran out: append songs like the last one and keep playing.
  private func continueWithSimilar() {
    let last = current
    guard let id = last.remote?.id, id.platform == .cloud else { return finish() }
    let service = cloud.service
    buffering = true
    continuationTask = Task {
      var failed = false
      var more = [MusicTrack]()
      do { more = try await service.similarSongs(id) } catch { failed = true }
      let fresh = OnlineCatalog.shared.songs(for: more).filter { !queue.contains($0) }.prefix(20)
      guard !Task.isCancelled, playing, current == last else { return }
      buffering = false
      guard !fresh.isEmpty else {
        show(failed ? "队列已播放完毕（续播推荐加载失败）" : "队列已播放完毕")
        return finish()
      }
      queue.append(contentsOf: fresh)
      show("队列已播完，为你续播相似歌曲")
      if prepare(fresh[fresh.startIndex]) { toggle() }
      save()
    }
  }

  /// Stops at the end of the queue, ready to start the song again.
  private func finish() {
    playing = false
    buffering = false
    seek(0)
  }

  // MARK: Clock

  @ObservationIgnored private var pendingHistory = false

  private func tick() {
    guard playing, let deck else { return }
    deck.checkSuccessor()
    guard deck === self.deck else { return }
    deck.check(lastPosition: position)
    if let fade = transition {
      fade.incoming.check()
      // The incoming song broke mid-fade: undo the overlap and let the current one play on.
      if fade.incoming.failure != nil { abortIncoming() }
    }
    if let failure = deck.failure {
      if transition != nil {
        if deck.failureKind == .network {
          // The outgoing song lost the network: stop the overlap and silence the incoming
          // song too, so nothing keeps sounding while playback reports itself stopped.
          finishTransition(promote: false)
        } else {
          // The outgoing song cannot continue; the healthy incoming one simply takes over.
          finishTransition(promote: true)
          return
        }
      }
      if tryAlternate(after: deck) { return }
      handle(failure, kind: deck.failureKind)
      return
    }
    if deck.awaitingPreviewDecision {
      if !tryAlternate(after:deck) { deck.play(from:position) }
      return
    }
    if deck.ended {
      // onEnd already dispatched the queue advance.
      buffering = true
      return
    }
    if let length = deck.duration, length != duration {
      duration = length
      remote.refresh(self)
    }
    position = deck.currentTime
    if buffering != deck.buffering { buffering = deck.buffering }
    if advancing {
      if pendingHistory {
        activity.listen(current)
        pendingHistory = false
      }
      activity.heard()
    } else { activity.pausedListening() }
    if deck.resource?.url != streamMedia?.url || deck.resource?.sampleRate != streamMedia?.sampleRate
      || deck.resource?.gain != streamMedia?.gain
    {
      streamMedia = deck.resource
      // The link (and its loudness gain) often arrives after the deck was set up: level again.
      applyVolume()
    }
    if ContinuousClock.now >= nextSample || lastAudioSample?.motion != deck.motion {
      observeAudio()
      remote.reconcile(self)
      checkOutput()
      guard playing else { return }
    }
    if advancing { failedInRow = 0 }
    guard duration > 0, !deck.seeking, deck.resource != nil else { return }
    prepareNextIfNeeded()
    analyzeMix(deck)
    stepTransition()
  }

  private func prefersContinuousQueue(_ settings: TransitionSettings) -> Bool {
    guard !roaming, mode != .repeatOne, let song = upcoming, song != current,
      song.isOnline, settings.mode != .off else { return false }
    if settings.mode == .gapless { return true }
    if settings.keepAlbumSegues && mode != .shuffle &&
      TransitionSettings.continuesAlbum(current.remote, song.remote) { return true }
    // Use the same limits as the actual fade, including short tracks and vocal endings.
    let incoming = song.remote?.durationMS.flatMap { $0 > 0 ? Double($0) / 1000 : nil }
    let end = richLyrics?.lines.last?.end
    let lastWord = end.flatMap { $0 <= duration + 1 ? min(duration, $0) : nil }
    return duration > 0 && settings.overlap(outgoing: duration, incoming: incoming,
      lastWordEnd: lastWord, firstWord: nil, preview: false) == 0
  }

  /// Fetches the next song's link (and, with preloading on, its first seconds) ahead of time.
  /// With preloading off, a crossfade still buffers the next song, but only just before the fade.
  private func prepareNextIfNeeded() {
    guard transition == nil else { return }
    let settings = TransitionSettings.current
    let lead = max(25, settings.fade + 15)
    guard nextDeck != nil || duration - position < lead else { return }
    if let next = nextDeck {
      if next.preloadRequested { next.check() }
      let continuous = prefersContinuousQueue(settings)
      let preload = QualityPolicy.current.allowsPreload(local: next.resource?.isLocal == true)
      if continuous && preload && !next.preloadRequested && next.failure == nil {
        guard next.resource != nil else { next.prefetch(); return }
        if deck?.enqueue(next) == true { return }
      }
      deck?.cancelSuccessor()
      if !next.preloadRequested && next.failure == nil &&
        ((settings.mode != .off && preload)
         || (!continuous && settings.mode.mixes && duration - position < settings.seconds + 8)) {
        next.preload()
      }
      return
    }
    guard let upcoming, upcoming != current, upcoming.isOnline else { return }
    // A refusal only blocks prefetches from the same platform.
    if resolver.coolingDown(for: upcoming.platform) {
      guard let id = upcoming.remote?.id, DownloadCenter.center(id.platform).localResource(for: id) != nil else { return }
    }
    let policy = QualityPolicy.current
    guard let ready = makeDeck(upcoming) else { return }
    if policy.preloadsNext && settings.mode != .off && !prefersContinuousQueue(settings) {
      ready.preload()
    } else {
      ready.prefetch()
    }
    nextDeck = ready
  }

  private struct Alternate {
    let song: Song
    let deck: StreamDeck
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
  }
  @ObservationIgnored private var alternate: Alternate?

  private func cancelAlternate() {
    alternate?.deck.stop()
    alternate = nil
  }

  // Driven by the current deck's clock, so a pause, skip or account change cannot
  // let an old lookup start audio. Leave the original failure intact until handoff.
  private func tryAlternate(after failed: StreamDeck) -> Bool {
    guard let id = current.alternateID, !roaming,
          let index = queue.firstIndex(where: { $0.id == current.id }),
          !queue.contains(where: { $0.id == id }) else {
      cancelAlternate()
      return false
    }
    if alternate == nil {
      guard let song = Song.find(id), let track = song.remote, let original = current.remote,
            UnifiedSearch.sameRecording(original, track) else { return false }
      let local = DownloadCenter.center(song.platform).localResource(for:track.id) != nil
      guard local || (NetworkMonitor.shared.connected && track.unplayable == nil &&
        !resolver.coolingDown(for:song.platform) &&
        (song.platform != .qq || musicAccounts?.qqSession?.valid == true)),
        let candidate = makeDeck(song) else { return false }
      remote.stopScan()
      cancelQualityChange()
      if !failed.awaitingPreviewDecision {
        observeAudio(Self.category(failed.failureKind), code:failed.failureCode)
      }
      if failed.currentTime > 0 { position = failed.currentTime }
      failed.pause()
      failed.cancelSuccessor()
      buffering = true
      activity.pausedListening()
      candidate.volume = 0
      alternate = Alternate(song:song, deck:candidate)
      candidate.preload()
      return true
    }
    guard let pending = alternate, pending.song.id == id else {
      cancelAlternate()
      return false
    }
    let candidate = pending.deck
    candidate.check()
    guard candidate.failure == nil, candidate.resource?.isPreview != true,
          ContinuousClock.now < pending.deadline else {
      cancelAlternate()
      return false
    }
    guard candidate.readyForHandoff else { return true }
    let at = position
    guard at < (candidate.duration ?? .infinity) else {
      cancelAlternate()
      return false
    }
    // The replacement carries no reverse link. Both sources failing cannot loop.
    let oldID = current.id
    let history = pendingHistory
    alternate = nil
    guard prepare(pending.song, ready:candidate) else { candidate.stop(); return false }
    replacedSourceID = oldID
    queue[index] = pending.song
    if let i = originalOrder?.firstIndex(where: { $0.id == oldID }) { originalOrder?[i] = pending.song }
    pendingHistory = history
    position = at
    toggle()
    remote.refresh(self, artwork:true)
    return true
  }

  /// Decides what a playback failure means: wait for the network, skip, or tell the listener.
  private func handle(_ message: String, kind: StreamDeck.FailureKind) {
    remote.stopScan()
    cancelQualityChange()
    // Whatever happens next, no deck keeps sounding while playback reports itself stopped.
    deck?.pause()
    finishTransition(promote: false)
    playing = false
    buffering = false
    observeAudio(Self.category(kind), code: deck?.failureCode)
    // Errors are shown as a banner; playback stops without a blocking alert.
    switch kind {
    case .network:
      if let time = deck?.currentTime, time > 0 { position = time }
      save()
      guard retriedAt.map({ Date.now.timeIntervalSince($0) >= 60 }) ?? true else {
        show("网络仍不稳定，已保留进度，轻点播放重试")
        return
      }
      recoveryDeadline = .now.advanced(by: .seconds(30))
      waitingForNetwork = true
      show("网络连接中断，正在等待恢复")
      recovery = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(3)) } catch { return }
        if NetworkMonitor.shared.connected { self?.networkRestored() }
        // A restored path can still be waiting for the audio interruption to end.
        guard let deadline = self?.recoveryDeadline else { return }
        do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
        self?.cancelRecovery()
        self?.show("自动续播已超时，已保留进度，轻点播放重试")
      }
    case .unavailable where queue.count > 1 && failedInRow < 3:
      failedInRow += 1
      show("《\(current.title)》暂时无法播放，已跳到下一首")
      move(1)
    case .refused:
      // No skipping and no retrying: every further song would hit the same refusal.
      show(message)
    case .login:
      show(current.platform == .qq ? "请先登录 QQ 音乐后再播放" : "网易云登录已失效，请重新登录后再播放")
    default:
      show(message)
    }
  }

  static func category(_ kind: StreamDeck.FailureKind) -> PlaybackCategory {
    switch kind {
    case .stalled: .stalled
    case .network: .network
    case .unavailable: .unavailable
    case .refused: .refused
    case .login: .login
    case .other: .server
    }
  }

  @ObservationIgnored private var networkPolicy = QualityPolicy.current

  func networkPolicyChanged(_ policy: QualityPolicy) {
    guard policy != networkPolicy else { return }
    networkPolicy = policy
    // Keep the audible item, including any active overlap. Rebuild silent online buffers.
    deck?.checkSuccessor()
    if let level = pendingLevel, policy.levels(manual: level).first != level {
      cancelQualityChange()
      show("网络条件已变化，已保留原音源")
    }
    dropRecent()
    guard transition == nil, let nextDeck, nextDeck.resource?.isLocal != true else { return }
    deck?.cancelSuccessor()
    nextDeck.stop()
    self.nextDeck = nil
  }

  func pathRestored() {
    if current.isOnline {
      remote.refresh(self, artwork:true)
      if lyricsFailed { retryLyrics() }
      if current.remote?.artwork == nil { fillDetails(current) }
    }
    if waitingForNetwork { networkRestored(); return }
    discardFailedPrefetch()
    guard playing, let deck else { return }
    deck.pathRestored()
  }

  // A path change can also arrive while paused or while recovering the current song.
  private func discardFailedPrefetch() {
    guard transition == nil, let next = nextDeck, next.failure != nil,
      next.failureKind == .network || next.failureKind == .stalled else { return }
    deck?.cancelSuccessor()
    next.stop()
    nextDeck = nil
  }

  func networkRestored(now: ContinuousClock.Instant = .now) {
    guard waitingForNetwork, audioState != .interrupted, !playing, let deck, let deadline = recoveryDeadline else { return }
    guard now < deadline else {
      cancelRecovery()
      show("已保留进度，轻点播放继续")
      return
    }
    cancelRecovery()
    discardFailedPrefetch()
    guard !resolver.coolingDown(for: current.platform) else { return }
    retriedAt = .now
    guard activateAudio() else { return }
    deck.reload(from: position)
    playing = true
    buffering = true
    show("正在从中断处继续播放")
  }

  func show(_ text: String) {
    notice = text
    noticeTask?.cancel()
    noticeTask = Task {
      try? await Task.sleep(for: .seconds(3))
      if !Task.isCancelled { notice = nil }
    }
  }

  func seek(_ seconds: Double, persist: Bool = true, for songID: Int? = nil) {
    guard seconds.isFinite else { return }
    let expected = songID ?? current.id
    deck?.checkSuccessor()
    // A gapless handoff can finish before the drag or lyric tap is delivered.
    guard current.id == expected, current.isOnline else { return }
    if persist { remote.stopScan() }
    if transition != nil { finishTransition(promote: false) }
    if let actual = deck?.duration { duration = actual }
    position = max(0, min(seconds, duration > 0 ? duration - 0.01 : seconds))
    deck?.seek(position)
    if playing { buffering = true }
    remote.refresh(self)
    if persist { save() }
  }

  fileprivate func seekMissed(_ source: StreamDeck, at actual: Double) {
    guard deck === source else { return }
    position = actual
    remote.refresh(self)
    save()
    show("未能跳到指定位置，已同步实际进度")
  }

  private func cancelQualityChange() {
    qualityTask?.cancel()
    qualityTask = nil
    pendingLevel = nil
  }

  /// Keep the current item audible while the replacement resolves and buffers.
  func switchQuality(to level: String) {
    deck?.checkSuccessor()
    guard alternate == nil, let original = deck, current.isOnline, level != pendingLevel else { return }
    guard !waitingForNetwork else {
      show("正在等待网络恢复，请稍后切换音质")
      return
    }
    cancelQualityChange()
    if streamMedia?.level == level && original.failure == nil {
      manualLevel = level
      return
    }
    guard transition == nil else { show("歌曲正在衔接，请稍后切换音质"); return }
    guard let replacement = makeDeck(current, level: level) else { return }
    pendingLevel = level
    replacement.volume = 0
    replacement.preload()
    qualityTask = Task { [weak self, weak original] in
      var installed = false
      defer {
        if !installed { replacement.stop() }
        if !Task.isCancelled {
          self?.pendingLevel = nil
          self?.qualityTask = nil
        }
      }
      let deadline = ContinuousClock.now.advanced(by: .seconds(15))
      while !Task.isCancelled && !replacement.isReady && ContinuousClock.now < deadline {
        replacement.check()
        if replacement.failure != nil { break }
        do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
      }
      // Probe the target position on the silent deck before releasing the old stream.
      guard !Task.isCancelled else { return }
      guard replacement.isReady, replacement.failure == nil else {
        self?.show("切换音质失败，已保留原音源")
        return
      }
      // A lyric tap can retarget the original while the replacement is still buffering.
      // Recheck the final target within the same deadline, without chasing normal playback.
      while let original, let position = self?.playbackTime,
        replacement.resource?.isPreview == false, position < (replacement.duration ?? .infinity),
        abs(replacement.currentTime - position) > 0.08 {
        guard !Task.isCancelled else { return }
        guard ContinuousClock.now < deadline else {
          self?.show("无法定位播放进度，已保留原音源")
          return
        }
        let revision = original.seekGeneration
        replacement.seek(position)
        while replacement.seeking && ContinuousClock.now < deadline {
          replacement.check()
          if replacement.failure != nil { break }
          do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
        }
        guard !Task.isCancelled else { return }
        if original.seekGeneration != revision && replacement.failure == nil && !replacement.seeking { continue }
        guard !replacement.seeking, abs(replacement.currentTime - position) <= 0.08 else {
          self?.show("无法定位播放进度，已保留原音源")
          return
        }
        break
      }
      guard let self, let original, !Task.isCancelled, self.deck === original else { return }
      original.checkSuccessor()
      guard self.deck === original, self.transition == nil else { return }
      guard replacement.failure == nil, replacement.readyForHandoff, let media = replacement.resource else {
        self.show("切换音质失败，已保留原音源")
        return
      }
      if media.isPreview && self.streamMedia?.isPreview == false {
        self.show("所选音质仅可试听，已保留完整音源")
        return
      }
      let at = self.playbackTime
      guard replacement.duration.map({ at < $0 }) ?? true else {
        self.show("新音源时长不匹配，已保留原音源")
        return
      }
      if let actual = media.level, actual != level {
        self.show("当前可用音质为" + QualityLevel.label(actual))
        if actual == self.streamMedia?.level && original.failure == nil {
          self.manualLevel = level
          return
        }
      }
      // Read the clock and play intent at handoff, including any intervening pause or seek.
      installed = true
      self.qualityTask = nil
      original.stop()
      self.deck = replacement
      self.manualLevel = level
      self.streamMedia = media
      self.duration = replacement.duration ?? self.duration
      self.position = at
      self.applyVolume()
      if self.playing { replacement.play(from: at) } else { replacement.seek(at) }
      self.buffering = self.playing && replacement.buffering
      self.remote.refresh(self)
      self.save()
    }
  }

  // MARK: Recent deck (short-lived memory buffer)

  // Keep at most two recently used audio buffers, never temporary files or new downloads.
  private struct RecentDeck {
    let deck: StreamDeck
    let song: Song
    let expires: ContinuousClock.Instant
  }
  @ObservationIgnored private var recent = [RecentDeck]()
  @ObservationIgnored private var eviction: Task<Void, Never>?
  static let recentWindow: TimeInterval = 90

  private func keepRecent(_ old: StreamDeck, song: Song) {
    guard old.failure == nil, old.resource != nil, song.isOnline else { return old.stop() }
    old.pause()
    old.setParked(true)
    old.volume = 0
    if let duplicate = recent.firstIndex(where: { $0.song.id == song.id }) {
      recent.remove(at: duplicate).deck.stop()
    }
    recent.append(RecentDeck(deck: old, song: song, expires: .now + .seconds(Self.recentWindow)))
    while recent.count > 2 { recent.removeFirst().deck.stop() }
    scheduleEviction()
  }

  private func scheduleEviction() {
    eviction?.cancel()
    guard let deadline = recent.first?.expires else { eviction = nil; return }
    eviction = Task { [weak self] in
      do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
      guard let self, !Task.isCancelled else { return }
      while let entry = recent.first, entry.expires <= .now { recent.removeFirst().deck.stop() }
      scheduleEviction()
    }
  }

  private func takeRecent(_ song: Song) -> StreamDeck? {
    guard let index = recent.firstIndex(where: { $0.song.id == song.id }) else { return nil }
    let entry = recent.remove(at: index)
    scheduleEviction()
    guard entry.expires > .now, entry.deck.failure == nil else {
      entry.deck.stop()
      return nil
    }
    entry.deck.setParked(false)
    return entry.deck
  }
  private func dropRecent() {
    eviction?.cancel()
    eviction = nil
    for entry in recent { entry.deck.stop() }
    recent.removeAll()
  }
  func releasePlaybackCaches() {
    dropRecent()
    clearLyricMemory()
  }
  func clearLyricMemory() {
    nextDeck?.resetIntroLyrics()
    OnlineCatalog.shared.clearLyricMemory()
    richCache.removeAll()
    richOrder.removeAll()
  }
  #if DEBUG
    var debugRecentSong: Song? { recent.last?.song }
    var debugBufferedSongs: [Song] { recent.map(\.song) }
  #endif

  /// Save the outgoing shelf before dismantling its queue. Restoration never starts audio.
  func accountChanged() {
    save()
    ownerRevision += 1
    savingCloudLikes.removeAll()
    lostPlayback = nil
    OnlineCatalog.releaseCoverMemory()
    releasePlaybackCaches()
    queueUndo = nil
    shelf = nil
    cancelFeed()
    previous = nil
    roamHeard = []
    roamFeedFailed = false
    queueSource = nil
    stopAll()
    noticeTask?.cancel()
    notice = nil
    problem = nil
    failedInRow = 0
    crossfadeBlocked = nil
    retriedAt = nil
    mode = .sequence
    volume = 0.6
    let owner = DownloadCenter.shared.owner
    resolver.use(folder: owner, renew: true)
    restorePlayback(owner)
    shelf = owner
  }

  // MARK: System

  @ObservationIgnored var activateSession: () throws -> Void = {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
    try session.setActive(true)
  }

  private func activateAudio() -> Bool {
    do {
      try activateSession()
      audioState = .activated
      return true
    } catch {
      audioState = .failed
      observeAudio(.audio, stage: .session, code: (error as NSError).code)
      show("音频输出暂不可用，轻点播放重试")
      return false
    }
  }

  func interruption(began: Bool, shouldResume: Bool) {
    let wasInterrupted = audioState == .interrupted
    audioState = began ? .interrupted : .unknown
    observeAudio(.interrupted, stage: .session, code: began ? 1 : 0)
    if began {
      cancelQualityChange()
      missingOutputSince = nil
      // Preserve the original recovery deadline. User pause and route loss still cancel it.
      if waitingForNetwork { return }
      let resume = playing || wasPlayingBeforeInterruption
      pauseIfPlaying()
      wasPlayingBeforeInterruption = resume
    } else {
      if wasInterrupted && waitingForNetwork {
        if !shouldResume { cancelRecovery() }
        else if NetworkMonitor.shared.connected { networkRestored() }
        remote.refresh(self)
        return
      }
      let resume = wasPlayingBeforeInterruption && shouldResume
      wasPlayingBeforeInterruption = false
      if resume && !playing { toggle() }
      remote.refresh(self)
    }
  }

  func routeChanged(_ reason: AVAudioSession.RouteChangeReason) {
    missingOutputSince = nil
    observeAudio(.route, stage: .session, code: Int(reason.rawValue))
    if reason == .oldDeviceUnavailable || reason == .noSuitableRouteForCategory {
      pauseIfPlaying()
    }
    if current.isOnline { remote.refresh(self) }
  }

  @ObservationIgnored private var lostPlayback: Int?

  private func discardInvalidAudio() {
    // A reset player may already report time zero. Keep the last sampled
    // position and history state instead of reading that clock or reselecting.
    remote.stopScan()
    cancelRecovery()
    cancelQualityChange()
    playing = false
    buffering = false
    transition = nil
    dropRecent()
    nextDeck?.stop()
    nextDeck = nil
    deck?.stop()
    deck = nil
    streamMedia = nil
    save()
  }

  func mediaServicesLost() {
    if playbackRequested { lostPlayback = current.id }
    audioState = .lost
    observeAudio(.audio, stage: .session)
    discardInvalidAudio()
  }

  func mediaServicesReset() {
    let interrupted = playbackRequested || lostPlayback == current.id
    lostPlayback = nil
    audioState = .reset
    observeAudio(.reset, stage: .session)
    discardInvalidAudio()
    guard let replacement = makeDeck(current, level: manualLevel) else { return }
    deck = replacement
    applyVolume()
    replacement.seek(position)
    remote.refresh(self)
    if interrupted { show("系统音频已重置，点播放从原进度继续") }
  }

  func foregrounded() {
    missingOutputSince = nil
    if playing {
      observeAudio()
      tick()
      remote.refresh(self)
    } else {
      audioOutput = outputState().0
      if NetworkMonitor.shared.connected { networkRestored() }
    }
  }

  // MARK: Likes

  func like() { like(current) }
  func like(_ song: Song) {
    let sources = likedSources(song)
    guard sources.count < 2 else {
      show("已在两个账号收藏，请在歌曲菜单中选择取消的账号")
      return
    }
    toggleSourceLike(sources.first ?? song)
  }

  func toggleSourceLike(_ song: Song) {
    guard !savingLike(song) else { return }
    if song.platform == .qq {
      guard musicAccounts?.qqSession != nil, let track = song.remote else { show("请先登录 QQ 音乐"); return }
      let state = qqLibrary
      guard state.pending.insert(track.id).inserted else { return }
      let desired = !state.liked.contains(track.id)
      Task {
        guard state === qqLibrary else { return }
        defer { state.pending.remove(track.id) }
        do {
          let undo = state.hasLocalChange(track.id)
          var localOnly = undo
          if !undo {
            do { try await qqCatalog.setFavorite(track, liked:desired) }
            catch QQCatalog.Failure.rejected(500026) { localOnly = true }
          }
          guard state === qqLibrary else { return }
          state.applyFavorite(track,song:song,desired:desired,localOnly:localOnly)
          if desired && !undo { DownloadCenter.qq.likedSong(song) }
          remote.refresh(self)
          if undo { show("已撤销本机收藏变更") }
          else if localOnly { show(desired ? "仅在本机收藏，未同步到云端" : "仅在本机取消，云端收藏未变") }
          else { show(desired ? "已添加到我喜欢的音乐" : "已取消收藏") }
        } catch {
          guard state === qqLibrary, !(error is CancellationError) else { return }
          let action = desired ? "收藏" : "取消收藏"
          switch error {
          case QQCatalog.Failure.rejected(let code): show("\(action)未成功，服务返回 \(code)")
          case QQCatalog.Failure.http(let status): show("\(action)未确认，网络请求返回 \(status)")
          case QQCatalog.PlaybackFailure.loginRequired, ServiceError.invalidSession:
            show("请重新登录 QQ 音乐后再试")
          case is URLError: show("网络异常，暂时无法确认\(action)结果")
          default: show("暂时无法确认\(action)结果，请刷新资料库")
          }
        }
      }
      return
    }
    // A restored account shelf must not silently accept a guest-only edit.
    if song.platform == .cloud, song.isOnline, cloud.account == nil,
       (cloud.likedLoaded || (DownloadCenter.shared.offlineOnly && DownloadCenter.shared.owner != "guest")) {
      show("网易云账号尚未恢复，请联网后再修改喜欢")
      return
    }
    let liking = !favorites.contains(song.id)
    if liking { favorites.insert(song.id) } else { favorites.remove(song.id) }
    // Online songs are liked on the NetEase account itself.
    guard song.platform == .cloud, song.isOnline, cloud.account != nil else { return }
    let token = ownerRevision
    savingCloudLikes.insert(song.id)
    Task {
      guard token == ownerRevision else { return }
      defer { if token == ownerRevision { savingCloudLikes.remove(song.id) } }
      let success = await cloud.setLiked(song, liking)
      guard token == ownerRevision else { return }
      if success {
        if liking { DownloadCenter.shared.likedSong(song) }
        return
      }
      if liking { favorites.remove(song.id) } else { favorites.insert(song.id) }
      problem = cloud.problem
    }
  }
  var likedSongs: [Song] {
    LibrarySongs.mergedRecordings(Self.interleave(cloudLikedSongs,qqLibrary.favorites))
  }

  static func interleave(_ first:[Song],_ second:[Song]) -> [Song] {
    guard !second.isEmpty else { return first }
    return (0..<max(first.count,second.count)).flatMap { i in
      [i < first.count ? first[i] : nil, i < second.count ? second[i] : nil].compactMap { $0 }
    }
  }

  var cloudLikedSongs: [Song] {
    if cloud.likedLoaded { return cloud.liked }
    return favorites.compactMap { Song.find($0) }.filter(\.isOnline)
  }

  // MARK: Transitions (gapless / crossfade)

  /// A crossfade in progress: the next song plays under the current one.
  private struct Fade {
    let song: Song
    let incoming: StreamDeck
    let start: ContinuousClock.Instant
    let length: Double
    let startPosition: Double
    let plan: MixPlan
    let automatic: Bool
  }
  private var transition: Fade?
  /// Shown in the player while two songs overlap.
  var crossfading: Bool { transition != nil }

  var mixLabel: String? {
    guard let transition, transition.automatic else { return nil }
    return transition.plan.matched ? "AutoMix · 节拍同步" : "AutoMix · 渐变"
  }

  private func analyzeMix(_ currentDeck: StreamDeck) {
    guard transition == nil else { return }
    let settings = TransitionSettings.current
    if settings.normalize, let media = currentDeck.resource, media.gain == nil {
      currentDeck.intro.request(media, track: currentDeck.track.id.storageKey, duration: duration, tail: false, owner:currentDeck.cacheOwner)
    }
    let target = loudness(currentDeck)
    if target != appliedLoudness {
      appliedLoudness = TransitionSettings.ramp(from: appliedLoudness, to: target)
      currentDeck.volume = outputVolume * appliedLoudness
    }
    adjustingLoudness = target != appliedLoudness
    guard let next = nextDeck, let media = next.resource, !media.isPreview else { return }
    let mixing = settings.mode == .autoMix && !currentDeck.hasSuccessor
    if mixing || (settings.mode == .crossfade && settings.adaptive) { next.checkCachedIntro() }
    if (mixing || (settings.normalize && media.gain == nil)), next.isReady, let length = next.duration {
      next.intro.request(media, track: next.track.id.storageKey, duration: length, tail: false, owner:next.cacheOwner)
    }
    if mixing, duration - position <= 17, let currentMedia = currentDeck.resource {
      currentDeck.outro.request(currentMedia, track: currentDeck.track.id.storageKey, duration: duration, tail: true, owner:currentDeck.cacheOwner)
    }
  }

  private func loudness(_ deck: StreamDeck?) -> Float {
    TransitionSettings.current.normalize ? TransitionSettings.loudness(gain: deck?.resource?.gain ?? deck?.intro.profile?.gain) : 1
  }

  @ObservationIgnored private var adjustingLoudness = false

  func normalizationChanged() {
    if !playing { applyVolume() }
  }

  private func applyVolume() {
    adjustingLoudness = false
    guard transition == nil else { return stepTransition() }
    appliedLoudness = loudness(deck)
    deck?.volume = outputVolume * appliedLoudness
  }
  /// The loudness factor last applied to the current song (1 = unchanged).
  private(set) var appliedLoudness: Float = 1
  #if DEBUG
    /// Tests only: resolve every song through this instead of NetEase.
    static var debugResolver: ((TrackID) async throws -> PlaybackResource)?
    func debugSeekMiss(at actual: Double) { deck?.debugSeekMiss(at: actual) }
    var debugIncoming: StreamDeck? { transition?.incoming }
    private(set) var debugQueueTransfers = 0
    var debugQueued: Bool { deck?.hasSuccessor == true }
    var debugNext: StreamDeck? { nextDeck }
    func debugFail(incoming: Bool, kind: StreamDeck.FailureKind) {
      (incoming ? transition?.incoming : deck)?.debugFail(kind)
    }
  #endif

  /// Starts the overlap when the current song nears its end, then steps both volumes along
  /// an equal-power curve.
  private func stepTransition() {
    if let fade = transition {
      if !advancing || (fade.incoming.buffering && fade.start.duration(to: .now) > .seconds(1)) {
        abortIncoming()
        return
      }
      // Follow media progress, so a buffering incoming track cannot fade the old one to silence.
      let elapsed = max(0, position - fade.startPosition)
      let t = min(elapsed, fade.incoming.currentTime / fade.plan.rate) / fade.length
      let (out, inn) = TransitionSettings.equalPower(t)
      appliedLoudness = loudness(deck)
      deck?.volume = outputVolume * appliedLoudness * Float(out)
      fade.incoming.volume = outputVolume * loudness(fade.incoming) * Float(inn)
      if t >= 1 { finishTransition(promote: true) }
      return
    }
    let settings = TransitionSettings.current
    // Only overlap a song that is already buffered; otherwise hand over gaplessly at the end.
    guard settings.mode.mixes, advancing, deck?.hasSuccessor == false, let next = nextDeck, next.isReady, next.failure == nil,
      let song = upcoming, song.id != crossfadeBlocked,
      next.track.id == song.remote?.id
    else { return }
    let remaining = duration - position
    guard remaining <= settings.seconds, remaining > 0.3 else { return }
    let incomingLyrics = richCache[song.id] ?? DownloadCenter.center(next.track.id.platform).record(for: next.track.id)?.lyrics ?? next.cachedIntro
    let incomingDuration = next.duration ?? next.track.durationMS.flatMap { $0 > 0 ? Double($0) / 1000 : nil }
    let automatic = settings.mode == .autoMix
    let firstLine = incomingLyrics?.lines.first
    let firstWord = firstLine?.words?.first?.start ?? (automatic ? firstLine?.time : nil)
    let lastLine = richLyrics?.lines.last
    // Line-only timestamps don't give an end. Reserve a phrase after the final cue.
    let lastWord = lastLine?.end ?? (automatic ? lastLine.map { min(duration, $0.time + 4) } : nil)
    let overlap = settings.overlap(outgoing: duration, incoming: incomingDuration,
      lastWordEnd: lastWord, firstWord: firstWord,
      preview: streamMedia?.isPreview == true || next.resource?.isPreview == true)
    let plan = automatic ? MixPlan.make(limit: overlap, duration: duration, tail: deck?.outro.profile,
                                        head: next.intro.profile) : MixPlan(seconds: overlap)
    guard remaining <= plan.seconds else { return }
    if mode != .shuffle && settings.keepAlbumSegues && TransitionSettings.continuesAlbum(current.remote, song.remote) { return }
    cancelQualityChange()
    next.volume = 0
    // A seek or late preroll can miss the beat. Do not change tempo on a late start.
    let actual = plan.matched && plan.seconds - remaining > 0.08 ? MixPlan(seconds: remaining) : plan
    next.play(from: 0, mixRate: actual.rate)
    transition = Fade(song: song, incoming: next, start: .now, length: remaining, startPosition: position,
                      plan: actual, automatic: automatic)
  }

  private func promoteIncoming(_ incoming: StreamDeck, song: Song) {
    let old = deck
    old?.onEnd = nil
    old?.stop()
    nextDeck = nil
    deck = incoming
    if roaming { roamHeard.insert(current.id) }
    current = song
    retriedAt = nil
    buffering = incoming.buffering
    manualLevel = nil
    crossfadeBlocked = nil
    let ms = song.remote?.durationMS ?? 0
    duration = incoming.duration ?? max(0, Double(ms) / 1000)
    position = incoming.currentTime
    streamMedia = incoming.resource
    pendingHistory = true
    loadLyrics(song)
    fillDetails(song)
    remote.refresh(self, artwork: true)
    topUpRoaming()
    save()
  }

  /// Ends a crossfade. Promoting makes the incoming song current without restarting it;
  /// otherwise the overlap is undone and the current song plays on alone.
  private func finishTransition(promote: Bool) {
    guard let fade = transition else { return }
    transition = nil
    if fade.plan.rate != 1 { fade.incoming.restoreTempo() }
    if promote {
      promoteIncoming(fade.incoming, song: fade.song)
    } else {
      fade.incoming.pause()
      fade.incoming.seek(0)
      fade.incoming.volume = 0
    }
    appliedLoudness = loudness(deck)
    deck?.volume = outputVolume * appliedLoudness
  }

  /// Drops a failed incoming song: the overlap is undone and a fresh deck is made later.
  private func abortIncoming() {
    guard let fade = transition else { return }
    finishTransition(promote: false)
    fade.incoming.stop()
    if nextDeck === fade.incoming { nextDeck = nil }
    // Do not try to crossfade into the same song again in this ending.
    crossfadeBlocked = fade.song.id
  }
  /// A song whose crossfade failed; the hand-over then happens at the very end instead.
  @ObservationIgnored private var crossfadeBlocked: Int?
}
