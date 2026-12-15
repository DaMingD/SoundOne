import SwiftUI
import WebKit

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
  enum Section: String {
    case likes = "我喜欢", lists = "个人歌单", daily = "每日推荐", picks = "推荐歌单"
    case charts = "排行榜", profile = "账号资料"
  }
  private(set) var pending: Set<Section> = []
  var dailyLoading: Bool { pending.contains(.daily) }
  var dailyFailed: Bool { failures.contains(.daily) }
  private var issue: String?
  var problem: String? {
    if let issue { return issue }
    let shown = failures.filter { $0 != .profile }
    return shown.isEmpty ? nil : shown.map(\.rawValue).joined(separator: "、") + "未能更新，请下拉重试。"
  }
  var onLikes: ((Set<Int>) -> Void)?

  func attach(_ accounts: MusicAccounts) {
    self.accounts = accounts
    service.ensureSession = { [weak self] in await self?.restore() }
  }

  /// Restores the saved sign-in once; concurrent callers wait for the same attempt.
  /// Gives up after 20 seconds so nothing waits on a stuck web view.
  func restore() async {
    if let restoreTask { return await restoreTask.value }
    guard let accounts else { return }
    if let verified = accounts.verified[.cloud], service.browser != nil {
      account = verified
      return
    }
    restoring = true
    let task = Task { [service] in
      defer {
        self.account = accounts.verified[.cloud]
        self.restoring = false
      }
      let attempt = Task { try await accounts.restore(using: service) }
      let watchdog = Task {
        try await Task.sleep(for: .seconds(20))
        attempt.cancel()
      }
      defer { watchdog.cancel() }
      do { try await attempt.value } catch ServiceError.invalidSession {
        service.browser = nil
        self.issue = "网易云登录已过期，请重新登录。"
      } catch ServiceError.superseded {
        return
      } catch is CancellationError {
        self.issue = "恢复网易云登录超时，请下拉重试或重新登录。"
      } catch {
        self.issue = "暂时无法恢复网易云登录，请下拉重试。"
      }
    }
    restoreTask = task
    await task.value
    restoreTask = nil
  }

  /// Reloads everything for the current account. Public picks load without one.
  func refresh() async {
    loading?.cancel()
    let task = Task { await load() }
    loading = task
    await task.value
  }

  private var loadedUser: String?
  private(set) var failures: [Section] = []

  private func load() async {
    issue = nil
    // Charts are public: start them before the sign-in check.
    async let charts: Void = loadCharts(from: service)
    await restore()
    guard !Task.isCancelled else { return }
    await loadSections(for: account, from: service)
    await charts
  }

  func loadCharts(from feeds: any LibraryFeeds) async {
    pending.insert(.charts)
    await update(.charts) { try await feeds.charts() } apply: { self.charts = $0 }
  }

  // Each section publishes as soon as it finishes. Keep prior values only for the same user.
  func loadSections(for owner: MusicAccount?, from feeds: any LibraryFeeds) async {
    if loadedUser != owner?.userID {
      if loadedUser != nil { onLikes?([]) }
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
    }
    failures = []
    let keep = pending.intersection([.charts])
    pending = keep.union(owner.flatMap { Int64($0.userID) } == nil ? [.picks] : [.likes, .lists, .daily, .picks, .profile])
    async let picks: Void = update(.picks) {
      try await feeds.recommendedLists(limit: 12)
    } apply: { self.recommended = $0 }
    if let owner, let user = Int64(owner.userID) {
      async let about: Void = update(.profile) {
        try await feeds.profile(for: user)
      } apply: { self.profile = $0 }
      async let likes: Void = update(.likes) {
        try await feeds.favorites(for: user)
      } apply: { tracks in
        self.liked = OnlineCatalog.shared.songs(for: tracks)
        self.likedLoaded = true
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
      }
      guard !Task.isCancelled else { return }
      _ = await (likes, mine, about)
      if !failures.contains(.likes) && !failures.contains(.lists) { syncedAt = .now }
    }
    await picks
  }

  private func update<T>(_ name: Section, fetch: @MainActor () async throws -> T,
                         apply: @MainActor (T) -> Void) async {
    guard !Task.isCancelled else { return }
    defer { if !Task.isCancelled { pending.remove(name) } }
    do {
      let result = try await fetch()
      try Task.checkCancellation()
      apply(result)
    } catch {
      guard !Task.isCancelled else { return }
      failures.append(name)
      if case ServiceError.invalidSession = error {
        issue = "网易云登录已过期，请重新登录。"
      }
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
    let replacement = try await service.dislikeDaily(id)
    guard let i = daily.firstIndex(of: song) else { return }
    if let replacement, let next = OnlineCatalog.shared.song(for: replacement), !daily.contains(next) {
      daily[i] = next
    } else {
      daily.remove(at: i)
    }
  }

  /// Per-song generation of like requests, so a late failure never undoes a newer tap.
  @ObservationIgnored private var likeGeneration: [Int: Int] = [:]

  /// Likes or unlikes on NetEase, updating the list right away and rolling back on failure.
  func setLiked(_ song: Song, _ like: Bool) async -> Bool {
    guard let track = song.remote else { return false }
    let generation = (likeGeneration[song.id] ?? 0) + 1
    likeGeneration[song.id] = generation
    let index = liked.firstIndex(of: song)
    if like {
      if index == nil { liked.insert(song, at: 0) }
    } else {
      liked.removeAll { $0 == song }
    }
    do {
      try await service.setLiked(track.id, like)
      return true
    } catch {
      // Only the newest request for this song may roll back.
      guard likeGeneration[song.id] == generation else { return true }
      if like {
        liked.removeAll { $0 == song }
      } else if !liked.contains(song) {
        liked.insert(song, at: min(index ?? 0, liked.count))
      }
      issue = like ? "未能同步到网易云「我喜欢」。" : "未能从网易云「我喜欢」中移除。"
      return false
    }
  }
  /// Whether `generation` is still the newest like request for `id`.
  func isLatestLike(_ id: Int, _ generation: Int) -> Bool { likeGeneration[id] == generation }

  /// Signs out on this device only: forgets the session and the isolated web store.
  func disconnect(_ accounts: MusicAccounts) {
    try? accounts.disconnect(.cloud)
    let id = service.browser?.id
    service.browser = nil
    if let id { WKWebsiteDataStore.remove(forIdentifier: id) { _ in } }
    signedOut()
  }

  func signedOut() {
    loading?.cancel()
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
    onLikes?([])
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
    var made = try await service.createPlaylist(name: name, hidden: hidden)
    if made.creator?.userId == nil, let me = account.flatMap({ Int64($0.userID) }) {
      made.creator = CloudList.Creator(userId: me, nickname: account?.nickname)
    }
    let likedIndex = lists.firstIndex(where: \.isLikedList).map { $0 + 1 } ?? 0
    lists.insert(made, at: min(likedIndex, lists.count))
    return made
  }

  func deleteList(_ id: Int64) async throws {
    try await service.deletePlaylist(id)
    lists.removeAll { $0.id == id }
  }

  func renameList(_ id: Int64, name: String, description: String?) async throws {
    try await service.renamePlaylist(id, name: name)
    if let description { try await service.describePlaylist(id, text: description) }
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
    let before = lists
    if on, !lists.contains(where: { $0.id == list.id }) { lists.append(list) }
    if !on { lists.removeAll { $0.id == list.id } }
    let ok = await collections.toggle(.playlist, list.id, to: on) { [service] in
      try await service.subscribePlaylist(list.id, on)
    }
    if !ok { lists = before }
    return ok
  }

  func addSongs(_ songs: [Song], to listID: Int64) async throws {
    let ids = songs.compactMap { $0.remote.flatMap { Int64($0.id.rawID) } }
    try await service.editTracks(.add, playlist: listID, ids: ids)
    bumpCount(listID, by: ids.count)
  }

  func removeSongs(_ songs: [Song], from listID: Int64) async throws {
    let ids = songs.compactMap { $0.remote.flatMap { Int64($0.id.rawID) } }
    try await service.editTracks(.del, playlist: listID, ids: ids)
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
  private var tint: Color {
    let hue = seed.utf8.reduce(0) { ($0 * 31 + Int($1)) % 360 }
    return Color(hue: Double(hue) / 360, saturation: 0.57, brightness: 0.86)
  }
  @State private var loaded: UIImage?
  var body: some View {
    Group {
      if let loaded {
        Image(uiImage: loaded).resizable().scaledToFill().accessibilityIdentifier("loadedCover")
      } else {
        placeholder
      }
    }.frame(width: side, height: side).clipShape(RoundedRectangle(cornerRadius: side * 0.13))
      .task(id: url) {
        loaded = nil
        guard let url else { return }
        loaded = await OnlineCatalog.image(url, size: side > 80 ? 600 : 160)
      }
  }
  private var placeholder: some View {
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
