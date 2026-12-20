import Foundation
import WebKit

enum CloudError: LocalizedError {
  case response, noAudio, expired, wrongPage
  var errorDescription: String? {
    switch self {
    case .response: return "网易云音乐暂时无法返回数据，请稍后重试。"
    case .noAudio: return "这首歌暂时无法播放，可能需要会员或已下架。"
    case .expired: return "二维码已过期"
    case .wrongPage: return "无法连接网易云音乐，请重试。"
    }
  }
}

struct CloudSong: Decodable {
  struct Artist: Decodable, Hashable {
    var id: Int64? = nil
    let name: String
  }
  struct Album: Decodable {
    let id: Int64?
    let name: String?
    let picUrl: String?
  }
  let id: Int64
  let name: String
  let artists: [Artist]?
  let album: Album?
  let duration: Int?
  let number: Int?
  let disc: String?
  let publishTime: Double?
  let fee: Int?
  let mv: Int64?
  let alias: [String]?
  let translations: [String]?
  private struct Original: Decodable { let songId: Int64 }
  let originCoverType: Int?
  let originalSongID: Int64?
  /// Some routes (daily picks, playlists) embed the account's playability per song.
  let privilege: CloudPrivilege?
  // Newer routes use short keys (ar, al, dt) for the same fields.
  private enum Keys: String, CodingKey {
    case originCoverType, originSongSimpleData
    case id, name, artists, album, duration, ar, al, dt, no, cd, publishTime, fee, mv, mvid, alia,
      alias, tns, transNames, position, disc, privilege
  }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: Keys.self)
    originCoverType = try? c.decode(Int.self, forKey: .originCoverType)
    originalSongID = try? c.decode(Original.self, forKey: .originSongSimpleData).songId
    id = try c.decode(Int64.self, forKey: .id)
    name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
    artists =
      try c.decodeIfPresent([Artist].self, forKey: .artists)
      ?? c.decodeIfPresent([Artist].self, forKey: .ar)
    album =
      try c.decodeIfPresent(Album.self, forKey: .album) ?? c.decodeIfPresent(Album.self, forKey: .al)
    duration =
      try c.decodeIfPresent(Int.self, forKey: .duration) ?? c.decodeIfPresent(Int.self, forKey: .dt)
    func integer(_ key: Keys) -> Int? {
      if let value = try? c.decode(Int.self, forKey: key) { return value }
      return (try? c.decode(String.self, forKey: key)).flatMap(Int.init)
    }
    func label(_ key: Keys) -> String? {
      if let value = try? c.decode(String.self, forKey: key), !value.isEmpty { return value }
      return integer(key).map(String.init)
    }
    number = integer(.no) ?? integer(.position)
    disc = label(.cd) ?? label(.disc)
    publishTime = try? c.decodeIfPresent(Double.self, forKey: .publishTime)
    fee = try? c.decodeIfPresent(Int.self, forKey: .fee)
    let mvID = (try? c.decodeIfPresent(Int64.self, forKey: .mv)) ?? (try? c.decodeIfPresent(Int64.self, forKey: .mvid)) ?? nil
    mv = mvID.flatMap { $0 > 0 ? $0 : nil }
    alias = (try? c.decodeIfPresent([String].self, forKey: .alia)) ?? (try? c.decodeIfPresent([String].self, forKey: .alias)) ?? nil
    translations = (try? c.decodeIfPresent([String].self, forKey: .tns)) ?? (try? c.decodeIfPresent([String].self, forKey: .transNames)) ?? nil
    privilege = try? c.decodeIfPresent(CloudPrivilege.self, forKey: .privilege)
  }
  var track: MusicTrack {
    var t = MusicTrack(
      id: TrackID(platform: .cloud, origin: .online, rawID: String(id)),
      title: name, artist: artists?.map(\.name).joined(separator: " / ") ?? "",
      album: album?.name, artwork: album?.picUrl.flatMap(CloudService.cover),
      durationMS: duration, isrc: nil)
    t.artists = artists?.map { ArtistRef(id: $0.id.flatMap { $0 > 0 ? $0 : nil }, name: $0.name) }
    t.albumID = album?.id.flatMap { $0 > 0 ? $0 : nil }
    t.trackNumber = number.flatMap { $0 > 0 ? $0 : nil }
    t.disc = disc.flatMap { $0.isEmpty ? nil : $0 }
    t.publishTime = publishTime.flatMap { $0 > 0 ? $0 : nil }
    t.fee = fee
    t.mvID = mv
    t.aliases = alias.flatMap { $0.isEmpty ? nil : $0 }
    t.translated = translations?.first
    t.originCoverType = originCoverType
    t.originalSongID = originalSongID
    return privilege.map { $0.apply(t) } ?? t
  }
}

/// Per-account playability NetEase returns next to song details.
struct CloudPrivilege: Decodable {
  let id: Int64
  let st: Int?
  let pl: Int?
  let fee: Int?
  let maxBrLevel: String?
  let plLevel: String?
  /// Applies the account's playability to a track.
  func apply(_ track: MusicTrack) -> MusicTrack {
    var t = track
    t.maxLevel = maxBrLevel ?? t.maxLevel
    if let st, st < 0 {
      t.unplayable = "暂无版权"
    } else if pl == 0 {
      t.unplayable = (fee == 1 || fee == 4) ? "需要会员或购买" : "暂时无法播放"
    } else {
      t.unplayable = nil
    }
    return t
  }
}

struct CloudList: Codable, Identifiable, Hashable {
  let id: Int64
  let name: String
  var coverImgUrl: String? = nil
  var picUrl: String? = nil
  var trackCount: Int? = nil
  var specialType: Int? = nil
  var creator: Creator? = nil
  var description: String? = nil
  var playCount: Double? = nil
  var subscribedCount: Int? = nil
  var subscribed: Bool? = nil
  var privacy: Int? = nil
  /// Charts: how often NetEase refreshes the list, and when it last did.
  var updateFrequency: String? = nil
  var updateTime: Double? = nil
  var ToplistType: String? = nil
  var tags: [String]? = nil
  var copywriter: String? = nil
  struct Creator: Codable, Hashable {
    var userId: Int64? = nil
    var nickname: String? = nil
    var avatarUrl: String? = nil
  }
  var cover: URL? { (coverImgUrl ?? picUrl).flatMap(CloudService.cover) }
  init(id: Int64, name: String) {
    self.id = id
    self.name = name
  }
  /// NetEase keeps each account's liked songs as a special playlist.
  var isLikedList: Bool { specialType == 5 }
  /// One of NetEase's own charts (飙升、新歌、原创、热歌).
  var isOfficialChart: Bool { ToplistType != nil }
  var updated: Date? { updateTime.map { Date(timeIntervalSince1970: $0 / 1000) } }
  var isPrivate: Bool { privacy == 10 }
}

// Public audio links can redirect to a CDN with an HTTP scheme. Only follow
// HTTPS to the music hosts, with no browser credentials.
final class CloudRedirect: NSObject, URLSessionTaskDelegate {
  static func allowed(_ url: URL) -> URL? {
    guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let host = c.host?.lowercased(), host.hasSuffix(".music.126.net"),
      ["http", "https"].contains(c.scheme), c.user == nil, c.password == nil, c.port == nil
    else { return nil }
    c.scheme = "https"
    return c.url
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    // Inspect the redirect without downloading the media file.
    completionHandler(nil)
  }
}

@MainActor final class CloudService {
  var browser: CloudBrowser?
  /// Restores the saved sign-in when a signed request needs it before any screen did.
  var ensureSession: (() async throws -> Void)?
  let platform = MusicPlatform.cloud
  private let session: URLSession
  init() {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.timeoutIntervalForResource = 20
    session = URLSession(configuration: config, delegate: CloudRedirect(), delegateQueue: nil)
  }
  nonisolated static func cover(_ raw: String) -> URL? {
    guard let url = URL(string: raw), let secure = CloudRedirect.allowed(url) else { return nil }
    return secure.appending(queryItems: [.init(name: "param", value: "240y240")])
  }
  private func url(_ path: String, _ params: [String: String]) -> URL {
    URL(string: "https://music.163.com")!.appending(path: path)
      .appending(queryItems: params.map { URLQueryItem(name: $0.key, value: $0.value) })
  }
  private func data(_ path: String, _ params: [String: String]) async throws -> Data {
    let (data, response) = try await session.data(from: url(path, params))
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else { throw LoginIssue.http(status) }
    return data
  }

  nonisolated static func decodeSearch(_ data: Data) throws -> [MusicTrack] {
    struct Reply: Decodable {
      struct Result: Decodable { let songs: [CloudSong]? }
      let code: Int
      let result: Result?
    }
    guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
      reply.code == 200, let result = reply.result
    else { throw CloudError.response }
    return (result.songs ?? []).map(\.track)
  }
  func search(_ text: String) async throws -> [MusicTrack] {
    let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return [] }
    return try Self.decodeSearch(
      await data("api/search/get", ["s": term, "type": "1", "limit": "30", "offset": "0"]))
  }

  func enrich(_ tracks: [MusicTrack]) async throws -> [MusicTrack] {
    struct Reply: Decodable { let songs: [CloudSong] }
    let ids = try tracks.filter { $0.artwork == nil }.map { try number($0.id) }
    guard !ids.isEmpty else { return tracks }
    let bytes = try await data("api/song/detail/", ["ids": "[" + ids.joined(separator: ",") + "]"])
    let details = try JSONDecoder().decode(Reply.self, from: bytes)
    let byID = Dictionary(
      details.songs.map { ($0.track.id, $0.track) }, uniquingKeysWith: { a, _ in a })
    return tracks.map { byID[$0.id] ?? $0 }
  }

  func playlists() async throws -> [ServicePlaylist] {
    guard let browser else { throw ServiceError.invalidSession }
    let account = try await browser.identity()
    return try await browser.lists(for: account).map {
      ServicePlaylist(platform: .cloud, rawID: String($0.id), title: $0.name, tracks: [])
    }
  }
  func playlist(_ id: Int64, browser: CloudBrowser? = nil) async throws -> ServicePlaylist {
    struct Reply: Decodable {
      struct List: Decodable {
        let name: String
        let tracks: [CloudSong]
      }
      let code: Int
      let result: List?
    }
    let bytes: Data
    if let browser {
      bytes = try await browser.request("/api/playlist/detail?id=\(id)")
    } else {
      bytes = try await data("api/playlist/detail", ["id": String(id)])
    }
    guard let reply = try? JSONDecoder().decode(Reply.self, from: bytes),
      reply.code == 200, let list = reply.result
    else { throw CloudError.response }
    return ServicePlaylist(
      platform: .cloud, rawID: String(id), title: list.name, tracks: list.tracks.map(\.track))
  }

  func number(_ id: TrackID) throws -> String {
    guard id.platform == .cloud, id.origin == .online, let n = Int64(id.rawID), n > 0
    else { throw ServiceError.wrongSource }
    return String(n)
  }
  func lyrics(for id: TrackID) async throws -> [String] {
    struct Reply: Decodable {
      struct Lines: Decodable { let lyric: String? }
      let lrc: Lines?
    }
    let bytes = try await data("api/song/lyric", ["id": try number(id), "lv": "1"])
    let text = try JSONDecoder().decode(Reply.self, from: bytes).lrc?.lyric ?? ""
    return text.components(separatedBy: .newlines).filter { !$0.isEmpty }
  }
  /// Sends a signed request with the signed-in session, if there is one.
  func signed(_ path: String, _ data: [String: Any] = [:], needsLogin: Bool = true) async throws
    -> Data
  {
    if browser == nil { try await ensureSession?() }
    try Task.checkCancellation()
    let origin = browser
    let values = try await CloudDeadline.run(.seconds(5)) { await origin?.sessionValues() ?? [:] }
    guard origin === browser else { throw CancellationError() }
    if needsLogin && values["MUSIC_U"] == nil { throw ServiceError.invalidSession }
    let bytes = try await send(path, data, values)
    try Task.checkCancellation()
    guard origin === browser else { throw CancellationError() }
    return bytes
  }

  /// One request, one fixed client identity. A refusal (including risk-control codes -460…-462)
  /// is reported to the caller as it is; nothing retries through other identities or routes.
  private func send(_ path: String, _ data: [String: Any], _ values: [String: String]) async throws -> Data {
    let request = try CloudSongURL.eapi(path, data: data, session: values)
    let (bytes, response) = try await session.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200 else { throw LoginIssue.http(status) }
    guard !bytes.isEmpty else { throw LoginIssue.malformed }
    return bytes
  }

  struct Status: Decodable {
    let code: Int?
    let message: String?
  }
  /// Some routes leave out `code` on success; only an explicit non-200 code is an error.
  func check(_ bytes: Data) throws {
    let status = try JSONDecoder().decode(Status.self, from: bytes)
    guard let code = status.code else { return }
    if code == 301 { throw ServiceError.invalidSession }
    guard code == 200 else { throw LoginIssue.server(code) }
  }
  /// A checked, decoded signed request.
  func fetch<Reply: Decodable>(
    _ type: Reply.Type, _ path: String, _ data: [String: Any] = [:], needsLogin: Bool = false
  ) async throws -> Reply {
    let bytes = try await signed(path, data, needsLogin: needsLogin)
    try check(bytes)
    return try JSONDecoder().decode(Reply.self, from: bytes)
  }

  func dailySongs() async throws -> [MusicTrack] { try await dailyPicks().tracks }

  /// Today's picks with NetEase's reason for each song, when it gives one.
  func dailyPicks() async throws -> (tracks: [MusicTrack], reasons: [TrackID: String]) {
    struct Reply: Decodable {
      struct Reason: Decodable {
        let songId: Int64
        let reason: String?
      }
      struct Payload: Decodable {
        let dailySongs: [CloudSong]?
        let recommendReasons: [Reason]?
      }
      let data: Payload?
    }
    let bytes = try await signed("/api/v3/discovery/recommend/songs")
    try check(bytes)
    let data = try JSONDecoder().decode(Reply.self, from: bytes).data
    guard let songs = data?.dailySongs else { throw CloudError.response }
    var reasons = [TrackID: String]()
    for r in data?.recommendReasons ?? [] {
      if let text = r.reason, !text.isEmpty {
        reasons[TrackID(platform: .cloud, origin: .online, rawID: String(r.songId))] = text
      }
    }
    return (songs.map(\.track), reasons)
  }

  func recommendedLists(limit: Int = 12) async throws -> [CloudList] {
    struct Reply: Decodable { let result: [CloudList]? }
    let bytes = try await signed(
      "/api/personalized/playlist", ["limit": limit, "total": true, "n": 1000], needsLogin: false)
    try check(bytes)
    guard let values = try JSONDecoder().decode(Reply.self, from: bytes).result else { throw CloudError.response }
    return values
  }

  func likedIDs(user: Int64) async throws -> [Int64] {
    struct Reply: Decodable { let ids: [Int64]? }
    let bytes = try await signed("/api/song/like/get", ["uid": user])
    try check(bytes)
    guard let values = try JSONDecoder().decode(Reply.self, from: bytes).ids else { throw CloudError.response }
    return values
  }

  func setLiked(_ id: TrackID, _ liked: Bool) async throws {
    let bytes = try await signed(
      "/api/radio/like",
      ["alg": "itembased", "trackId": try number(id), "like": liked, "time": "3"])
    try check(bytes)
  }

  /// Full song details, in the order given.
  func songs(_ ids: [Int64]) async throws -> [MusicTrack] {
    struct Reply: Decodable {
      let songs: [CloudSong]?
      let privileges: [CloudPrivilege]?
    }
    var found = [Int64: MusicTrack]()
    for start in stride(from: 0, to: ids.count, by: 400) {
      let chunk = ids[start..<min(ids.count, start + 400)]
      let c = "[" + chunk.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
      let bytes = try await signed("/api/v3/song/detail", ["c": c], needsLogin: false)
      try check(bytes)
      let reply = try JSONDecoder().decode(Reply.self, from: bytes)
      guard let songs = reply.songs else { throw CloudError.response }
      let rights = Dictionary(
        (reply.privileges ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
      for song in songs {
        found[song.id] = rights[song.id].map { $0.apply(song.track) } ?? song.track
      }
    }
    return ids.compactMap { found[$0] }
  }

  func playback(for id: TrackID, preferred: MusicQuality) async throws -> PlaybackResource {
    try await playback(for: id, levels: CloudSongURL.levels)
  }

  /// Resolve once at the selected quality. An expired login must not silently become guest playback.
  func playback(for id: TrackID, levels: [String]) async throws -> PlaybackResource {
    let number = try number(id)
    if browser == nil { try await ensureSession?() }
    try Task.checkCancellation()
    if let browser {
      let values = try await CloudDeadline.run(.seconds(5)) { await browser.sessionValues() }
      guard browser === self.browser else { throw CancellationError() }
      guard values["MUSIC_U"] != nil else { throw ServiceError.invalidSession }
      if let n = Int64(number) {
        // Exactly one request per call, so one resolver fetch is one network attempt.
        // There is no automatic step down to another level: an empty answer can just as well
        // mean no rights for this account, and nothing in the reply says a level is unsupported.
        // The listener can still choose another level by hand.
        let level = levels.first ?? "exhigh"
        try Task.checkCancellation()
        let bytes = try await send(
          "/api/song/enhance/player/url/v1",
          ["ids": "[\(n)]", "level": level, "encodeType": "flac"], values)
        guard browser === self.browser else { throw CancellationError() }
        try check(bytes)
        // `decode` also reports a refusal or other non-success code on the song's own entry.
        guard let source = try CloudSongURL.decode(bytes, id: n) else {
          loginLog.info("song url none for signed session")
          throw CloudError.noAudio
        }
        loginLog.info(
          "song url level \(source.level ?? "-", privacy: .public) trial \(source.isTrial, privacy: .public)")
        return source.resource()
      }
      throw ServiceError.wrongSource
    }
    let endpoint = url("song/media/outer/url", ["id": number])
    let (_, response) = try await session.data(from: endpoint)
    guard browser == nil else { throw CancellationError() }
    if let status = (response as? HTTPURLResponse)?.statusCode, status >= 400 { throw LoginIssue.http(status) }
    guard let http = response as? HTTPURLResponse, (300..<400).contains(http.statusCode),
      let location = http.value(forHTTPHeaderField: "Location"), let raw = URL(string: location),
      let media = CloudRedirect.allowed(raw)
    else { throw CloudError.noAudio }
    return PlaybackResource(url: media, quality: .unknown, expiresAt: nil, isPreview: false)
  }
}
