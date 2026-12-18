import Foundation

/// One playlist category NetEase offers (华语、摇滚、学习…), grouped by kind.
struct PlaylistCategory: Hashable, Sendable {
  let name: String
  /// 语种、风格、场景、情感、主题.
  let group: String
  let hot: Bool
}

extension CloudService {
  /// Daily picks: "not interested" returns a replacement song when NetEase has one.
  func dislikeDaily(_ id: TrackID) async throws -> MusicTrack? {
    struct Reply: Decodable {
      struct Payload: Decodable { let songs: [CloudSong]? }
      let data: Payload?
    }
    let reply = try await fetch(
      Reply.self, "/api/v2/discovery/recommend/dislike",
      ["resId": try number(id), "resType": 4, "sceneType": 1], needsLogin: true)
    return reply.data?.songs?.first?.track
  }

  /// Dates of past daily picks (NetEase offers this to members).
  func dailyHistoryDates() async throws -> [String] {
    struct Reply: Decodable {
      struct Payload: Decodable { let dates: [String]? }
      let data: Payload?
    }
    return try await fetch(Reply.self, "/api/discovery/recommend/songs/history/recent", needsLogin: true)
      .data?.dates ?? []
  }

  func dailyHistory(_ date: String) async throws -> [MusicTrack] {
    struct Reply: Decodable {
      struct Payload: Decodable { let songs: [CloudSong]? }
      let data: Payload?
    }
    let songs = try await fetch(
      Reply.self, "/api/discovery/recommend/songs/history/detail", ["date": date], needsLogin: true
    ).data?.songs ?? []
    return songs.map(\.track)
  }

  /// Heart mode from any liked-list seed song.
  func heartMode(from song: TrackID, likedList: Int64) async throws -> [MusicTrack] {
    try await heartMode(seed: song, list: likedList)
  }

  func playlistCategories() async throws -> [PlaylistCategory] {
    struct Reply: Decodable {
      struct Sub: Decodable {
        let name: String
        let category: Int?
        let hot: Bool?
      }
      let sub: [Sub]?
      let categories: [String: String]?
    }
    let reply = try await fetch(Reply.self, "/api/playlist/catalogue")
    let groups = reply.categories ?? [:]
    return (reply.sub ?? []).map {
      PlaylistCategory(name: $0.name, group: groups[String($0.category ?? -1)] ?? "其他", hot: $0.hot ?? false)
    }
  }

  /// Popular playlists in a category, a page at a time.
  func categoryLists(_ category: String, offset: Int, limit: Int = 30) async throws -> (lists: [CloudList], more: Bool) {
    struct Reply: Decodable {
      let playlists: [CloudList]?
      let more: Bool?
    }
    let reply = try await fetch(
      Reply.self, "/api/playlist/list",
      ["cat": category, "order": "hot", "offset": offset, "limit": limit, "total": true])
    return (reply.playlists ?? [], reply.more ?? false)
  }

  /// 精品歌单.
  func qualityLists(_ category: String = "全部", limit: Int = 20) async throws -> [CloudList] {
    struct Reply: Decodable { let playlists: [CloudList]? }
    return try await fetch(
      Reply.self, "/api/playlist/highquality/list", ["cat": category, "limit": limit, "lasttime": 0, "total": true]
    ).playlists ?? []
  }

  func hotArtists(offset: Int = 0, limit: Int = 30) async throws -> [CloudArtist] {
    struct Reply: Decodable { let artists: [CloudArtist]? }
    return try await fetch(Reply.self, "/api/artist/top", ["limit": limit, "offset": offset, "total": true]).artists ?? []
  }

  func newAlbumPage(offset: Int, area: String = "ALL", limit: Int = 30) async throws -> [CloudAlbum] {
    struct Reply: Decodable { let albums: [CloudAlbum]? }
    return try await fetch(
      Reply.self, "/api/album/new", ["limit": limit, "offset": offset, "total": true, "area": area]
    ).albums ?? []
  }
}

/// Paging over a live NetEase list whose order can shift between requests.
/// The cursor is the raw offset (what the server returned so far), never the de-duplicated
/// count, so a page with repeats does not make the next request fetch the same rows again.
/// Items are de-duplicated within and across pages; a run of pages with nothing new ends
/// paging instead of spinning.
struct Pager<Item: Identifiable>: Sendable where Item.ID: Hashable & Sendable, Item: Sendable {
  private(set) var items: [Item] = []
  /// Raw offset for the next request.
  private(set) var cursor = 0
  private(set) var more = true
  /// Consecutive pages that brought nothing new.
  private(set) var idlePages = 0
  /// Rows dropped as repeats, for diagnostics.
  private(set) var repeats = 0
  static var maxIdlePages: Int { 3 }
  private var seen = Set<Item.ID>()

  init() {}

  /// Adds one page; returns how many items were new.
  @discardableResult
  mutating func absorb(_ page: [Item], serverHasMore: Bool, rawCount: Int? = nil) -> Int {
    let received = rawCount ?? page.count
    cursor += received
    var fresh = [Item]()
    for item in page where seen.insert(item.id).inserted { fresh.append(item) }
    repeats += page.count - fresh.count
    items += fresh
    idlePages = fresh.isEmpty ? idlePages + 1 : 0
    more = serverHasMore && received > 0 && idlePages < Self.maxIdlePages
    return fresh.count
  }

  mutating func stop() { more = false }
}
