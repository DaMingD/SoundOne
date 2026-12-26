import SwiftUI
import WebKit
import CryptoKit

@MainActor protocol LibraryFeeds {
  func favorites(for user: Int64) async throws -> [MusicTrack]
  func playlists(for account: MusicAccount) async throws -> [CloudList]
  func dailySongs() async throws -> [MusicTrack]
  func recommendedLists(limit: Int) async throws -> [CloudList]
  func charts() async throws -> [CloudList]
  func profile(for user: Int64) async throws -> CloudProfile
}

extension LibraryFeeds {
  func charts() async throws -> [CloudList] { throw ServiceError.unavailable }
  func profile(for user: Int64) async throws -> CloudProfile { throw ServiceError.unavailable }
}

extension CloudService: LibraryFeeds {
  func favorites(for user: Int64) async throws -> [MusicTrack] {
    try await songs(likedIDs(user: user))
  }

  func playlists(for account: MusicAccount) async throws -> [CloudList] {
    guard let browser else { throw CloudError.response }
    return try await browser.lists(for: account)
  }

  func charts() async throws -> [CloudList] { try await toplists() }

  func profile(for user: Int64) async throws -> CloudProfile {
    async let detail = userDetail(user)
    async let vip = try? vipStatus(user)
    var profile = try await detail
    profile.vip = await vip ?? nil
    profile.syncedAt = .now
    return profile
  }
}

/// The signed-in NetEase account's own music: liked songs, playlists and daily picks.
/// Online songs play through `Player`; this only holds what the account owns.
/// Sign-in restore, each library section and public charts load independently, so a slow
/// section never blocks signing in or any other section.
@MainActor @Observable final class CloudConnection {
  @ObservationIgnored let service = CloudService()
  @ObservationIgnored private let cacheRoot: URL?
  @ObservationIgnored private let feedsOverride: (any LibraryFeeds)?
  @ObservationIgnored private var cacheFolder: URL?
  private var timestamps: [Section: Date] = [:]
  private var cached: Set<Section> = []

  private let network: NetworkMonitor
  private let recoveryInterval: Duration
  init(cacheRoot: URL? = nil, feeds: (any LibraryFeeds)? = nil,
       network: NetworkMonitor? = nil, recoveryInterval: Duration = .seconds(5)) {
    self.network = network ?? .shared
    self.recoveryInterval = recoveryInterval
    self.cacheRoot = cacheRoot
    self.feedsOverride = feeds
  }

  // Enqueue writes synchronously in publication order. A later read (also after re-login)
  // runs behind all earlier writes, including writes made by a previous model.
  nonisolated static let cacheQueue = DispatchQueue(label: "dev.daming.MusicStudio.home", qos: .utility)
  @ObservationIgnored private var cacheGeneration = 0
  private struct Snapshot: Codable, Sendable {
    var date = Date()
    var tracks: [MusicTrack] = []
    var lists: [CloudList] = []
    var reasons: [Int: String] = [:]
  }

  var cacheLabel: String? {
    let stale = cached.union(failures)
    let labels = [Section.daily, .picks, .charts, .likes].compactMap { section -> String? in
      guard stale.contains(section), let date = timestamps[section] else { return nil }
      return section.rawValue + " " + date.formatted(.dateTime.month().day().hour().minute())
    }
    return labels.isEmpty ? nil : "上次更新 · " + labels.joined(separator: "，")
  }

  // Bind offline reads to the saved Keychain session, without copying it into the cache.
  private func folder(for owner: String?) -> URL? {
    guard let cacheRoot else { return nil }
    func digest(_ data: Data) -> String {
      SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    let key = (try? accounts?.savedCloudSession()).map { digest($0) }
    if let owner {
      let folder = digest(Data(owner.utf8))
      if let key { accounts?.bindCache(folder, to: key, owner: owner) }
      return cacheRoot.appendingPathComponent(folder)
    }
    guard let key, let saved = accounts?.boundCache(for: key),
          saved.count == 64, saved.allSatisfy(\.isHexDigit) else { return nil }
    return cacheRoot.appendingPathComponent(saved)
  }

  private func discardOfflineCache() {
    guard cacheFolder != nil, loadedUser == nil else { return }
    cacheFolder = nil
    timestamps = [:]
    cached = []
    daily = []
    dailyDate = nil
    dailyReasons = [:]
    liked = []
    likedLoaded = false
    recommended = []
    charts = []
  }

  private func readCache(_ folder: URL?) async {
    guard let folder, folder != cacheFolder else { return }
    cacheFolder = folder
    let token = cacheGeneration
    let snapshots: [(Section, Snapshot)] = await withCheckedContinuation { continuation in
      Self.cacheQueue.async {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let values = [Section.daily, .picks, .charts, .likes].compactMap { section -> (Section, Snapshot)? in
          guard let data = try? Data(contentsOf: folder.appendingPathComponent(section.rawValue)),
                let value = try? JSONDecoder().decode(Snapshot.self, from: data) else { return nil }
          return (section, value)
        }
        continuation.resume(returning: values)
      }
    }
    guard !Task.isCancelled, token == cacheGeneration, cacheFolder == folder else { return }
    for (section, value) in snapshots where timestamps[section] == nil {
      switch section {
      case .daily:
        daily = OnlineCatalog.shared.songs(for: value.tracks)
        dailyReasons = value.reasons
        dailyDate = value.date
      case .likes:
        liked = OnlineCatalog.shared.songs(for: value.tracks)
        likedLoaded = true
        if account != nil { onLikes?(Set(liked.map(\.id))) }
      case .picks: recommended = value.lists
      case .charts: charts = value.lists
      default: continue
      }
      cached.insert(section)
      timestamps[section] = value.date
    }
  }

  private func persist(_ section: Section, _ value: Snapshot) {
    cached.remove(section)
    timestamps[section] = value.date
    guard let cacheFolder else { return }
    Self.cacheQueue.async {
      dispatchPrecondition(condition: .notOnQueue(.main))
      do {
        try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        let bytes = try JSONEncoder().encode(value)
        try bytes.write(to: cacheFolder.appendingPathComponent(section.rawValue),
                        options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      } catch {
        let code = (error as NSError).code
        Task { @MainActor in
          PlaybackDiagnostics.shared.record(song: "-", stage: .cache, .storage, code: code)
        }
      }
    }
  }

  /// Saved albums, followed artists and MVs, with optimistic collect toggles.
  let collections = CloudCollections()
  @ObservationIgnored private weak var accounts: MusicAccounts?
  @ObservationIgnored private var restoreTask: Task<Void, Never>?
  @ObservationIgnored private var loading: Task<Void, Never>?

  private(set) var account: MusicAccount?
  /// True only while the saved sign-in is being checked. Never disables signing in.
  private(set) var restoring = false
  private(set) var profile: CloudProfile?
  /// Liked songs, newest first, as player slots.
  private(set) var liked = [Song]()
  private(set) var likedLoaded = false
  private(set) var lists = [CloudList]()
  private(set) var listsLoaded = false
  private(set) var dailyDate: Date?
  private(set) var daily = [Song]()
  /// NetEase's reason for each daily pick, by song slot.
  private(set) var dailyReasons = [Int: String]()
  private(set) var recommended = [CloudList]()
  /// NetEase's charts with real covers, shared by 主页 and 新发现.
  private(set) var charts = [CloudList]()
  private(set) var syncedAt: Date?
  enum Section: String, Sendable {
    case likes = "我喜欢", lists = "个人歌单", daily = "每日推荐", picks = "推荐歌单"
    case charts = "排行榜", profile = "账号资料"
  }
  private(set) var pending: Set<Section> = []
  var dailyLoading: Bool { pending.contains(.daily) }
  var dailyFailed: Bool { failures.contains(.daily) }
  var shouldRefreshDaily: Bool {
    account != nil && dailyDate != nil && Self.dailyStale(dailyDate) && !dailyLoading
      && !dailyFailed && terminal.isEmpty && loading == nil
  }
  private var issue: String?
  private var errors: [Section: String] = [:]
  private var interrupted: Set<Section> = []
  @ObservationIgnored private var retryTask: Task<Void, Never>?
  @ObservationIgnored private var revision = 0
  private var restoreError: Error?
  private var recoveryUsed = false
  private var pathPending = false
  private var nextRecovery: ContinuousClock.Instant?
  private var restoreRevision = 0
  private var sessionReady = false
  var onOwner: ((String?) -> Void)?
  var onOfflineOwner: ((String?) -> Void)?
  var canRecover: Bool {
    !recoveryUsed && loading == nil && (!interrupted.isEmpty || restoreError.map { PlaybackErrors.classify($0).0 == .network } == true)
  }

  var problem: String? {
    if let issue { return issue }
    let shown = failures.filter { $0 != .profile }
    guard !shown.isEmpty else { return nil }
    let causes = Set(shown.compactMap { errors[$0] }).sorted().joined(separator: "、")
    if shown.contains(where: { terminal.contains($0) }) { return causes }
    return causes + "，" + (shown.count >= 4 ? "部分内容" : shown.map(\.rawValue).joined(separator: "、")) + "未更新，请下拉重试。"

  }
  var onLikes: ((Set<Int>) -> Void)?

  private var terminal: Set<Section> = []
  func attach(_ accounts: MusicAccounts) {
    self.accounts = accounts
    service.ensureSession = { [weak self] in
      guard let self else { throw CancellationError() }
      if !self.sessionReady && (self.restoring || self.restoreError == nil) { await self.restore() }
      try Task.checkCancellation()
      if let error = self.restoreError { throw error }
      guard self.sessionReady else { throw CancellationError() }
    }
  }

  func connected(_ browser: CloudBrowser) {
    guard let owner = accounts?.verified[.cloud] else { return }
    let previous = service.browser?.id
    clearSession()
    service.browser = browser
    if let previous, previous != browser.id { WKWebsiteDataStore.remove(forIdentifier:previous) { _ in } }
    sessionReady = true
    account = owner
    onOwner?(owner.userID)
    Task { await refresh() }
  }

  /// Only publish the candidate browser after validation and the account revision check.
  func restore(using verifier: (any AuthorizedMusicService)? = nil) async {
    if let restoreTask { return await restoreTask.value }
    guard let accounts, !sessionReady else { return }
    if let restoreError, PlaybackErrors.classify(restoreError).0 == .login {
      issue = PlaybackErrors.message(restoreError)
      return
    }
    let token = restoreRevision
    restoring = true
    let task = Task {
      let candidate = CloudService()
      do {
        try await CloudDeadline.run(.seconds(20)) { try await accounts.restore(using: verifier ?? candidate) }
        guard !Task.isCancelled, token == restoreRevision else { return }
        service.browser = candidate.browser
        account = accounts.verified[.cloud]
        if account == nil { discardOfflineCache() }
        sessionReady = true
        restoreError = nil
        issue = nil
        onOwner?(account?.userID)
      } catch {
        guard !Task.isCancelled, token == restoreRevision else { return }
        if case ServiceError.superseded = error { restoreError = CancellationError(); return }
        restoreError = error
        let (kind, code) = PlaybackErrors.classify(error)
        PlaybackDiagnostics.shared.record(song: "-", stage: .restore, kind, code: code)
        if kind == .login {
          discardOfflineCache()
          onOfflineOwner?(nil)
        } else if kind != .cancelled {
          let bound = folder(for: nil)
          if kind == .network, let id = accounts.localOwner, !id.isEmpty,
             bound?.lastPathComponent == SHA256.hash(data: Data(id.utf8)).map({ String(format: "%02x", $0) }).joined() {
            onOfflineOwner?(id)
          } else {
            onOfflineOwner?(nil)
          }
          await readCache(bound)
        }
        guard !Task.isCancelled, token == restoreRevision else { return }
        issue = "恢复网易云登录失败，" + PlaybackErrors.message(error)
      }
    }
    restoreTask = task
    await task.value
    guard token == restoreRevision else { return }
    restoring = false
    restoreTask = nil
  }

  /// Reloads everything for the current account. Public picks load without one.
  func refresh() async {
    if let loading { return await loading.value }
    recoveryUsed = false
    pathPending = false
    terminal = []
    revision += 1
    let version = revision
    retryTask?.cancel()
    failures = []
    errors = [:]
    interrupted = []
    pending = []
    let task = Task { await load() }
    loading = task
    await task.value
    guard revision == version else { return }
    loading = nil
    scheduleRecovery()
  }

  // A real path change grants one new attempt. Keep at most one event during a refresh.
  func pathRestored() {
    pathPending = true
    if loading == nil { scheduleRecovery() }
  }

  private func scheduleRecovery() {
    let changed = pathPending
    pathPending = false
    if changed { recoveryUsed = false }
    guard canRecover else { return }
    retryTask?.cancel()
    let version = revision
    let earliest = ContinuousClock.now.advanced(by: changed ? .milliseconds(350) : .seconds(4))
    let deadline = max(earliest, nextRecovery ?? earliest)
    retryTask = Task { [weak self] in
      do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
      guard let self, !Task.isCancelled, version == self.revision else { return }
      self.recoverIfNeeded()
    }
  }

  // The ordinary timer / foreground share a single retry budget until the next path change.
  func recoverIfNeeded() {
    guard canRecover, network.connected else { return }
    let now = ContinuousClock.now
    guard nextRecovery.map({ now >= $0 }) ?? true else { return }
    retryTask?.cancel()
    nextRecovery = now.advanced(by: recoveryInterval)
    recoveryUsed = true
    let version = revision
    let sections = interrupted
    let task = Task {
      guard version == revision, !Task.isCancelled else { return }
      if restoreError != nil { await load() }
      else { await retrySections(sections, for: account, from: feedsOverride ?? service) }
      if version == revision {
        loading = nil
        if pathPending { scheduleRecovery() }
      }
    }
    loading = task
  }

  func retrySections(_ sections: Set<Section>, for owner: MusicAccount?, from feeds: any LibraryFeeds) async {
    guard !Task.isCancelled, loadedUser == owner?.userID else { return }
    let retry = sections.intersection(interrupted).subtracting(terminal)
    guard !retry.isEmpty else { return }
    pending.formUnion(retry)
    async let charts: Void = retry.contains(.charts) ? loadCharts(from: feeds) : ()
    await loadSections(for: owner, from: feeds, only: retry)
    await charts
  }

  private var loadedUser: String?
  private(set) var failures: [Section] = []

  private func load() async {
    guard !Task.isCancelled else { return }
    issue = nil
    await restore()
    guard !Task.isCancelled, restoreError == nil else { return }
    let feeds = feedsOverride ?? service
    guard await selectOwner(account) else { return }
    async let charts: Void = loadCharts(from: feeds)
    await fetchSections(for: account, from: feeds, only: nil)
    await charts
  }

  func loadCharts(from feeds: any LibraryFeeds) async {
    guard !Task.isCancelled else { return }
    pending.insert(.charts)
    await update(.charts) { try await feeds.charts() } apply: { self.charts = $0; self.persist(.charts, Snapshot(lists: $0)) }
  }

  // Each section publishes as soon as it finishes. Keep prior values only for the same user.
  func loadSections(for owner: MusicAccount?, from feeds: any LibraryFeeds, only: Set<Section>? = nil) async {
    guard !Task.isCancelled else { return }
    guard await selectOwner(owner) else { return }
    await fetchSections(for: owner, from: feeds, only: only)
  }

  private func selectOwner(_ owner: MusicAccount?) async -> Bool {
    if loadedUser != owner?.userID {
      cacheGeneration += 1
      discardOfflineCache()
      cacheFolder = nil
      timestamps = [:]
      cached = []
      if loadedUser != nil {
        charts = []
        failures = []
        errors = [:]
        interrupted = []
        terminal = []
      }
      dailyReasons = [:]
      liked = []
      likedLoaded = false
      lists = []
      listsLoaded = false
      dailyDate = nil
      daily = []
      recommended = []
      profile = nil
      syncedAt = nil
      collections.reset()
      loadedUser = owner?.userID
      let generation = cacheGeneration
      if let owner { await readCache(folder(for: owner.userID)) }
      guard generation == cacheGeneration else { return false }
    }
    return !Task.isCancelled && loadedUser == owner?.userID
  }

  private func fetchSections(for owner: MusicAccount?, from feeds: any LibraryFeeds, only: Set<Section>?) async {
    if only == nil {
      pending = pending.intersection([.charts]).union(owner.flatMap { Int64($0.userID) } == nil ? [.picks] : [.likes, .lists, .daily, .picks, .profile])
    }
    let version = revision
    async let picks: Void = update(.picks) {
      try await feeds.recommendedLists(limit: 12)
    } apply: { self.recommended = $0; self.persist(.picks, Snapshot(lists: $0)) }
    if let owner, let user = Int64(owner.userID) {
      async let about: Void = update(.profile) {
        try await feeds.profile(for: user)
      } apply: { self.profile = $0 }
      let versions = likeGeneration
      let unsettled = pendingLikes
      async let likes: Void = update(.likes) {
        try await feeds.favorites(for: user)
      } apply: { tracks in
        let changed = unsettled.union(self.likeGeneration.keys.filter { self.likeGeneration[$0] != versions[$0] })
        self.liked = Self.mergeLikes(OnlineCatalog.shared.songs(for:tracks),current:self.liked,changed:changed)
        self.likedLoaded = true
        if self.pendingLikes.isEmpty {
          self.persist(.likes, Snapshot(tracks:self.liked.compactMap(\.remote)))
        }
        self.onLikes?(Set(self.liked.map(\.id)))
      }
      async let mine: Void = update(.lists) {
        try await feeds.playlists(for: owner)
      } apply: {
        self.lists = $0
        self.listsLoaded = true
      }
      await update(.daily) {
        if let service = feeds as? CloudService { return try await service.dailyPicks() }
        return (try await feeds.dailySongs(), [:])
      } apply: { picks in
        self.dailyDate = .now
        self.daily = OnlineCatalog.shared.songs(for: picks.tracks)
        var reasons = [Int: String]()
        for song in self.daily {
          if let id = song.remote?.id, let r = picks.reasons[id] { reasons[song.id] = r }
        }
        self.dailyReasons = reasons
        self.persist(.daily, Snapshot(tracks: picks.tracks, reasons: reasons))
      }
      guard !Task.isCancelled else { return }
      _ = await (likes, mine, about)
      guard version == revision, !Task.isCancelled, loadedUser == owner.userID else { return }
      if only?.isDisjoint(with: [.likes, .lists]) != true,
         !failures.contains(.likes), !failures.contains(.lists) { syncedAt = .now }
    }
    await picks
  }

  private func update<T>(_ name: Section, fetch: @escaping @MainActor () async throws -> T,
                         apply: @MainActor (T) -> Void) async {
    guard !Task.isCancelled, pending.contains(name) else { return }
    let version = revision
    let generation = cacheGeneration
    terminal.remove(name)
    failures.removeAll { $0 == name }
    interrupted.remove(name)
    errors[name] = nil
    defer { if !Task.isCancelled, version == revision, generation == cacheGeneration { pending.remove(name) } }
    do {
      let result = try await CloudDeadline.run(.seconds(35), operation: fetch)
      guard version == revision, generation == cacheGeneration else { return }
      try Task.checkCancellation()
      apply(result)
    } catch {
      guard !Task.isCancelled, version == revision, generation == cacheGeneration else { return }
      let (kind, code) = PlaybackErrors.classify(error)
      guard kind != .cancelled else { return }
      failures.append(name)
      if kind == .login || kind == .refused || code == 403 {
        terminal.insert(name)
      } else if kind == .network || PlaybackErrors.isTransient(error) {
        interrupted.insert(name)
      }
      errors[name] = PlaybackErrors.message(error)
      PlaybackDiagnostics.shared.record(song: "-", stage: PlaybackStage(rawValue: name.rawValue) ?? .library,
                                        kind, code: code)
    }
  }

  /// NetEase refreshes daily picks at 06:00 China time, not at local midnight.
  nonisolated static func dailyStale(_ fetched: Date?, now: Date = .now) -> Bool {
    guard let fetched else { return true }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
    let today6 = calendar.date(bySettingHour: 6, minute: 0, second: 0, of: now) ?? now
    let boundary = now >= today6 ? today6 : calendar.date(byAdding: .day, value: -1, to: today6) ?? today6
    return fetched < boundary
  }

  /// Swaps a daily pick NetEase should not recommend for the replacement it offers.
  func dislikeDaily(_ song: Song) async throws {
    guard let id = song.remote?.id else { return }
    let token = restoreRevision
    let replacement = try await service.dislikeDaily(id)
    guard token == restoreRevision else { throw CancellationError() }
    guard let i = daily.firstIndex(of: song) else { return }
    if let replacement, let next = OnlineCatalog.shared.song(for: replacement), !daily.contains(next) {
      daily[i] = next
    } else {
      daily.remove(at: i)
    }
    dailyReasons[song.id] = nil
    persist(.daily, Snapshot(date: dailyDate ?? .now, tracks: daily.compactMap(\.remote), reasons: dailyReasons))
  }

  /// Per-song generation of like requests, so a late failure never undoes a newer tap.
  @ObservationIgnored private var likeGeneration: [Int: Int] = [:]
  @ObservationIgnored private var pendingLikes = Set<Int>()

  static func mergeLikes(_ fetched:[Song], current:[Song], changed:Set<Int>) -> [Song] {
    guard !changed.isEmpty else { return fetched }
    return current.filter { changed.contains($0.id) } + fetched.filter { !changed.contains($0.id) }
  }

  /// Likes or unlikes on NetEase, updating the list right away and rolling back on failure.
  func setLiked(_ song: Song, _ like: Bool) async -> Bool {
    guard song.platform == .cloud, let track = song.remote else { return false }
    let token = restoreRevision
    let generation = (likeGeneration[song.id] ?? 0) + 1
    likeGeneration[song.id] = generation
    pendingLikes.insert(song.id)
    defer {
      if token == restoreRevision && likeGeneration[song.id] == generation {
        pendingLikes.remove(song.id)
        if likedLoaded && pendingLikes.isEmpty { persist(.likes,Snapshot(tracks:liked.compactMap(\.remote))) }
      }
    }
    let index = liked.firstIndex { $0.id == song.id }
    if like {
      if index == nil { liked.insert(song, at: 0) }
    } else {
      liked.removeAll { $0.id == song.id }
    }
    do {
      try await service.setLiked(track.id, like)
      guard token == restoreRevision else { return false }
      return true
    } catch {
      guard token == restoreRevision else { return false }
      // Only the newest request for this song may roll back.
      guard likeGeneration[song.id] == generation else { return true }
      if like {
        liked.removeAll { $0.id == song.id }
      } else if !liked.contains(where:{ $0.id == song.id }) {
        liked.insert(song, at: min(index ?? 0, liked.count))
      }
      issue = PlaybackErrors.message(error)
      return false
    }
  }
  /// Whether `generation` is still the newest like request for `id`.
  func isLatestLike(_ id: Int, _ generation: Int) -> Bool { likeGeneration[id] == generation }

  /// Signs out on this device only: forgets the session and the isolated web store.
  func disconnect(_ accounts: MusicAccounts) {
    do { try accounts.disconnect(.cloud) } catch { issue = "未能退出登录，请重试"; return }
    let id = service.browser?.id
    service.browser = nil
    if let id { WKWebsiteDataStore.remove(forIdentifier: id) { _ in } }
    signedOut()
    sessionReady = true
    Task { await refresh() }
  }

  func signedOut() {
    clearSession()
    onOwner?(nil)
  }

  private func clearSession() {
    cacheGeneration += 1
    pathPending = false
    recoveryUsed = false
    nextRecovery = nil
    cacheFolder = nil
    cached = []
    timestamps = [:]
    restoreRevision += 1
    restoreTask?.cancel()
    restoreTask = nil
    restoring = false
    sessionReady = false
    service.browser = nil
    restoreError = nil
    terminal = []
    charts = []
    dailyReasons = [:]
    likeGeneration = [:]
    pendingLikes = []
    revision += 1
    retryTask?.cancel()
    loading?.cancel()
    loading = nil
    failures = []
    errors = [:]
    interrupted = []
    issue = nil
    loadedUser = nil
    recommended = []
    account = nil
    profile = nil
    liked = []
    likedLoaded = false
    lists = []
    listsLoaded = false
    dailyDate = nil
    daily = []
    syncedAt = nil
    pending = []
    collections.reset()
  }
}

// MARK: Playlist management

extension CloudConnection {
  var ownLists: [CloudList] {
    guard let me = account?.userID else { return [] }
    return lists.filter { !$0.isLikedList && $0.creator?.userId.map(String.init) == me }
  }
  var savedLists: [CloudList] {
    guard let me = account?.userID else { return [] }
    return lists.filter { !$0.isLikedList && $0.creator?.userId.map(String.init) != me }
  }
  func owns(_ listID: Int64) -> Bool {
    lists.contains { $0.id == listID && $0.creator?.userId.map(String.init) == account?.userID }
  }

  /// Creates a playlist on the account and shows it at the top of 创建的歌单.
  func createList(name: String, hidden: Bool) async throws -> CloudList {
    let owner = cacheGeneration
    var made = try await service.createPlaylist(name: name, hidden: hidden)
    guard owner == cacheGeneration else { throw ServiceError.superseded }
    if made.creator?.userId == nil, let me = account.flatMap({ Int64($0.userID) }) {
      made.creator = CloudList.Creator(userId: me, nickname: account?.nickname)
    }
    let likedIndex = lists.firstIndex(where: \.isLikedList).map { $0 + 1 } ?? 0
    lists.insert(made, at: min(likedIndex, lists.count))
    return made
  }

  func deleteList(_ id: Int64) async throws {
    let owner = cacheGeneration
    try await service.deletePlaylist(id)
    guard owner == cacheGeneration else { throw ServiceError.superseded }
    lists.removeAll { $0.id == id }
  }

  func renameList(_ id: Int64, name: String, description: String?) async throws {
    let owner = cacheGeneration
    try await service.renamePlaylist(id, name: name)
    guard owner == cacheGeneration else { throw ServiceError.superseded }
    if let description {
      try await service.describePlaylist(id, text: description)
      guard owner == cacheGeneration else { throw ServiceError.superseded }
    }
    if let i = lists.firstIndex(where: { $0.id == id }) {
      var updated = CloudList(id: id, name: name)
      let old = lists[i]
      updated.coverImgUrl = old.coverImgUrl
      updated.trackCount = old.trackCount
      updated.creator = old.creator
      updated.privacy = old.privacy
      updated.description = description ?? old.description
      lists[i] = updated
    }
  }

  /// Saves or unsaves someone else's playlist, updating 收藏的歌单 at once.
  func setSaved(_ list: CloudList, _ on: Bool) async -> Bool {
    await updateSaved(list,on) { [service] in
      try await service.subscribePlaylist(list.id,on)
    }
  }

  func updateSaved(_ list:CloudList, _ on:Bool, send:@escaping () async throws -> Void) async -> Bool {
    let owner = cacheGeneration
    let position = lists.firstIndex { $0.id == list.id }
    let previous = position.map { lists[$0] }
    if on && position == nil { lists.append(list) }
    if !on { lists.removeAll { $0.id == list.id } }
    let ok = await collections.toggle(.playlist,list.id,to:on,send:send)
    guard owner == cacheGeneration else { return false }
    if !ok {
      lists.removeAll { $0.id == list.id }
      if let position, let previous { lists.insert(previous,at:min(position,lists.count)) }
    }
    return ok
  }

  func addSongs(_ songs: [Song], to listID: Int64) async throws {
    let ids = songs.compactMap { $0.remote?.id.netEaseNumber }
    guard ids.count == songs.count else { throw ServiceError.wrongSource }
    let owner = cacheGeneration
    try await service.editTracks(.add, playlist: listID, ids: ids)
    guard owner == cacheGeneration else { throw ServiceError.superseded }
    bumpCount(listID, by: ids.count)
  }

  func removeSongs(_ songs: [Song], from listID: Int64) async throws {
    let ids = songs.compactMap { $0.remote?.id.netEaseNumber }
    guard ids.count == songs.count else { throw ServiceError.wrongSource }
    let owner = cacheGeneration
    try await service.editTracks(.del, playlist: listID, ids: ids)
    guard owner == cacheGeneration else { throw ServiceError.superseded }
    bumpCount(listID, by: -ids.count)
  }

  private func bumpCount(_ id: Int64, by delta: Int) {
    guard let i = lists.firstIndex(where: { $0.id == id }) else { return }
    lists[i].trackCount = max(0, (lists[i].trackCount ?? 0) + delta)
  }
}

struct CloudCover: View {
  let url: URL?
  let seed: String
  let side: CGFloat
  private struct CoverKey: Equatable {
    let url: URL?
    let size: Int
  }
  private struct Attempt: Equatable { let key:CoverKey; let recovery:Int }
  @State private var loaded: (key: CoverKey, image: UIImage)?
  var body: some View {
    let request = CoverKey(url: url, size: side > 80 ? 600 : 160)
    Group {
      if let loaded, loaded.key.url == request.url {
        Image(uiImage: loaded.image).resizable().scaledToFill().accessibilityIdentifier("loadedCover")
      } else {
        RecordPlaceholder(seed:seed,side:side)
      }
    }.frame(width: side, height: side).clipShape(RoundedRectangle(cornerRadius: side * 0.13))
      .task(id: Attempt(key:request,recovery:NetworkMonitor.shared.recovery)) {
        guard loaded?.key != request, let url else { return }
        if request.size > 160, let preview = await OnlineCatalog.cachedPreview(url), !Task.isCancelled {
          loaded = (CoverKey(url:url,size:160),preview)
        }
        guard let image = await OnlineCatalog.image(url, size: request.size), !Task.isCancelled else { return }
        loaded = (request, image)
      }
  }
}

struct RecordPlaceholder: View {
  let seed: String
  let side: CGFloat
  private var tint: Color {
    let hue = seed.utf8.reduce(0) { ($0 * 31 + Int($1)) % 360 }
    return Color(hue: Double(hue) / 360, saturation: 0.57, brightness: 0.86)
  }
  var body: some View {
      ZStack {
        LinearGradient(
          colors: [tint.opacity(0.48), tint, tint.mix(with: .black, by: 0.44)],
          startPoint: .topLeading, endPoint: .bottomTrailing)
        Circle().fill(
          AngularGradient(
            colors: [.black, .gray, .black, .black, .gray, .black], center: .center,
            angle: .degrees(-38))
        )
        .overlay {
          if side > 80 {
            ForEach(0..<15, id: \.self) { i in
              Circle().stroke(.white.opacity(0.12), lineWidth: 0.6)
                .padding(CGFloat(i + 1) * side * 0.016)
            }
          }
        }.padding(side * 0.09).shadow(
          color: .black.opacity(0.35), radius: side * 0.035, y: side * 0.03)
        Circle().fill(tint).frame(width: side * 0.29)
        Circle().fill(.white.opacity(0.88)).frame(width: side * 0.05)
      }.accessibilityLabel("唱片占位图")
  }
}
