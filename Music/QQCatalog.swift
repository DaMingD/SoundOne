import Foundation

/// Public metadata and account-authorized playback use separate requests.
struct QQCatalog {
  var login: (@MainActor () -> QQSession?)? = nil
  enum Failure: Error, Equatable {
    case http(Int), rejected(Int), malformed
  }

  private static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.timeoutIntervalForRequest = 10
    return URLSession(configuration: config, delegate: QQRedirectPolicy(), delegateQueue: nil)
  }()

  private func fetch(_ endpoint: URL, _ query: [URLQueryItem]) async throws -> Data {
    let (data, response) = try await Self.session.data(from: endpoint.appending(queryItems: query))
    try Task.checkCancellation()
    guard let http = response as? HTTPURLResponse else { throw Failure.malformed }
    guard http.statusCode == 200 else { throw Failure.http(http.statusCode) }
    return data
  }

  private static func checked(_ data: Data) throws -> [String: Any] {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw Failure.malformed
    }
    try validate(object)
    return object
  }

  private static func validate(_ object: [String: Any]) throws {
    guard let code = object["code"] as? Int else { throw Failure.malformed }
    guard code == 0 else { throw Failure.rejected(code) }
    for key in ["subcode", "retcode"] {
      if let value = object[key] as? Int, value != 0 { throw Failure.rejected(value) }
    }
  }

  static func valid(_ mid: String) -> Bool {
    !mid.isEmpty && mid.utf8.count <= 64 && mid.utf8.allSatisfy {
      (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
    }
  }

  func suggestions(_ text: String) async throws -> [MusicTrack] {
    let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return [] }
    let data = try await fetch(URL(string: "https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg")!,
                               [.init(name: "key", value: term), .init(name: "format", value: "json")])
    return try Self.parseSuggestions(data)
  }

  static func parseSuggestions(_ data: Data) throws -> [MusicTrack] {
    let root = try checked(data)
    guard let body = root["data"] as? [String: Any],
          let songs = body["song"] as? [String: Any],
          let rows = songs["itemlist"] as? [[String: Any]] else { throw Failure.malformed }
    var seen = Set<String>()
    let tracks = rows.compactMap { row -> MusicTrack? in
      guard let mid = row["mid"] as? String, valid(mid),
            let title = row["name"] as? String, !title.isEmpty,
            let artist = row["singer"] as? String, !artist.isEmpty,
            seen.insert(mid).inserted else { return nil }
      return MusicTrack(id: TrackID(platform: .qq, origin: .online, rawID: mid),
                        title: title, artist: artist, album: nil, artwork: nil, durationMS: nil, isrc: nil)
    }
    if tracks.isEmpty && (!rows.isEmpty || (songs["count"] as? Int ?? 0) > 0) { throw Failure.malformed }
    return tracks
  }

  private func request(_ id: TrackID, module: String, method: String, parameters: [String: Any]) async throws -> Data {
    guard id.platform == .qq, Self.valid(id.rawID) else { throw ServiceError.wrongSource }
    let payload: [String: Any] = [
      "comm": ["ct": 24, "cv": 0],
      "req": ["module": module, "method": method, "param": parameters]
    ]
    let json = try JSONSerialization.data(withJSONObject: payload)
    return try await fetch(URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!,
                           [.init(name: "data", value: String(decoding: json, as: UTF8.self))])
  }

  private static func responseBody(_ data: Data) throws -> [String: Any] {
    guard let req = try checked(data)["req"] as? [String: Any] else { throw Failure.malformed }
    try validate(req)
    guard let body = req["data"] as? [String: Any] else { throw Failure.malformed }
    return body
  }

  func lyrics(_ id: TrackID) async throws -> RichLyrics {
    let data = try await request(id, module: "music.musichallSong.PlayLyricInfo", method: "GetPlayLyricInfo",
                                 parameters: ["songMID": id.rawID, "qrc": 0, "trans": 0, "roma": 0])
    return try Self.parseLyrics(data)
  }

  static func parseLyrics(_ data: Data) throws -> RichLyrics {
    let body = try responseBody(data)
    guard let encoded = body["lyric"] as? String,
          let bytes = Data(base64Encoded: encoded), let lrc = String(data: bytes, encoding: .utf8)
    else { throw Failure.malformed }
    func extra(_ key: String) -> String? {
      guard let raw = body[key] as? String, let bytes = Data(base64Encoded: raw) else { return nil }
      return String(data: bytes, encoding: .utf8)
    }
    return RichLyrics.build(lrc: lrc, yrc: nil, translation: extra("trans"), romaji: extra("roma"))
  }

  func detail(_ id: TrackID) async throws -> MusicTrack {
    let data = try await request(id, module: "music.pf_song_detail_svr", method: "get_song_detail_yqq",
                                 parameters: ["song_mid": id.rawID])
    return try Self.parseDetail(data, for: id)
  }

  static func parseDetail(_ data: Data, for id: TrackID) throws -> MusicTrack {
    let body = try responseBody(data)
    guard id.platform == .qq,
          let row = body["track_info"] as? [String: Any], row["mid"] as? String == id.rawID,
          let track = track(row) else { throw Failure.malformed }
    return track
  }

  static func track(_ row: [String: Any]) -> MusicTrack? {
    guard let mid = row["mid"] as? String, valid(mid),
          let title = row["title"] as? String, !title.isEmpty,
          let singers = row["singer"] as? [[String: Any]] else { return nil }
    let names = singers.compactMap { $0["name"] as? String }.filter { !$0.isEmpty }
    guard !names.isEmpty else { return nil }
    let album = row["album"] as? [String: Any]
    let cover = (album?["mid"] as? String).flatMap { mid -> URL? in
      guard valid(mid) else { return nil }
      return URL(string: "https://y.gtimg.cn/music/photo_new/T002R500x500M000\(mid).jpg")
    }
    let seconds = row["interval"] as? Int ?? 0
    let id = TrackID(platform: .qq, origin: .online, rawID: mid)
    let file = row["file"] as? [String: Any]
    let sizes = ["standard":"size_128mp3", "exhigh":"size_320mp3", "lossless":"size_flac"]
      .compactMapValues { file?[$0] as? Int }.filter { $0.value > 0 }
    let maxLevel = (file?["size_flac"] as? Int ?? 0) > 0 ? "lossless" :
      ((file?["size_320mp3"] as? Int ?? 0) > 0 ? "exhigh" : nil)
    return MusicTrack(id: id, title: title, artist: names.joined(separator: " / "),
                      album: album?["name"] as? String, artwork: cover,
                      durationMS: (1...Int.max / 1000).contains(seconds) ? seconds * 1000 : nil, isrc: nil,
                      artists: names.map { ArtistRef(id: nil, name: $0) }, maxLevel: maxLevel,
                      qqMediaMID: file?["media_mid"] as? String, qqSongID: row["id"] as? Int, qqType: row["type"] as? Int,
                      qqSizes: sizes.isEmpty ? nil : sizes)
  }
}

extension QQCatalog {
  enum PlaybackFailure: Error, Equatable {
    case loginRequired, restricted, deviceLimit, invalidLink
    var message: String {
      switch self {
      case .loginRequired: "请先登录 QQ 音乐后再播放"
      case .restricted: "QQ 音乐未提供可播放版本，请检查账号权益或歌曲版权。"
      case .deviceLimit: "QQ 音乐提示播放设备受限，请检查账号设备管理。"
      case .invalidLink: "QQ 音乐返回的播放地址无效，请稍后重试。"
      }
    }
  }

  @MainActor func rpc(_ module: String, _ method: String, _ params: [String: Any],
                              account: QQSession) async throws -> [String: Any] {
    let comm = ["ct":"24", "cv":"4747474", "platform":"yqq.json", "format":"json",
                "uin":account.user, "authst":account.key, "tmeAppID":"qqmusic",
                "tmeLoginType":account.method == .qq ? "2" : "1"]
    let req: [String: Any] = ["module":module, "method":method, "param":params]
    var request = URLRequest(url: URL(string:"https://u.y.qq.com/cgi-bin/musicu.fcg")!)
    request.httpMethod = "POST"
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(account.cookie, forHTTPHeaderField: "Cookie")
    request.httpBody = try JSONSerialization.data(withJSONObject: ["comm":comm, "req":req])
    let (data, response) = try await Self.session.data(for: request)
    try Task.checkCancellation()
    guard let current = login?(), current.user == account.user, current.key == account.key else {
      throw CancellationError()
    }
    guard let http = response as? HTTPURLResponse else { throw Failure.malformed }
    guard http.statusCode == 200 else { throw Failure.http(http.statusCode) }
    return try Self.responseBody(data)
  }

  @MainActor func searchPage(_ text: String, offset: Int) async throws -> CloudService.SearchPage {
    let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return .init(more: false) }
    if let account = login?() {
      let result = try await rpc("music.search.SearchCgiService", "DoSearchForQQMusicMobile",
        ["query":term, "num_per_page":20, "page_num":offset / 20 + 1, "search_type":0,
         "searchid":String(UInt64.random(in: 100000000000000000...999999999999999999)),
         "grp":1, "highlight":0, "selectors":[String:String](), "vec_selectors":[String]()], account: account)
      let page = try Self.parsePage(result, offset: offset)
      if offset > 0 || !page.songs.isEmpty { return page }
    }
    let hits = try await suggestions(term)
    let tracks = await withTaskGroup(of: (Int,MusicTrack).self) { group in
      for (index, hit) in hits.prefix(5).enumerated() {
        group.addTask { (index, (try? await detail(hit.id)) ?? hit) }
      }
      var rows = hits
      for await (index, track) in group { rows[index] = track }
      return rows
    }
    try Task.checkCancellation()
    return .init(songs: tracks, more: false)
  }

  static func parsePage(_ result: [String:Any], offset: Int) throws -> CloudService.SearchPage {
    guard let body = result["body"] as? [String:Any],
          let rows = body["item_song"] as? [[String:Any]] else { throw Failure.malformed }
    let meta = result["meta"] as? [String:Any]
    if let ret = meta?["ret"] as? Int, ret != 0 { throw Failure.rejected(ret) }
    var ids = Set<TrackID>()
    let tracks = rows.compactMap(track).filter { ids.insert($0.id).inserted }
    guard rows.isEmpty || !tracks.isEmpty else { throw Failure.malformed }
    let total = meta?["sum"] as? Int
    let cursor = offset + 20
    return .init(songs: tracks, total: total, cursor: cursor,
                 more: !rows.isEmpty && (meta?["nextpage"] as? Int != -1) && (total.map { $0 > cursor } ?? (rows.count == 20)))
  }

  static func files(_ mid: String, levels: [String]) -> [(String,String)] {
    levels.compactMap { level in
      switch level {
      case "lossless": (level,"F000" + mid + ".flac")
      case "exhigh": (level,"M800" + mid + ".mp3")
      case "standard": (level,"M500" + mid + ".mp3")
      default: nil
      }
    }
  }

  @MainActor func audio(_ id: TrackID, levels: [String]) async throws -> PlaybackResource {
    guard id.platform == .qq, Self.valid(id.rawID) else { throw ServiceError.wrongSource }
    guard let login else { throw ServiceError.unavailable }
    guard let account = login(), account.valid else { throw PlaybackFailure.loginRequired }
    let cache = OnlineCatalog.shared
    var song = cache.slot(of: id).flatMap { cache.track($0) }
    if song?.qqMediaMID == nil { song = try await detail(id) }
    let media = song?.qqMediaMID
    try Task.checkCancellation()
    guard login()?.key == account.key else { throw CancellationError() }
    let mid = media.flatMap { Self.valid($0) ? $0 : nil } ?? (id.rawID + id.rawID)
    let choices = Self.files(mid, levels: levels)
    guard !choices.isEmpty else { throw PlaybackFailure.restricted }
    return try await authorizedResource(id, choices:choices, account:account, sizes:song?.qqSizes)
  }

  @MainActor private func authorizedResource(_ id: TrackID, choices: [(String,String)], account: QQSession,
                                              sizes: [String:Int]?) async throws -> PlaybackResource {
    guard login?()?.key == account.key, login?()?.user == account.user else { throw CancellationError() }
    let body = try await rpc("music.vkey.GetVkey", "UrlGetVkey",
      ["uin":account.user, "guid":String(UInt32.random(in: 100000000...UInt32.max)),
       "filename":choices.map { $0.1 }, "songmid":Array(repeating:id.rawID,count:choices.count),
       "songtype":Array(repeating:0,count:choices.count), "ctx":0], account:account)
    return try Self.resource(body, id: id, choices: choices, sizes:sizes)
  }

  // A playable membership stream alone does not establish a right to save it offline.
  static func downloadLevels(_ row: [String:Any], id: TrackID, requested: [String]) throws -> [String] {
    guard id.platform == .qq, row["mid"] as? String == id.rawID,
          let pay = row["pay"] as? [String:Any], pay["pay_down"] as? Int == 0,
          pay["pay_play"] as? Int == 0, pay["pay_month"] as? Int == 0,
          let action = row["action"] as? [String:Any], action["msgid"] as? Int == 0,
          action["msgdown"] as? Int == 0, let flags = action["switch"] as? Int, flags > 0,
          let song = track(row), let sizes = song.qqSizes else { throw DownloadIssue.restricted }
    // Check playback AND download flags separately for the exact requested rendition.
    let bits = ["standard":1, "exhigh":2, "lossless":3]
    let available = requested.filter { level in
      guard let bit = bits[level], sizes[level] != nil else { return false }
      return flags & (1 << bit) != 0 && flags & (1 << (bit + 3)) != 0
    }
    guard !available.isEmpty else { throw DownloadIssue.restricted }
    return available
  }

  @MainActor func download(_ id: TrackID, levels: [String]) async throws -> PlaybackResource {
    guard id.platform == .qq, Self.valid(id.rawID) else { throw ServiceError.wrongSource }
    guard let account = login?(), account.valid else { throw PlaybackFailure.loginRequired }
    let body = try await rpc("music.pf_song_detail_svr", "get_song_detail_yqq", ["song_mid":id.rawID], account:account)
    guard let row = body["track_info"] as? [String:Any] else { throw Failure.malformed }
    let allowed = try Self.downloadLevels(row, id:id, requested:levels)
    guard let song = Self.track(row), let mid = song.qqMediaMID, Self.valid(mid) else { throw Failure.malformed }
    let choices = Self.files(mid, levels:allowed)
    return try await authorizedResource(id, choices:choices, account:account, sizes:song.qqSizes)
  }

  static func resource(_ body: [String:Any], id: TrackID, choices: [(String,String)], sizes: [String:Int]? = nil) throws -> PlaybackResource {
    guard let rows = body["midurlinfo"] as? [[String:Any]] else { throw Failure.malformed }
    let hosts = (body["sip"] as? [String] ?? []) + ["https://isure.stream.qqmusic.qq.com/"]
    for (level,file) in choices {
      guard let row = rows.first(where: { $0["songmid"] as? String == id.rawID && $0["filename"] as? String == file }) else { continue }
      if row["result"] as? Int == 104013 { throw PlaybackFailure.deviceLimit }
      guard row["result"] as? Int == 0, let path = row["purl"] as? String, !path.isEmpty else { continue }
      guard let relative = URLComponents(string: path), relative.host == nil, relative.scheme == nil,
            relative.path.split(separator:"/").last == Substring(file) else { throw PlaybackFailure.invalidLink }
      for host in hosts {
        guard let base = URL(string:host), let url = URL(string:path, relativeTo:base)?.absoluteURL,
              var parts = URLComponents(url:url,resolvingAgainstBaseURL:false),
              let domain = parts.host?.lowercased(), domain.hasSuffix(".qq.com"),
              parts.user == nil, parts.password == nil, parts.port == nil,
              ["http","https"].contains(parts.scheme ?? "") else { continue }
        parts.scheme = "https"
        guard let link = parts.url else { continue }
        let seconds = min(1200, max(0, body["expiration"] as? Int ?? 0))
        return PlaybackResource(url:link, quality:level == "lossless" ? .lossless : level == "exhigh" ? .high : .standard,
          expiresAt:Date().addingTimeInterval(Double(seconds)), isPreview:false, level:level,
          bitrate:level == "lossless" ? nil : level == "exhigh" ? 320000 : 128000,
          format:level == "lossless" ? "flac" : "mp3", size:sizes?[level])
      }
    }
    throw PlaybackFailure.restricted
  }
}
