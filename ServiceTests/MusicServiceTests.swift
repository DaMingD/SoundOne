import SwiftUI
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
            let rpc = json["req_0"] as? [String:Any] else { return fail() }
      if let comm = json["comm"] as? [String:Any], comm["tmeLoginMethod"] as? Int == 3 {
        guard url.query == nil, cookie.isEmpty, request.httpMethod == "POST",
              rpc["module"] as? String == "music.login.LoginServer",
              let params = rpc["param"] as? [String:Any], params["phoneNo"] as? String == "10000000000" else { return fail() }
        if rpc["method"] as? String == "SendPhoneAuthCode", params["areaCode"] as? String == "86" {
          body = #"{"code":0,"req_0":{"code":0,"data":{}}}"#
        } else if rpc["method"] as? String == "Login", comm["tmeLoginType"] as? Int == 0,
                  params["code"] as? String == "001234", params["loginMode"] as? Int == 1 {
          body = #"{"code":0,"req_0":{"code":0,"data":{"musicid":123,"musickey":"sample","encryptUin":"enc","loginType":1}}}"#
        } else { return fail() }
        break
      }
      guard let comm = json["comm"] as? [String:String] else { return fail() }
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
    XCTAssertThrowsError(try QQCatalog.favoriteParams(track,metadata:["dirinfo":["id":0,"title":"喜欢"]]))
    let params = try QQCatalog.favoriteParams(track,metadata:["dirinfo":["id":"12345678901","title":"喜欢"]])
    XCTAssertEqual(params["tid"] as? Int,12345678901)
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

  func testArtistMatchingAndAvailability() {
    var artist = CloudArtist(id:1,name:"南拳妈妈")
    artist.alias = ["Nan Quan Mama"]
    let match = QQPage.Item.artist("band","Nan Quan Mama")
    XCTAssertEqual(ArtistCatalog.match(artist,[match]),match.id)
    XCTAssertNil(ArtistCatalog.match(artist,[.artist("cover","南拳妈妈翻唱")]))
    XCTAssertNil(ArtistCatalog.match(artist,[match,.artist("other","Nan Quan Mama")]))
    var blocked = recording(.cloud)
    blocked.unplayable = "不可播"
    let qq = recording(.qq)
    let groups = UnifiedSearch.grouped(ArtistCatalog.merge([blocked],[qq,recording(.qq,title:"十年 Live")]))
    XCTAssertEqual(groups.first?.alternate?.id,qq.id)
    for loggedIn in [false,true] {
      XCTAssertGreaterThan(UnifiedSearch.preference(qq,qqSignedIn:loggedIn,qqVIP:false,cloudVIP:false),
                           UnifiedSearch.preference(blocked,qqSignedIn:loggedIn,qqVIP:false,cloudVIP:true))
    }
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

extension MusicServiceTests {
  func testQQPhoneLoginWithStub() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [QQLoginStub.self]
    let service = QQAccountService(configuration:config)
    let sent = try await service.phone("10000000000",code:nil)
    XCTAssertNil(sent)
    let result = try await service.phone("10000000000",code:"001234")
    let bytes = try XCTUnwrap(result)
    let session = try JSONDecoder().decode(QQSession.self,from:bytes)
    XCTAssertEqual(session.phoneLoginType,1)
    XCTAssertEqual(session.encryptedUser,"enc")
    XCTAssertFalse(String(decoding:bytes,as:UTF8.self).contains("001234"))
    let store = SessionStore(service:UUID().uuidString)
    defer { try? store.remove(.qq) }
    let accounts = MusicAccounts(store:store)
    try await accounts.connect(bytes,using:service)
    XCTAssertEqual(accounts.verified[.qq]?.nickname,"测试账号")
    XCTAssertEqual(accounts.verified[.qq]?.membership,"超级会员")
  }

  func testQQSMSFailures() {
    XCTAssertFalse(QQAccountService.validPhone("1234"))
    XCTAssertThrowsError(try QQAccountService.phoneReply(Data(#"{"code":0,"req_0":{"code":100001}}"#.utf8))) {
      guard case QQAccountService.SMSFailure.limited = $0 else { return XCTFail() }
    }
    for host in ["captcha.qq.com","captcha.qq.com.example.org"] {
      let data = Data("{\"code\":0,\"req_0\":{\"code\":20276,\"data\":{\"securityURL\":\"https://\(host)/\"}}}".utf8)
      XCTAssertThrowsError(try QQAccountService.phoneReply(data)) {
        if case QQAccountService.SMSFailure.challenge = $0 { XCTAssertEqual(host,"captcha.qq.com") }
        else { XCTAssertNotEqual(host,"captcha.qq.com") }
      }
    }
  }

  func testQQCollectionPagingAndComments() throws {
    let row = ["singerMid":"Test","singerName":"歌手"]
    var page = try QQCatalog.collectionResults(["body":["singer":[row,row]],"meta":["sum":22]],kind:1,offset:0)
    XCTAssertEqual(page.qqItems.count,1)
    XCTAssertEqual(page.qqItems.first?.id,.singer("Test"))
    XCTAssertTrue(page.more)
    let more = try QQCatalog.collectionResults(["body":["singer":[row,["mid":"T2","name":"乙"]]]],kind:1,offset:20)
    CloudService.merge(&page,more)
    XCTAssertEqual(page.count,2)
    XCTAssertFalse(page.more)
    let comment = ["CmId":"1","Nick":"甲","Content":"测试","SeqNo":"abc"]
    let list = try QQCommentPage(["CommentList":["Comments":[comment,comment],"HasMore":1,"Total":5]])
    XCTAssertEqual(list.items.count,1)
    XCTAssertEqual(list.next,"abc")
    XCTAssertThrowsError(try QQCommentPage([:]))
  }
}

extension MusicServiceTests {
  func testQQUnifiedFavoritesAndStalePages() async {
    let state = QQLibraryState()
    let cloud = recording(.cloud)
    let qq = recording(.qq)
    let second = MusicStudio.MusicTrack(id:.init(platform:.qq,origin:.online,rawID:"otherQQ"),
      title:"乙",artist:"乙",album:nil,artwork:nil,durationMS:nil,isrc:nil)
    await state.sync(.liked,force:true) { offset in
      offset == 0 ? QQPage(tracks:[qq],next:1) : QQPage(tracks:[qq,second])
    }
    XCTAssertEqual(state.favorites.count,2)
    let mixed = Player.interleave(OnlineCatalog.shared.songs(for:[cloud]),state.favorites)
    XCTAssertEqual(mixed.map(\.platform),[.cloud,.qq,.qq])
    await state.sync(.liked,force:true) { _ in
      state.revision += 1
      return QQPage()
    }
    XCTAssertEqual(state.favorites.count,2)
    await state.sync(.liked,force:true) { _ in throw URLError(.timedOut) }
    XCTAssertTrue(state.errors.contains(.liked))
    XCTAssertEqual(state.favorites.count,2)
    await state.sync(.liked,force:false) { _ in QQPage() }
    XCTAssertTrue(state.favorites.isEmpty)
    XCTAssertTrue(state.errors.isEmpty)
  }

  func testQQCollectionIndexDropsRemovedPlaylist() async {
    let state = QQLibraryState()
    let item = QQPage.Item(id:.playlist(20), name:"测试")
    await state.sync(.saved,force:true) { _ in QQPage(items:[item]) }
    await state.sync(item.id,force:true) { _ in QQPage(tracks:[self.recording(.qq)]) }
    XCTAssertEqual(state.indexSongs.count,1)
    await state.sync(.saved,force:true) { _ in QQPage() }
    XCTAssertTrue(state.indexed.isEmpty)
    XCTAssertTrue(state.indexSongs.isEmpty)
  }
}

extension MusicServiceTests {
  func testQQProfileWithVerifiedFixture() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [QQLoginStub.self]
    let service = QQAccountService(configuration:config)
    let store = SessionStore(service:UUID().uuidString)
    defer { try? store.remove(.qq) }
    let accounts = MusicAccounts(store:store)
    let session = QQSession(method:.qq,user:"123",key:"sample")
    try await accounts.connect(JSONEncoder().encode(session),using:service)
    let player = Player()
    let state = player.qqLibrary
    for section in [QQSection.created,.saved,.singers,.albums,.liked] { state.collections[section] = [] }
    state.favorites = OnlineCatalog.shared.songs(for:[recording(.qq)])
    let host = UIHostingController(rootView: QQAccountSheet().environment(accounts).environment(player))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene:scene)
    window.rootViewController = host
    window.isHidden = false
    defer { window.isHidden = true }
    try await Task.sleep(for:.milliseconds(500))
    let view = try XCTUnwrap(host.view)
    let image = UIGraphicsImageRenderer(bounds:view.bounds).image { _ in
      view.drawHierarchy(in:view.bounds,afterScreenUpdates:true)
    }
    let screenshot = XCTAttachment(image:image)
    screenshot.name = "QQProfile"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    XCTAssertEqual(player.likedSongs.filter { $0.platform == .qq }.count,1)
    player.sessionChanged(for:.qq)
    XCTAssertTrue(player.qqLibrary.favorites.isEmpty)
    XCTAssertTrue(player.qqLibrary.collections.isEmpty)
  }
}

extension MusicServiceTests {
  func testQQDetailIdentifiersAndAlbumOrder() throws {
    let row: [String:Any] = ["mid":"001A","title":"测试","album":["mid":"0123","name":"专辑"],
      "singer":[["mid":"00A","name":"甲"],["mid":"00B","name":"乙"]],"index_cd":0,"index_album":1]
    let song = try XCTUnwrap(QQCatalog.track(row))
    XCTAssertNil(song.albumID)
    XCTAssertEqual(song.artists?.compactMap(\.qqMID),["00A","00B"])
    let copy = try JSONDecoder().decode(MusicStudio.MusicTrack.self,from:JSONEncoder().encode(song))
    XCTAssertEqual(copy.qqAlbumMID,"0123")
    var second = copy
    second.trackNumber = 2
    XCTAssertTrue(TransitionSettings.continuesAlbum(song,second))
    second.qqAlbumMID = "123"
    XCTAssertFalse(TransitionSettings.continuesAlbum(song,second))
    XCTAssertThrowsError(try QQProfileInfo.parse(.album("0123"),["basicInfo":["albumMid":"123"]]))
    XCTAssertThrowsError(try QQProfileInfo.parse(.singer("00A"),["singer_list":[["basic_info":["singer_mid":"00B"]]]]))
  }
}

extension MusicServiceTests {
  func testQQAlbumSortsAcrossPagesAndDiscs() async throws {
    func track(_ mid:String,_ disc:Int,_ number:Int) -> MusicStudio.MusicTrack {
      .init(id:.init(platform:.qq,origin:.online,rawID:mid),title:mid,artist:"甲",album:"测试",artwork:nil,
            durationMS:nil,isrc:nil,trackNumber:number,disc:String(disc),qqAlbumMID:"Album")
    }
    let result = try await QQCatalog.completeAlbum { offset in
      if offset == 0 { return QQPage(tracks:[track("c",2,1),track("b",1,2)],next:2) }
      XCTAssertEqual(offset,2)
      return QQPage(tracks:[track("a",1,1),track("b",1,2)])
    }
    XCTAssertEqual(result.tracks.map(\.title),["a","b","c"])
    XCTAssertNil(result.next)
  }
}

extension MusicServiceTests {
  func testQQDiscussionWritesAndPreviews() throws {
    let target = QQDiscussion.playlist(9584942144)
    let fields = try target.payload(text:"  你好\n",reply:"parent")
    XCTAssertEqual(fields["BizType"] as? Int,3)
    XCTAssertEqual(fields["BizId"] as? String,"9584942144")
    XCTAssertEqual(fields["Content"] as? String,"你好")
    XCTAssertEqual(fields["RepliedCmId"] as? String,"parent")
    XCTAssertNil(try QQDiscussion.song(1).payload(text:"好",reply:nil)["RepliedCmId"])
    XCTAssertThrowsError(try target.payload(text:"  ",reply:nil))
    XCTAssertFalse(QQDiscussion.accepted(["SubCode":0]))
    XCTAssertFalse(QQDiscussion.accepted(["SubCode":1,"AddedCmId":"42"]))
    XCTAssertTrue(QQDiscussion.accepted(["SubCode":0,"AddedCmId":"42"]))
    let child = ["CmId":"kid","Content":"回复"]
    let row:[String:Any] = ["CmId":"parent","Content":"评论","SubComments":[child,child]]
    let list = try QQCommentPage(["CommentList":["Comments":[row]]])
    XCTAssertEqual(list.items.first?.preview.map(\.id),["kid"])
  }

  @MainActor func testQQPlaylistFavoriteAndDelayedSync() async throws {
    let body:[String:Any] = ["dirinfo":["id":"42","title":"测试","creator":["nick":"作者"],"songnum":3]]
    let info = try QQPlaylistInfo(tid:42,body:body)
    XCTAssertEqual(info.author,"作者")
    XCTAssertEqual(info.total,3)
    XCTAssertThrowsError(try QQPlaylistInfo(tid:43,body:body))
    XCTAssertTrue(QQPlaylistInfo.confirmed(["result":0],tid:42))
    XCTAssertFalse(QQPlaylistInfo.confirmed(["result":0,"v_failedPlaylistId":["42"]],tid:42))
    XCTAssertFalse(QQPlaylistInfo.confirmed(["result":0,"v_failedPlaylistId":[42]],tid:42))
    let state = QQLibraryState()
    let item = QQPage.Item(id:.playlist(42),name:info.title)
    await state.sync(.saved,force:true) { _ in
      state.applyPlaylist(item,saved:true)
      return QQPage()
    }
    XCTAssertEqual(state.indexSources.map(\.id),[item.id])
    state.indexed[item.id] = []
    state.applyPlaylist(item,saved:false)
    XCTAssertNil(state.indexed[item.id])
    XCTAssertTrue(state.indexSources.isEmpty)
  }

  @MainActor func testQQRoamingSourceAndOrder() {
    let qq = RadioSelection.qq, mixed = RadioSelection.mixed
    XCTAssertEqual(RadioSelection.resolve(RadioSelection.automatic,cloud:true,qq:true),mixed)
    XCTAssertEqual(RadioSelection.resolve(RadioSelection.automatic,cloud:false,qq:true),qq)
    XCTAssertEqual(RadioSelection.resolve(RadioSelection.automatic,cloud:true,qq:false),0)
    XCTAssertEqual(RadioSelection.resolve(RadioSelection.automatic,cloud:false,qq:false),0)
    XCTAssertEqual(RadioSelection.resolve(0,cloud:true,qq:true),0)
    XCTAssertEqual(RadioSelection.resolve(0,cloud:false,qq:true),qq)
    XCTAssertEqual(RadioSelection.resolve(mixed,cloud:true,qq:false),0)
    XCTAssertEqual(RadioSelection.resolve(mixed,cloud:true,qq:true),mixed)
    let songs = (1...4).map { Song(id: -$0,title:"歌",artist:"艺人",platform:.qq) }
    let batch = RadioSelection.fresh(songs + songs,excluding:[-3],recent:[-1])
    XCTAssertEqual(batch.map(\.id),[-2,-4,-1])
    XCTAssertEqual(Player.interleave([songs[2]],batch).map(\.id),[-3,-2,-4,-1])
  }
}

extension MusicServiceTests {
  func testDailyGroupingKeepsRankingAndVersions() {
    let net = recording(.cloud)
    var qq = recording(.qq)
    qq.artists = [.init(id:nil,name:"陈奕迅",qqMID:"abc")]
    qq.qqAlbumMID = "xyz"
    let groups = UnifiedSearch.grouped([net,qq,net])
    XCTAssertEqual(groups.count,1)
    XCTAssertEqual(groups.first?.primary.id,net.id)
    XCTAssertEqual(groups.first?.alternate?.id,qq.id)
    qq.aliases = ["现场"]
    XCTAssertEqual(UnifiedSearch.grouped([net,qq]).count,2)
    let related = UnifiedSearch.related([qq,net,qq],term:"陈奕迅")
    XCTAssertEqual(related.artists.map(\.id),[.singer("abc")])
    XCTAssertEqual(related.albums.map(\.id),[.album("xyz")])
  }

  func testDailyRefreshRetainsGoodPageOnFailure() async {
    let state = QQLibraryState()
    let song = recording(.qq)
    await state.refreshDaily(force:false) { QQPage(tracks:[song]) }
    XCTAssertEqual(state.dailySongs.first?.remote?.id,song.id)
    await state.refreshDaily(force:false) { XCTFail("重复加载"); return QQPage() }
    await state.refreshDaily(force:true) { throw QQCatalog.Failure.http(503) }
    XCTAssertTrue(state.dailyFailed)
    XCTAssertEqual(state.dailySongs.count,1)
    await state.refreshDaily(force:false) { QQPage(tracks:[song]) }
    XCTAssertFalse(state.dailyFailed)
    XCTAssertFalse(state.refreshingDaily)
  }

  func testQQSearchCacheSeparatesAccountsAndCategories() async {
    let results = SearchResults()
    var calls = 0
    func load(_ category:String, _ owner:String, _ retry:Int = 0) async {
      await results.load(.init(term:"十年",category:category,owner:owner,retry:retry)) {
        calls += 1
        return .init(songs:[self.recording(category == "综合" ? .cloud : .qq)],more:false)
      }
    }
    await load("QQ 音乐","a")
    await load("综合","a")
    await load("QQ 音乐","a")
    XCTAssertEqual(calls,2)
    XCTAssertEqual(results.songs.first?.platform,.qq)
    await load("QQ 音乐","b")
    await load("QQ 音乐","b",1)
    XCTAssertEqual(calls,4)
  }

  func testQQCoverSizing() throws {
    let url = try XCTUnwrap(URL(string:"https://y.gtimg.cn/music/photo_new/T002R500x500M000abc.jpg"))
    XCTAssertEqual(OnlineCatalog.qqThumbnail(url,size:160)?.lastPathComponent,"T002R150x150M000abc.jpg")
    XCTAssertNil(OnlineCatalog.qqThumbnail(url,size:600))
    XCTAssertNil(OnlineCatalog.qqThumbnail(URL(string:"https://p1.music.126.net/music/photo_new/T002R500x500M000abc.jpg")!,size:160))
  }

  func testQQConcurrentPlaybackAndCoverDetails() async throws {
    actor Calls {
      var count = 0
      func add() { count += 1 }
    }
    let calls = Calls()
    let cache = QQTrackDetails()
    let track = recording(.qq)
    let fetch: @Sendable () async throws -> MusicStudio.MusicTrack = {
      await calls.add()
      try await Task.sleep(for:.milliseconds(40))
      return track
    }
    async let audio = cache.value(track.id,fetch:fetch)
    async let image = cache.value(track.id,fetch:fetch)
    let (a,b) = try await (audio,image)
    XCTAssertEqual(a,b)
    _ = try await cache.value(track.id,fetch:fetch)
    let count = await calls.count
    XCTAssertEqual(count,1)
  }
}

extension MusicServiceTests {
  func testMixedFavoritesKeepSourceAndFilter() {
    let net = Song(id:-71,title:"十年",artist:"陈奕迅",platform:.cloud)
    let qq = Song(id:-72,title:"十年",artist:"陈奕迅",platform:.qq)
    let other = Song(id:-73,title:"海阔天空",artist:"Beyond",platform:.cloud)
    XCTAssertEqual(LibrarySongs.favorites([net,other],[qq],source:nil,query:"").map(\.id),[-71,-72,-73])
    XCTAssertEqual(LibrarySongs.favorites([net,other],[qq],source:.qq,query:"陈奕迅").map(\.id),[-72])
    XCTAssertEqual(LibrarySongs.favorites([net,other],[qq],source:.cloud,query:" beyond ").map(\.id),[-73])
  }

  func testQQPlaylistOwnershipAndValidation() throws {
    let rows = [["tid":"5","dirId":"201","dirName":"心形"],["tid":"6","dirId":"9","dirName":"自建"]]
    let own = try QQCatalog.libraryPage(.created,["v_playlist":rows],offset:0,size:30)
    XCTAssertEqual(own.items.map(\.directory),[9])
    let saved = try QQCatalog.libraryPage(.saved,["v_list":rows],offset:0,size:30)
    XCTAssertNil(saved.items.last?.directory)
    var track = recording(.qq)
    track.qqType = 1
    track.qqSongID = 45
    XCTAssertThrowsError(try QQCatalog.playlistParams([track],item:saved.items[1]))
    XCTAssertThrowsError(try QQCatalog.playlistParams([track,recording(.cloud)],item:own.items[0]))
    XCTAssertThrowsError(try QQCatalog.createdPlaylist(["retCode":0,"result":rows[0]]))
    XCTAssertThrowsError(try QQCatalog.createdPlaylist(["retCode":1,"result":rows[1]]))
  }

  func testQQPlaylistStaleRefreshDoesNotUndoEdit() async {
    let state = QQLibraryState()
    let old = QQPage.Item(id:.playlist(1),name:"旧",directory:3)
    let new = QQPage.Item(id:.playlist(2),name:"新",directory:4)
    await state.sync(.created,force:true) { _ in
      state.didCreate(new)
      return QQPage(items:[old])
    }
    XCTAssertEqual(state.indexSources.map(\.name),["新","旧"])
    await state.sync(old.id,force:true) { _ in
      state.invalidatePlaylist(old.id)
      return QQPage(tracks:[self.recording(.qq)])
    }
    XCTAssertNil(state.indexed[old.id])
  }

  #if DEBUG
  func testFavoriteLocalFallbackPersistsOnlyForOwner() async throws {
    let suite = "local.likes." + UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName:suite))
    defer { prefs.removePersistentDomain(forName:suite) }
    let track = recording(.qq)
    let song = try XCTUnwrap(OnlineCatalog.shared.song(for:track))
    let first = QQLibraryState(owner:"1",prefs:prefs)
    first.applyFavorite(track,song:song,desired:true,localOnly:true)
    let state = QQLibraryState(owner:"1",prefs:prefs)
    XCTAssertTrue(state.liked.contains(track.id))
    XCTAssertEqual(state.favorites,[song])
    XCTAssertTrue(QQLibraryState(owner:"2",prefs:prefs).favorites.isEmpty)
    await state.sync(.liked,force:true) { _ in QQPage() }
    XCTAssertEqual(state.favorites,[song])
    state.applyFavorite(track,song:song,desired:false,localOnly:true)
    XCTAssertEqual(state.localCount,0)
    XCTAssertTrue(QQLibraryState(owner:"1",prefs:prefs).favorites.isEmpty)
    await state.sync(.liked,force:true) { _ in QQPage(tracks:[track]) }
    state.applyFavorite(track,song:song,desired:false,localOnly:true)
    let restored = QQLibraryState(owner:"1",prefs:prefs)
    await restored.sync(.liked,force:true) { _ in QQPage(tracks:[track]) }
    XCTAssertTrue(restored.favorites.isEmpty)
    XCTAssertTrue(restored.hasLocalChange(track.id))
    restored.applyFavorite(track,song:song,desired:true,localOnly:true)
    XCTAssertEqual(restored.favorites,[song])
    XCTAssertEqual(restored.localCount,0)
    restored.applyFavorite(track,song:song,desired:false,localOnly:true)
    await restored.sync(.liked,force:true) { _ in QQPage() }
    XCTAssertEqual(restored.localCount,0)
  }

  func testQQFavoriteConfirmationAndRecovery() async throws {
    var account = QQSession(method:.wechat,user:"51",key:"fixture",encryptedUser:"owner")
    var catalog = QQCatalog(login:{ account })
    let row: [String:Any] = ["mid":"rainTest","id":56,"type":0,"title":"下雨天","singer":[["name":"南拳妈妈"]]]
    let track = try XCTUnwrap(QQCatalog.track(row))
    var methods = [String]()
    var response: [String:Any] = [:]
    var rows = [row]
    var timeout = false
    var change = false
    var total = 1
    catalog.testTransport = { request in
      let json = try XCTUnwrap(try JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? [String:Any])
      let key = json["req_0"] == nil ? "req" : "req_0"
      let req = try XCTUnwrap(json[key] as? [String:Any])
      let name = try XCTUnwrap(req["method"] as? String)
      methods.append(name)
      let params = try XCTUnwrap(req["param"] as? [String:Any])
      var body = response
      if name == "CgiGetDiss" {
        XCTAssertEqual(params["enc_host_uin"] as? String,"owner")
        body = ["dirinfo":["id":9999,"title":"喜欢"],"songlist":rows,"total_song_num":total,"hasmore":false]
      } else {
        XCTAssertEqual(key,"req_0")
        XCTAssertEqual((json["comm"] as? [String:Any])?["tmeLoginType"] as? Int,1)
        XCTAssertEqual(params["tid"] as? Int,9999)
        if timeout { throw URLError(.timedOut) }
        XCTAssertEqual(params["dirId"] as? Int,201)
        XCTAssertEqual(params["v_songInfo"] as? [[String:Int]],[["songId":56,"songType":0]])
      }
      if change { account = QQSession(method:.qq,user:"52",key:"other") }
      return (try JSONSerialization.data(withJSONObject:["code":0,key:["code":0,"data":body]]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    try await catalog.setFavorite(track,liked:true)
    rows = []
    total = 0
    timeout = true
    try await catalog.setFavorite(track,liked:false)
    timeout = false
    XCTAssertEqual(methods,["CgiGetDiss","AddSonglist","CgiGetDiss","CgiGetDiss","DelSonglist","CgiGetDiss"])
    response = ["retCode":"0"]
    try await catalog.setFavorite(track,liked:true)
    XCTAssertEqual(methods.last,"AddSonglist")
    total = 1
    response = ["retCode":80092]
    do { try await catalog.setFavorite(track,liked:false); XCTFail("不完整列表不能证明取消成功") }
    catch QQCatalog.Failure.rejected(80092) {}
    change = true
    do { try await catalog.setFavorite(track,liked:true); XCTFail("账号已切换") }
    catch is CancellationError {}
    XCTAssertEqual(methods.last,"CgiGetDiss")
  }

  func testQQPlaylistWriteTransportAndSwitch() async throws {
    var account = QQSession(method:.wechat,user:"51",key:"fixture")
    var catalog = QQCatalog(login:{ account })
    var methods = [String]()
    var change = false
    catalog.testTransport = { request in
      let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String:Any])
      let req = try XCTUnwrap(json["req"] as? [String:Any])
      let name = try XCTUnwrap(req["method"] as? String)
      methods.append(name)
      let params = try XCTUnwrap(req["param"] as? [String:Any])
      var body: [String:Any] = ["retCode":0]
      if name == "AddPlaylist" {
        XCTAssertEqual(params["dirName"] as? String,"旅途")
        body["result"] = ["tid":9876543210,"dirId":8,"dirName":"旅途"]
      } else {
        XCTAssertEqual(params["tid"] as? Int,9876543210)
        XCTAssertEqual(params["dirId"] as? Int,8)
        XCTAssertEqual(params["v_songInfo"] as? [[String:Int]],[["songId":56,"songType":0]])
      }
      if change { account = QQSession(method:.qq,user:"52",key:"other") }
      return (try JSONSerialization.data(withJSONObject:["code":0,"req":["code":0,"data":body]]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    let list = try await catalog.createList(" 旅途 ")
    let track = try XCTUnwrap(QQCatalog.track(["mid":"testEdit56","id":56,"type":1,"title":"测试","singer":[["name":"歌手"]]]))
    let song = try XCTUnwrap(OnlineCatalog.shared.song(for:track))
    try await catalog.editList(list,songs:[song,song],adding:true)
    try await catalog.editList(list,songs:[song],adding:false)
    XCTAssertEqual(methods,["AddPlaylist","AddSonglist","DelSonglist"])
    change = true
    do {
      _ = try await catalog.createList("旅途")
      XCTFail("账号已切换")
    } catch is CancellationError {}
  }
  #endif
}

extension MusicServiceTests {
  func testQueueSaveUsesOnlyConnectedPlatforms() {
    let net = Song(id:-1,title:"A",artist:"A",platform:.cloud)
    let qq = Song(id:-2,title:"B",artist:"B",platform:.qq)
    XCTAssertEqual(PlaylistTargets.available([qq],cloud:false,qq:true),[.qq])
    XCTAssertTrue(PlaylistTargets.available([qq],cloud:true,qq:false).isEmpty)
    XCTAssertEqual(PlaylistTargets.available([net,qq],cloud:true,qq:true),[.cloud,.qq])
    XCTAssertEqual(PlaylistTargets.available([net,qq],cloud:true,qq:false),[.cloud])
    XCTAssertTrue(PlaylistTargets.available([],cloud:true,qq:true).isEmpty)
  }

  func testPlaylistRollbackRetainsConcurrentSave() async {
    let connection = CloudConnection()
    let a = CloudList(id:1,name:"A")
    let b = CloudList(id:2,name:"B")
    let ok = await connection.updateSaved(a,true) {
      let saved = await connection.updateSaved(b,true) {}
      XCTAssertTrue(saved)
      throw URLError(.notConnectedToInternet)
    }
    XCTAssertFalse(ok)
    XCTAssertEqual(connection.lists.map(\.id),[2])
    let removed = await connection.updateSaved(b,false) {
      _ = await connection.updateSaved(a,true) {}
      throw URLError(.timedOut)
    }
    XCTAssertFalse(removed)
    XCTAssertEqual(connection.lists.map(\.id),[2,1])
  }

  func testPlaylistResponseAfterSignOutIsDiscarded() async {
    let connection = CloudConnection()
    let list = CloudList(id:11,name:"原账号")
    _ = await connection.updateSaved(list,true) {}
    let ok = await connection.updateSaved(list,false) {
      connection.signedOut()
      throw URLError(.cancelled)
    }
    XCTAssertFalse(ok)
    XCTAssertTrue(connection.lists.isEmpty)
    XCTAssertNil(connection.collections.problem)
  }

  func testDailyMixAndFavoritesAfterQQAccountChange() async throws {
    let prefs = try XCTUnwrap(UserDefaults(suiteName:"DualAcceptance." + UUID().uuidString))
    let player = Player(prefs:prefs)
    let owner = MusicAccount(platform:.cloud,userID:"1",nickname:"测试",membership:nil)
    await player.cloud.loadSections(for:owner,from:TestFeeds())
    let state = player.qqLibrary
    await state.refreshDaily(force:false) { QQPage(tracks:[self.recording(.qq)]) }
    state.favorites = state.dailySongs
    state.didCreate(.init(id:.playlist(55),name:"原账号歌单",directory:5))
    XCTAssertEqual(player.dailyMix.map(\.platform),[.cloud,.qq])
    player.sessionChanged(for:.qq)
    XCTAssertEqual(player.dailyMix.map(\.platform),[.cloud])
    XCTAssertTrue(player.qqLibrary.indexSources.isEmpty)
    XCTAssertTrue(player.qqLibrary.favorites.isEmpty)
    XCTAssertEqual(player.cloud.lists.first?.id,12)
  }
}

extension MusicServiceTests {
  func testAutomaticSourceRankingAndManualPin() throws {
    var cloud = recording(.cloud)
    var qq = recording(.qq)
    cloud.maxLevel = "exhigh"
    qq.maxLevel = "hires"
    let pair = [cloud,qq]
    let songs = OnlineCatalog.shared.songs(for:pair)
    func score(_ t: MusicStudio.MusicTrack) -> Int {
      UnifiedSearch.preference(t,qqSignedIn:true,qqVIP:true,cloudVIP:true)
    }
    XCTAssertEqual(UnifiedSearch.selection(pair,manual:nil,score:score)?.id,songs[1].id)
    XCTAssertEqual(UnifiedSearch.selection(pair,manual:nil,score:score)?.alternateID,songs[0].id)
    let pinned = try XCTUnwrap(UnifiedSearch.selection(pair,manual:cloud.id,score:score))
    XCTAssertEqual(pinned,songs[0])
    XCTAssertNil(pinned.alternateID)
    XCTAssertNil(UnifiedSearch.selection([cloud],manual:nil,score:score)?.alternateID)
    XCTAssertGreaterThan(UnifiedSearch.preference(cloud,qqSignedIn:true,qqVIP:true,cloudVIP:false,downloaded:"standard"),score(qq))
    XCTAssertLessThan(UnifiedSearch.preference(qq,qqSignedIn:true,qqVIP:true,cloudVIP:true,coolingDown:true),score(cloud))
    XCTAssertEqual(UnifiedSearch.preference(qq,qqSignedIn:true,qqVIP:true,cloudVIP:true,ceiling:"exhigh"),score(cloud))
    qq.aliases = ["Karaoke"]
    XCTAssertFalse(UnifiedSearch.sameRecording(cloud,qq))
  }
}

extension MusicServiceTests {
  func testArtistFollowBothDirectionsAndAmbiguousWrite() async throws {
    let session = QQSession(method:.wechat,user:"91",key:"fixture")
    var catalog = QQCatalog(login:{session})
    let singer = QQPage.Item.artist("abc123","演唱者")
    let state = QQLibraryState()
    state.collections[.singers] = []
    var writes = [Int]()
    var on = false
    var timeout = false
    var deny = false
    catalog.testTransport = { request in
      let json = try XCTUnwrap(try JSONSerialization.jsonObject(with:XCTUnwrap(request.httpBody)) as? [String:Any])
      let req = try XCTUnwrap(json["req"] as? [String:Any])
      XCTAssertEqual(req["module"] as? String,"Concern.ConcernSystemServer")
      let params = try XCTUnwrap(req["param"] as? [String:Any])
      XCTAssertEqual(params["encrypt_singerid"] as? Int,1)
      let data:[String:Any]
      if req["method"] as? String == "cgi_concern_user_v2" {
        let target = try XCTUnwrap(params["userinfo"] as? [String:Any])
        XCTAssertEqual(target["userid"] as? String,"abc123")
        XCTAssertEqual(target["usertype"] as? Int,1)
        let op = try XCTUnwrap(params["opertype"] as? Int)
        writes.append(op)
        if !deny { on = op == 0 }
        if timeout { throw URLError(.timedOut) }
        data = ["code":deny ? 405 : 0]
      } else {
        XCTAssertEqual(req["method"] as? String,"cgi_qry_concern_status")
        XCTAssertEqual(params["opertype"] as? Int,5)
        data = ["map_singer_status":["abc123":on ? 1 : 0]]
      }
      return (try JSONSerialization.data(withJSONObject:["code":0,"req":["code":0,"data":data]]),
              HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    try await state.setSinger(singer,on:true,catalog:catalog)
    XCTAssertEqual(state.collections[.singers]?.first?.id,singer.id)
    XCTAssertEqual(state.follows(singer.id),true)
    timeout = true
    try await state.setSinger(singer,on:false,catalog:catalog)
    XCTAssertEqual(state.follows(singer.id),false)
    XCTAssertTrue(state.collections[.singers]?.isEmpty == true)
    timeout = false
    deny = true
    do { try await state.setSinger(singer,on:true,catalog:catalog); XCTFail() }
    catch QQCatalog.Failure.rejected(405) {}
    XCTAssertEqual(writes,[0,1,0])
    XCTAssertEqual(state.follows(singer.id),false)
    XCTAssertTrue(state.pendingSingers.isEmpty)
  }

  func testSingerChangeDuringWriteNeverUsesNewAccount() async throws {
    var login = QQSession(method:.qq,user:"91",key:"mock")
    var catalog = QQCatalog(login:{login})
    var calls = 0
    catalog.testTransport = { request in
      calls += 1
      login = QQSession(method:.wechat,user:"92",key:"other")
      return (Data(),HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!)
    }
    do { try await catalog.followSinger("abc123",on:true); XCTFail() } catch is CancellationError {}
    XCTAssertEqual(calls,1)
  }

  func testCloudArtistFollowFailureRestoresListAndExplainsTimeout() async {
    let c = CloudCollections()
    let artist = CloudArtist(id:97,name:"测试")
    let ok = await c.toggle(.artist,97,to:true,send:{ throw URLError(.timedOut) },artist:artist)
    XCTAssertFalse(ok)
    XCTAssertTrue(c.artists.isEmpty)
    XCTAssertFalse(c.isFollowing(97))
    XCTAssertTrue(c.pendingArtists.isEmpty)
    XCTAssertTrue(c.problem?.contains("关注") == true)
    XCTAssertTrue(c.problem?.contains("超时") == true)
  }

  func testCloudRefusalPreservesArtistOrderAndMetadata() async {
    let c = CloudCollections()
    let saved = CloudArtist(id:97,name:"原有歌手",picUrl:"https://example.org/portrait")
    let other = CloudArtist(id:98,name:"其他歌手")
    for a in [saved,other] {
      _ = await c.toggle(.artist,a.id,to:true,send:{},artist:a)
    }
    let ok = await c.toggle(.artist,97,to:false,send:{
      XCTAssertTrue(c.pendingArtists.contains(97))
      XCTAssertTrue(c.isFollowing(97))
      XCTAssertEqual(c.artists,[other,saved])
      throw LoginIssue.server(-460)
    },artist:CloudArtist(id:97,name:"简略信息"))
    XCTAssertFalse(ok)
    XCTAssertEqual(c.artists,[other,saved])
    XCTAssertTrue(c.isFollowing(97))
    XCTAssertTrue(c.pendingArtists.isEmpty)
    XCTAssertTrue(c.problem?.contains("-460") == true)
  }

  func testCloudPendingFollowCannotLeakToNewAccount() async {
    let c = CloudCollections()
    let a = CloudArtist(id:97,name:"测试")
    let ok = await c.toggle(.artist,a.id,to:true,send:{
      XCTAssertFalse(c.isFollowing(a.id))
      XCTAssertTrue(c.artists.isEmpty)
      c.reset()
    },artist:a)
    XCTAssertFalse(ok)
    XCTAssertFalse(c.isFollowing(a.id))
    XCTAssertTrue(c.artists.isEmpty)
    XCTAssertTrue(c.pendingArtists.isEmpty)
    XCTAssertNil(c.problem)
  }

  func testAlbumFusionKeepsEditionsAndOriginalOrder() throws {
    var album = CloudAlbum(id:87,name:"The Album")
    album.publishTime = 1704067200000
    let other = [QQPage.Item.album("new","The Album",date:"2025-03-01"),
                 .album("same","TheAlbum",date:"2024-01-01")]
    let releases = ArtistCatalog.releases([album],other)
    XCTAssertEqual(releases.count,2)
    XCTAssertEqual(releases.first?.qq?.id,.album("new"))
    XCTAssertEqual(releases.last?.cloud?.id,87)
    XCTAssertEqual(releases.last?.qq?.id,.album("same"))
    let primary = recording(.cloud)
    let version = recording(.qq)
    let matches = AlbumFusion.matched([primary],[version])
    XCTAssertEqual(matches.map(\.id),[version.id])
    XCTAssertTrue(AlbumFusion.matched([primary],[recording(.qq,title:"十年 Live")]).isEmpty)
  }
}

extension MusicServiceTests {
  func testCloudPollBlockedRequiresVerifiedIdentity() async throws {
    for valid in [true,false] {
      var count = 0
      do {
        let state = try await CloudBrowser.checkedStatus(poll:{ throw LoginIssue.server(8821) }, verified:{
          count += 1
          return valid
        })
        XCTAssertTrue(valid)
        XCTAssertEqual(state,.confirmed)
      } catch LoginIssue.server(8821) { XCTAssertFalse(valid) }
      XCTAssertEqual(count,1)
    }
    let scanned = try await CloudBrowser.checkedStatus(poll:{ .scanned },verified:{ XCTFail(); return true })
    XCTAssertEqual(scanned,.scanned)
  }

  func testArtistWebFollowRequiresAccountAndCSRF() throws {
    let session = ["MUSIC_U":"test-only", "__csrf":"proof"]
    for on in [true, false] {
      let request = try CloudService.artistFollowForm(97, on:on, session:session)
      XCTAssertEqual(request.path, on ? "/api/artist/sub" : "/api/artist/unsub")
      XCTAssertEqual(request.form, ["artistId":"97","artistIds":"[97]","csrf_token":"proof"])
    }
    XCTAssertThrowsError(try CloudService.artistFollowForm(0, on:true, session:session))
    for incomplete in [["MUSIC_U":"test-only"], ["__csrf":"proof"], ["MUSIC_U":"test-only","__csrf":""]] {
      XCTAssertThrowsError(try CloudService.artistFollowForm(97, on:true, session:incomplete))
    }
  }

  func testArtistMembershipOverridesFalseDetailFlagAndStopsOnMatch() async throws {
    var target = CloudArtist(id:97,name:"目标")
    target.followed = false
    let other = CloudArtist(id:98,name:"甲")
    var offsets = [Int]()
    let result = try await CloudService.readFollowedArtists(through:97) { offset in
      offsets.append(offset)
      if offset == 0 { return .init(data:[other],hasMore:true) }
      return .init(data:[other,target],hasMore:true)
    }
    XCTAssertEqual(offsets,[0,1])
    XCTAssertEqual(result.map(\.id),[98,97])
  }

  func testArtistAbsenceRequiresCompleteList() async throws {
    let other = CloudArtist(id:98,name:"甲")
    var offsets = [Int]()
    let result = try await CloudService.readFollowedArtists(through:97) { offset in
      offsets.append(offset)
      return .init(data:offset == 0 ? [other,other] : [],hasMore:offset == 0)
    }
    XCTAssertEqual(offsets,[0,2])
    XCTAssertEqual(result.map(\.id),[98])
    for partial in [#"{"data":[]}"#, #"{"hasMore":false}"#] {
      XCTAssertThrowsError(try JSONDecoder().decode(CloudService.FollowedArtistPage.self,from:Data(partial.utf8)))
    }
    for items in [[],[other]] {
      do {
        _ = try await CloudService.readFollowedArtists(through:97) { _ in .init(data:items,hasMore:true) }
        XCTFail("Incomplete page cannot confirm an unfollow")
      } catch CloudError.response {}
    }
  }

  func testFollowReadbackNoDuplicateWrites() async throws {
    var writes = 0
    var reads = 0
    try await CloudService.confirmFollow(true,write:{ writes += 1 },read:{ reads += 1; return reads == 2 })
    XCTAssertEqual(writes,1)
    XCTAssertEqual(reads,2)
    try await CloudService.confirmFollow(false,write:{ writes += 1; throw URLError(.timedOut) },read:{ false })
    XCTAssertEqual(writes,2)
    do {
      try await CloudService.confirmFollow(true,write:{ writes += 1 },read:{ false })
      XCTFail()
    } catch CloudError.response {}
    XCTAssertEqual(writes,3)
  }

  func testFollowRefusalAndCancellationStopReadback() async throws {
    for failure in [LoginIssue.server(8821),LoginIssue.server(-460),LoginIssue.server(301)] {
      do {
        try await CloudService.confirmFollow(true,write:{ throw failure },read:{ XCTFail();return true })
        XCTFail()
      } catch let e as LoginIssue { XCTAssertEqual(e.localizedDescription,failure.localizedDescription) }
    }
    do {
      try await CloudService.confirmFollow(true,write:{},read:{ throw CancellationError() })
      XCTFail()
    } catch is CancellationError {}
  }
}

extension MusicServiceTests {
  private func pair(_ seed:Int) throws -> (Song,Song) {
    let items = [MusicPlatform.cloud,.qq].map { source in
      MusicTrack(id:TrackID(platform:source,origin:.online,rawID:String(seed)),
        title:"配对测试 \(seed)",artist:"测试艺人",album:source == .qq ? "合辑" : "原专辑",
        artwork:nil,durationMS:200_000,isrc:nil)
    }
    let songs = OnlineCatalog.shared.songs(for:items)
    return (try XCTUnwrap(songs.first),try XCTUnwrap(songs.last))
  }

  func testUnifiedFavoritesKeepBothAccountsAndFilterBeforeMerging() throws {
    let (net,qq) = try pair(985701)
    let merged = LibrarySongs.favorites([net],[qq],source:nil,query:"")
    XCTAssertEqual(merged,[net])
    XCTAssertEqual(merged.first?.alternateID,qq.id)
    XCTAssertEqual(LibrarySongs.favorites([net],[qq],source:nil,query:"合辑"),[qq])
    XCTAssertEqual(LibrarySongs.favorites([net],[qq],source:.cloud,query:""),[net])
    XCTAssertEqual(LibrarySongs.favorites([net],[qq],source:.qq,query:""),[qq])
  }

  func testHeartFollowsRecordingWithoutImplicitSecondWrite() throws {
    let (net,qq) = try pair(985702)
    let player = Player(prefs:try XCTUnwrap(UserDefaults(suiteName:UUID().uuidString)))
    player.favorites = [net.id]
    XCTAssertTrue(player.isLiked(qq))
    XCTAssertEqual(player.likedSources(qq),[net])
    let id = try XCTUnwrap(qq.remote?.id)
    player.qqLibrary.liked = [id]
    player.like(qq)
    XCTAssertEqual(player.favorites,[net.id])
    XCTAssertEqual(player.qqLibrary.liked,[id])
    player.favorites = []
    XCTAssertTrue(player.isLiked(net))
    XCTAssertEqual(player.likedSources(net),[qq])
  }

  func testPlaylistMappingKeepsOrderAndSkipsDifferentEditions() throws {
    let (net,qq) = try pair(985703)
    let (other,second) = try pair(985704)
    var live = try XCTUnwrap(qq.remote)
    live.aliases = ["现场版"]
    _ = OnlineCatalog.shared.song(for:live)
    XCTAssertNil(net.recordingPeer)
    XCTAssertEqual(LibrarySongs.playlistTracks([qq,second,other,net],for:.cloud),[other,net])
    XCTAssertEqual(LibrarySongs.playlistTracks([net,other,second,qq],for:.qq),[second,qq])
    XCTAssertEqual(LibrarySongs.mergedRecordings([net,qq]),[net,qq])
  }

  func testAmbiguousPairInvalidatesBothDirections() throws {
    let (net,qq) = try pair(985705)
    let base = try XCTUnwrap(qq.remote)
    let extra = MusicTrack(id:TrackID(platform:.qq,origin:.online,rawID:"985705b"),
      title:base.title,artist:base.artist,album:base.album,artwork:nil,durationMS:base.durationMS,isrc:nil)
    _ = OnlineCatalog.shared.song(for:extra)
    XCTAssertNil(net.recordingPeer)
    XCTAssertNil(qq.recordingPeer)
    XCTAssertTrue(LibrarySongs.playlistTracks([net],for:.qq).isEmpty)
  }

  func testHistoryCombinesCountsAndForgetsBothSources() throws {
    let (net,qq) = try pair(985706)
    let activity = ListeningActivity()
    let owner = UUID().uuidString
    activity.use(account:owner)
    defer {
      activity.use(account:nil)
      for key in ["playedIDs","stats.v1"] { UserDefaults.musicPreferences.removeObject(forKey:key+"."+owner) }
    }
    activity.listen(net)
    activity.listen(qq)
    XCTAssertEqual(activity.recent,[qq])
    XCTAssertEqual(activity.stats.topSongs(2).count,1)
    XCTAssertEqual(activity.stats.topSongs(1).first?.plays,2)
    activity.forget(net)
    XCTAssertTrue(activity.recentIDs.isEmpty)
  }
}

extension MusicServiceTests {
  func testPlaylistPreviewIgnoresAmbiguousVersionsAndRetainsOrder() async throws {
    func make(_ source:MusicPlatform,_ id:String,_ title:String) -> MusicStudio.MusicTrack {
      MusicTrack(id:TrackID(platform:source,origin:.online,rawID:id),title:title,artist:"歌手",album:nil,
                 artwork:nil,durationMS:190000,isrc:nil)
    }
    let name = UUID().uuidString
    let list = OnlineCatalog.shared.songs(for:[make(.cloud,"986701",name),make(.qq,"986702",name+"B"),make(.cloud,"986703",name+"C")])
    let page = try await PlaylistMatch.build(list+[list[1]],target:.qq,progress:{ _ in }) { track in
      if track.title == name { return [make(.qq,"986711",name)] }
      return [make(.qq,"986712",name+"C"),make(.qq,"986713",name+"C")]
    }
    XCTAssertEqual(page.tracks.map(\.title),[name,name+"B"])
    XCTAssertTrue(page.tracks.allSatisfy { $0.platform == .qq })
    XCTAssertEqual(page.unmatched,[list[2]])
    XCTAssertEqual(page.duplicates,1)
    XCTAssertFalse(page.interrupted)
  }

  func testPlaylistPreviewStopsOnNetworkFailureAndKeepsDirectMatches() async throws {
    let list = OnlineCatalog.shared.songs(for:(1...4).map { i in
      MusicTrack(id:TrackID(platform:i == 4 ? .qq : .cloud,origin:.online,rawID:String(987700+i)),
                 title:UUID().uuidString,artist:"甲",album:nil,artwork:nil,durationMS:88000,isrc:nil)
    })
    var calls = 0
    let page = try await PlaylistMatch.build(list,target:.qq,progress:{ _ in }) { _ in
      calls += 1
      throw URLError(.timedOut)
    }
    XCTAssertEqual(calls,1)
    XCTAssertEqual(page.tracks,[list[3]])
    XCTAssertEqual(page.unmatched,Array(list.prefix(3)))
    XCTAssertTrue(page.interrupted)
  }
}

extension MusicServiceTests {
  func testOlderLikesRefreshPreservesOnlyConcurrentEdits() {
    let a = Song(id:-101,title:"新增",artist:"甲",platform:.cloud)
    let b = Song(id:-102,title:"移除",artist:"乙",platform:.cloud)
    let c = Song(id:-103,title:"其他设备新增",artist:"丙",platform:.cloud)
    let rows = CloudConnection.mergeLikes([b,c],current:[a],changed:[a.id,b.id])
    XCTAssertEqual(rows,[a,c])
    XCTAssertEqual(CloudConnection.mergeLikes([b,c],current:[a],changed:[]),[b,c])
  }

  func testPendingHeartBlocksRepeatedTapOnAlternate() throws {
    let (net,qq) = try pair(986718)
    let player = Player(prefs:try XCTUnwrap(UserDefaults(suiteName:UUID().uuidString)))
    let id = try XCTUnwrap(qq.remote?.id)
    player.qqLibrary.pending.insert(id)
    XCTAssertTrue(player.savingLike(net))
    player.like(net)
    XCTAssertFalse(player.favorites.contains(net.id))
  }
}
