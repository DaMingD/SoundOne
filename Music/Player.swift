import AVFoundation
import SwiftUI

struct Song: Identifiable, Hashable {
  let id: Int
  let title: String
  let artist: String
  let platform: MusicPlatform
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
  /// Switches history to another account, keeping each account's records apart.
  func use(account: String?) {
    let next = account ?? "guest"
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
  var recent: [Song] { played.compactMap { Song.find($0) }.filter(\.isOnline) }
  var recentIDs: [Int] { played }
  func listen(_ song: Song) {
    guard played.first != song.id, !UserDefaults.standard.bool(forKey: "silentPreview") else {
      return
    }
    played = [song.id] + played.filter { $0 != song.id }.prefix(Self.limit - 1)
    if let track = song.remote {
      stats.play(id: track.id.rawID, title: song.title, artist: song.artist)
      statsDirty = true
    }
  }
  func forget(_ song: Song) { played.removeAll { $0 == song.id } }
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
  @ObservationIgnored private let remote = RemoteControl()
  /// Plays online tracks through the shared queue, history and player.
  func stream(_ song: MusicTrack, in tracks: [MusicTrack]) {
    let songs = OnlineCatalog.shared.songs(for: tracks)
    guard let selected = OnlineCatalog.shared.song(for: song) else { return }
    select(selected, in: songs.contains(selected) ? songs : [selected])
  }
  private var deck: StreamDeck?
  private var nextDeck: StreamDeck?
  /// Waiting for an online song's audio to arrive.
  private(set) var buffering = false {
    didSet { if buffering != oldValue { remote.refresh(self) } }
  }
  var advancing: Bool { playing && !buffering && deck?.advancing == true }
  private(set) var lyrics = [String]()
  private(set) var lyricTimes: [Double]?
  private(set) var streamMedia: PlaybackResource?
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
  @ObservationIgnored private(set) lazy var resolver: PlaybackResolver = {
    let service = cloud.service
    return PlaybackResolver { id, ladder in
      #if DEBUG
        if let debug = Player.debugResolver { return try await debug(id) }
      #endif
      return try await service.playback(for: id, levels: ladder)
    }
  }()
  private func makeDeck(_ song: Song, level: String? = nil) -> StreamDeck? {
    guard let track = song.remote else { return nil }
    let ladder = level.map { [$0] + QualityPolicy.below($0) } ?? QualityPolicy.current.ladder
    let resolver = resolver
    let deck = StreamDeck(track: track) { [weak self] id in
      // A download plays first, unless the listener asked for a different quality by hand
      // and the network is there to stream it.
      if let local = DownloadCenter.shared.localResource(for: id),
        level == nil || local.level == level || !NetworkMonitor.shared.connected
      {
        PlaybackDiagnostics.shared.record(song: id.rawID, stage: .resolve, .local, level: local.level)
        return local
      }
      let now = self?.current.remote?.id == id
      return try await resolver.resolve(track, levels: ladder, priority: now ? .current : .prefetch)
    }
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
    guard let track = song.remote, track.artwork == nil || track.albumID == nil else { return }
    let service = cloud.service
    let token = ownerRevision
    Task {
      guard token == ownerRevision, let id = Int64(track.id.rawID),
        let full = try? await service.songs([id]).first, token == ownerRevision else { return }
      _ = OnlineCatalog.shared.song(for: full)
      if self.current == song { self.remote.refresh(self, artwork: true) }
    }
  }
  /// Word timing, translation, romaji and credits for the current song, when NetEase has them.
  private(set) var richLyrics: RichLyrics?
  /// The lyric request for the current song failed; the lyric panel says so instead of "暂无歌词".
  private(set) var lyricsFailed = false
  @ObservationIgnored private var richCache = [Int: RichLyrics]()
  @ObservationIgnored private var richOrder = [Int]()
  /// The lyric clock: playback time moved by the listener's offset.
  var lyricTime: Double { playbackTime + LyricSettings.offset }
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
    lyricsFailed = false
    if let rich = richCache[song.id] { return apply(rich) }
    // Saved with the download: lyrics work offline too.
    if let id = song.remote?.id, let saved = DownloadCenter.shared.record(for: id)?.lyrics { return apply(saved) }
    richLyrics = nil
    lyrics = song.lyricLines
    lyricTimes = song.isOnline ? OnlineCatalog.shared.cachedLyricTimes(song.id) : nil
    guard song.isOnline, let track = song.remote else { return }
    let service = cloud.service
    lyricTask = Task { [weak self] in
      do {
        let rich = try await service.richLyrics(for: track.id)
        guard !Task.isCancelled, let self else { return }
        self.richCache[song.id] = rich
        self.richOrder.append(song.id)
        if self.richOrder.count > 40 { self.richCache[self.richOrder.removeFirst()] = nil }
        if self.current == song { self.apply(rich) }
      } catch {
        // Fall back to the plain lyric route; report only if that fails too.
        guard !Task.isCancelled, OnlineCatalog.shared.cachedLyrics(song.id) == nil else { return }
        do {
          let lines = try await service.lyrics(for: track.id)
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
  private(set) var current = Song.idle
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
    advanceWhenFed = false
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
    didSet { if background != oldValue && playing { observeAudio() } }
  }
  @ObservationIgnored private var audioState = AudioSample.Session.unknown
  @ObservationIgnored private var lastAudioSample: AudioSample?
  @ObservationIgnored private var nextSample = ContinuousClock.now
  @ObservationIgnored private var heartbeat = ContinuousClock.now
  @ObservationIgnored var outputState: () -> (AudioSample.Output, Bool) = {
    let session = AVAudioSession.sharedInstance()
    return (AudioSample.Output(session.currentRoute.outputs.first?.portType), session.outputVolume == 0)
  }

  fileprivate func observeAudio(_ event: PlaybackCategory? = nil, stage: PlaybackStage = .play,
                                code: Int? = nil, source: StreamDeck? = nil) {
    let source = source ?? deck
    let (output, zero) = outputState()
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
        activity.pausedListening()
        return
      }
      observeAudio()
      activity.listen(current)
      clock = Task { [weak self] in
        var checkpoint = ContinuousClock.now
        while !Task.isCancelled {
          let interval = self?.tickInterval ?? .milliseconds(200)
          do { try await Task.sleep(for: interval) } catch { return }
          guard let self, self.playing else { return }
          self.tick()
          if !Task.isCancelled, !self.roaming, checkpoint.duration(to: .now) >= .seconds(5) {
            self.save()
            checkpoint = .now
          }
        }
      }
    }
  }
  /// Fast while a crossfade runs, slow in the background, normal otherwise.
  private var tickInterval: Duration {
    if transition != nil { return .milliseconds(40) }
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
      if oldValue.contains(current.id) != favorites.contains(current.id) { remote.refresh(self) }
    }
  }
  var favorite: Bool { favorites.contains(current.id) }
  var problem: String?

  init(prefs: UserDefaults = .musicPreferences) {
    self.prefs = prefs
    cloud.onOwner = { [weak self] id in
      guard let self else { return }
      DownloadCenter.shared.use(account: id)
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
      keep.formUnion(self.cloud.liked.map(\.id))
      keep.formUnion(self.cloud.daily.map(\.id))
      for r in DownloadCenter.shared.records {
        if let slot = OnlineCatalog.shared.slot(of: r.track.id) { keep.insert(slot) }
      }
      return keep
    }
    NetworkMonitor.shared.onRestore = { [weak self] in
      self?.networkRestored()
      self?.cloud.pathRestored()
      DownloadCenter.shared.pump()
    }
    let service = cloud.service
    DownloadCenter.shared.resolve = { [weak self] id in
      let choice = UserDefaults.musicPreferences.string(forKey: "quality.download") ?? "lossless"
      guard let self, let slot = OnlineCatalog.shared.slot(of: id), let track = OnlineCatalog.shared.track(slot)
      else { return try await service.playback(for: id, levels: QualityPolicy.ladder(from: choice)) }
      // Downloads share the player's merging, cap and refusal cooldown.
      return try await self.resolver.resolve(track, levels: QualityPolicy.ladder(from: choice), priority: .prefetch)
    }
    DownloadCenter.shared.lyrics = { id in try await service.richLyrics(for: id) }
  }

  private func restorePlayback(_ owner: String) {
    // Legacy playback.v1, song, time, playMode and liked have no provable owner.
    favorites = Set(prefs.array(forKey: "liked." + owner) as? [Int] ?? [])
    guard let data = prefs.data(forKey: "playback.v1." + owner),
          let state = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
    mode = state.mode ?? .sequence
    volume = min(1, max(0, state.volume))
    var seen = Set<Int>()
    let restored = state.ids.compactMap { Song.find($0) }.filter { seen.insert($0.id).inserted }
    guard let song = restored.first(where: { $0.id == state.current }), prepare(song) else { return }
    queue = restored
    queueSource = state.source
    originalOrder = state.original?.compactMap { Song.find($0) }.filter { seen.contains($0.id) }
    seek(state.seconds, persist: false)
    #if DEBUG
      if let fraction = UserDefaults.standard.object(forKey: "previewFraction") as? String,
         let value = Double(fraction) { seek(duration * value, persist: false) }
    #endif
  }

  private func prepare(_ song: Song, level: String? = nil) -> Bool {
    guard song.isOnline else { return false }
    // A prepared deck is reused only when it is for this song, at the default quality, and healthy.
    let reuse = level == nil && nextDeck?.track.id == song.remote?.id && nextDeck?.failure == nil ? nextDeck : nil
    // Going back to the song just left reuses its paused deck (link and buffered audio).
    let back = level == nil && reuse == nil ? takeRecent(song) : nil
    guard let next = reuse ?? back ?? makeDeck(song, level: level) else {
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
      original: (previous == nil ? originalOrder : previous?.original)?.map(\.id))
    if let data = try? JSONEncoder().encode(snapshot) {
      prefs.set(data, forKey: "playback.v1." + shelf)
    }
  }

  // MARK: Roaming

  private var previous: (queue: [Song], song: Song, time: Double, playing: Bool, source: String?, original: [Song]?)?
  var roaming: Bool { previous != nil }
  /// A roaming refill failed; the roam screen offers a retry.
  private(set) var roamFeedFailed = false

  func startRoaming(_ song: Song, in songs: [Song], feed: (@MainActor () async -> [Song])? = nil) {
    let saved = previous ?? (queue, current, playbackTime, playing, queueSource, originalOrder)
    guard songs.contains(song), prepare(song) else { return }
    previous = saved
    queue = songs
    originalOrder = nil
    cancelFeed()
    roamFeed = feed
    roamFeedFailed = false
    toggle()
    topUpRoaming()
  }
  /// Supplies more songs while roaming an endless channel such as the personal radio.
  private var roamFeed: (@MainActor () async -> [Song])?
  private var feedTask: Task<Void, Never>?
  /// Advance once the next batch arrives (the queue ran out while it was loading).
  @ObservationIgnored private var advanceWhenFed = false
  /// Songs heard while roaming, so a refill never brings them straight back.
  @ObservationIgnored private var roamHeard = Set<Int>()
  private func cancelFeed() {
    feedTask?.cancel()
    feedTask = nil
    roamFeed = nil
    advanceWhenFed = false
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
        if advanceWhenFed {
          advanceWhenFed = false
          show("暂时没有更多推荐，可在漫游页重试")
        }
        return
      }
      roamFeedFailed = false
      queue.append(contentsOf: fresh)
      trimRoamingQueue()
      if advanceWhenFed {
        advanceWhenFed = false
        move(1)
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
    guard roaming, queue.count > 1 else { return }
    if song == current { move(1) }
    queue.removeAll { $0 == song }
    topUpRoaming()
  }

  func restoreQueue() {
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
    if saved.playing { toggle() }
  }

  private func stopAll() {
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
    remote.refresh(self)
    save()
  }

  func requestPlay() {
    guard !playing else { return }
    cancelRecovery()
    toggle()
  }

  func pauseIfPlaying() {
    cancelRecovery()
    if playing { toggle() }
  }

  func toggle() {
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
      if shouldQueueAlbum { deck.enableAlbumQueue() }
      deck.play(from: position)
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
    queue = reordered
    invalidateNext()
    save()
  }

  /// Puts songs right after the current one, moving them if already queued.
  func playNext(_ song: Song) {
    guard song.isOnline else { return }
    guard current.isOnline, !queue.isEmpty else {
      select(song, in: [song])
      return
    }
    guard song != current else { return }
    queue.removeAll { $0 == song }
    let at = (queue.firstIndex(of: current) ?? -1) + 1
    queue.insert(song, at: min(at, queue.count))
    if let original = originalOrder, !original.contains(song) { originalOrder = original + [song] }
    invalidateNext()
    show("将在下一首播放《\(song.title)》")
    save()
  }

  /// Adds songs to the end of the queue, skipping ones already in it.
  func enqueue(_ songs: [Song]) {
    let fresh = songs.filter { $0.isOnline && !queue.contains($0) }
    guard !fresh.isEmpty else { return }
    guard current.isOnline, !queue.isEmpty else {
      select(fresh[0], in: fresh)
      return
    }
    queue.append(contentsOf: fresh)
    originalOrder?.append(contentsOf: fresh)
    invalidateNext()
    show(fresh.count == 1 ? "已添加到队列末尾" : "已添加 \(fresh.count) 首到队列末尾")
    save()
  }

  /// Removes songs from the queue. Removing the playing song moves on to the next one left.
  func remove(_ ids: Set<Int>) {
    guard !ids.isEmpty else { return }
    let remaining = queue.filter { !ids.contains($0.id) }
    if ids.contains(current.id) {
      guard !remaining.isEmpty else {
        stopAll()
        return
      }
      let i = queue.firstIndex(of: current) ?? 0
      let after = queue[(i + 1)...].first { !ids.contains($0.id) } ?? remaining[0]
      let resume = playing
      queue = remaining
      if prepare(after), resume { toggle() }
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
    queue = Array(queue.prefix(through: i))
    originalOrder = nil
    invalidateNext()
    save()
  }

  /// Stops playback and empties the queue.
  func clearQueue() {
    previous = nil
    cancelFeed()
    queueSource = nil
    stopAll()
  }

  /// Drops a prepared next song when the queue order changes under it.
  private func invalidateNext() {
    deck?.cancelSuccessor()
    guard let next = nextDeck else { return }
    if upcoming?.remote?.id != next.track.id {
      if transition != nil { finishTransition(promote: false) }
      next.stop()
      nextDeck = nil
    }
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
    guard let track = song.remote else { return }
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
    guard let track = song.remote, let liked = cloud.lists.first(where: \.isLikedList)?.id else {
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
  func move(_ delta: Int) {
    guard !queue.isEmpty, let index = queue.firstIndex(of: current) else { return }
    // Skipping forward mid-crossfade lands on the song already fading in.
    if delta == 1, let fade = transition, upcoming == fade.song { return finishTransition(promote: true) }
    if roaming, delta > 0, index + delta >= queue.count {
      advanceWhenFed = true
      topUpRoaming(force: true)
      return
    }
    let target = (index + delta + queue.count) % queue.count
    if roaming { roamHeard.insert(current.id) }
    guard prepare(queue[target]) else { return }
    toggle()
    topUpRoaming()
  }

  /// Previous: restarts the song if more than three seconds in, otherwise goes back one.
  func previousTrack() {
    if playbackTime > 3 {
      seek(0)
    } else {
      move(-1)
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
        advanceWhenFed = true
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
    guard let id = last.remote?.id else { return finish() }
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
      handle(failure, kind: deck.failureKind)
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
    if advancing { activity.heard() } else { activity.pausedListening() }
    if deck.resource?.url != streamMedia?.url || deck.resource?.sampleRate != streamMedia?.sampleRate
      || deck.resource?.gain != streamMedia?.gain
    {
      streamMedia = deck.resource
      // The link (and its loudness gain) often arrives after the deck was set up: level again.
      applyVolume()
    }
    if ContinuousClock.now >= nextSample || lastAudioSample?.motion != deck.motion { observeAudio() }
    if advancing { failedInRow = 0 }
    guard duration > 0, !deck.seeking else { return }
    prepareNextIfNeeded()
    stepTransition()
  }

  private var shouldQueueAlbum: Bool {
    let settings = TransitionSettings.current
    return !roaming && (mode == .sequence || mode == .repeatAll)
      && (settings.mode == .gapless || (settings.mode == .crossfade && settings.keepAlbumSegues))
      && TransitionSettings.continuesAlbum(current.remote, upcoming?.remote)
      && QualityPolicy.current.preloadsNext
  }

  /// Fetches the next song's link (and, with preloading on, its first seconds) ahead of time.
  /// With preloading off, a crossfade still buffers the next song, but only just before the fade.
  private func prepareNextIfNeeded() {
    let settings = TransitionSettings.current
    let lead = max(25, settings.fade + 15)
    guard nextDeck != nil || duration - position < lead else { return }
    if let next = nextDeck {
      if shouldQueueAlbum && !next.preloadRequested && next.failure == nil {
        guard next.resource != nil else { next.prefetch(); return }
        if deck?.enqueue(next) == true { return }
      }
      deck?.cancelSuccessor()
      if !next.preloadRequested && next.failure == nil &&
        ((settings.mode != .off && QualityPolicy.current.preloadsNext)
         || (settings.mode == .crossfade && duration - position < settings.seconds + 8)) {
        next.preload()
      }
      return
    }
    guard let upcoming, upcoming != current, upcoming.isOnline else { return }
    // While NetEase refuses link requests, do not even queue a prefetch.
    guard !resolver.coolingDown else { return }
    let policy = QualityPolicy.current
    guard let ready = makeDeck(upcoming) else { return }
    if policy.preloadsNext && settings.mode != .off && !shouldQueueAlbum {
      ready.preload()
    } else {
      ready.prefetch()
    }
    nextDeck = ready
  }

  /// Decides what a playback failure means: wait for the network, skip, or tell the listener.
  private func handle(_ message: String, kind: StreamDeck.FailureKind) {
    // Whatever happens next, no deck keeps sounding while playback reports itself stopped.
    deck?.pause()
    if let fade = transition {
      fade.incoming.pause()
      transition = nil
    }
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
        if NetworkMonitor.shared.connected {
          self?.networkRestored()
        } else {
          guard let deadline = self?.recoveryDeadline else { return }
          do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
          self?.cancelRecovery()
          self?.show("网络仍未恢复，已保留进度，轻点播放重试")
        }
      }
    case .unavailable where queue.count > 1 && failedInRow < 3:
      failedInRow += 1
      show("《\(current.title)》暂时无法播放，已跳到下一首")
      move(1)
    case .refused:
      // No skipping and no retrying: every further song would hit the same refusal.
      show(message)
    case .login:
      show("网易云登录已失效，请重新登录后再播放")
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

  func networkRestored(now: ContinuousClock.Instant = .now) {
    guard waitingForNetwork, !playing, let deck, let deadline = recoveryDeadline else { return }
    guard now < deadline else {
      cancelRecovery()
      show("已保留进度，轻点播放继续")
      return
    }
    cancelRecovery()
    guard !resolver.coolingDown else { return }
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

  func seek(_ seconds: Double, persist: Bool = true) {
    guard seconds.isFinite else { return }
    deck?.checkSuccessor()
    if transition != nil { finishTransition(promote: false) }
    if let actual = deck?.duration { duration = actual }
    position = max(0, min(seconds, duration > 0 ? duration - 0.01 : seconds))
    deck?.seek(position)
    if playing { buffering = true }
    remote.refresh(self)
    if persist { save() }
  }

  /// Plays the current song again at another quality, from the same place.
  func switchQuality(to level: String) {
    let song = current
    let at = playbackTime
    let resume = playing
    guard prepare(song, level: level) else { return }
    manualLevel = level
    seek(at, persist: false)
    if resume { toggle() }
  }

  // MARK: Recent deck (short-lived memory buffer)

  /// The deck of the song just left, paused and silent, kept briefly so going back is instant
  /// and needs no new link request.
  @ObservationIgnored private var recent: (deck: StreamDeck, song: Song, at: Date)?
  static let recentWindow: TimeInterval = 90
  private func keepRecent(_ old: StreamDeck, song: Song) {
    dropRecent()
    guard old.failure == nil, old.resource != nil, song.isOnline else { return old.stop() }
    old.pause()
    old.volume = 0
    recent = (old, song, .now)
  }
  private func takeRecent(_ song: Song) -> StreamDeck? {
    guard let r = recent, r.song == song else { return nil }
    recent = nil
    guard Date.now.timeIntervalSince(r.at) < Self.recentWindow, r.deck.failure == nil else {
      r.deck.stop()
      return nil
    }
    return r.deck
  }
  private func dropRecent() {
    recent?.deck.stop()
    recent = nil
  }
  #if DEBUG
    var debugRecentSong: Song? { recent?.song }
  #endif

  /// Save the outgoing shelf before dismantling its queue. Restoration never starts audio.
  func accountChanged() {
    save()
    ownerRevision += 1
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
    audioState = began ? .interrupted : .unknown
    observeAudio(.interrupted, stage: .session, code: began ? 1 : 0)
    if began {
      let resume = playing || wasPlayingBeforeInterruption
      pauseIfPlaying()
      wasPlayingBeforeInterruption = resume
    } else {
      let resume = wasPlayingBeforeInterruption && shouldResume
      wasPlayingBeforeInterruption = false
      if resume && !playing { toggle() }
    }
  }

  func routeChanged(_ reason: AVAudioSession.RouteChangeReason) {
    observeAudio(.route, stage: .session, code: Int(reason.rawValue))
    if reason == .oldDeviceUnavailable || reason == .noSuitableRouteForCategory {
      pauseIfPlaying()
    }
  }

  func mediaServicesLost() {
    audioState = .lost
    observeAudio(.audio, stage: .session)
    pauseIfPlaying()
  }

  func mediaServicesReset() {
    audioState = .reset
    observeAudio(.reset, stage: .session)
    let at = position
    pauseIfPlaying()
    dropRecent()
    nextDeck?.stop()
    nextDeck = nil
    deck?.stop()
    deck = nil
    guard prepare(current, level: manualLevel) else { return }
    seek(at)
    show("音频服务已重置，轻点播放继续")
  }

  func foregrounded() {
    if playing {
      observeAudio()
      tick()
    } else if NetworkMonitor.shared.connected { networkRestored() }
  }

  // MARK: Likes

  func like() { like(current) }
  func like(_ song: Song) {
    let liking = !favorites.contains(song.id)
    if liking { favorites.insert(song.id) } else { favorites.remove(song.id) }
    // Online songs are liked on the NetEase account itself.
    guard song.isOnline, cloud.account != nil else { return }
    let token = ownerRevision
    Task {
      guard token == ownerRevision else { return }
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
  /// Songs liked on NetEase when signed in; otherwise songs liked on this device.
  var likedSongs: [Song] {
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
  }
  private var transition: Fade?
  /// Shown in the player while two songs overlap.
  var crossfading: Bool { transition != nil }

  private func loudness(_ deck: StreamDeck?) -> Float {
    TransitionSettings.current.normalize ? TransitionSettings.loudness(gain: deck?.resource?.gain) : 1
  }

  private func applyVolume() {
    guard transition == nil else { return stepTransition() }
    appliedLoudness = loudness(deck)
    deck?.volume = outputVolume * appliedLoudness
  }
  /// The loudness factor last applied to the current song (1 = unchanged).
  @ObservationIgnored private(set) var appliedLoudness: Float = 1
  #if DEBUG
    /// Tests only: resolve every song through this instead of NetEase.
    static var debugResolver: ((TrackID) async throws -> PlaybackResource)?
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
      let t = (fade.start.duration(to: .now) / .seconds(1)) / fade.length
      let (out, inn) = TransitionSettings.equalPower(t)
      appliedLoudness = loudness(deck)
      deck?.volume = outputVolume * appliedLoudness * Float(out)
      fade.incoming.volume = outputVolume * loudness(fade.incoming) * Float(inn)
      if t >= 1 { finishTransition(promote: true) }
      return
    }
    let settings = TransitionSettings.current
    // Only overlap a song that is already buffered; otherwise hand over gaplessly at the end.
    guard settings.mode == .crossfade, advancing, let next = nextDeck, next.isReady, next.failure == nil,
      let song = upcoming, song.id != crossfadeBlocked,
      next.track.id == song.remote?.id, duration > settings.seconds * 2.5
    else { return }
    let remaining = duration - position
    guard remaining <= settings.seconds, remaining > 0.3 else { return }
    if settings.keepAlbumSegues && TransitionSettings.continuesAlbum(current.remote, song.remote) { return }
    next.volume = 0
    next.play(from: 0)
    transition = Fade(song: song, incoming: next, start: .now, length: min(settings.seconds, remaining))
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
    activity.listen(song)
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
