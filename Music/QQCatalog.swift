import Foundation

/// Only public track metadata is shared. Playback URLs remain scoped to the account.
actor QQTrackDetails {
  static let shared = QQTrackDetails()
  private var pending = [TrackID:Task<MusicTrack,Error>]()
  private var recent = [TrackID:(ContinuousClock.Instant,MusicTrack)]()

  func value(_ id:TrackID, fetch:@escaping @Sendable () async throws -> MusicTrack) async throws -> MusicTrack {
    try Task.checkCancellation()
    if let (until,hit) = recent[id], until > .now { return hit }
    if let existing = pending[id] {
      let track = try await existing.value
      try Task.checkCancellation()
      return track
    }
    let task = Task {
      let result = try await fetch()
      guard result.id == id else { throw QQCatalog.Failure.malformed }
      return result
    }
    pending[id] = task
    defer { pending[id] = nil }
    let track = try await task.value
    if recent.count >= 80, let oldest = recent.min(by:{ $0.value.0 < $1.value.0 }) {
      recent[oldest.key] = nil
    }
    recent[id] = (.now.advanced(by:.seconds(90)),track)
    try Task.checkCancellation()
    return track
  }
}

/// Public metadata and account-authorized playback use separate requests.
struct QQCatalog {
  var login: (@MainActor () -> QQSession?)? = nil
  #if DEBUG
  var testTransport: (@MainActor (URLRequest) async throws -> (Data,URLResponse))? = nil
  #endif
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
    return try await publicRequest(module:module,method:method,parameters:parameters)
  }

  private func publicRequest(module:String,method:String,parameters:[String:Any]) async throws -> Data {
    let payload: [String: Any] = [
      "comm": ["ct": 24, "cv": 0],
      "req": ["module": module, "method": method, "param": parameters]
    ]
    let json = try JSONSerialization.data(withJSONObject: payload)
    return try await fetch(URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!,
                           [.init(name: "data", value: String(decoding: json, as: UTF8.self))])
  }

  private static func responseBody(_ data: Data, key:String = "req") throws -> [String: Any] {
    guard let req = try checked(data)[key] as? [String: Any] else { throw Failure.malformed }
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
    try await QQTrackDetails.shared.value(id) {
      let data = try await QQCatalog().request(id, module:"music.pf_song_detail_svr",method:"get_song_detail_yqq",
                                               parameters:["song_mid":id.rawID])
      return try Self.parseDetail(data,for:id)
    }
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
    let people = singers.compactMap { row -> ArtistRef? in
      guard let name = row["name"] as? String, !name.isEmpty else { return nil }
      let mid = row["mid"] as? String
      return ArtistRef(id:nil,name:name,qqMID:mid.flatMap { valid($0) ? $0 : nil })
    }
    let names = people.map(\.name)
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
                      artists:people, trackNumber:(row["index_album"] as? Int).flatMap { $0 > 0 ? $0 : nil },
                      disc:(row["index_cd"] as? Int).flatMap { (0..<1000).contains($0) ? String($0+1) : nil },
                      maxLevel: maxLevel, qqAlbumMID:(album?["mid"] as? String).flatMap { valid($0) ? $0 : nil },
                      qqMediaMID: (file?["media_mid"] as? String).flatMap { valid($0) ? $0 : nil }, qqSongID: row["id"] as? Int, qqType: row["type"] as? Int,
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
                "tmeLoginType":account.phoneLoginType.map(String.init) ?? (account.method == .qq ? "2" : "1")]
    let req: [String: Any] = ["module":module, "method":method, "param":params]
    var request = URLRequest(url: URL(string:"https://u.y.qq.com/cgi-bin/musicu.fcg")!)
    request.httpMethod = "POST"
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(account.cookie, forHTTPHeaderField: "Cookie")
    let favoriteWrite = module == "music.musicasset.PlaylistDetailWrite" && params["dirId"] as? Int == 201
    let requestKey = favoriteWrite ? "req_0" : "req"
    var context: [String:Any] = comm
    if module == "Concern.ConcernSystemServer" {
      let token = Int(QQAccountService.token(account.key, seed:5381)) ?? 5381
      context["ct"] = 20
      context["cv"] = 2276
      context["platform"] = "wk_v17"
      context["g_tk"] = token
      context["g_tk_new_20200303"] = token
    }
    if favoriteWrite {
      context = ["ct":11, "cv":14090008, "v":14090008, "chid":"10003505",
                 "tmeAppID":"qqmusic", "format":"json", "qq":account.user, "authst":account.key,
                 "tmeLoginType":account.phoneLoginType ?? (account.method == .qq ? 2 : 1)]
    }
    request.httpBody = try JSONSerialization.data(withJSONObject: ["comm":context, requestKey:req])
    #if DEBUG
    let (data,response): (Data,URLResponse)
    if let testTransport { (data,response) = try await testTransport(request) }
    else { (data,response) = try await Self.session.data(for:request) }
    #else
    let (data,response) = try await Self.session.data(for:request)
    #endif
    try Task.checkCancellation()
    guard let current = login?(), current.user == account.user, current.key == account.key else {
      throw CancellationError()
    }
    guard let http = response as? HTTPURLResponse else { throw Failure.malformed }
    guard http.statusCode == 200 else { throw Failure.http(http.statusCode) }
    return try Self.responseBody(data,key:requestKey)
  }

  @MainActor func searchPage(_ text: String, offset: Int, category: String = "歌曲") async throws -> CloudService.SearchPage {
    let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return .init(more: false) }
    let kind = ["艺人":1,"专辑":2,"歌单":3][category] ?? 0
    if let account = login?() {
      let result = try await rpc("music.search.SearchCgiService", "DoSearchForQQMusicMobile",
        ["query":term, "num_per_page":20, "page_num":offset / 20 + 1, "search_type":kind,
         "searchid":String(UInt64.random(in: 100000000000000000...999999999999999999)),
         "grp":1, "highlight":0, "selectors":[String:String](), "vec_selectors":[String]()], account: account)
      if kind != 0 { return try Self.collectionResults(result,kind:kind,offset:offset) }
      let page = try Self.parsePage(result, offset: offset)
      if offset > 0 || !page.songs.isEmpty { return page }
    }
    if kind == 1 || kind == 2 {
      let data = try await fetch(URL(string:"https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg")!,
                                 [.init(name:"key",value:term),.init(name:"format",value:"json")])
      let root = try Self.checked(data)
      guard let body = root["data"] as? [String:Any],
            let result = body[kind == 1 ? "singer" : "album"] as? [String:Any],
            let rows = result["itemlist"] as? [[String:Any]] else { throw Failure.malformed }
      let key = kind == 1 ? "singer" : "item_album"
      var page = try Self.collectionResults(["body":[key:rows]],kind:kind,offset:0)
      page.more = false
      return page
    }
    guard kind == 0 else { throw PlaybackFailure.loginRequired }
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
    if song?.qqMediaMID.map(Self.valid) != true {
      song = try await detail(id)
      if let song { _ = cache.song(for:song) }
    }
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

extension QQCatalog {
  func comments(_ id: TrackID, songID: Int, hot: Bool, page: Int, cursor: String?) async throws -> QQCommentPage {
    guard id.platform == .qq, Self.valid(id.rawID) else { throw ServiceError.wrongSource }
    return try await comments(.song(songID),hot:hot,page:page,cursor:cursor)
  }

  func comments(_ target: QQDiscussion, hot: Bool, page: Int, cursor: String?) async throws -> QQCommentPage {
    guard target.id > 0 else { throw Failure.malformed }
    var params: [String:Any] = ["BizType":target.type,"BizId":String(target.id),"PageNum":page,"PageSize":20,
                              "LastCommentSeqNo":cursor ?? "", "PicEnable":1]
    if hot { params["HotType"] = 1 }
    let data = try await publicRequest(module:"music.globalComment.CommentRead",
                                 method:hot ? "GetHotCommentList" : "GetNewCommentList",parameters:params)
    return try QQCommentPage(Self.responseBody(data))
  }
}

extension QQCatalog {
  static func collectionResults(_ result:[String:Any],kind:Int,offset:Int) throws -> CloudService.SearchPage {
    guard let key = [1:"singer",2:"item_album",3:"item_songlist"][kind],
          let body = result["body"] as? [String:Any] else { throw Failure.malformed }
    let meta = result["meta"] as? [String:Any]
    if let ret = meta?["ret"] as? Int, ret != 0 { throw Failure.rejected(ret) }
    let rows = body[key] as? [[String:Any]] ?? []
    let total = meta?["sum"] as? Int
    if rows.isEmpty && (total ?? 0) > offset { throw Failure.malformed }
    var items = [QQPage.Item]()
    var seen = Set<QQSection>()
    for row in rows {
      func text(_ keys:String...) -> String? {
        keys.compactMap { row[$0] as? String }.first { !$0.isEmpty }
      }
      guard let name = text("name","title","singerName","albumName","dissname") else { continue }
      let item: QQPage.Item
      if kind == 3 {
        guard let tid = (row["tid"] ?? row["id"] ?? row["dissid"]) as? Int ?? Int(text("tid","id","dissid") ?? ""),tid > 0 else { continue }
        let cover = row["cover"] as? [String:Any]
        let url = text("picurl","cover","logo","picUrl") ?? cover?["medium_url"] as? String ?? cover?["small_url"] as? String
        item = .init(id:.playlist(tid),name:name,cover:url.flatMap { URL(string:$0) })
      } else {
        guard let mid = text("mid","albumMid","albumMID","singerMid","singerMID"),valid(mid) else { continue }
        let prefix = kind == 1 ? "T001" : "T002"
        item = .init(id:kind == 1 ? .singer(mid) : .album(mid),name:name,
          cover:URL(string:"https://y.gtimg.cn/music/photo_new/\(prefix)R300x300M000\(mid).jpg"))
      }
      if seen.insert(item.id).inserted { items.append(item) }
    }
    if !rows.isEmpty && items.isEmpty { throw Failure.malformed }
    return .init(qqItems:items,total:total,cursor:offset+20,
                 more:!rows.isEmpty && meta?["nextpage"] as? Int != -1 && (total.map { $0 > offset+20 } ?? (rows.count == 20)))
  }

  func recommendedLists() async throws -> [QQPage.Item] {
    let data = try await publicRequest(module:"music.playlist.PlaylistSquare",method:"GetRecommendFeed",
                                       parameters:["From":0,"Size":10])
    let body = try Self.responseBody(data)
    guard let rows = body["List"] as? [[String:Any]] else { throw Failure.malformed }
    let basics = rows.compactMap { ($0["Playlist"] as? [String:Any])?["basic"] as? [String:Any] }
    return try Self.collectionResults(["body":["item_songlist":basics]],kind:3,offset:0).qqItems
  }
}

extension QQCatalog {
  func publicDetail(_ module: String, _ method: String, _ parameters: [String:Any]) async throws -> [String:Any] {
    let data = try await publicRequest(module:module,method:method,parameters:parameters)
    return try Self.responseBody(data)
  }
}
