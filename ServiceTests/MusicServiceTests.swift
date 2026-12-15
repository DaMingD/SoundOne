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
    try await manager.connect(Data([1]), using: cloud)
    try await manager.connect(Data([2]), using: qq)
    try await manager.connect(Data([3]), using: cloud)
    cloud.reject = true
    do {
      try await manager.connect(Data([4]), using: cloud)
      XCTFail("Invalid account accepted")
    } catch ServiceError.invalidSession {}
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
