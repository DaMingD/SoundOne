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
    owner = next
    // The first account on this device keeps the history from before histories were split.
    if next != "guest", prefs.object(forKey: key("playedIDs")) == nil, !prefs.bool(forKey: "history.migrated") {
      prefs.set(true, forKey: "history.migrated")
      prefs.set(prefs.array(forKey: "playedIDs"), forKey: key("playedIDs"))
      prefs.set(prefs.stringArray(forKey: "searchTerms"), forKey: key("searchTerms"))
    }
    flushStats()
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
  let cloud = CloudConnection()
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
  private(set) var buffering = false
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
  private func makeDeck(_ song: Song, level: String? = nil) -> StreamDeck? {
    guard let track = song.remote else { return nil }
    let service = cloud.service
    let ladder = level.map { [$0] + QualityPolicy.below($0) } ?? QualityPolicy.current.ladder
    #if DEBUG
      if let resolver = Self.debugResolver { return StreamDeck(track: track, resolve: resolver).wired(to: self) }
    #endif
    let deck = StreamDeck(track: track) { id in
      // A download plays first, unless the listener asked for a different quality by hand
      // and the network is there to stream it.
      if let local = DownloadCenter.shared.localResource(for: id),
        level == nil || local.level == level || !NetworkMonitor.shared.connected
      {
        return local
      }
      return try await service.playback(for: id, levels: ladder)
    }
    return deck.wired(to: self)
  }
  fileprivate func deckEnded(_ deck: StreamDeck) {
    guard deck === self.deck else { return }
    // The outgoing song ended mid-crossfade: the incoming one simply carries on.
    if transition != nil { return finishTransition(promote: true) }
    advance()
  }
  /// Search hits can arrive without a cover. Fetch details once so artwork follows.
  private func fillDetails(_ song: Song) {
    guard let track = song.remote, track.artwork == nil || track.albumID == nil else { return }
    let service = cloud.service
    Task {
      guard let id = Int64(track.id.rawID), let full = try? await service.songs([id]).first else { return }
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
    return lyrics[timing.locate(lyricTime).0]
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
  private(set) var mode: PlayMode = PlayMode(rawValue: UserDefaults.musicPreferences.integer(forKey: "playMode")) ?? .sequence {
    didSet { UserDefaults.musicPreferences.set(mode.rawValue, forKey: "playMode") }
  }
  /// Short, non-blocking messages such as a skipped song. Cleared after a few seconds.
  private(set) var notice: String?
  @ObservationIgnored private var noticeTask: Task<Void, Never>?
  /// Waiting for the network to come back before resuming.
  private(set) var waitingForNetwork = false
  @ObservationIgnored private var failedInRow = 0
  @ObservationIgnored private var wasPlayingBeforeInterruption = false
  /// The app is in the background: the clock ticks slower to save power.
  var background = false
  @ObservationIgnored private var clock: Task<Void, Never>?
  private(set) var playing = false {
    didSet {
      guard playing != oldValue else { return }
      clock?.cancel()
      remote.refresh(self)
      guard playing else {
        clock = nil
        return
      }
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
  var duration = 1.0
  var favorites = Set(UserDefaults.musicPreferences.array(forKey: "liked") as? [Int] ?? []) {
    didSet {
      UserDefaults.musicPreferences.set(Array(favorites), forKey: "liked")
      if oldValue.contains(current.id) != favorites.contains(current.id) { remote.refresh(self) }
    }
  }
  var favorite: Bool { favorites.contains(current.id) }
  var problem: String?

  init() {
    let prefs = UserDefaults.musicPreferences
    defer {
      cloud.onLikes = { [weak self] slots in
        guard let self else { return }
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
        DownloadCenter.shared.pump()
      }
      let service = cloud.service
      DownloadCenter.shared.resolve = { id in
        let choice = UserDefaults.musicPreferences.string(forKey: "quality.download") ?? "lossless"
        return try await service.playback(for: id, levels: QualityPolicy.ladder(from: choice))
      }
      DownloadCenter.shared.lyrics = { id in try await service.richLyrics(for: id) }
    }
    let state = prefs.data(forKey: "playback.v1").flatMap {
      try? JSONDecoder().decode(Snapshot.self, from: $0)
    }
    let id = state?.current ?? prefs.integer(forKey: "song")
    let song = Song.find(id)
    if let state {
      var seen = Set<Int>()
      let restored = state.ids.compactMap { Song.find($0) }.filter { seen.insert($0.id).inserted }
      if let song, restored.contains(song) { queue = restored }
      volume = min(1, max(0, state.volume))
      queueSource = state.source
      if let original = state.original {
        let songs = original.compactMap { Song.find($0) }
        originalOrder = songs.isEmpty ? nil : songs
      }
    }
    if let song, prepare(song) {
      seek(state?.seconds ?? prefs.double(forKey: "time"), persist: false)
    }
    #if DEBUG
      if let fraction = UserDefaults.standard.object(forKey: "previewFraction") as? String,
        let value = Double(fraction)
      {
        seek(duration * value)
      }
      if UserDefaults.standard.bool(forKey: "silentPreview") { toggle() }
    #endif
  }

  private func prepare(_ song: Song, level: String? = nil) -> Bool {
    guard song.isOnline else { return false }
    // A prepared deck is reused only when it is for this song, at the default quality, and healthy.
    let reuse = level == nil && nextDeck?.track.id == song.remote?.id && nextDeck?.failure == nil ? nextDeck : nil
    guard let next = reuse ?? makeDeck(song, level: level) else {
      problem = "找不到这首歌的信息"
      return false
    }
    finishTransition(promote: false)
    deck?.stop()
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
    duration = ms > 0 ? Double(ms) / 1000 : 1
    position = 0
    buffering = false
    streamMedia = next.resource
    playing = false
    waitingForNetwork = false
    loadLyrics(song)
    fillDetails(song)
    remote.refresh(self, artwork: true)
    return true
  }

  func save() {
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
      original: (previous == nil ? originalOrder : nil)?.map(\.id))
    if let data = try? JSONEncoder().encode(snapshot) {
      UserDefaults.musicPreferences.set(data, forKey: "playback.v1")
    }
  }

  // MARK: Roaming

  private var previous: (queue: [Song], song: Song, time: Double, playing: Bool, source: String?)?
  var roaming: Bool { previous != nil }
  /// A roaming refill failed; the roam screen offers a retry.
  private(set) var roamFeedFailed = false

  func startRoaming(_ song: Song, in songs: [Song], feed: (@MainActor () async -> [Song])? = nil) {
    let saved = previous ?? (queue, current, playbackTime, playing, queueSource)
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
    queueSource = saved.source
    seek(saved.time)
    if saved.playing { toggle() }
  }

  private func stopAll() {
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

  func pauseIfPlaying() {
    if playing { toggle() }
  }

  func toggle() {
    guard let deck else { return }
    if playing {
      position = deck.currentTime
      deck.pause()
      nextDeck?.pause()
      finishTransition(promote: false)
      playing = false
      buffering = false
    } else {
      try? AVAudioSession.sharedInstance().setActive(true)
      deck.play(from: position)
      playing = true
      buffering = deck.buffering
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
    Task {
      var failed = false
      var more = [MusicTrack]()
      do { more = try await service.similarSongs(id) } catch { failed = true }
      let fresh = OnlineCatalog.shared.songs(for: more).filter { !queue.contains($0) }.prefix(20)
      guard current == last else { return }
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
    deck.check()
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
      advance()
      return
    }
    if let length = deck.duration, abs(length - duration) > 0.5 {
      duration = length
      remote.refresh(self)
    }
    position = min(duration, deck.currentTime)
    if buffering != deck.buffering { buffering = deck.buffering }
    if deck.buffering { activity.pausedListening() } else { activity.heard() }
    if deck.resource?.url != streamMedia?.url || deck.resource?.sampleRate != streamMedia?.sampleRate
      || deck.resource?.gain != streamMedia?.gain
    {
      streamMedia = deck.resource
      // The link (and its loudness gain) often arrives after the deck was set up: level again.
      applyVolume()
    }
    if deck.resource != nil { failedInRow = 0 }
    prepareNextIfNeeded()
    stepTransition()
  }

  /// Fetches the next song's link (and, with preloading on, its first seconds) ahead of time.
  /// With preloading off, a crossfade still buffers the next song, but only just before the fade.
  private func prepareNextIfNeeded() {
    let settings = TransitionSettings.current
    if let next = nextDeck {
      if settings.mode == .crossfade, !next.preloadRequested, duration - position < settings.seconds + 8 {
        next.preload()
      }
      return
    }
    guard let upcoming, upcoming != current, upcoming.isOnline else { return }
    let policy = QualityPolicy.current
    let lead = max(25, settings.fade + 15)
    guard duration - position < lead else { return }
    guard let ready = makeDeck(upcoming) else { return }
    if policy.preloadsNext && settings.mode != .off {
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
    switch kind {
    case .network:
      waitingForNetwork = true
      position = deck?.currentTime ?? position
      show("网络连接中断，恢复后将自动继续播放")
    case .unavailable where queue.count > 1 && failedInRow < 3:
      failedInRow += 1
      show("《\(current.title)》暂时无法播放，已跳到下一首")
      move(1)
    default:
      problem = message
    }
  }

  private func networkRestored() {
    guard waitingForNetwork, let deck else { return }
    waitingForNetwork = false
    deck.reload(from: position)
    playing = true
    show("网络已恢复，继续播放")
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
    if transition != nil { finishTransition(promote: false) }
    position = min(max(0, seconds), duration - 0.01)
    deck?.seek(position)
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

  /// After an account switch, nothing keeps playing from the previous account's downloads:
  /// a prepared local next song is dropped, and a local current song switches to streaming.
  func accountChanged() {
    if let next = nextDeck, next.resource?.isLocal == true {
      if transition != nil { finishTransition(promote: false) }
      next.stop()
      nextDeck = nil
    }
    guard streamMedia?.isLocal == true || deck?.resource?.isLocal == true, let id = current.remote?.id,
      DownloadCenter.shared.localResource(for: id) == nil
    else { return }
    let at = playbackTime
    let resume = playing
    let level = manualLevel
    guard prepare(current, level: level) else { return }
    manualLevel = level
    seek(at, persist: false)
    if resume { toggle() }
  }

  // MARK: System

  /// Pauses for calls and alarms, and resumes afterwards when the system says so.
  func interruption(began: Bool, shouldResume: Bool) {
    if began {
      wasPlayingBeforeInterruption = playing
      pauseIfPlaying()
    } else if shouldResume && wasPlayingBeforeInterruption && !playing {
      wasPlayingBeforeInterruption = false
      toggle()
    }
  }

  // MARK: Likes

  func like() { like(current) }
  func like(_ song: Song) {
    let liking = !favorites.contains(song.id)
    if liking { favorites.insert(song.id) } else { favorites.remove(song.id) }
    // Online songs are liked on the NetEase account itself.
    guard song.isOnline, cloud.account != nil else { return }
    Task {
      if await cloud.setLiked(song, liking) {
        if liking { DownloadCenter.shared.likedSong(song) }
        return
      }
      if liking { favorites.remove(song.id) } else { favorites.insert(song.id) }
      problem = cloud.problem
    }
  }
  /// Songs liked on NetEase when signed in; otherwise songs liked on this device.
  var likedSongs: [Song] {
    if cloud.account != nil { return cloud.liked }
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
    var debugNext: StreamDeck? { nextDeck }
    func debugFail(incoming: Bool, kind: StreamDeck.FailureKind) {
      (incoming ? transition?.incoming : deck)?.debugFail(kind)
    }
  #endif

  /// Starts the overlap when the current song nears its end, then steps both volumes along
  /// an equal-power curve.
  private func stepTransition() {
    if let fade = transition {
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
    guard settings.mode == .crossfade, playing, let next = nextDeck, next.isReady, next.failure == nil,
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

  /// Ends a crossfade. Promoting makes the incoming song current without restarting it;
  /// otherwise the overlap is undone and the current song plays on alone.
  private func finishTransition(promote: Bool) {
    guard let fade = transition else { return }
    transition = nil
    if promote {
      let old = deck
      old?.onEnd = nil
      old?.stop()
      nextDeck = nil
      deck = fade.incoming
      if roaming { roamHeard.insert(current.id) }
      current = fade.song
      manualLevel = nil
      crossfadeBlocked = nil
      let ms = fade.song.remote?.durationMS ?? 0
      duration = fade.incoming.duration ?? (ms > 0 ? Double(ms) / 1000 : 1)
      position = fade.incoming.currentTime
      streamMedia = fade.incoming.resource
      activity.listen(fade.song)
      loadLyrics(fade.song)
      fillDetails(fade.song)
      remote.refresh(self, artwork: true)
      topUpRoaming()
      save()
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
