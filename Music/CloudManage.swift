import Foundation
import Observation

/// A playlist with everything its detail page shows.
struct CloudPlaylistDetail: Sendable {
  var list: CloudList
  var tracks: [MusicTrack]
  /// Every track ID NetEase lists, which can exceed the tracks returned inline.
  var trackIDs: [Int64]
  /// Chart positions from the previous update, by track ID (charts only).
  var lastRanks: [Int64: Int]
  var commentCount: Int?
  var shareCount: Int?
  var complete: Bool { tracks.count >= trackIDs.count }
}

/// Account writes and collections on NetEase. Every write runs only when the listener taps
/// the matching control; nothing here changes the account on its own.
extension CloudService {
  /// Full playlist detail. Large playlists return only part of their songs inline, so the
  /// rest are filled from the complete ID list in batches.
  func playlistDetail(_ id: Int64, previewLimit: Int? = nil) async throws -> CloudPlaylistDetail {
    struct Reply: Decodable {
      struct Ref: Decodable {
        let id: Int64
        let lr: Int?
      }
      struct List: Decodable {
        let id: Int64
        let name: String
        let coverImgUrl: String?
        let description: String?
        let trackCount: Int?
        let playCount: Double?
        let subscribedCount: Int?
        let subscribed: Bool?
        let commentCount: Int?
        let shareCount: Int?
        let privacy: Int?
        let specialType: Int?
        let updateFrequency: String?
        let updateTime: Double?
        let ToplistType: String?
        let tags: [String]?
        let creator: CloudList.Creator?
        let tracks: [CloudSong]?
        let trackIds: [Ref]?
      }
      let playlist: List?
      let privileges: [CloudPrivilege]?
    }
    var bytes = try await signed("/api/v6/playlist/detail", ["id": id, "n": previewLimit ?? 1000, "s": 8], needsLogin: false)
    try check(bytes)
    bytes = Self.dropNullDuplicates(bytes, key: "updateFrequency")
    let reply = try JSONDecoder().decode(Reply.self, from: bytes)
    guard let p = reply.playlist else { throw CloudError.response }
    var list = CloudList(id: p.id, name: p.name)
    list.coverImgUrl = p.coverImgUrl
    list.description = p.description
    list.trackCount = p.trackCount
    list.playCount = p.playCount
    list.subscribedCount = p.subscribedCount
    list.subscribed = p.subscribed
    list.privacy = p.privacy
    list.specialType = p.specialType
    list.updateFrequency = p.updateFrequency
    list.updateTime = p.updateTime
    list.ToplistType = p.ToplistType
    list.tags = p.tags
    list.creator = p.creator
    let rights = Dictionary(
      (reply.privileges ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    var tracks = (p.tracks ?? []).map { song in rights[song.id].map { $0.apply(song.track) } ?? song.track }
    let refs = p.trackIds ?? []
    let ids = refs.prefix(previewLimit ?? refs.count).map(\.id)
    if let previewLimit { tracks = Array(tracks.prefix(previewLimit)) }
    let have = Set(tracks.compactMap { Int64($0.id.rawID) })
    let missing = ids.filter { !have.contains($0) }
    if !missing.isEmpty {
      let extra = try await songs(missing)
      let byID = Dictionary((tracks + extra).map { (Int64($0.id.rawID) ?? 0, $0) }, uniquingKeysWith: { a, _ in a })
      tracks = ids.compactMap { byID[$0] }
    }
    var ranks = [Int64: Int]()
    for ref in p.trackIds ?? [] { if let lr = ref.lr { ranks[ref.id] = lr } }
    return CloudPlaylistDetail(
      list: list, tracks: tracks, trackIDs: ids.isEmpty ? tracks.compactMap { Int64($0.id.rawID) } : ids,
      lastRanks: ranks, commentCount: p.commentCount, shareCount: p.shareCount)
  }

  // MARK: Playlist writes

  func createPlaylist(name: String, hidden: Bool) async throws -> CloudList {
    struct Reply: Decodable {
      let id: Int64?
      let playlist: CloudList?
    }
    let reply = try await fetch(
      Reply.self, "/api/playlist/create",
      ["name": name, "privacy": hidden ? "10" : "0", "type": "NORMAL"], needsLogin: true)
    if let list = reply.playlist { return list }
    guard let id = reply.id else { throw CloudError.response }
    var list = CloudList(id: id, name: name)
    list.privacy = hidden ? 10 : 0
    list.trackCount = 0
    return list
  }

  func deletePlaylist(_ id: Int64) async throws {
    _ = try await fetch(Status.self, "/api/playlist/remove", ["ids": "[\(id)]"], needsLogin: true)
  }

  func renamePlaylist(_ id: Int64, name: String) async throws {
    _ = try await fetch(Status.self, "/api/playlist/update/name", ["id": id, "name": name], needsLogin: true)
  }

  func describePlaylist(_ id: Int64, text: String) async throws {
    _ = try await fetch(Status.self, "/api/playlist/desc/update", ["id": id, "desc": text], needsLogin: true)
  }

  func subscribePlaylist(_ id: Int64, _ on: Bool) async throws {
    _ = try await fetch(
      Status.self, on ? "/api/playlist/subscribe" : "/api/playlist/unsubscribe", ["id": id],
      needsLogin: true)
  }

  enum TrackEdit: String { case add, del, update }
  /// Adds, removes or (with `.update` and every ID in order) reorders songs in an own playlist.
  func editTracks(_ op: TrackEdit, playlist: Int64, ids: [Int64]) async throws {
    guard !ids.isEmpty else { return }
    _ = try await fetch(
      Status.self, "/api/playlist/manipulate/tracks",
      ["op": op.rawValue, "pid": playlist, "trackIds": "[" + ids.map(String.init).joined(separator: ",") + "]",
       "imme": "true"], needsLogin: true)
  }

  // MARK: Albums, artists, MVs

  func subscribeAlbum(_ id: Int64, _ on: Bool) async throws {
    _ = try await fetch(Status.self, on ? "/api/album/sub" : "/api/album/unsub", ["id": id], needsLogin: true)
  }

  // Detail responses can say followed=false even for artists in the signed-in
  // user's list. Only membership in that list establishes a follow.
  func artistFollowing(_ id: Int64) async throws -> Bool {
    guard id > 0 else { throw CloudError.response }
    return try await followedArtists(through: id).contains { $0.id == id }
  }

  static func artistFollowForm(_ id: Int64, on: Bool, session: [String: String]) throws
    -> (path: String, form: [String: String])
  {
    guard id > 0 else { throw CloudError.response }
    guard session["MUSIC_U"]?.isEmpty == false, let token = session["__csrf"], !token.isEmpty
    else { throw ServiceError.invalidSession }
    return (on ? "/api/artist/sub" : "/api/artist/unsub",
            ["artistId": String(id), "artistIds": "[\(id)]", "csrf_token": token])
  }

  func followArtist(_ id: Int64, _ on: Bool, userID: String) async throws {
    guard id > 0 else { throw CloudError.response }
    if browser == nil { try await ensureSession?() }
    guard let owner = browser, try await owner.identity().userID == userID else {
      throw ServiceError.invalidSession
    }
    let session = try await CloudDeadline.run(.seconds(5)) { await owner.sessionValues() }
    let request = try Self.artistFollowForm(id, on: on, session: session)
    try Task.checkCancellation()
    guard owner === browser else { throw CancellationError() }
    try await Self.confirmFollow(on, write: {
      let bytes = try await owner.request(request.path, form: request.form)
      try self.check(bytes)
      let result = try JSONDecoder().decode(Status.self, from: bytes)
      guard result.code == 200 else { throw CloudError.response }
    }, read: {
      guard owner === self.browser else { throw CancellationError() }
      return try await self.artistFollowing(id)
    })
  }

  static func confirmFollow(_ desired:Bool, write:() async throws -> Void, read:() async throws -> Bool) async throws {
    var failure: Error?
    do { try await write() }
    catch {
      let category = PlaybackErrors.classify(error).0
      guard ![.cancelled,.login,.refused].contains(category) else { throw error }
      if case LoginIssue.server(8821) = error { throw error }
      failure = error
    }
    // Allow a brief propagation delay. Never retry the write.
    for attempt in 0...1 {
      try Task.checkCancellation()
      if attempt == 1 { try await Task.sleep(for:.milliseconds(650)) }
      do {
        let actual = try await read()
        try Task.checkCancellation()
        if actual == desired { return }
      } catch {
        if error is CancellationError { throw error }
        throw failure ?? error
      }
    }
    throw failure ?? CloudError.response
  }

  func subscribeMV(_ id: Int64, _ on: Bool) async throws {
    _ = try await fetch(
      Status.self, on ? "/api/mv/sub" : "/api/mv/unsub", ["mvId": id, "mvIds": "[\(id)]"],
      needsLogin: true)
  }

  func savedAlbums() async throws -> [CloudAlbum] {
    struct Reply: Decodable {
      let data: [CloudAlbum]?
      let hasMore: Bool?
    }
    var all = [CloudAlbum]()
    while true {
      let page = try await fetch(
        Reply.self, "/api/album/sublist", ["limit": 100, "offset": all.count, "total": true],
        needsLogin: true)
      let items = page.data ?? []
      all += items
      if page.hasMore != true || items.isEmpty || all.count > 3000 { return all }
    }
  }

  struct FollowedArtistPage: Decodable {
    let data: [CloudArtist]
    let hasMore: Bool
  }

  func followedArtists(through target: Int64? = nil) async throws -> [CloudArtist] {
    if browser == nil { try await ensureSession?() }
    guard let owner = browser else { throw ServiceError.invalidSession }
    return try await Self.readFollowedArtists(through: target) { offset in
      guard owner === self.browser else { throw CancellationError() }
      return try await self.fetch(
        FollowedArtistPage.self, "/api/artist/sublist",
        ["limit": 100, "offset": offset, "total": true], needsLogin: true)
    }
  }

  static func readFollowedArtists(
    through target: Int64? = nil, page: (Int) async throws -> FollowedArtistPage
  ) async throws -> [CloudArtist] {
    var artists = [CloudArtist]()
    var seen = Set<Int64>()
    var offset = 0
    while true {
      try Task.checkCancellation()
      let result = try await page(offset)
      try Task.checkCancellation()
      let previous = seen.count
      for artist in result.data where seen.insert(artist.id).inserted {
        artists.append(artist)
        if artist.id == target { return artists }
      }
      if !result.hasMore { return artists }
      // Never report a successful unfollow based on a truncated or stalled list.
      guard seen.count > previous else { throw CloudError.response }
      offset += result.data.count
    }
  }

  func savedMVs() async throws -> [CloudMV] {
    struct Reply: Decodable {
      struct Item: Decodable {
        let vid: String?
        let title: String?
        let coverUrl: String?
        let durationms: Int?
        let creator: [Creator]?
        struct Creator: Decodable { let userName: String? }
      }
      let data: [Item]?
    }
    let reply = try await fetch(
      Reply.self, "/api/cloudvideo/allvideo/sublist", ["limit": 100, "offset": 0, "total": true],
      needsLogin: true)
    return (reply.data ?? []).compactMap { item in
      guard let raw = item.vid, let id = Int64(raw) else { return nil }
      return CloudMV(
        id: id, name: item.title ?? "MV", artistName: item.creator?.compactMap(\.userName).joined(separator: " / ") ?? "",
        cover: item.coverUrl, duration: item.durationms)
    }
  }

  /// Songs NetEase finds similar to one song.
  func similarSongs(_ id: TrackID) async throws -> [MusicTrack] {
    struct Reply: Decodable { let songs: [CloudSong]? }
    let reply = try await fetch(
      Reply.self, "/api/v1/discovery/simiSong", ["songid": try number(id), "limit": 50, "offset": 0])
    return try await songs((reply.songs ?? []).map(\.id))
  }
}

struct CloudMV: Identifiable, Hashable, Decodable, Sendable {
  let id: Int64
  let name: String
  var artistName: String = ""
  var cover: String? = nil
  var duration: Int? = nil
  var playCount: Double? = nil
  var coverURL: URL? { cover.flatMap(CloudService.cover) }
  private enum Keys: String, CodingKey {
    case id, vid, name, title, artistName, cover, imgurl16v9, imgurl, coverUrl, duration, durationms, playCount
  }
  init(id: Int64, name: String, artistName: String = "", cover: String? = nil, duration: Int? = nil) {
    self.id = id
    self.name = name
    self.artistName = artistName
    self.cover = cover
    self.duration = duration
  }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: Keys.self)
    if let n = try? c.decode(Int64.self, forKey: .id) { id = n }
    else if let s = try? c.decode(String.self, forKey: .vid), let n = Int64(s) { id = n }
    else { throw CloudError.response }
    name = (try? c.decode(String.self, forKey: .name)) ?? (try? c.decode(String.self, forKey: .title)) ?? "MV"
    artistName = (try? c.decode(String.self, forKey: .artistName)) ?? ""
    cover = (try? c.decode(String.self, forKey: .cover)) ?? (try? c.decode(String.self, forKey: .imgurl16v9))
      ?? (try? c.decode(String.self, forKey: .imgurl)) ?? (try? c.decode(String.self, forKey: .coverUrl))
    duration = (try? c.decode(Int.self, forKey: .duration)) ?? (try? c.decode(Int.self, forKey: .durationms))
    playCount = try? c.decode(Double.self, forKey: .playCount)
  }
}

/// Saved albums, followed artists and MVs, plus the optimistic state of every collect toggle.
/// A toggle shows at once everywhere; a failure rolls back only if no newer tap happened.
@MainActor @Observable final class CloudCollections {
  private(set) var albums = [CloudAlbum]()
  private(set) var artists = [CloudArtist]()
  private(set) var mvs = [CloudMV]()
  private(set) var loaded: Set<Kind> = []
  private(set) var loading: Set<Kind> = []
  private(set) var failed: Set<Kind> = []
  private(set) var failures: [Kind: String] = [:]
  /// Optimistic overrides, keyed by kind and ID.
  private var overrides: [Key: Bool] = [:]
  @ObservationIgnored private var generation: [Key: Int] = [:]
  var problem: String?

  enum Kind: String, Hashable { case album, artist, mv, playlist }
  struct Key: Hashable {
    let kind: Kind
    let id: Int64
  }

  private var artistRevision = 0
  private(set) var pendingArtists = Set<Int64>()
  private var revision = 0
  func reset() {
    revision += 1
    pendingArtists = []
    generation = [:]
    problem = nil
    loading = []
    albums = []
    artists = []
    mvs = []
    loaded = []
    failures = [:]
    failed = []
    overrides = [:]
  }

  func load(_ kind: Kind, from service: CloudService, force: Bool = false) async {
    guard force || !loaded.contains(kind), !loading.contains(kind) else { return }
    let version = revision
    loading.insert(kind)
    defer { if version == revision { loading.remove(kind) } }
    do {
      switch kind {
      case .album:
        let result = try await service.savedAlbums()
        guard revision == version, !Task.isCancelled else { return }
        albums = result
      case .artist:
        let start = artistRevision
        let result = try await service.followedArtists()
        guard revision == version, !Task.isCancelled else { return }
        if start == artistRevision && pendingArtists.isEmpty {
          artists = result
          overrides = overrides.filter { $0.key.kind != .artist }
        } else {
          let changed = overrides.filter { $0.key.kind == .artist }
          artists = artists.filter { changed[Key(kind:.artist,id:$0.id)] == true }
            + result.filter { changed[Key(kind:.artist,id:$0.id)] == nil }
        }
      case .mv:
        let result = try await service.savedMVs()
        guard revision == version, !Task.isCancelled else { return }
        mvs = result
      case .playlist: return
      }
      loaded.insert(kind)
      failed.remove(kind)
      failures[kind] = nil
    } catch {
      guard version == revision, !Task.isCancelled else { return }
      failed.insert(kind)
      failures[kind] = PlaybackErrors.message(error)
      let (category, code) = PlaybackErrors.classify(error)
      PlaybackDiagnostics.shared.record(song: "-", stage: .library, category, code: code)
    }
  }

  func isAlbumSaved(_ id: Int64) -> Bool {
    overrides[Key(kind: .album, id: id)] ?? albums.contains { $0.id == id }
  }
  func isFollowing(_ id: Int64) -> Bool {
    overrides[Key(kind: .artist, id: id)] ?? artists.contains { $0.id == id }
  }
  func isMVSaved(_ id: Int64) -> Bool {
    overrides[Key(kind: .mv, id: id)] ?? mvs.contains { $0.id == id }
  }
  func isListSaved(_ id: Int64, fallback: Bool) -> Bool {
    overrides[Key(kind: .playlist, id: id)] ?? fallback
  }

  /// Artist writes keep the last confirmed state while pending. In particular, a
  /// refused unfollow must not remove and reinsert a different copy at the top.
  @discardableResult
  func toggle(_ kind: Kind, _ id: Int64, to on: Bool, send: @escaping () async throws -> Void,
              album: CloudAlbum? = nil, artist: CloudArtist? = nil) async -> Bool {
    let version = revision
    let key = Key(kind: kind, id: id)
    if kind == .artist { pendingArtists.insert(id); artistRevision += 1 }
    let n = (generation[key] ?? 0) + 1
    defer {
      if kind == .artist, revision == version, generation[key] == n {
        pendingArtists.remove(id)
        artistRevision += 1
      }
    }
    generation[key] = n
    if kind != .artist {
      overrides[key] = on
      apply(kind, id, on, album: album, artist: artist)
    }
    do {
      try await send()
      if kind == .artist {
        guard version == revision, generation[key] == n else { return false }
        overrides[key] = on
        apply(kind, id, on, album: album, artist: artist)
      }
      return true
    } catch {
      guard version == revision, generation[key] == n else { return kind != .artist }
      if kind != .artist {
        overrides[key] = !on
        apply(kind, id, !on, album: album, artist: artist)
      }
      let action = kind == .artist ? (on ? "关注" : "取消关注") : (on ? "收藏" : "取消收藏")
      let reason: String
      if kind == .artist, case LoginIssue.server(8821) = error {
        reason = "网易云要求验证（8821），请在个人中心通过官方登录页重新验证"
      } else if kind == .artist, case CloudError.response = error {
        reason = "关注状态未确认，请下拉刷新关注列表"
      } else { reason = kind == .artist ? PlaybackErrors.message(error) : StreamDeck.describe(error) }
      problem = action + "未能同步到网易云：" + reason
      return false
    }
  }

  private func apply(_ kind: Kind, _ id: Int64, _ on: Bool, album: CloudAlbum?, artist: CloudArtist?) {
    switch kind {
    case .album:
      albums.removeAll { $0.id == id }
      if on, let album { albums.insert(album, at: 0) }
    case .artist:
      artists.removeAll { $0.id == id }
      if on, let artist { artists.insert(artist, at: 0) }
    case .mv:
      if !on { mvs.removeAll { $0.id == id } }
    case .playlist: break
    }
  }
}
