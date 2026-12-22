import WebKit
import XCTest

@testable import MusicStudio

@MainActor final class MusicServiceTests: XCTestCase {
  func testIdentity() throws {
    let cloud = TrackID(platform: .cloud, origin: .online, rawID: "0041")
    let ids = [
      cloud, TrackID(platform: .qq, origin: .online, rawID: "0041"),
      TrackID(platform: .cloud, origin: .online, rawID: "41"),
      TrackID(platform: .qq, origin: .online, rawID: "41"),
    ]
    XCTAssertEqual(Set(ids).count, ids.count)
    XCTAssertEqual(try JSONDecoder().decode([TrackID].self, from: JSONEncoder().encode(ids)), ids)
  }

  func testLegacyDemoAccountsCleared() throws {
    let name = UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { prefs.removePersistentDomain(forName: name) }
    prefs.set(3, forKey: "demoAccounts")
    let manager = MusicAccounts(prefs: prefs, store: SessionStore(service: UUID().uuidString))
    XCTAssertTrue(manager.verified.isEmpty)
    XCTAssertNil(prefs.object(forKey: "demoAccounts"))
  }

  func testSessionsAndReplacement() async throws {
    let store = SessionStore(service: UUID().uuidString)
    defer { for platform in MusicPlatform.allCases { try? store.remove(platform) } }
    let manager = MusicAccounts(store: store)
    let cloud = TestService(platform: .cloud)
    let qq = TestService(platform: .qq)
    var changed: [MusicPlatform] = []
    manager.onSessionChange = { changed.append($0) }
    try await manager.connect(Data([1]), using: cloud)
    try await manager.connect(Data([2]), using: qq)
    try await manager.connect(Data([3]), using: cloud)
    cloud.reject = true
    do {
      try await manager.connect(Data([4]), using: cloud)
      XCTFail("Invalid account accepted")
    } catch ServiceError.invalidSession {}
    XCTAssertEqual(changed, [.cloud, .qq, .cloud])
    XCTAssertEqual(try store.read(.cloud), Data([3]))
    XCTAssertEqual(manager.verified[.cloud]?.userID, "3")
    let restored = MusicAccounts(store: store)
    try await restored.restore(using: qq)
    XCTAssertEqual(restored.verified[.qq]?.userID, "2")
    do {
      try await restored.restore(using: cloud)
      XCTFail("Expired session accepted")
    } catch ServiceError.invalidSession {}
    XCTAssertNil(try store.read(.cloud))
    XCTAssertEqual(try store.read(.qq), Data([2]))
    try restored.disconnect(.qq)
    XCTAssertNil(try store.read(.qq))
    XCTAssertTrue(restored.verified.isEmpty)
  }

  func testDisconnectDuringLogin() async throws {
    let store = SessionStore(service: UUID().uuidString)
    defer { try? store.remove(.qq) }
    let manager = MusicAccounts(store: store)
    let service = TestService(platform: .qq)
    service.beforeReply = { try manager.disconnect(.qq) }
    do {
      try await manager.connect(Data([1]), using: service)
      XCTFail("Stale reply accepted")
    } catch ServiceError.superseded {}
    XCTAssertNil(manager.verified[.qq])
    XCTAssertNil(try store.read(.qq))
  }
}

@MainActor private final class TestService: AuthorizedMusicService {
  let platform: MusicPlatform
  var reject = false
  var beforeReply: (() throws -> Void)?
  init(platform: MusicPlatform) { self.platform = platform }
  func verify(session: Data) async throws -> MusicAccount {
    try beforeReply?()
    guard !reject, let id = session.first else { throw ServiceError.invalidSession }
    return MusicAccount(platform: platform, userID: String(id), nickname: "Test", membership: nil)
  }
  func search(_ text: String) -> [MusicTrack] { [] }
  func playlists() -> [ServicePlaylist] { [] }
  func lyrics(for id: TrackID) -> [String] { [] }
  func playback(for id: TrackID, preferred: MusicQuality) throws -> PlaybackResource {
    throw ServiceError.unavailable
  }
}

@MainActor private final class TestFeeds: LibraryFeeds {
  var missingLikes = true
  var offline = false
  func favorites(for user: Int64) async throws -> [MusicTrack] {
    if missingLikes || offline { throw URLError(.timedOut) }
    return []
  }
  func playlists(for account: MusicAccount) async throws -> [CloudList] {
    if offline { throw URLError(.notConnectedToInternet) }
    return [CloudList(id: 12, name: "个人歌单")]
  }
  func dailySongs() async throws -> [MusicTrack] {
    if offline { throw CloudError.response }
    return [MusicTrack(id: TrackID(platform: .cloud, origin: .online, rawID: "186016"),
                       title: "晴天", artist: "周杰伦", album: "叶惠美", artwork: nil,
                       durationMS: 269000, isrc: nil)]
  }
  func recommendedLists(limit: Int) async throws -> [CloudList] {
    if offline { throw CloudError.response }
    return [CloudList(id: 13, name: "推荐")]
  }
}

extension MusicServiceTests {
  func testIndependentSectionsAndRecovery() async {
    let model = CloudConnection()
    let feeds = TestFeeds()
    let owner = MusicAccount(platform: .cloud, userID: "1", nickname: "A", membership: nil)
    await model.loadSections(for: owner, from: feeds)
    XCTAssertFalse(model.likedLoaded)
    XCTAssertEqual(model.daily.first?.id, -186016)
    XCTAssertEqual(model.lists.first?.id, 12)
    XCTAssertTrue(model.problem?.contains("我喜欢") == true)
    feeds.missingLikes = false
    await model.loadSections(for: owner, from: feeds)
    XCTAssertTrue(model.likedLoaded)
    XCTAssertNil(model.problem)
    feeds.offline = true
    await model.loadSections(for: owner, from: feeds)
    XCTAssertTrue(model.dailyFailed)
    XCTAssertFalse(model.dailyLoading)
    XCTAssertEqual(model.daily.count, 1)
    XCTAssertEqual(model.lists.first?.id, 12)
    XCTAssertEqual(model.recommended.first?.id, 13)
    let other = MusicAccount(platform: .cloud, userID: "2", nickname: "B", membership: nil)
    await model.loadSections(for: other, from: feeds)
    XCTAssertTrue(model.daily.isEmpty && model.lists.isEmpty && model.recommended.isEmpty)
    XCTAssertFalse(model.likedLoaded)
  }
}

extension MusicServiceTests {
  func testHeartMixStartsWithLikeAndRemovesDuplicates() {
    let a = Song(id: -1, title: "A", artist: "A", platform: .cloud)
    let b = Song(id: -2, title: "B", artist: "B", platform: .cloud)
    XCTAssertEqual(HeartMix.songs(seed: a, recommendations: [b, a, b]), [a, b])
  }
}

extension MusicServiceTests {
  func testColdStartSharesVerificationAndBindsOfflineHomeToSavedSession() async throws {
    let name = UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
    let root = URL.temporaryDirectory.appendingPathComponent(name)
    let store = SessionStore(service: name)
    defer {
      try? store.remove(.cloud)
      prefs.removePersistentDomain(forName: name)
      try? FileManager.default.removeItem(at: root)
    }
    try store.save(Data([8]), for: .cloud)
    let accounts = MusicAccounts(prefs: prefs, store: store)
    let service = TestService(platform: .cloud)
    var calls = 0
    service.beforeReply = { calls += 1 }
    let model = CloudConnection(cacheRoot: root, feeds: TestFeeds())
    model.attach(accounts)
    async let first: Void = model.restore(using: service)
    async let second: Void = model.restore(using: service)
    _ = await (first, second)
    XCTAssertEqual(calls, 1)
    XCTAssertEqual(model.account?.userID, "8")
    await model.refresh()
    XCTAssertEqual(model.daily.count, 1)
    let coldAccounts = MusicAccounts(prefs: prefs, store: store)
    let cold = CloudConnection(cacheRoot: root)
    cold.attach(coldAccounts)
    var offline: String?
    cold.onOfflineOwner = { offline = $0 }
    service.beforeReply = { throw URLError(.timedOut) }
    await cold.restore(using: service)
    XCTAssertNil(cold.account)
    XCTAssertEqual(offline, "8")
    XCTAssertEqual(cold.daily, model.daily)
    XCTAssertNotNil(cold.cacheLabel)
    XCTAssertTrue(cold.canRecover)
    do {
      try await cold.service.ensureSession?()
      XCTFail("An unverified session must not fall back to guest playback")
    } catch { XCTAssertEqual(PlaybackErrors.classify(error).0, .network) }
    try store.save(Data([9]), for: .cloud)
    let switched = CloudConnection(cacheRoot: root)
    switched.attach(coldAccounts)
    switched.onOfflineOwner = { offline = $0 }
    await switched.restore(using: service)
    XCTAssertNil(offline)
    XCTAssertTrue(switched.daily.isEmpty)
    service.beforeReply = nil
    service.reject = true
    await cold.restore(using: service)
    XCTAssertNil(cold.cacheLabel)
    XCTAssertTrue(cold.daily.isEmpty)
    XCTAssertTrue(cold.problem?.contains("重新登录") == true)
  }
}

extension MusicServiceTests {
  func testQQSuggestionsPreserveMIDAndSeparateCatalogSlots() throws {
    let data = Data(#"{"code":0,"data":{"song":{"itemlist":[{"mid":"0041","name":"同名","singer":"甲"},{"mid":"0041","name":"重复","singer":"甲"},{"mid":"41","name":"同名","singer":"乙"}]}}}"#.utf8)
    let hits = try QQCatalog.parseSuggestions(data)
    XCTAssertEqual(hits.map(\.id.rawID), ["0041", "41"])
    XCTAssertTrue(hits.allSatisfy { $0.id.platform == .qq })
    let suite = UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let file = URL.temporaryDirectory.appending(path: suite)
    let catalog = OnlineCatalog(defaults: prefs, file: file)
    let cloud = MusicTrack(id: TrackID(platform: .cloud, origin: .online, rawID: "41"),
                           title: "同名", artist: "乙", album: nil, artwork: nil, durationMS: nil, isrc: nil)
    let songs = catalog.songs(for: hits + [cloud])
    XCTAssertEqual(Set(songs.map(\.id)).count, 3)
    XCTAssertEqual(songs.compactMap { catalog.track($0.id)?.id }, hits.map(\.id) + [cloud.id])
  }

  func testQQFailuresAreDistinctFromNoMatches() throws {
    for json in [#"{"code":405}"#, #"{"code":0,"data":{}}"#,
                 #"{"code":0,"data":{"song":{"itemlist":[{"mid":""}]}}}"#] {
      XCTAssertThrowsError(try QQCatalog.parseSuggestions(Data(json.utf8)))
    }
    let empty = Data(#"{"code":0,"data":{"song":{"count":0,"itemlist":[]}}}"#.utf8)
    XCTAssertTrue(try QQCatalog.parseSuggestions(empty).isEmpty)
  }

  func testQQDetailValidatesIdentityAndDoesNotImportNetEaseIDs() throws {
    let data = Data(#"{"code":0,"req":{"code":0,"data":{"track_info":{"mid":"001","title":"歌","interval":299,"singer":[{"name":"甲","id":12},{"name":"乙"}],"album":{"id":1,"mid":"002","name":"专辑"}}}}}"#.utf8)
    let track = try QQCatalog.parseDetail(data, for: TrackID(platform: .qq, origin: .online, rawID: "001"))
    XCTAssertEqual(track.durationMS, 299000)
    XCTAssertEqual(track.artist, "甲 / 乙")
    XCTAssertNil(track.artists?.first?.id)
    XCTAssertNil(track.albumID)
    XCTAssertEqual(track.artwork?.scheme, "https")
    XCTAssertThrowsError(try QQCatalog.parseDetail(data, for: TrackID(platform: .qq, origin: .online, rawID: "1")))
    XCTAssertThrowsError(try QQCatalog.parseDetail(data, for: TrackID(platform: .cloud, origin: .online, rawID: "001")))
  }
}

extension MusicServiceTests {
  func testQQTimedLyricsAndNestedFailure() throws {
    let lrc = Data("[00:03.25]测试甲\n[00:08.50]测试乙".utf8).base64EncodedString()
    let data = Data(#"{"code":0,"req":{"code":0,"data":{"lyric":"\#(lrc)"}}}"#.utf8)
    XCTAssertEqual(try QQCatalog.parseLyrics(data).lines.map(\.time), [3.25, 8.5])
    let denied = Data(#"{"code":0,"req":{"code":104003}}"#.utf8)
    XCTAssertThrowsError(try QQCatalog.parseLyrics(denied)) {
      XCTAssertEqual($0 as? QQCatalog.Failure, .rejected(104003))
    }
  }
}

extension MusicServiceTests {
  func testPlatformStorageAndSharing() {
    let cloud = TrackID(platform: .cloud, origin: .online, rawID: "42")
    let qq = TrackID(platform: .qq, origin: .online, rawID: "42")
    XCTAssertEqual(cloud.storageKey, "42")
    XCTAssertNotEqual(qq.storageKey, cloud.storageKey)
    XCTAssertNil(qq.netEaseNumber)
    XCTAssertEqual(qq.shareURL?.host, "y.qq.com")
    XCTAssertEqual(cloud.shareURL?.host, "music.163.com")
    let mids = ["00Ab", "00ab", "0Ab"].map { TrackID(platform: .qq, origin: .online, rawID: $0) }
    XCTAssertEqual(Set(mids.map { $0.storageKey.lowercased() }).count, 3)
    XCTAssertEqual(mids.first?.shareURL?.lastPathComponent, "00Ab")
  }

  func testMissingProviderDoesNotFallBackToCloud() async throws {
    let qq = TrackID(platform: .qq, origin: .online, rawID: "42")
    for router in [TrackServices([CloudService()]), TrackServices([CloudService(), QQCatalog()])] {
      do {
        _ = try await router.playback(for: qq, levels: ["standard"])
        XCTFail("No authorized playback provider")
      } catch ServiceError.unavailable {}
    }
  }
}

extension MusicServiceTests {
  func testMixedQueueRestoresSameNumberOnBothPlatforms() throws {
    let suite = UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let songs = OnlineCatalog.shared.songs(for: MusicPlatform.allCases.map { platform in
      MusicTrack(id: TrackID(platform: platform, origin: .online, rawID: "fixture-mixed"),
                 title: "同名", artist: "甲", album: "专辑", artwork: URL(fileURLWithPath: "/cover"),
                 durationMS: 30_000, isrc: nil, albumID: 12, trackNumber: platform.id)
    })
    XCTAssertEqual(songs.count, 2)
    let first = try XCTUnwrap(songs.first)
    let last = try XCTUnwrap(songs.last)
    XCTAssertFalse(TransitionSettings.continuesAlbum(first.remote, last.remote))
    let snapshot: [String: Any] = ["ids": songs.map(\.id), "current": first.id, "seconds": 3, "volume": 0]
    prefs.set(try JSONSerialization.data(withJSONObject: snapshot),
              forKey: "playback.v1." + DownloadCenter.shared.owner)
    let restored = Player(prefs: prefs)
    restored.accountChanged()
    XCTAssertEqual(restored.queue.map(\.platform), [.cloud, .qq])
    XCTAssertEqual(restored.queue.map(\.id), songs.map(\.id))
    XCTAssertFalse(restored.playing)
  }

  func testMixedPlaylistEditRejectsWholeBatchBeforeSending() async throws {
    let songs = OnlineCatalog.shared.songs(for: MusicPlatform.allCases.map { platform in
      MusicTrack(id: TrackID(platform: platform, origin: .online, rawID: "390001"),
                 title: "测试", artist: "甲", album: nil, artwork: nil, durationMS: nil, isrc: nil)
    })
    let cloud = CloudConnection()
    do {
      try await cloud.addSongs(songs, to: 1)
      XCTFail("Mixed playlist addition accepted")
    } catch ServiceError.wrongSource {}
    do {
      try await cloud.removeSongs(songs, from: 1)
      XCTFail("Mixed playlist removal accepted")
    } catch ServiceError.wrongSource {}
  }
}

extension MusicServiceTests {
  func testQQScanStatesAreMethodSpecific() throws {
    XCTAssertEqual(try QQAccountService.parse("ptuiCB('66','0','','')", method: .qq), .waiting)
    XCTAssertEqual(try QQAccountService.parse("ptuiCB('67','0','','')", method: .qq), .scanned)
    XCTAssertEqual(try QQAccountService.parse("window.wx_errcode=404;window.wx_code='';", method: .wechat), .scanned)
    XCTAssertEqual(try QQAccountService.parse("window.wx_errcode=405;window.wx_code='demo';", method: .wechat), .authorized("demo"))
    XCTAssertThrowsError(try QQAccountService.parse("ptuiCB('65','0','','')", method: .qq))
    XCTAssertThrowsError(try QQAccountService.parse("window.wx_errcode=403;window.wx_code='';", method: .wechat))
    XCTAssertThrowsError(try QQAccountService.parse("window.wx_errcode=405;window.wx_code='';", method: .wechat))
    XCTAssertThrowsError(try QQAccountService.parse("ptuiCB('0','0','url','')", method: .wechat))
  }

  func testQQCallbackBoundToOriginAndAttempt() throws {
    let url = "https://y.qq.com/portal/wx_redirect.html?login_type=1&code=demo&state=active"
    XCTAssertEqual(try QQAccountService.callbackCode(url, state: "active"), "demo")
    let explicitPort = url.replacingOccurrences(of: "y.qq.com", with: "Y.QQ.COM:443")
    XCTAssertEqual(try QQAccountService.callbackCode(explicitPort, state: "active"), "demo")
    for bad in [url + "&state=other", url + "&code=other", url + "&error=denied",
                url.replacingOccurrences(of: "y.qq.com", with: "y.qq.com:444"),
                url.replacingOccurrences(of: "code=demo", with: "code="),
                url.replacingOccurrences(of: "&state=active", with: "")] {
      XCTAssertThrowsError(try QQAccountService.callbackCode(bad, state: "active"))
    }
    XCTAssertThrowsError(try QQAccountService.callbackCode(url, state: "previous"))
    XCTAssertThrowsError(try QQAccountService.callbackCode(url.replacingOccurrences(of: "y.qq.com", with: "example.org"), state: "active"))
  }

  func testQQProfileAndMembership() throws {
    let login = QQSession(method: .wechat, user: "123", key: "test")
    let data = Data(#"{"code":0,"data":{"creator":{"nick":"测试","headpic":"https://example.org/pic"}}}"#.utf8)
    let account = try QQAccountService.profile(data, login: login)
    XCTAssertEqual(account.nickname, "测试")
    XCTAssertEqual(account.platform, .qq)
    XCTAssertEqual(account.userID, "123")
    XCTAssertEqual(QQAccountService.membership(["svip":1, "identity":["HugeVip":1]]), "超级会员")
    XCTAssertEqual(QQAccountService.membership(["identity":["HugeVip":1]]), "豪华绿钻")
    XCTAssertNil(QQAccountService.membership([:]))
    XCTAssertFalse(QQSession(method: .qq, user: "123", key: "bad; cookie").valid)
    XCTAssertThrowsError(try QQAccountService.profile(Data(#"{"code":0}"#.utf8), login: login))
  }

  func testQQRestorePreservesSessionOnTimeoutAndSwitchFailure() async throws {
    let store = SessionStore(service: UUID().uuidString)
    defer { for platform in MusicPlatform.allCases { try? store.remove(platform) } }
    let manager = MusicAccounts(store: store)
    let cloud = TestService(platform: .cloud)
    let qq = TestService(platform: .qq)
    try await manager.connect(Data([5]), using: cloud)
    try store.save(Data([7]), for: .qq)
    qq.beforeReply = { throw URLError(.timedOut) }
    await manager.restoreQQ(using: qq)
    XCTAssertNotNil(manager.qqIssue)
    XCTAssertEqual(try store.read(.qq), Data([7]))
    qq.beforeReply = nil
    await manager.restoreQQ(using: qq)
    XCTAssertNil(manager.qqIssue)
    XCTAssertEqual(manager.verified[.qq]?.userID, "7")
    qq.reject = true
    do {
      try await manager.connect(Data([8]), using: qq)
      XCTFail("Rejected replacement was saved")
    } catch ServiceError.invalidSession {}
    XCTAssertEqual(try store.read(.qq), Data([7]))
    XCTAssertEqual(manager.verified[.qq]?.userID, "7")
    try manager.disconnect(.qq)
    XCTAssertNil(try store.read(.qq))
    XCTAssertEqual(try store.read(.cloud), Data([5]))
    XCTAssertEqual(manager.verified[.cloud]?.userID, "5")
  }
}

private final class QQLoginStub: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  private func readBody() -> Data {
    var bytes = request.httpBody ?? Data()
    if let stream = request.httpBodyStream {
      stream.open()
      defer { stream.close() }
      var buffer = [UInt8](repeating: 0, count: 1024)
      while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        bytes.append(contentsOf: buffer.prefix(count))
      }
    }
    return bytes
  }
  override func startLoading() {
    guard let url = request.url else { return }
    var headers = [String: String]()
    var body = ""
    let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
    switch url.host {
    case "ssl.ptlogin2.qq.com", "lp.open.weixin.qq.com":
      client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
      return
    case "ssl.ptlogin2.graph.qq.com":
      headers["Set-Cookie"] = [
        "p_skey=old; Domain=.graph.qq.com; Path=/; Secure",
        "uin=o123; Domain=.qq.com; Path=/; Secure",
        "p_skey=mock; Domain=.graph.qq.com; Path=/; Secure; HttpOnly",
        "stale=expired; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Domain=.qq.com; Path=/",
        "private=unused; Domain=.graph.qq.com; Path=/other",
        "local=unused; Path=/"
      ].joined(separator: ", ")
    case "graph.qq.com" where url.path == "/oauth2.0/login_jump":
      guard request.httpMethod == "GET", request.httpBody == nil else { return fail() }
      headers["Location"] = "https://y.qq.com/portal/wx_redirect.html?code=demo&state=active"
    case "graph.qq.com":
      guard Set(cookie.components(separatedBy: "; ")) == ["p_skey=mock", "uin=o123"] else { return fail() }
      let bytes = readBody()
      let encoded = String(decoding: bytes, as: UTF8.self)
      let form = URLComponents(string: "https://example.invalid/?" + encoded)
      guard form?.queryItems?.first(where: { $0.name == "g_tk" })?.value == "2090514991",
            encoded.contains("redirect_uri=https%3A%2F%2Fy.qq.com%2F"),
            form?.queryItems?.first(where: { $0.name == "redirect_uri" })?.value ==
              "https://y.qq.com/portal/wx_redirect.html?login_type=1&surl=https://y.qq.com/" else { return fail() }
      let compatibility = request.value(forHTTPHeaderField: "X-Test-Mode") == "compat"
      guard let state = form?.queryItems?.first(where: { $0.name == "state" })?.value,
            UUID(uuidString: state) != nil,
            form?.queryItems?.first(where: { $0.name == "scope" })?.value ==
              (compatibility ? "get_user_info,get_app_friends" : "get_user_info"),
            form?.queryItems?.first(where: { $0.name == "openapi" })?.value ==
              (compatibility ? "1010_1030" : nil) else { return fail() }
      headers["Location"] = "https://y.qq.com/portal/wx_redirect.html?code=demo&state=" + state
    case "c6.y.qq.com":
      guard cookie.contains("qm_keyst=sample"), cookie.contains("qqmusic_uin=123") else { return fail() }
      body = #"{"code":0,"data":{"creator":{"nick":"测试账号"}}}"#
    case "u.y.qq.com":
      guard let json = try? JSONSerialization.jsonObject(with: readBody()) as? [String:Any],
            let comm = json["comm"] as? [String:String],
            let rpc = json["req_0"] as? [String:Any] else { return fail() }
      let method = rpc["method"] as? String
      if method == "GetSession" {
        guard comm["sid"] == nil else { return fail() }
        body = #"{"code":0,"req_0":{"code":0,"data":{"session":{"uid":321,"sid":"test-session"}}}}"#
        break
      }
      if method == "get_song_detail_yqq" || method == "QQLogin" {
        guard comm["uid"] == "321", comm["sid"] == "test-session" else { return fail() }
      } else if comm["sid"] != nil { return fail() }
      if cookie.isEmpty {
        body = #"{"code":0,"req_0":{"code":0,"data":{"musicid":123,"musickey":"sample"}}}"#
      } else {
        guard cookie.contains("qqmusic_key=sample"), cookie.contains("uin=123") else { return fail() }
        body = #"{"code":0,"req_0":{"code":0,"data":{"svip":1}}}"#
      }
    default: return fail()
    }
    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
  private func fail() { client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)) }
}

extension MusicServiceTests {
  func testQQAuthorizationHandoff() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [QQLoginStub.self]
    let service = QQAccountService(configuration: config)
    let jar = try XCTUnwrap(URLSessionConfiguration.ephemeral.httpCookieStorage)
    let endpoint = try XCTUnwrap(URL(string: "https://graph.qq.com/oauth2.0/authorize"))
    func response(_ location: String) throws -> HTTPURLResponse {
      try XCTUnwrap(HTTPURLResponse(url: endpoint, statusCode: 302, httpVersion: nil, headerFields: ["Location":location]))
    }
    let jump = "https://graph.qq.com/oauth2.0/login_jump"
    let code = try await service.resolveAuthorization(response(jump), state: "active", jar: jar)
    XCTAssertEqual(code, "demo")
    for url in [jump + "?state=wrong", jump + "?error=denied", jump + "?code=demo",
                jump + "/extra", "https://graph.qq.com/oauth2.0/show",
                "https://graph.qq.com.example.org/oauth2.0/login_jump",
                "http://graph.qq.com/oauth2.0/login_jump"] {
      do {
        _ = try await service.resolveAuthorization(response(url), state: "active", jar: jar)
        XCTFail("Unexpected redirect accepted")
      } catch is QQAccountService.Failure {}
    }
  }

  func testQQWebDetectsVisibleContent() async throws {
    let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
    web.loadHTMLString("<html><head><title>QQ</title></head><body></body></html>", baseURL: nil)
    for _ in 0..<100 where web.title != "QQ" { try await Task.sleep(for: .milliseconds(50)) }
    let blank = await QQConsentController.hasContent(web)
    XCTAssertFalse(blank)
    _ = try await web.evaluateJavaScript("document.body.innerHTML = '<button>Confirm</button>'")
    let visible = await QQConsentController.hasContent(web)
    XCTAssertTrue(visible)
  }

  func testQQWebRecoveryControls() throws {
    let prompt = QQConsentController()
    let web = try XCTUnwrap(prompt.view as? WKWebView)
    let panel = try XCTUnwrap(web.subviews.first { $0.accessibilityIdentifier == "qqConsentUnavailable" } as? UIStackView)
    XCTAssertTrue(panel.isHidden)
    let buttons = panel.arrangedSubviews.compactMap { $0 as? UIButton }
    XCTAssertEqual(buttons.map { $0.currentTitle }, ["重新加载", "退出本次授权"])
    XCTAssertTrue(buttons.allSatisfy { $0.allControlEvents.contains(.touchUpInside) })
  }

  func testQQWebConsent() async throws {
    let service = QQAccountService()
    let jar = try XCTUnwrap(URLSessionConfiguration.ephemeral.httpCookieStorage)
    let endpoint = try XCTUnwrap(URL(string: "https://graph.qq.com/oauth2.0/authorize"))
    func response(_ suffix: String) throws -> HTTPURLResponse {
      try XCTUnwrap(HTTPURLResponse(url: endpoint, statusCode: 302, httpVersion: nil,
        headerFields: ["Location":"https://graph.qq.com/oauth2.0/show" + suffix]))
    }
    var opened = 0
    service.presentConsent = { page, _ in
      opened += 1
      XCTAssertTrue(QQConsentController.allowed(page))
      let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems
      XCTAssertEqual(items?.first(where: { $0.name == "state" })?.value, "active")
      XCTAssertEqual(items?.first(where: { $0.name == "scope" })?.value, "get_user_info")
      return URL(string: "https://y.qq.com/portal/wx_redirect.html?code=abc&state=active")!
    }
    let code = try await service.resolveAuthorization(response(""), state: "active", jar: jar)
    XCTAssertEqual(code, "abc")
    for bad in ["?client_id=1", "?state=wrong", "?redirect_uri=https://example.org", "?scope=other"] {
      do {
        _ = try await service.resolveAuthorization(response(bad), state: "active", jar: jar)
        XCTFail("Invalid consent page opened")
      } catch QQAccountService.Failure.graphError {}
    }
    XCTAssertEqual(opened, 1)
    XCTAssertFalse(QQConsentController.allowed(URL(string: "https://graph.qq.com.example.org/")!))
    service.presentConsent = { _, _ in throw QQAccountService.Failure.rejected }
    do {
      _ = try await service.resolveAuthorization(response(""), state: "active", jar: jar)
      XCTFail("Cancelled consent succeeded")
    } catch QQAccountService.Failure.rejected {}
    service.presentConsent = { _, _ in URL(string: "https://y.qq.com/portal/wx_redirect.html?state=old&code=demo")! }
    do {
      _ = try await service.resolveAuthorization(response(""), state: "active", jar: jar)
      XCTFail("Old callback accepted")
    } catch QQAccountService.Failure.mismatchedState {}
  }

  func testQQPollTimeoutKeepsChallengeActive() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [QQLoginStub.self]
    let service = QQAccountService(configuration: config)
    for method in QQLoginMethod.allCases {
      let progress = try await service.poll(.init(method: method, image: Data(), identifier: "demo"))
      XCTAssertEqual(progress, .waiting)
    }
  }

  func testQQCompatibleAuthorization() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [QQLoginStub.self]
    config.httpAdditionalHeaders = ["X-Test-Mode":"compat"]
    let service = QQAccountService(configuration: config, includeAppFriends: true)
    var stages: [String] = []
    service.stage = { stages.append($0) }
    try await service.prepareQQ()
    _ = try await service.exchange("https://example.invalid/?uin=123&ptsigx=demo", method: .qq)
    XCTAssertEqual(stages, ["session", "preflight", "ticket", "authorize", "exchange"])
  }

  func testQQAndWXExchangeThroughRestore() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [QQLoginStub.self]
    let service = QQAccountService(configuration: config)
    let store = SessionStore(service: UUID().uuidString)
    defer { try? store.remove(.qq) }
    for method in QQLoginMethod.allCases {
      let payload = method == .qq ? "https://example.invalid/?uin=123&ptsigx=demo" : "demo"
      if method == .qq { try await service.prepareQQ() }
      let data = try await service.exchange(payload, method: method)
      XCTAssertEqual(try JSONDecoder().decode(QQSession.self, from: data).method, method)
      let first = MusicAccounts(store: store)
      try await first.connect(data, using: service)
      XCTAssertEqual(first.verified[.qq]?.membership, "超级会员")
      let fresh = MusicAccounts(store: store)
      await fresh.restoreQQ(using: service)
      XCTAssertEqual(fresh.verified[.qq]?.nickname, "测试账号")
      try fresh.disconnect(.qq)
      XCTAssertTrue(try store.read(.qq) == nil)
    }
  }
}

extension MusicServiceTests {
  func testQQSearchMetadataAndPaging() throws {
    let row: [String: Any] = ["mid":"T1", "title":"雨", "singer":[["name":"歌手"]],
                              "file":["media_mid":"M1","size_flac":100], "interval":180]
    let page = try QQCatalog.parsePage(["body":["item_song":[row,row]], "meta":["sum":41,"nextpage":2]], offset:0)
    XCTAssertEqual(page.songs.count, 1)
    XCTAssertEqual(page.cursor, 20)
    XCTAssertTrue(page.more)
    let hit = try XCTUnwrap(page.songs.first)
    XCTAssertEqual(hit.id.platform, .qq)
    XCTAssertEqual(hit.qqMediaMID, "M1")
    XCTAssertEqual(hit.maxLevel, "lossless")
    XCTAssertEqual(hit.durationMS, 180000)
    XCTAssertThrowsError(try QQCatalog.parsePage(["body":["item_song":[["mid":""]]]], offset:0))
  }

  func testQQQualityFallsBackToAuthorizedFile() throws {
    let id = TrackID(platform:.qq, origin:.online, rawID:"T1")
    let choices = QQCatalog.files("M1", levels:QualityPolicy.ladder(from:"auto"))
    XCTAssertEqual(choices.map { $0.1 }, ["F000M1.flac","M800M1.mp3","M500M1.mp3"])
    let rows: [[String:Any]] = [
      ["songmid":"T1","filename":"F000M1.flac","result":104003,"purl":""],
      ["songmid":"T1","filename":"M500M1.mp3","result":0,"purl":"M500M1.mp3?test=1"],
      ["songmid":"T1","filename":"M800M1.mp3","result":0,"purl":"M800M1.mp3?test=1"]
    ]
    let media = try QQCatalog.resource(["midurlinfo":rows, "sip":["http://test.stream.qqmusic.qq.com/"]], id:id, choices:choices)
    XCTAssertEqual(media.level,"exhigh")
    XCTAssertEqual(media.bitrate,320000)
    XCTAssertEqual(media.url.scheme,"https")
    XCTAssertEqual(media.url.host,"test.stream.qqmusic.qq.com")
    XCTAssertThrowsError(try QQCatalog.resource(["midurlinfo":[rows[0]]], id:id, choices:choices))
    var bad = rows[2]
    bad["purl"] = "https://other.invalid/M800M1.mp3"
    XCTAssertThrowsError(try QQCatalog.resource(["midurlinfo":[bad]], id:id, choices:choices))
  }

  func testQQRequiresOwnLogin() async throws {
    let catalog = QQCatalog(login: { nil })
    do {
      _ = try await catalog.playback(for:.init(platform:.qq,origin:.online,rawID:"T1"), levels:["standard"])
      XCTFail("Unexpected playback")
    } catch QQCatalog.PlaybackFailure.loginRequired {}
    XCTAssertTrue(StreamDeck.describe(QQCatalog.PlaybackFailure.loginRequired).contains("QQ"))
  }
}

extension MusicServiceTests {
  func testQQCollections() throws {
    let rows: [[String:Any]] = [["tid":12,"dirId":201,"dirName":"喜欢"], ["tid":"23","dirName":"测试"]]
    let own = try QQCatalog.libraryPage(.created, ["v_playlist":rows], offset:0, size:2)
    XCTAssertEqual(own.items.map(\.id), [.playlist(23)])
    XCTAssertNil(own.next)
    let saved = try QQCatalog.libraryPage(.saved, ["v_list":rows,"hasmore":1], offset:30, size:30)
    XCTAssertEqual(saved.next,32)
    let albums = try QQCatalog.libraryPage(.albums, ["v_list":[["albumMID":"AB1","albumName":"专辑"]]], offset:0, size:30)
    XCTAssertEqual(albums.items.first?.id,.album("AB1"))
    let artists = try QQCatalog.libraryPage(.singers, ["List":[["MID":"CD1","Name":"歌手"]]], offset:0, size:30)
    XCTAssertEqual(artists.items.first?.id,.singer("CD1"))
  }

  func testQQFavoriteSongIdentity() throws {
    let song: [String:Any] = ["mid":"qq1","id":45,"type":1,"title":"示例","singer":[["name":"歌手"]]]
    let liked = try QQCatalog.libraryPage(.liked, ["songlist":[song,song],"total_song_num":3], offset:0, size:30)
    XCTAssertEqual(liked.tracks.count,1)
    XCTAssertEqual(liked.next,2)
    let track = try XCTUnwrap(liked.tracks.first)
    let params = try QQCatalog.favoriteParams(track)
    XCTAssertEqual(params["dirId"] as? Int,201)
    XCTAssertEqual(params["v_songInfo"] as? [[String:Int]], [["songId":45,"songType":0]])
    let detail = try QQCatalog.libraryPage(.album("abc"),["songList":[["songInfo":song]]],offset:0,size:30)
    XCTAssertEqual(detail.tracks.first?.id,track.id)
    let daily = try QQCatalog.libraryPage(.daily,["tracks":[song]],offset:0,size:1)
    XCTAssertNil(daily.next)
    XCTAssertEqual(daily.tracks.first?.id,track.id)
  }

  func testQQLibraryErrors() async throws {
    for body: [String:Any] in [[:], ["hide":true,"v_list":[]], ["retCode":1], ["v_list":[],"hasmore":1]] {
      XCTAssertThrowsError(try QQCatalog.libraryPage(.saved,body,offset:0,size:30))
    }
    let guest = QQCatalog()
    do { _ = try await guest.library(.liked); XCTFail() } catch QQCatalog.PlaybackFailure.loginRequired {}
    let legacy = QQCatalog(login:{ QQSession(method:.qq,user:"1",key:"sample") })
    do { _ = try await legacy.library(.albums); XCTFail() } catch QQCatalog.LibraryIssue.identity {}
  }
}

extension MusicServiceTests {
  private func recording(_ platform: MusicPlatform, title: String = "十年", artist: String = "陈奕迅",
                         duration: Int = 205000, isrc: String? = nil) -> MusicStudio.MusicTrack {
    .init(id:.init(platform:platform,origin:.online,rawID:"123"),title:title,artist:artist,
          album:"黑白灰",artwork:nil,durationMS:duration,isrc:isrc)
  }

  func testUnifiedRecordingIdentity() {
    let cloud = recording(.cloud)
    let qq = recording(.qq, title:"十 年", duration:206000)
    let matches = UnifiedSearch.matches([cloud,qq,qq],term:"十年")
    XCTAssertEqual(matches.count,1)
    XCTAssertEqual(matches.first?.alternate?.id,cloud.id)
    for other in [recording(.qq,title:"十年 (Live)"),recording(.qq,title:"十年（伴奏）"),
                  recording(.qq,artist:"翻唱者"),recording(.qq,duration:220000),cloud] {
      XCTAssertFalse(UnifiedSearch.sameRecording(cloud,other))
    }
    XCTAssertFalse(UnifiedSearch.sameRecording(recording(.cloud,isrc:"A"),recording(.qq,isrc:"B")))
    var live = qq
    live.aliases = ["演唱会版"]
    XCTAssertFalse(UnifiedSearch.sameRecording(cloud,live))
  }

  func testUnifiedPreferenceAndMetadata() {
    var cloud = recording(.cloud)
    var qq = recording(.qq)
    qq.qqSongID = 127
    qq.qqMediaMID = "mid"
    qq.qqType = 1
    qq.maxLevel = "lossless"
    let merged = recording(.qq).merged(over:qq)
    XCTAssertEqual(merged.qqSongID,127)
    XCTAssertEqual(merged.qqMediaMID,"mid")
    XCTAssertEqual(merged.qqType,1)
    func rank(_ song: MusicStudio.MusicTrack, _ member: Bool) -> Int {
      UnifiedSearch.preference(song,qqSignedIn:member,qqVIP:member,cloudVIP:false)
    }
    XCTAssertGreaterThan(rank(cloud,false),rank(qq,false))
    XCTAssertGreaterThan(rank(qq,true),rank(cloud,true))
    cloud.unplayable = "不可用"
    XCTAssertGreaterThan(rank(qq,true),rank(cloud,true))
  }
}

extension MusicServiceTests {
  func testQQCacheUsesDeliveredFormatSize() throws {
    let id = TrackID(platform:.qq,origin:.online,rawID:"AB")
    let choices = QQCatalog.files("AB",levels:["lossless","standard"])
    let row: [String:Any] = ["filename":"M500AB.mp3","songmid":"AB","result":0,"purl":"M500AB.mp3"]
    let resource = try QQCatalog.resource(["midurlinfo":[row]],id:id,choices:choices,
                                          sizes:["lossless":40000000,"standard":4000000])
    XCTAssertEqual(resource.size,4000000)
    XCTAssertEqual(resource.level,"standard")
    let loader = ListeningLoader(resource, owner:"qq.test",track:id.storageKey)
    XCTAssertNotNil(loader)
    loader?.cancel()
  }

  func testQQDownloadRejectsPaymentAndMissingRights() throws {
    let id = TrackID(platform:.qq,origin:.online,rawID:"ABC")
    var row: [String:Any] = ["mid":"ABC","title":"Example","singer":[["name":"Singer"]],
                             "file":["size_128mp3":6000000],"pay":["pay_down":0,"pay_play":0,"pay_month":0]]
    func levels() throws -> [String] {
      try QQCatalog.downloadLevels(row,id:id,requested:["lossless","exhigh","standard"])
    }
    XCTAssertThrowsError(try levels())
    row["action"] = ["switch":1,"msgid":23,"msgdown":0]
    XCTAssertThrowsError(try levels())
    row["action"] = ["switch":15,"msgid":0,"msgdown":0]
    XCTAssertThrowsError(try levels())
    row["action"] = ["switch":255,"msgid":0,"msgdown":0]
    XCTAssertEqual(try levels(),["standard"])
    row["pay"] = ["pay_down":1,"pay_play":0,"pay_month":0]
    XCTAssertThrowsError(try levels())
  }
}

extension MusicServiceTests {
  func testQQSavedOfflineOwnerDoesNotAuthorizeStreaming() throws {
    let store = SessionStore(service: UUID().uuidString)
    defer { try? store.remove(.qq) }
    let accounts = MusicAccounts(store:store)
    let session = QQSession(method:.wechat,user:"301",key:"sample")
    try store.save(JSONEncoder().encode(session),for:.qq)
    XCTAssertEqual(accounts.savedQQOwner(),"301")
    XCTAssertNil(accounts.qqSession)
    XCTAssertNil(accounts.verified[.qq])
    try accounts.disconnect(.qq)
    XCTAssertNil(accounts.savedQQOwner())
  }
}
