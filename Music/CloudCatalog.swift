import Foundation

/// Everything the artist page shows beyond the basics.
struct ArtistInfo: Sendable {
  var artist: CloudArtist
  var hot: [MusicTrack]
  var followed: Bool?
}

struct ArtistIntro: Sendable {
  var brief: String?
  var sections: [(title: String, text: String)]
}

struct AlbumInfo: Sendable {
  var album: CloudAlbum
  var tracks: [MusicTrack]
  var saved: Bool?
  var savedCount: Int?
  var commentCount: Int?
}

struct CloudUser: Identifiable, Hashable, Decodable, Sendable {
  let userId: Int64
  let nickname: String
  var avatarUrl: String? = nil
  var signature: String? = nil
  var id: Int64 { userId }
  var avatar: URL? { avatarUrl.flatMap(CloudService.cover) }
}

struct CloudRadio: Identifiable, Hashable, Decodable, Sendable {
  struct DJ: Decodable, Hashable, Sendable { let nickname: String? }
  let id: Int64
  let name: String
  var picUrl: String? = nil
  var dj: DJ? = nil
  var programCount: Int? = nil
  var desc: String? = nil
  var cover: URL? { picUrl.flatMap(CloudService.cover) }
}

/// A lyric search hit: the song and the matching lines.
struct LyricHit: Identifiable, Sendable {
  let track: MusicTrack
  let lines: [String]
  var id: TrackID { track.id }
}

extension CloudService {
  // MARK: Artists

  func artistInfo(_ id: Int64) async throws -> ArtistInfo {
    struct Reply: Decodable {
      let artist: CloudArtist
      let hotSongs: [CloudSong]?
    }
    let reply = try await fetch(Reply.self, "/api/v1/artist/\(id)")
    let hot = try await songs((reply.hotSongs ?? []).map(\.id))
    return ArtistInfo(artist: reply.artist, hot: hot, followed: reply.artist.followed)
  }

  /// All of an artist's songs, a page at a time, by popularity or newest first.
  func artistSongs(_ id: Int64, newest: Bool, offset: Int, limit: Int = 50) async throws -> (songs: [MusicTrack], more: Bool) {
    struct Reply: Decodable {
      let songs: [CloudSong]?
      let more: Bool?
    }
    let reply = try await fetch(
      Reply.self, "/api/v1/artist/songs",
      ["id": id, "private_cloud": "true", "work_type": 1, "order": newest ? "time" : "hot",
       "offset": offset, "limit": limit])
    let tracks = try await songs((reply.songs ?? []).map(\.id))
    return (tracks, reply.more ?? false)
  }

  func artistAlbums(_ id: Int64, offset: Int = 0, limit: Int = 50) async throws -> (albums: [CloudAlbum], more: Bool) {
    struct Reply: Decodable {
      let hotAlbums: [CloudAlbum]?
      let more: Bool?
    }
    let reply = try await fetch(
      Reply.self, "/api/artist/albums/\(id)", ["limit": limit, "offset": offset, "total": true])
    return (reply.hotAlbums ?? [], reply.more ?? false)
  }

  /// When the album list itself is unavailable, the albums that appear among songs the page
  /// has already loaded. No extra request: this is partial by nature and the UI says so.
  static func albums(from songs: [MusicTrack]) -> [CloudAlbum] {
    var seen = Set<Int64>()
    var albums = [CloudAlbum]()
    for song in songs {
      guard let albumID = song.albumID, albumID > 0, seen.insert(albumID).inserted else { continue }
      var album = CloudAlbum(id: albumID, name: song.album ?? "专辑", picUrl: song.artwork?.absoluteString)
      album.publishTime = song.publishTime
      albums.append(album)
    }
    return albums.sorted { ($0.publishTime ?? 0) > ($1.publishTime ?? 0) }
  }

  func artistMVs(_ id: Int64, offset: Int = 0, limit: Int = 30) async throws -> [CloudMV] {
    struct Reply: Decodable { let mvs: [CloudMV]? }
    return try await fetch(
      Reply.self, "/api/artist/mvs", ["artistId": id, "limit": limit, "offset": offset, "total": true]
    ).mvs ?? []
  }

  /// Needs a signed-in account.
  func similarArtists(_ id: Int64) async throws -> [CloudArtist] {
    struct Reply: Decodable { let artists: [CloudArtist]? }
    return try await fetch(Reply.self, "/api/discovery/simiArtist", ["artistid": id], needsLogin: true)
      .artists ?? []
  }

  func artistIntro(_ id: Int64) async throws -> ArtistIntro {
    struct Reply: Decodable {
      struct Part: Decodable {
        let ti: String?
        let txt: String?
      }
      let briefDesc: String?
      let introduction: [Part]?
    }
    let reply = try await fetch(Reply.self, "/api/artist/introduction", ["id": id])
    return ArtistIntro(
      brief: reply.briefDesc,
      sections: (reply.introduction ?? []).compactMap { p in
        guard let text = p.txt, !text.isEmpty else { return nil }
        return (p.ti ?? "", text)
      })
  }

  // MARK: Albums

  func albumInfo(_ id: Int64) async throws -> AlbumInfo {
    let (album, tracks) = try await self.album(id)
    struct Dynamic: Decodable {
      let isSub: Bool?
      let subCount: Int?
      let commentCount: Int?
    }
    let dynamic = try? await fetch(Dynamic.self, "/api/album/detail/dynamic", ["id": id])
    // Song details add quality tiers and playability for this account.
    let detailed = (try? await songs(tracks.compactMap { Int64($0.id.rawID) })) ?? []
    let byID = Dictionary(detailed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let merged = tracks.map { t in byID[t.id].map { d in
      var m = t
      m.trackNumber = t.trackNumber ?? d.trackNumber
      m.disc = t.disc ?? d.disc
      m.maxLevel = d.maxLevel
      m.unplayable = d.unplayable
      m.fee = d.fee ?? t.fee
      return m
    } ?? t }
    return AlbumInfo(
      album: album, tracks: AlbumDisc.ordered(merged), saved: dynamic?.isSub, savedCount: dynamic?.subCount,
      commentCount: dynamic?.commentCount)
  }

  // MARK: Search

  /// The lyric lines that contain the search, or the opening lines when none match exactly.
  nonisolated static func matchingLines(_ lyric: String, term: String, limit: Int = 2) -> [String] {
    let lines = lyric.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    let words = term.split(whereSeparator: \.isWhitespace).map(String.init)
    let hits = lines.filter { line in words.contains { line.localizedCaseInsensitiveContains($0) } }
    var seen = Set<String>()
    return Array((hits.isEmpty ? lines : hits).filter { seen.insert($0).inserted }.prefix(limit))
  }

  enum SearchType: Int, CaseIterable {
    case songs = 1, albums = 10, artists = 100, lists = 1000, users = 1002, mvs = 1004, lyrics = 1006, radios = 1009
  }

  struct SearchPage: Sendable {
    var qqItems: [QQPage.Item] = []
    var unavailable: [String] = []
    var songs: [MusicTrack] = []
    var lyrics: [LyricHit] = []
    var albums: [CloudAlbum] = []
    var artists: [CloudArtist] = []
    var lists: [CloudList] = []
    var mvs: [CloudMV] = []
    var users: [CloudUser] = []
    var radios: [CloudRadio] = []
    var total: Int?
    /// Raw offset for the next page: rows the server has returned so far, repeats included.
    var cursor = 0
    /// Whether to offer another page. Ends on an empty page, at the total, or after pages
    /// that brought nothing new (live results can shift between requests).
    var more = true
    var idlePages = 0
    var count: Int {
      songs.count + lyrics.count + albums.count + artists.count + lists.count + mvs.count + users.count
        + radios.count + qqItems.count
    }
  }

  /// Adds a further page, skipping anything already shown, and moves the raw cursor on.
  static func merge(_ current: inout SearchPage, _ next: SearchPage) {
    func add<T: Identifiable>(_ old: inout [T], _ new: [T]) -> Int where T.ID: Hashable {
      var seen = Set(old.map(\.id))
      let fresh = new.filter { seen.insert($0.id).inserted }
      old += fresh
      return fresh.count
    }
    var fresh = add(&current.songs, next.songs)
    fresh += add(&current.qqItems, next.qqItems)
    fresh += add(&current.lyrics, next.lyrics)
    fresh += add(&current.albums, next.albums)
    fresh += add(&current.artists, next.artists)
    fresh += add(&current.lists, next.lists)
    fresh += add(&current.mvs, next.mvs)
    fresh += add(&current.users, next.users)
    fresh += add(&current.radios, next.radios)
    current.cursor = next.cursor
    if let total = next.total { current.total = total }
    current.idlePages = fresh == 0 ? current.idlePages + 1 : 0
    current.more = next.more && current.idlePages < 3
  }

  /// The overview is one request. Individual tabs still fetch complete, paged results.
  func combinedSearch(_ term: String) async throws -> SearchPage {
    let bytes = try await signed("/api/search/get",
      ["s": term, "type": 1018, "limit": 20, "offset": 0], needsLogin: false)
    return try decodeCombinedSearch(bytes, term: term)
  }

  func decodeCombinedSearch(_ bytes: Data, term: String) throws -> SearchPage {
    try check(bytes)
    guard let reply = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
          let result = reply["result"] as? [String: Any] else { throw CloudError.response }
    if let code = result["code"] as? Int, code != 200 { throw LoginIssue.server(code) }
    var page = SearchPage(more: false)
    var recognized = false
    let decoder = JSONDecoder()
    func rows<T: Decodable & Identifiable>(_ group: String, _ field: String, _ label: String) -> [T] {
      guard let section = result[group] as? [String: Any] else { return [] }
      guard let items = section[field] as? [Any] else {
        page.unavailable.append(label)
        return []
      }
      recognized = true
      var seen = Set<T.ID>()
      let decoded = items.compactMap { item -> T? in
        guard let object = item as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: object),
              let value = try? decoder.decode(T.self, from: data), seen.insert(value.id).inserted else { return nil }
        return value
      }
      if decoded.isEmpty && !items.isEmpty { page.unavailable.append(label) }
      return decoded
    }
    let songs: [CloudSong] = rows("song", "songs", "歌曲")
    page.songs = SongSearchOrder.ranked(songs.map(\.track), term: term)
    page.artists = rows("artist", "artists", "艺人")
    page.albums = rows("album", "albums", "专辑")
    page.lists = rows("playList", "playLists", "歌单")
    var seen = Set<Int64>()
    page.mvs = page.songs.compactMap { song in
      guard let id = song.mvID, seen.insert(id).inserted else { return nil }
      return CloudMV(id: id, name: song.title, artistName: song.artist, cover: song.artwork?.absoluteString)
    }
    guard recognized || (result["order"] as? [String])?.isEmpty == true else { throw CloudError.response }
    if page.count == 0 && !page.unavailable.isEmpty { throw CloudError.response }
    return page
  }

  /// One page of search results of a kind, with the total NetEase reports.
  func searchPage(_ term: String, _ type: SearchType, offset: Int, limit: Int = 30) async throws -> SearchPage {
    let bytes = try await signed(
      "/api/search/get", ["s": term, "type": type.rawValue, "limit": limit, "offset": offset],
      needsLogin: false)
    return try await decodeSearchPage(bytes, term: term, type: type, offset: offset) { try await self.songs($0) }
  }

  func decodeSearchPage(_ bytes: Data, term: String, type: SearchType, offset: Int,
                        details: ([Int64]) async throws -> [MusicTrack]) async throws -> SearchPage {
    try check(bytes)
    struct Reply: Decodable {
      struct Result: Decodable {
        let songs: [CloudSong]?
        let albums: [CloudAlbum]?
        let artists: [CloudArtist]?
        let playlists: [CloudList]?
        let mvs: [CloudMV]?
        let userprofiles: [CloudUser]?
        let djRadios: [CloudRadio]?
        let songCount: Int?
        let albumCount: Int?
        let artistCount: Int?
        let playlistCount: Int?
        let mvCount: Int?
        let userprofileCount: Int?
        let djRadiosCount: Int?
      }
      let result: Result?
    }
    guard let r = try JSONDecoder().decode(Reply.self, from: bytes).result else { throw CloudError.response }
    var page = SearchPage()
    page.albums = r.albums ?? []
    page.artists = r.artists ?? []
    page.lists = r.playlists ?? []
    page.mvs = r.mvs ?? []
    page.users = r.userprofiles ?? []
    page.radios = r.djRadios ?? []
    let raw = r.songs ?? []
    if !raw.isEmpty {
      let enriched = (try? await details(raw.map(\.id))) ?? []
      try Task.checkCancellation()
      let tracks = Dictionary(enriched.map { ($0.id.rawID, $0) }, uniquingKeysWith: { first, _ in first })
      let detailed = raw.map { tracks[String($0.id)] ?? $0.track }
      if type == .lyrics {
        let byID = Dictionary(detailed.map { ($0.id.rawID, $0) }, uniquingKeysWith: { a, _ in a })
        let hits = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        let songsJSON = ((hits?["result"] as? [String: Any])?["songs"] as? [[String: Any]]) ?? []
        page.lyrics = songsJSON.compactMap { item in
          guard let id = (item["id"] as? NSNumber)?.int64Value, let track = byID[String(id)] else { return nil }
          let found = (item["lyrics"] as? [String]) ?? ((item["lyrics"] as? [String: Any])?["txt"] as? String).map { [$0] } ?? []
          let cleaned = found.joined(separator: "\n")
            .replacingOccurrences(of: "<b>", with: "").replacingOccurrences(of: "</b>", with: "")
          return LyricHit(track: track, lines: Self.matchingLines(cleaned, term: term))
        }
      } else {
        page.songs = SongSearchOrder.ranked(detailed, term: term)
      }
    }
    switch type {
    case .songs, .lyrics: page.total = r.songCount
    case .albums: page.total = r.albumCount
    case .artists: page.total = r.artistCount
    case .lists: page.total = r.playlistCount
    case .mvs: page.total = r.mvCount
    case .users: page.total = r.userprofileCount
    case .radios: page.total = r.djRadiosCount
    }
    let rawCount = [r.songs?.count, r.albums?.count, r.artists?.count, r.playlists?.count, r.mvs?.count,
                    r.userprofiles?.count, r.djRadios?.count].compactMap { $0 }.max() ?? 0
    if rawCount == 0, page.total != 0, offset == 0 { throw CloudError.response }
    page.cursor = offset + rawCount
    page.more = rawCount > 0 && (page.total.map { page.cursor < $0 } ?? true)
    return page
  }
}

/// Only re-order strong title matches within the current page. The service's
/// relevance order breaks ties and remains untouched for artist-only queries.
enum SongSearchOrder {
  private static func key(_ text: String) -> String {
    text.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
      .filter { $0.isLetter || $0.isNumber }
  }

  static func ranked(_ tracks: [MusicTrack], term: String) -> [MusicTrack] {
    let query = key(term)
    guard !query.isEmpty, tracks.count > 1 else { return tracks }
    let variants = ["live", "现场", "演唱会", "翻唱", "cover", "伴奏", "instrumental", "remix",
                    "混音", "dj版", "钢琴版", "男声版", "女声版", "demo", "acoustic", "原唱"]
    var matches: [(track: MusicTrack, studio: Bool, named: Bool)] = []
    var others = [MusicTrack]()
    for track in tracks {
      let title = key(track.title)
      let artists = (track.artists?.map(\.name) ?? [track.artist]).map(key).filter { !$0.isEmpty }
      if track.id == tracks.first?.id, artists.contains(query) { return tracks }
      let base = key(String(track.title.prefix { !"（(【[".contains($0) }))
      let named = artists.contains { query == $0 + base || query == base + $0 || query == $0 + title || query == title + $0 }
      let suffix = title.hasPrefix(query) ? String(title.dropFirst(query.count)) : ""
      guard !base.isEmpty, title == query || base == query || named || variants.contains(suffix) else {
        others.append(track)
        continue
      }
      // Inspect version labels separately so titles like “Live Forever” stay intact.
      let labels = (track.aliases ?? []).map(key)
      let variant = variants.contains(suffix) || labels.contains { variants.contains($0) }
      matches.append((track, title == base && !variant, named))
    }
    guard !matches.isEmpty else { return tracks }
    let references = Set(matches.compactMap { $0.track.originalSongID }.filter { $0 > 0 }.map(String.init))
    let linkedArtists = Set(matches.filter { $0.track.id.platform == .cloud && references.contains($0.track.id.rawID) }.map { $0.track.artist })
    func priority(_ item: (track: MusicTrack, studio: Bool, named: Bool)) -> Int {
      let song = item.track
      let linked = song.id.platform == .cloud && references.contains(song.id.rawID)
      let cover = song.originCoverType == 2 || song.originalSongID != nil
      // An unrelated song can have the same name and its own original flag.
      let original = song.originCoverType == 1 && (references.isEmpty || linkedArtists.contains(song.artist))
      return (item.named ? 100 : 0) + (linked ? 40 : 0) + (item.studio ? 10 : 0)
        + (original ? 4 : 0) - (cover && (references.isEmpty || !linkedArtists.isEmpty) ? 2 : 0)
    }
    return matches.sorted { priority($0) > priority($1) }.map(\.track) + others
  }
}
