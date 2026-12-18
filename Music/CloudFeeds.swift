import Foundation

struct CloudAlbum: Decodable, Identifiable, Hashable {
  let id: Int64
  let name: String
  var picUrl: String? = nil
  var artists: [CloudSong.Artist]? = nil
  var artist: CloudSong.Artist? = nil
  var publishTime: Double? = nil
  var size: Int? = nil
  var description: String? = nil
  var company: String? = nil
  var type: String? = nil
  var subType: String? = nil
  var alias: [String]? = nil
  init(id: Int64, name: String, picUrl: String? = nil) {
    self.id = id
    self.name = name
    self.picUrl = picUrl
  }
  var cover: URL? { picUrl.flatMap(CloudService.cover) }
  var by: String {
    (artists ?? artist.map { [$0] } ?? []).map(\.name).joined(separator: " / ")
  }
  var people: [CloudSong.Artist] { artists ?? artist.map { [$0] } ?? [] }
  var released: Date? {
    publishTime.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0 / 1000) : nil }
  }
  var year: Int? { released.map { Calendar.current.component(.year, from: $0) } }
}

struct CloudArtist: Decodable, Identifiable, Hashable {
  let id: Int64
  let name: String
  var picUrl: String? = nil
  var img1v1Url: String? = nil
  var alias: [String]? = nil
  var briefDesc: String? = nil
  var musicSize: Int? = nil
  var albumSize: Int? = nil
  var mvSize: Int? = nil
  var followed: Bool? = nil
  init(id: Int64, name: String, picUrl: String? = nil) {
    self.id = id
    self.name = name
    self.picUrl = picUrl
  }
  var cover: URL? {
    [picUrl, img1v1Url].compactMap { $0 }.first { !$0.isEmpty && !$0.contains("5639395138885805") }
      .flatMap(CloudService.cover)
  }
}

struct CloudComment: Decodable, Identifiable, Hashable {
  struct User: Decodable, Hashable {
    let nickname: String?
    let avatarUrl: String?
  }
  let commentId: Int64
  let content: String?
  let likedCount: Int?
  let time: Double?
  let user: User?
  var id: Int64 { commentId }
}

/// Personal-radio flavours NetEase offers on `/api/v1/radio/get`.
enum CloudRadioMode: String, CaseIterable {
  case standard = "DEFAULT", explore = "EXPLORE", familiar = "FAMILIAR"
}

/// Public and personal NetEase feeds used by Browse, Roam and Search.
extension CloudService {
  func newSongs(area: Int = 0) async throws -> [MusicTrack] {
    struct Reply: Decodable { let data: [CloudSong]? }
    let reply = try await fetch(
      Reply.self, "/api/v1/discovery/new/songs", ["areaId": area, "total": true])
    return try await withCovers((reply.data ?? []).map(\.track))
  }

  func newAlbums(limit: Int = 12) async throws -> [CloudAlbum] {
    struct Reply: Decodable { let albums: [CloudAlbum]? }
    return try await fetch(
      Reply.self, "/api/album/new",
      ["limit": limit, "offset": 0, "total": true, "area": "ALL"]
    ).albums ?? []
  }

  func album(_ id: Int64) async throws -> (CloudAlbum, [MusicTrack]) {
    struct Reply: Decodable {
      let album: CloudAlbum
      let songs: [CloudSong]?
    }
    let reply = try await fetch(Reply.self, "/api/v1/album/\(id)")
    let cover = reply.album.cover
    let tracks = (reply.songs ?? []).map { song in
      var t = song.track
      if t.album == nil || t.artwork == nil {
        t = MusicTrack(
          id: t.id, title: t.title, artist: t.artist, album: t.album ?? reply.album.name,
          artwork: t.artwork ?? cover, durationMS: t.durationMS, isrc: nil
        ).merged(over: t)
      }
      if t.albumID == nil { t.albumID = reply.album.id }
      return t
    }
    return (reply.album, tracks)
  }

  func toplists() async throws -> [CloudList] {
    struct Reply: Decodable { let list: [CloudList]? }
    var bytes = try await signed("/api/toplist", needsLogin: false)
    try check(bytes)
    bytes = Self.dropNullDuplicates(bytes, key: "updateFrequency")
    guard let charts = try JSONDecoder().decode(Reply.self, from: bytes).list, !charts.isEmpty else { throw LoginIssue.malformed }
    return charts
  }

  /// The chart route sends some keys twice, first as null and then with the value. Drop the
  /// null copies so the decoder keeps the real one.
  nonisolated static func dropNullDuplicates(_ bytes: Data, key: String) -> Data {
    let text = String(decoding: bytes, as: UTF8.self)
    return Data(text.replacingOccurrences(of: "\"\(key)\":null,", with: "").utf8)
  }

  func hotLists(limit: Int = 12) async throws -> [CloudList] {
    struct Reply: Decodable { let playlists: [CloudList]? }
    return try await fetch(
      Reply.self, "/api/playlist/list",
      ["cat": "全部", "order": "hot", "offset": 0, "limit": limit, "total": true]
    ).playlists ?? []
  }

  /// A few songs from the account's personal radio.
  func radio(_ mode: CloudRadioMode) async throws -> [MusicTrack] {
    struct Reply: Decodable { let data: [CloudSong]? }
    let reply = try await fetch(
      Reply.self, "/api/v1/radio/get", ["mode": mode.rawValue, "limit": 3], needsLogin: true)
    return try await withCovers((reply.data ?? []).map(\.track))
  }

  /// Tells the personal radio not to play a song again.
  func dislike(_ id: TrackID) async throws {
    _ = try await fetch(
      Status.self, "/api/radio/trash/add", ["alg": "RT", "songId": try number(id), "time": 25],
      needsLogin: true)
  }

  /// Heart mode: songs like `seed`, drawn from the liked-songs playlist.
  func heartMode(seed: TrackID, list: Int64) async throws -> [MusicTrack] {
    struct Reply: Decodable {
      struct Item: Decodable { let id: Int64 }
      let data: [Item]?
    }
    let n = try number(seed)
    let reply = try await fetch(
      Reply.self, "/api/playmode/intelligence/list",
      ["songId": n, "type": "fromPlayOne", "playlistId": list, "startMusicId": n, "count": 10],
      needsLogin: true)
    return try await songs((reply.data ?? []).map(\.id))
  }

  func comments(_ id: TrackID) async throws -> [CloudComment] {
    struct Reply: Decodable {
      let hotComments: [CloudComment]?
      let comments: [CloudComment]?
    }
    let n = try number(id)
    let reply = try await fetch(
      Reply.self, "/api/v1/resource/comments/R_SO_4_\(n)",
      ["rid": n, "limit": 20, "offset": 0, "beforeTime": 0])
    var seen = Set<Int64>()
    return ((reply.hotComments ?? []) + (reply.comments ?? [])).filter { seen.insert($0.id).inserted }
  }

  struct SearchResult {
    var songs: [MusicTrack] = []
    var albums: [CloudAlbum] = []
    var artists: [CloudArtist] = []
    var lists: [CloudList] = []
  }
  enum SearchKind: Int { case songs = 1, albums = 10, artists = 100, lists = 1000 }

  func search(_ term: String, _ kind: SearchKind, limit: Int = 30) async throws -> SearchResult {
    struct Reply: Decodable {
      struct Result: Decodable {
        let songs: [CloudSong]?
        let albums: [CloudAlbum]?
        let artists: [CloudArtist]?
        let playlists: [CloudList]?
      }
      let result: Result?
    }
    let r = try await fetch(
      Reply.self, "/api/search/get",
      ["s": term, "type": kind.rawValue, "limit": limit, "offset": 0]
    ).result
    var out = SearchResult()
    out.albums = r?.albums ?? []
    out.artists = r?.artists ?? []
    out.lists = r?.playlists ?? []
    // Search results carry no cover; the detail route does.
    let ids = (r?.songs ?? []).map(\.id)
    if !ids.isEmpty { out.songs = (try? await songs(ids)) ?? (r?.songs ?? []).map(\.track) }
    return out
  }

  func suggestions(_ term: String) async throws -> [String] {
    struct Reply: Decodable {
      struct Result: Decodable {
        struct Match: Decodable { let keyword: String }
        let allMatch: [Match]?
      }
      let result: Result?
    }
    var seen = Set<String>()
    return try await fetch(Reply.self, "/api/search/suggest/keyword", ["s": term])
      .result?.allMatch?.map(\.keyword).filter { seen.insert($0).inserted } ?? []
  }

  func hotSearches() async throws -> [String] {
    struct Reply: Decodable {
      struct Item: Decodable { let searchWord: String }
      let data: [Item]?
    }
    return try await fetch(Reply.self, "/api/hotsearchlist/get").data?.map(\.searchWord) ?? []
  }

  func artist(_ id: Int64) async throws -> (CloudArtist, [MusicTrack]) {
    struct Reply: Decodable {
      let artist: CloudArtist
      let hotSongs: [CloudSong]?
    }
    let reply = try await fetch(Reply.self, "/api/v1/artist/\(id)")
    return (reply.artist, try await withCovers((reply.hotSongs ?? []).map(\.track)))
  }

  /// Fills in covers that a route left out, from the song-detail route.
  private func withCovers(_ tracks: [MusicTrack]) async throws -> [MusicTrack] {
    let missing = tracks.filter { $0.artwork == nil }.compactMap { Int64($0.id.rawID) }
    guard !missing.isEmpty else { return tracks }
    let detailed = (try? await songs(missing)) ?? []
    let byID = Dictionary(detailed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    return tracks.map { byID[$0.id] ?? $0 }
  }
}
