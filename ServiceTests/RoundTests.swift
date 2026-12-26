import SwiftUI
import XCTest
import UIKit

@testable import MusicStudio

/// Offline checks for the 网易云 optimization rounds. No network, no account writes.
@MainActor final class RoundTests: XCTestCase {
  // MARK: Round 1

  func testIdentityKeepsAvatar() throws {
    let account = try CloudBrowser.decodeIdentity(
      Data(#"{"code":200,"accountId":9,"userId":9,"nickname":"甲","avatarUrl":"https://p1.music.126.net/a.jpg"}"#.utf8))
    XCTAssertEqual(account.avatar?.host, "p1.music.126.net")
    let bare = try CloudBrowser.decodeIdentity(Data(#"{"code":200,"accountId":9}"#.utf8))
    XCTAssertNil(bare.avatar)
  }

  func testVIPDecodingNeverGuesses() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let future = (now.timeIntervalSince1970 + 86_400) * 1000
    let past = (now.timeIntervalSince1970 - 86_400) * 1000
    let black = CloudService.decodeVIP(
      Data(#"{"code":200,"data":{"associator":{"expireTime":\#(future)},"redVipLevel":6}}"#.utf8), now: now)
    XCTAssertEqual(black?.name, "黑胶VIP")
    XCTAssertEqual(black?.level, 6)
    let svip = CloudService.decodeVIP(
      Data(#"{"code":200,"data":{"redplus":{"expireTime":\#(future)},"associator":{"expireTime":\#(future)}}}"#.utf8), now: now)
    XCTAssertEqual(svip?.name, "黑胶SVIP")
    XCTAssertNil(CloudService.decodeVIP(
      Data(#"{"code":200,"data":{"associator":{"expireTime":\#(past)}}}"#.utf8), now: now))
    XCTAssertNil(CloudService.decodeVIP(Data(#"{"code":200,"data":{}}"#.utf8), now: now))
    XCTAssertNil(CloudService.decodeVIP(Data("oops".utf8), now: now))
  }

  func testChartsDecodeWithCoverAndFrequency() throws {
    let json = #"{"id":19723756,"name":"飙升榜","coverImgUrl":"https://p2.music.126.net/x.jpg","updateFrequency":"每天更新","updateTime":1700000000000,"ToplistType":"S"}"#
    let list = try JSONDecoder().decode(CloudList.self, from: Data(json.utf8))
    XCTAssertNotNil(list.cover)
    XCTAssertTrue(list.isOfficialChart)
    XCTAssertEqual(list.updateFrequency, "每天更新")
    XCTAssertNotNil(list.updated)
  }

  func testHomeRecoversOnlyInterruptedSections() async {
    let cloud = CloudConnection()
    let feeds = FakeFeeds()
    let owner = MusicAccount(platform: .cloud, userID: "7", nickname: "A", membership: nil)
    await cloud.loadCharts(from: feeds)
    feeds.chartError = URLError(.timedOut)
    feeds.dailyError = LoginIssue.server(-460)
    await cloud.loadCharts(from: feeds)
    await cloud.loadSections(for: owner, from: feeds)
    XCTAssertEqual(cloud.charts.count, 2)
    XCTAssertTrue(cloud.problem?.contains("-1001") == true)
    XCTAssertTrue(cloud.problem?.contains("-460") == true)
    XCTAssertTrue(cloud.canRecover)
    feeds.chartError = nil
    await cloud.retrySections([.daily, .charts, .lists], for: owner, from: feeds)
    XCTAssertEqual(cloud.failures, [.daily])
    XCTAssertFalse(cloud.canRecover)
    XCTAssertEqual(feeds.dailyCalls, 1)
    XCTAssertEqual(feeds.listCalls, 1)
    XCTAssertTrue(cloud.pending.isEmpty)
    cloud.signedOut()
    XCTAssertNil(cloud.problem)
  }

  func testProfileAndChartsLoadIndependently() async {
    let model = CloudConnection()
    let feeds = FakeFeeds()
    let owner = MusicAccount(platform: .cloud, userID: "7", nickname: "A", membership: nil)
    await model.loadSections(for: owner, from: feeds)
    await model.loadCharts(from: feeds)
    XCTAssertEqual(model.profile?.level, 9)
    XCTAssertEqual(model.charts.count, 2)
    XCTAssertTrue(model.listsLoaded)
    XCTAssertNotNil(model.syncedAt)
    XCTAssertTrue(model.pending.isEmpty)
    // A failing profile never hides the library or shows as a library problem.
    feeds.profileFails = true
    await model.loadSections(for: owner, from: feeds)
    XCTAssertNil(model.problem)
    XCTAssertEqual(model.lists.count, 1)
    model.signedOut()
    XCTAssertNil(model.profile)
    XCTAssertFalse(model.listsLoaded)
  }
}

@MainActor final class FakeFeeds: LibraryFeeds {
  var profileFails = false
  var chartError: Error?
  var dailyError: Error?
  var dailyCalls = 0
  var listCalls = 0
  func favorites(for user: Int64) async throws -> [MusicTrack] { [] }
  func playlists(for account: MusicAccount) async throws -> [CloudList] {
    listCalls += 1
    return [CloudList(id: 1, name: "歌单")]
  }
  func dailySongs() async throws -> [MusicTrack] {
    dailyCalls += 1
    if let dailyError { throw dailyError }
    return []
  }
  func recommendedLists(limit: Int) async throws -> [CloudList] { [] }
  func charts() async throws -> [CloudList] {
    if let chartError { throw chartError }
    return [CloudList(id: 19_723_756, name: "飙升榜"), CloudList(id: 3_778_678, name: "热歌榜")]
  }
  func profile(for user: Int64) async throws -> CloudProfile {
    if profileFails { throw URLError(.timedOut) }
    return CloudProfile(nickname: "A", level: 9)
  }
}

// MARK: Round 2

extension RoundTests {
  func testRichSongDecoding() throws {
    let json = #"{"id":186016,"name":"晴天","ar":[{"id":6452,"name":"周杰伦"}],"al":{"id":18905,"name":"叶惠美","picUrl":"https://p1.music.126.net/c.jpg"},"dt":269000,"no":3,"cd":"1","publishTime":1059580800000,"fee":1,"mv":504177,"alia":["Sunny Day"],"tns":["晴天"]}"#
    let song = try JSONDecoder().decode(CloudSong.self, from: Data(json.utf8))
    let t = song.track
    XCTAssertEqual(t.artists, [ArtistRef(id: 6452, name: "周杰伦")])
    XCTAssertEqual(t.albumID, 18905)
    XCTAssertEqual(t.trackNumber, 3)
    XCTAssertEqual(t.disc, "1")
    XCTAssertEqual(t.mvID, 504177)
    XCTAssertTrue(t.isVIP)
    XCTAssertNotNil(t.released)
    // Old search shape: artists/album/mvid keys, mv 0 means none.
    let old = #"{"id":1,"name":"x (Live)","artists":[{"id":2,"name":"y"}],"album":{"id":3,"name":"z"},"mvid":0}"#
    let o = try JSONDecoder().decode(CloudSong.self, from: Data(old.utf8)).track
    XCTAssertNil(o.mvID)
    XCTAssertEqual(o.albumID, 3)
    XCTAssertEqual(o.versionTags, ["Live"])
  }

  func testPrivilegeMarksUnplayable() {
    let base = MusicTrack(id: TrackID(platform: .cloud, origin: .online, rawID: "1"), title: "a", artist: "b", album: nil, artwork: nil, durationMS: nil, isrc: nil)
    let gone = CloudPrivilege(id: 1, st: -200, pl: 0, fee: 0, maxBrLevel: "lossless", plLevel: nil).apply(base)
    XCTAssertEqual(gone.unplayable, "暂无版权")
    XCTAssertEqual(gone.maxLevel, "lossless")
    let vip = CloudPrivilege(id: 1, st: 0, pl: 0, fee: 1, maxBrLevel: "hires", plLevel: nil).apply(base)
    XCTAssertEqual(vip.unplayable, "需要会员或购买")
    let ok = CloudPrivilege(id: 1, st: 0, pl: 320000, fee: 8, maxBrLevel: "exhigh", plLevel: "exhigh").apply(gone)
    XCTAssertNil(ok.unplayable)
  }

  func testMergeKeepsRicherDetails() {
    let id = TrackID(platform: .cloud, origin: .online, rawID: "9")
    var rich = MusicTrack(id: id, title: "a", artist: "b", album: "c", artwork: nil, durationMS: 1, isrc: nil)
    rich.albumID = 5
    rich.mvID = 7
    let light = MusicTrack(id: id, title: "a", artist: "b", album: nil, artwork: nil, durationMS: nil, isrc: nil)
    let merged = light.merged(over: rich)
    XCTAssertEqual(merged.albumID, 5)
    XCTAssertEqual(merged.mvID, 7)
    XCTAssertEqual(merged.album, "c")
    // Old saved records without the new keys still decode.
    let saved = #"{"id":{"platform":"netease","origin":"online","rawID":"9"},"title":"a","artist":"b"}"#
    XCTAssertNoThrow(try JSONDecoder().decode(MusicTrack.self, from: Data(saved.utf8)))
  }

  func testCollectToggleRollsBackOnlyLatest() async {
    let store = CloudCollections()
    let album = CloudAlbum(id: 42, name: "专辑")
    let ok = await store.toggle(.album, 42, to: true, send: {}, album: album)
    XCTAssertTrue(ok)
    XCTAssertTrue(store.isAlbumSaved(42))
    let failed = await store.toggle(.album, 42, to: false, send: { throw URLError(.timedOut) }, album: album)
    XCTAssertFalse(failed)
    XCTAssertTrue(store.isAlbumSaved(42), "rolled back to saved")
    XCTAssertNotNil(store.problem)
    // A slow failure superseded by a newer tap must not undo it.
    let gate = AsyncStream<Void>.makeStream()
    async let slow = store.toggle(.artist, 1, to: true, send: {
      for await _ in gate.stream { break }
      throw URLError(.timedOut)
    }, artist: CloudArtist(id: 1, name: "甲"))
    try? await Task.sleep(for: .milliseconds(20))
    _ = await store.toggle(.artist, 1, to: false, send: {})
    gate.continuation.yield()
    _ = await slow
    XCTAssertFalse(store.isFollowing(1))
  }

  func testLibraryLayoutPersists() {
    let layout = LibraryLayout()
    let before = layout.rows
    defer { layout.rows = before }
    layout.set(.mvs, true)
    layout.set(.albums, false)
    let again = LibraryLayout()
    XCTAssertTrue(again.shows(.mvs))
    XCTAssertFalse(again.shows(.albums))
  }

  func testPlayNextAndEnqueue() {
    let player = Player()
    player.volume = 0
    let songs = OnlineCatalog.shared.songs(for: (1...4).map {
      MusicTrack(id: TrackID(platform: .cloud, origin: .online, rawID: "90000\($0)"), title: "\($0)", artist: "测试", album: nil, artwork: nil, durationMS: 200_000, isrc: nil)
    })
    player.select(songs[0], in: [songs[0], songs[1]])
    player.pauseIfPlaying()
    player.playNext(songs[2])
    XCTAssertEqual(player.queue.map(\.id), [songs[0], songs[2], songs[1]].map(\.id))
    player.enqueue([songs[3], songs[1]])
    XCTAssertEqual(player.queue.last, songs[3])
    XCTAssertEqual(player.queue.count, 4)
    player.playNext(songs[3])
    XCTAssertEqual(player.queue[1], songs[3])
  }
}

// MARK: Round 3

extension RoundTests {
  private func makeSongs(_ n: Int, base: Int = 800_000) -> [Song] {
    OnlineCatalog.shared.songs(for: (1...n).map {
      MusicTrack(id: TrackID(platform: .cloud, origin: .online, rawID: "\(base + $0)"), title: "\($0)", artist: "测试", album: nil, artwork: nil, durationMS: 200_000, isrc: nil)
    })
  }

  func testShuffleAvoidsRecentSongs() {
    let songs = makeSongs(20)
    let recent = songs.prefix(5).map(\.id)
    for _ in 0..<50 {
      let order = Shuffle.order(songs, avoiding: recent)
      XCTAssertEqual(Set(order), Set(songs))
      XCTAssertFalse(recent.contains(order[0].id))
    }
  }

  func testShuffleModeKeepsOriginalOrder() {
    let player = Player()
    player.volume = 0
    let saved = player.mode
    defer { player.setMode(saved) }
    player.setMode(.sequence)
    let songs = makeSongs(8)
    player.select(songs[2], in: songs)
    player.pauseIfPlaying()
    player.setMode(.shuffle)
    XCTAssertEqual(player.queue.first, songs[2])
    XCTAssertEqual(Set(player.queue), Set(songs))
    player.setMode(.repeatAll)
    XCTAssertEqual(player.queue, songs, "original order restored")
    XCTAssertEqual(player.current, songs[2])
  }

  func testQueueRemoveAndClear() {
    let player = Player()
    player.volume = 0
    let songs = makeSongs(5, base: 810_000)
    player.select(songs[1], in: songs)
    player.pauseIfPlaying()
    player.remove([songs[3].id])
    XCTAssertEqual(player.queue.count, 4)
    // Removing the playing song moves on to the next one left.
    player.remove([songs[1].id])
    XCTAssertEqual(player.current, songs[2])
    player.clearUpcoming()
    XCTAssertEqual(player.queue.last, songs[2])
    player.clearQueue()
    XCTAssertTrue(player.queue.isEmpty)
    XCTAssertFalse(player.current.isOnline)
  }

  func testUpcomingFollowsMode() {
    let player = Player()
    player.volume = 0
    let saved = player.mode
    defer { player.setMode(saved) }
    let songs = makeSongs(3, base: 820_000)
    player.setMode(.sequence)
    player.select(songs[2], in: songs)
    player.pauseIfPlaying()
    XCTAssertNil(player.upcoming)
    player.setMode(.repeatAll)
    XCTAssertEqual(player.upcoming, songs[0])
    player.setMode(.repeatOne)
    XCTAssertNil(player.upcoming)
  }

  func testQualityPolicy() {
    let name = "q-\(UUID().uuidString)"
    let prefs = UserDefaults(suiteName: name)!
    defer { prefs.removePersistentDomain(forName: name) }
    XCTAssertEqual(QualityPolicy.make(prefs: prefs, cellular: false, constrained: false).ladder, ["exhigh", "standard"])
    XCTAssertEqual(QualityPolicy.make(prefs: prefs, cellular: true, constrained: false).ladder, ["standard"])
    prefs.set("auto", forKey: "quality.wifi")
    prefs.set("hires", forKey: "quality.cellular")
    for cellular in [false, true] {
      XCTAssertEqual(QualityPolicy.make(prefs: prefs, cellular: cellular, constrained: false).ladder.first, "hires")
    }
    prefs.set("lossless", forKey: "quality.wifi")
    prefs.set(true, forKey: "quality.wifiOnlyHigh")
    XCTAssertEqual(QualityPolicy.make(prefs: prefs, cellular: false, constrained: false).ladder, ["lossless", "exhigh", "standard"])
    let cell = QualityPolicy.make(prefs: prefs, cellular: true, constrained: false)
    XCTAssertEqual(cell.ladder.first, "exhigh")
    XCTAssertFalse(cell.allowsPreload(local: false), "no cellular preload by default")
    XCTAssertTrue(cell.allowsPreload(local: true))
    prefs.set(false, forKey: "preload.next")
    XCTAssertFalse(QualityPolicy.make(prefs: prefs, cellular: true, constrained: false).allowsPreload(local: true))
    XCTAssertEqual(QualityPolicy.make(prefs: prefs, cellular: false, constrained: true).ladder, ["standard"])
  }

  func testFailureKinds() {
    XCTAssertEqual(StreamDeck.kind(of: URLError(.notConnectedToInternet)), .network)
    XCTAssertEqual(StreamDeck.kind(of: CloudError.noAudio), .unavailable)
  }

  func testHistoryIsPerAccount() {
    let activity = ListeningActivity()
    let song = makeSongs(1, base: 830_000)[0]
    let first = "t\(UUID().uuidString.prefix(6))"
    activity.use(account: first)
    activity.listen(song)
    XCTAssertEqual(activity.recentIDs.first, song.id)
    activity.use(account: "other-\(UUID().uuidString.prefix(6))")
    XCTAssertFalse(activity.recentIDs.contains(song.id))
    activity.use(account: first)
    XCTAssertEqual(activity.recentIDs.first, song.id)
    activity.use(account: nil)
  }

  func testQQHistorySurvivesRestoreAndNeverLeaksIntoGuestOrCloud() throws {
    let id = UUID().uuidString
    let activity = ListeningActivity()
    let guest = (activity.recentIDs, activity.searches)
    let song = try XCTUnwrap(OnlineCatalog.shared.song(for:MusicTrack(
      id:TrackID(platform:.qq, origin:.online, rawID:"HistoryQQ840001"), title:"历史测试",
      artist:"测试", album:nil, artwork:nil, durationMS:200_000, isrc:nil)))
    defer {
      for key in ["playedIDs","searchTerms","stats.v1"] {
        UserDefaults.musicPreferences.removeObject(forKey: key + ".qq." + id)
      }
    }
    activity.useQQ(account:id)
    activity.use(account:nil)
    activity.listen(song)
    activity.search(id)
    activity.use(account:id)
    XCTAssertTrue(activity.recentIDs.isEmpty)
    XCTAssertTrue(activity.searches.isEmpty)
    activity.useQQ(account:id + "2")
    XCTAssertEqual(activity.owner,id)
    activity.use(account:nil)
    XCTAssertTrue(activity.recentIDs.isEmpty)
    XCTAssertTrue(activity.searches.isEmpty)
    activity.useQQ(account:nil)
    XCTAssertEqual(activity.recentIDs,guest.0)
    XCTAssertEqual(activity.searches,guest.1)
    let restored = ListeningActivity()
    restored.useQQ(account:id)
    XCTAssertEqual(restored.recentIDs,[song.id])
    XCTAssertEqual(restored.searches,[id])
    XCTAssertEqual(restored.stats.topSongs(1).first?.plays,1)
  }
}

// MARK: Round 4

extension RoundTests {
  func testEqualPowerCurve() {
    for t in stride(from: 0.0, through: 1.0, by: 0.1) {
      let (a, b) = TransitionSettings.equalPower(t)
      XCTAssertEqual(a * a + b * b, 1, accuracy: 0.0001)
    }
    XCTAssertEqual(TransitionSettings.equalPower(0).out, 1, accuracy: 0.0001)
    XCTAssertEqual(TransitionSettings.equalPower(1).in, 1, accuracy: 0.0001)
  }

  func testAlbumSegueDetection() {
    func t(_ album: Int64?, _ n: Int?, disc: String? = "1") -> MusicTrack {
      var m = MusicTrack(id: TrackID(platform: .cloud, origin: .online, rawID: "1"), title: "", artist: "", album: nil, artwork: nil, durationMS: nil, isrc: nil)
      m.albumID = album
      m.trackNumber = n
      m.disc = disc
      return m
    }
    XCTAssertTrue(TransitionSettings.continuesAlbum(t(5, 3), t(5, 4)))
    XCTAssertFalse(TransitionSettings.continuesAlbum(t(5, 3), t(5, 5)))
    XCTAssertFalse(TransitionSettings.continuesAlbum(t(5, 3), t(6, 4)))
    XCTAssertTrue(TransitionSettings.continuesAlbum(t(5, 12, disc: "1"), t(5, 1, disc: "2")))
    XCTAssertFalse(TransitionSettings.continuesAlbum(t(nil, 1), t(nil, 2)))
  }

  func testLoudnessNeverBoosts() {
    XCTAssertEqual(TransitionSettings.loudness(gain: nil), 1)
    XCTAssertEqual(TransitionSettings.loudness(gain: 6), 1)
    XCTAssertEqual(TransitionSettings.loudness(gain: -6), 0.501, accuracy: 0.01)
    XCTAssertEqual(TransitionSettings.loudness(gain: -40), 0.25)
  }

  func testTransitionSettingsLoad() {
    let name = "t-\(UUID().uuidString)"
    let prefs = UserDefaults(suiteName: name)!
    defer { prefs.removePersistentDomain(forName: name) }
    let defaults = TransitionSettings.load(prefs)
    XCTAssertEqual(defaults.mode, .autoMix)
    XCTAssertEqual(defaults.fade, 6)
    XCTAssertTrue(defaults.keepAlbumSegues)
    for mode in TransitionSettings.Mode.allCases {
      prefs.set(mode.rawValue, forKey: "transition.mode")
      XCTAssertEqual(TransitionSettings.load(prefs).mode, mode)
    }
    prefs.set(TransitionSettings.Mode.crossfade.rawValue, forKey: "transition.mode")
    prefs.set(40.0, forKey: "transition.seconds")
    let t = TransitionSettings.load(prefs)
    XCTAssertEqual(t.fade, 12, "clamped to 12 s")
  }

  func testURLReplyKeepsGainAndSize() throws {
    let json = #"{"code":200,"data":[{"id":5,"url":"http://m701.music.126.net/a.flac","br":999000,"level":"lossless","type":"FLAC","size":31000000,"gain":-4.2,"peak":0.98}]}"#
    let source = try XCTUnwrap(CloudSongURL.decode(Data(json.utf8), id: 5))
    let r = source.resource()
    XCTAssertEqual(r.level, "lossless")
    XCTAssertEqual(r.format, "flac")
    XCTAssertEqual(r.size, 31_000_000)
    XCTAssertEqual(r.gain ?? 0, -4.2, accuracy: 0.001)
    XCTAssertEqual(r.url.scheme, "https")
  }

  // MARK: Round 6 / 风控整改

  func testDailyStaleAtSixShanghai() {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let d = { (day: Int, h: Int) in c.date(from: DateComponents(year: 2026, month: 12, day: day, hour: h))! }
    XCTAssertTrue(CloudConnection.dailyStale(nil))
    XCTAssertFalse(CloudConnection.dailyStale(d(15, 7), now: d(15, 22)))
    XCTAssertTrue(CloudConnection.dailyStale(d(15, 5), now: d(15, 7)), "fetched before 6:00 is stale after 6:00")
    XCTAssertFalse(CloudConnection.dailyStale(d(14, 23), now: d(15, 5)), "same NetEase day before 6:00")
    XCTAssertTrue(CloudConnection.dailyStale(d(14, 7), now: d(15, 7)))
  }

  func testLyricMatchingLines() {
    let lyric = "[00:01]第一句\n天青色等烟雨\n而我在等你\n"
    let hit = CloudService.matchingLines(lyric, term: "等你")
    XCTAssertEqual(hit.first, "而我在等你")
  }

  /// Albums are only ever rebuilt from songs the page already has: no extra request.
  func testAlbumsFromKnownSongsArePartialAndDeduplicated() {
    func t(_ id: String, album: Int64?, name: String, time: Double) -> MusicTrack {
      var m = MusicTrack(id: TrackID(platform: .cloud, origin: .online, rawID: id), title: id, artist: "a",
                         album: name, artwork: nil, durationMS: nil, isrc: nil)
      m.albumID = album
      m.publishTime = time
      return m
    }
    let albums = CloudService.albums(from: [
      t("1", album: 10, name: "旧", time: 1), t("2", album: 20, name: "新", time: 9),
      t("3", album: 10, name: "旧", time: 1), t("4", album: nil, name: "无", time: 5),
    ])
    XCTAssertEqual(albums.map(\.id), [20, 10])
  }

  /// One fixed client identity: building the same request twice never changes the header kind.
  func testSignedRequestHasOneIdentity() throws {
    let r = try CloudSongURL.eapi("/api/v1/discovery/recommend/songs", data: [:], session: ["MUSIC_U": "x", "__csrf": "y"])
    XCTAssertEqual(r.url?.host, "interface.music.163.com")
    let agent = try XCTUnwrap(r.value(forHTTPHeaderField: "User-Agent"))
    XCTAssertTrue(agent.hasPrefix("SoundOne/"))
    let metadata = try XCTUnwrap(r.value(forHTTPHeaderField: "Cookie"))
    XCTAssertTrue(metadata.contains("os=ios"))
    XCTAssertFalse(metadata.contains("Windows"))
    let other = try CloudSongURL.request(id: 1, level: "exhigh", session: ["MUSIC_U": "x"])
    XCTAssertEqual(other.value(forHTTPHeaderField: "User-Agent"), agent)
  }

  func testMusicSessionSelection() throws {
    func cookie(_ domain: String, _ name: String, _ value: String, path: String = "/") throws -> HTTPCookie {
      try XCTUnwrap(HTTPCookie(properties: [.domain:domain, .name:name, .value:value, .path:path]))
    }
    let set = try [cookie(".163.com", "MUSIC_U", "parent"), cookie(".163.com", "__csrf", "old"),
                   cookie(".music.163.com", "MUSIC_U", "current"), cookie(".music.163.com", "__csrf", "new"),
                   cookie("other163.com", "MUSIC_U", "foreign"), cookie("music.163.com", "MUSIC_U", "limited", path: "/login")]
    let expected = ["MUSIC_U":"current", "__csrf":"new"]
    XCTAssertEqual(CloudBrowser.musicSession(set), expected)
    XCTAssertEqual(CloudBrowser.musicSession(Array(set.reversed())), expected)
    XCTAssertTrue(CloudBrowser.musicSession(Array(set.suffix(2))).isEmpty)
    XCTAssertNil(CloudBrowser.musicSession([set[1], set[2]])["__csrf"])
  }

  func testConflictingSessionsAreRejected() throws {
    let cookies = try ["one", "two"].map { value in
      try XCTUnwrap(HTTPCookie(properties: [.domain:".music.163.com", .name:"MUSIC_U", .value:value, .path:"/"]))
    }
    XCTAssertTrue(CloudBrowser.musicSession(cookies).isEmpty)
  }

  /// A risk-control refusal surfaces as a readable error, not a silent fallback.
  func testRiskCodeIsReported() {
    let text = LoginIssue.server(-460).errorDescription ?? ""
    XCTAssertTrue(text.contains("拒绝"), text)
  }

  // MARK: Paging over shifting live lists

  private struct Row: Identifiable, Sendable { let id: Int }

  /// The ranking shifted between requests, so page 2 repeats rows from page 1.
  func testPagerAdvancesRawCursorAndDeduplicates() {
    var pager = Pager<Row>()
    XCTAssertEqual(pager.absorb((0..<10).map(Row.init), serverHasMore: true), 10)
    XCTAssertEqual(pager.cursor, 10)
    // Overlap of 4 with the first page, plus a repeat within the page itself.
    let second = [3, 4, 5, 6, 10, 11, 11, 12, 13, 14].map(Row.init)
    XCTAssertEqual(pager.absorb(second, serverHasMore: true), 5)
    XCTAssertEqual(pager.cursor, 20, "cursor follows raw rows, not de-duplicated count")
    XCTAssertEqual(pager.items.map(\.id), Array(0..<15))
    XCTAssertEqual(Set(pager.items.map(\.id)).count, pager.items.count)
    XCTAssertEqual(pager.repeats, 5)
    XCTAssertTrue(pager.more)
  }

  /// A whole page of repeats does not end paging at once, but a run of them does.
  func testPagerStopsAfterBoundedIdlePages() {
    var pager = Pager<Row>()
    pager.absorb((0..<10).map(Row.init), serverHasMore: true)
    pager.absorb((0..<10).map(Row.init), serverHasMore: true)
    XCTAssertTrue(pager.more, "one all-repeat page keeps going")
    XCTAssertEqual(pager.cursor, 20)
    pager.absorb((20..<30).map(Row.init), serverHasMore: true)
    XCTAssertEqual(pager.idlePages, 0, "new rows reset the idle run")
    for _ in 0..<Pager<Row>.maxIdlePages { pager.absorb((0..<10).map(Row.init), serverHasMore: true) }
    XCTAssertFalse(pager.more, "stops after \(Pager<Row>.maxIdlePages) pages with nothing new")
    XCTAssertEqual(pager.items.count, 20)
  }

  func testPagerEndsOnServerEndOrEmptyPage() {
    var a = Pager<Row>()
    a.absorb([Row(id: 1)], serverHasMore: false)
    XCTAssertFalse(a.more)
    var b = Pager<Row>()
    b.absorb([], serverHasMore: true)
    XCTAssertFalse(b.more, "an empty page ends paging even if the server says more")
    var c = Pager<Row>()
    c.absorb([Row(id: 1)], serverHasMore: true)
    c.stop()
    XCTAssertFalse(c.more)
  }

  // MARK: Round 7 lyrics & comments

  func testYRCWordsTranslationRomajiAndCredits() {
    let yrc = """
    {"t":0,"c":[{"tx":"作词: "},{"tx":"方文山"}]}
    {"t":500,"c":[{"tx":"作曲: "},{"tx":"周杰伦"}]}
    [1000,2000](1000,500,0)天(1500,500,0)青(2000,1000,0)色
    [4000,1000](4000,1000,0)等烟雨
    """
    let trans = "[00:01.00]Blue and white\n[00:04.05]Waiting for rain"
    let roma = "[00:01.00]tian qing se"
    let rich = RichLyrics.build(lrc: "[00:01.00]天青色", yrc: yrc, translation: trans, romaji: roma)
    XCTAssertEqual(rich.lines.map(\.text), ["天青色", "等烟雨"])
    XCTAssertTrue(rich.hasWords)
    XCTAssertEqual(rich.lines[0].translation, "Blue and white")
    XCTAssertEqual(rich.lines[1].translation, "Waiting for rain", "matched within tolerance")
    XCTAssertEqual(rich.lines[0].romaji, "tian qing se")
    XCTAssertNil(rich.lines[1].romaji)
    XCTAssertEqual(rich.credits, [LyricCredit(role: "作词", names: "方文山"), LyricCredit(role: "作曲", names: "周杰伦")])
    XCTAssertEqual(rich.lines[0].end ?? 0, 3, accuracy: 0.001)
  }

  func testWordSweepFollowsWordTiming() throws {
    let line = RichLyrics.build(lrc: nil, yrc: "[1000,2000](1000,500,0)天(1500,500,0)青(2000,1000,0)色",
                                translation: nil, romaji: nil).lines[0]
    XCTAssertEqual(try XCTUnwrap(line.sweep(at: 0.5)), 0)
    XCTAssertEqual(try XCTUnwrap(line.sweep(at: 1.25)), 1.0 / 6, accuracy: 0.001)
    XCTAssertEqual(try XCTUnwrap(line.sweep(at: 2.5)), 2.5 / 3, accuracy: 0.001, "third word half sung")
    XCTAssertEqual(try XCTUnwrap(line.sweep(at: 9)), 1)
    XCTAssertNil(LyricLine(time: 0, text: "x").sweep(at: 1), "no words: even sweep is used")
  }

  func testLRCCreditLinesMoveToCreditsAndPureMusic() {
    let lrc = "[00:00.00] 作词 : 林夕\n[00:00.50] 作曲 : 陈小霞\n[00:10.00]第一句\n[00:12.00]作曲家也会哭"
    let rich = RichLyrics.build(lrc: lrc, yrc: nil, translation: nil, romaji: nil)
    XCTAssertEqual(rich.lines.map(\.text), ["第一句", "作曲家也会哭"], "only leading credits are lifted")
    XCTAssertEqual(rich.credits.map(\.role), ["作词", "作曲"])
    XCTAssertFalse(rich.hasWords)
    XCTAssertTrue(RichLyrics.build(lrc: "[00:00.00]纯音乐，请欣赏", yrc: nil, translation: nil, romaji: nil).pureMusic)
  }

  func testCommentTimestamps() {
    XCTAssertEqual(RichLyrics.timestamps(in: "1:23 这里绝了，还有 03:05"), [83, 185])
    XCTAssertEqual(RichLyrics.timestamps(in: "12:30:45 不是时间戳 1:99 也不是"), [])
  }

  func testCommentThreadKeys() {
    XCTAssertEqual(CommentThread.song(5).key, "R_SO_4_5")
    XCTAssertEqual(CommentThread.playlist(5).key, "A_PL_0_5")
    XCTAssertEqual(CommentThread.album(5).key, "R_AL_3_5")
    XCTAssertEqual(CommentThread.mv(5).key, "R_MV_5_5")
  }

  // MARK: Round 8 downloads

  private func tempCenter() -> (DownloadCenter, URL, UserDefaults, String) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(UUID().uuidString)")
    let name = "dl-\(UUID().uuidString)"
    let prefs = UserDefaults(suiteName: name)!
    return (DownloadCenter(base: dir, prefs: prefs), dir, prefs, name)
  }

  private func track(_ raw: String) -> MusicTrack {
    MusicTrack(id: TrackID(platform: .cloud, origin: .online, rawID: raw), title: "t\(raw)", artist: "a",
               album: nil, artwork: nil, durationMS: 1000, isrc: nil)
  }

  private func tempAudio() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data(repeating: 7, count: 2048).write(to: url)
    return url
  }

  private func waitFor(_ timeout: Double = 5, _ condition: () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while !condition() && Date() < end { try? await Task.sleep(for: .milliseconds(50)) }
  }

  /// Account A's downloads are invisible and unplayable for account B and for guests.
  func testDownloadsAreIsolatedPerAccount() async throws {
    let (center, dir, prefs, name) = tempCenter()
    defer { try? FileManager.default.removeItem(at: dir); prefs.removePersistentDomain(forName: name) }
    center.use(account: "111")
    let t = track("9001")
    try center.adopt(try tempAudio(), track: t, resource: nil)
    XCTAssertEqual(center.localResource(for: t.id)?.isLocal, true)
    XCTAssertEqual(center.totalBytes, 2048)
    let index = dir.appendingPathComponent("u111/index.json")
    await waitFor { FileManager.default.fileExists(atPath: index.path) }
    center.use(account: "222")
    XCTAssertNil(center.localResource(for: t.id), "other account cannot play A's file")
    XCTAssertTrue(center.records.isEmpty)
    center.use(account: nil)
    XCTAssertNil(center.localResource(for: t.id), "guest cannot play A's file")
    center.use(account: "111")
    XCTAssertNotNil(center.localResource(for: t.id), "A's downloads come back from disk")
    center.delete([t.id.rawID])
    await center.flushIndex()
    XCTAssertNil(center.localResource(for: t.id))
    XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("u111/9001.mp3").path))
  }

  func testDownloadFolderNames() {
    XCTAssertEqual(DownloadCenter.folderName(for: nil), "guest")
    XCTAssertEqual(DownloadCenter.folderName(for: ""), "guest")
    XCTAssertEqual(DownloadCenter.folderName(for: "12/../34"), "u1234", "no path tricks")
  }

  /// Trial clips are refused and reported; nothing is saved.
  func testDownloadRefusesPreviewAndReportsFailures() async throws {
    let (center, dir, prefs, name) = tempCenter()
    defer { try? FileManager.default.removeItem(at: dir); prefs.removePersistentDomain(forName: name) }
    prefs.set(false, forKey: DownloadCenter.wifiOnlyKey)
    center.resolve = { _ in
      PlaybackResource(url: URL(string: "https://example.invalid/a.mp3")!, quality: .high, expiresAt: nil, isPreview: true)
    }
    let songs = OnlineCatalog.shared.songs(for: [track("9101")])
    XCTAssertEqual(center.enqueue(songs), 1)
    XCTAssertEqual(center.enqueue(songs), 0, "no duplicate jobs")
    await waitFor { center.jobs.first.map { if case .failed = $0.state { true } else { false } } ?? false }
    guard case .failed(let why) = center.jobs.first?.state else { return XCTFail("expected failure") }
    XCTAssertTrue(why.contains("试听"), why)
    XCTAssertTrue(center.records.isEmpty)
    center.resolve = { _ in throw ServiceError.unavailable }
    center.retryFailed()
    await waitFor { center.jobs.first.map { if case .failed = $0.state { true } else { false } } ?? false }
    center.clearFailed()
    XCTAssertTrue(center.jobs.isEmpty)
  }

  /// Switching account drops the previous account's queue instead of finishing into the new one.
  func testAccountSwitchDropsQueue() async throws {
    let (center, dir, prefs, name) = tempCenter()
    defer { try? FileManager.default.removeItem(at: dir); prefs.removePersistentDomain(forName: name) }
    prefs.set(false, forKey: DownloadCenter.wifiOnlyKey)
    center.use(account: "1")
    center.resolve = { _ in
      try await Task.sleep(for: .milliseconds(300))
      return PlaybackResource(url: URL(string: "https://example.invalid/a.mp3")!, quality: .high, expiresAt: nil, isPreview: false)
    }
    center.enqueue(OnlineCatalog.shared.songs(for: [track("9201")]))
    center.use(account: "2")
    XCTAssertTrue(center.jobs.isEmpty)
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertTrue(center.jobs.isEmpty && center.records.isEmpty, "late result never lands in account 2")
  }

  // MARK: Round 9 stats

  func testListeningStatsDaysAndTops() {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let now = c.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 12))!
    var stats = ListeningStats()
    stats.add(seconds: 600, at: now, calendar: c)
    stats.add(seconds: 300, at: c.date(byAdding: .day, value: -1, to: now)!, calendar: c)
    stats.add(seconds: 999, at: c.date(byAdding: .day, value: -10, to: now)!, calendar: c)
    XCTAssertEqual(stats.recent(days: 7, now: now, calendar: c).count, 7)
    XCTAssertEqual(stats.recent(days: 7, now: now, calendar: c).last?.seconds, 600)
    XCTAssertEqual(stats.total(days: 7, now: now, calendar: c), 900)
    XCTAssertEqual(stats.total(days: 30, now: now, calendar: c), 1899)
    stats.play(id: "1", title: "晴天", artist: "周杰伦")
    stats.play(id: "1", title: "晴天", artist: "周杰伦")
    stats.play(id: "2", title: "x", artist: "周杰伦 / 费玉清")
    XCTAssertEqual(stats.topArtists(1).first?.0, "周杰伦")
    XCTAssertEqual(stats.topArtists(1).first?.1, 3)
    XCTAssertEqual(stats.topSongs(1).first?.title, "晴天")
    XCTAssertEqual(stats.topSongs(1).first?.plays, 2)
  }

  func testListeningStatsStayBounded() {
    var stats = ListeningStats()
    for i in 0..<(ListeningStats.songLimit + 50) { stats.play(id: "\(i)", title: "t", artist: "a") }
    XCTAssertLessThanOrEqual(stats.songPlays.count, ListeningStats.songLimit)
    XCTAssertEqual(stats.titles.count, stats.songPlays.count)
  }

  /// Only continuous playback counts; gaps (paused, background) do not; stats follow the account.
  func testHeardTimeAndAccountSeparation() {
    let prefs = UserDefaults.musicPreferences
    let keys = ["stats.v1.r9a", "stats.v1.r9b", "playedIDs.r9a", "playedIDs.r9b", "searchTerms.r9a", "searchTerms.r9b"]
    defer { keys.forEach { prefs.removeObject(forKey: $0) } }
    let activity = ListeningActivity()
    activity.use(account: "r9a")
    let base = Date()
    activity.heard(at: base)
    activity.heard(at: base.addingTimeInterval(1))
    activity.heard(at: base.addingTimeInterval(2))
    activity.heard(at: base.addingTimeInterval(60))  // gap: not counted
    activity.heard(at: base.addingTimeInterval(61))
    XCTAssertEqual(activity.stats.allTime, 3, accuracy: 0.001)
    activity.pausedListening()
    activity.heard(at: base.addingTimeInterval(62))
    XCTAssertEqual(activity.stats.allTime, 3, accuracy: 0.001, "first tick after pause only starts the clock")
    activity.use(account: "r9b")
    XCTAssertEqual(activity.stats.allTime, 0, "another account starts empty")
    activity.use(account: "r9a")
    XCTAssertEqual(activity.stats.allTime, 3, accuracy: 0.001, "saved and restored per account")
  }

  // MARK: Round 10 player

  /// One second of silent 16-bit mono WAV, so AVPlayer has a real file to play.
  private func silentWAV(seconds: Int = 30) throws -> URL {
    let rate = 8000, samples = rate * seconds
    var d = Data()
    func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
    func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
    d.append(contentsOf: Array("RIFF".utf8)); u32(36 + samples * 2); d.append(contentsOf: Array("WAVE".utf8))
    d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
    d.append(contentsOf: Array("data".utf8)); u32(samples * 2); d.append(Data(count: samples * 2))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    try d.write(to: url)
    return url
  }

  /// The link and its gain arrive after the deck is set up: loudness is applied once they do.
  func testLoudnessRecomputedWhenResourceArrivesLate() async throws {
    let prefs = UserDefaults.musicPreferences
    let savedNormalize = prefs.object(forKey: "transition.normalize")
    let savedPlayback = prefs.object(forKey: "playback.v1")
    defer {
      prefs.set(savedNormalize, forKey: "transition.normalize")
      prefs.set(savedPlayback, forKey: "playback.v1")
      Player.debugResolver = nil
    }
    prefs.set(true, forKey: "transition.normalize")
    let file = try silentWAV()
    Player.debugResolver = { _ in
      try await Task.sleep(for: .milliseconds(600))
      return PlaybackResource(url: file, quality: .standard, expiresAt: nil, isPreview: false, gain: -6)
    }
    let song = try XCTUnwrap(OnlineCatalog.shared.songs(for: [track("9301")]).first)
    let player = Player()
    player.volume = 0
    player.select(song, in: [song])
    XCTAssertEqual(player.appliedLoudness, 1, "no gain known yet")
    await waitFor(10) { player.streamMedia?.gain != nil && player.position > 0.2 }
    XCTAssertEqual(player.streamMedia?.gain, -6)
    XCTAssertEqual(player.appliedLoudness, TransitionSettings.loudness(gain: -6), accuracy: 0.001)
    player.pauseIfPlaying()
  }

  /// Eviction drops the least recently used songs, never protected ones (queue, likes…).
  func testCatalogEvictionProtectsSongsInUse() {
    let name = "cat-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".json")
    defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: file) }
    let catalog = OnlineCatalog(defaults: defaults, file: file)
    let first = catalog.songs(for: (1...20).map { track(String($0)) })
    _ = catalog.songs(for: (21...(OnlineCatalog.limit + 30)).map { track(String($0)) })
    // Touch song 20 again: it is now recently used.
    _ = catalog.song(for: track("20"))
    let protected = Set(first.prefix(5).map(\.id))
    catalog.trimNow(keeping: protected)
    XCTAssertEqual(catalog.count, OnlineCatalog.limit)
    for id in protected { XCTAssertNotNil(catalog.track(id), "protected song kept") }
    XCTAssertNotNil(catalog.track(first[19].id), "recently used song kept")
    XCTAssertNil(catalog.track(first[6].id), "old, unprotected song dropped")
  }

  /// The catalog lives in its own file, written off the main thread, and moves out of preferences.
  func testCatalogPersistsToFileAndMigrates() async throws {
    let name = "cat-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".json")
    defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: file) }
    defaults.set(try JSONEncoder().encode([track("77"), track("78")]), forKey: "onlineTracks.v1")
    let migrated = OnlineCatalog(defaults: defaults, file: file)
    XCTAssertEqual(migrated.count, 2)
    XCTAssertNil(defaults.data(forKey: "onlineTracks.v1"), "moved out of preferences")
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    _ = migrated.songs(for: [track("79")])
    await waitFor(5) { (OnlineCatalog(defaults: defaults, file: file).count) == 3 }
    XCTAssertEqual(OnlineCatalog(defaults: defaults, file: file).count, 3)
  }

  /// Switching account while a downloaded song plays: playback moves off the old account's file.
  func testAccountSwitchStopsUsingPreviousAccountsDownload() async throws {
    let center = DownloadCenter.shared
    let before = center.owner
    let prefs = UserDefaults.musicPreferences
    let savedPlayback = prefs.object(forKey: "playback.v1")
    let t = track("9401")
    defer {
      Player.debugResolver = nil
      center.use(account: "r10a")
      center.delete([t.id.rawID])
      center.use(account: before == "guest" ? nil : String(before.dropFirst()))
      prefs.set(savedPlayback, forKey: "playback.v1")
    }
    center.use(account: "r10a")
    try center.adopt(try silentWAV(), track: t, resource: nil)
    let song = try XCTUnwrap(OnlineCatalog.shared.songs(for: [t]).first)
    let suite = UUID().uuidString
    let isolated = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { isolated.removePersistentDomain(forName: suite) }
    let player = Player(prefs: isolated)
    player.accountChanged()
    player.volume = 0
    player.select(song, in: [song])
    await waitFor(10) { player.streamMedia?.isLocal == true && player.position > 0.2 }
    XCTAssertEqual(player.streamMedia?.isLocal, true, "plays account A's download")
    let streamed = try silentWAV()
    Player.debugResolver = { _ in PlaybackResource(url: streamed, quality: .standard, expiresAt: nil, isPreview: false) }
    center.use(account: "r10b")
    player.accountChanged()
    XCTAssertFalse(player.playbackRequested)
    XCTAssertNil(player.streamMedia)
    XCTAssertEqual(player.current, .idle)
    XCTAssertTrue(player.queue.isEmpty)
    player.volume = 0
    player.select(song, in: [song])
    await waitFor(10) { player.streamMedia != nil && player.streamMedia?.isLocal == false && player.position > 0.2 }
    XCTAssertEqual(player.streamMedia?.isLocal, false, "no longer reads A's file")
    XCTAssertEqual(player.current, song)
    XCTAssertTrue(player.playing)
    player.pauseIfPlaying()
  }

  // MARK: Cover network

  /// Counts calls and concurrency for a fake host set.
  private actor Probe {
    var calls = [String]()
    var now = 0
    var peak = 0
    func begin(_ host: String) { calls.append(host); now += 1; peak = max(peak, now) }
    func end() { now -= 1 }
  }

  private func cover(_ probe: Probe, slow: Set<String> = [], failing: Set<String> = [], delay: Duration = .milliseconds(100))
    -> @Sendable (URL) async -> Data?
  {
    { url in
      let host = url.host ?? ""
      await probe.begin(host)
      if !failing.contains(host) {
        try? await Task.sleep(for: slow.contains(host) ? .seconds(10) : delay)
      }
      // Finish counting before the network hands this slot to the next request.
      await probe.end()
      return Task.isCancelled || failing.contains(host) ? nil : Data(host.utf8)
    }
  }

  private var hosts: [String] { ["p1.music.126.net", "p2.music.126.net", "p3.music.126.net", "p4.music.126.net"] }
  nonisolated private var url: @Sendable (String) -> URL? { { URL(string:"https://\($0)/a.jpg") } }

  func testLargePlaybackCoverPrecedesWaitingThumbnails() async {
    let probe = Probe()
    let net = CoverNetwork(limit:1,fetch:cover(probe,delay:.milliseconds(300)))
    let url: @Sendable (String) -> URL? = { URL(string:"https://" + $0 + "/art.jpg") }
    async let first = net.data(key:"first",hosts:["first.test"],url:url)
    for _ in 0..<100 {
      if await net.started > 0 { break }
      try? await Task.sleep(for:.milliseconds(5))
    }
    async let thumb = net.data(key:"thumb",hosts:["thumb.test"],url:url)
    try? await Task.sleep(for:.milliseconds(30))
    async let large = net.data(key:"large",hosts:["large.test"],priority:true,url:url)
    _ = await (first,thumb,large)
    let calls = await probe.calls
    XCTAssertEqual(calls,["first.test","large.test","thumb.test"])
  }

  /// Ten views asking for the same cover at once cause one request.
  func testCoverRequestsAreMerged() async {
    let probe = Probe()
    let net = CoverNetwork(fetch: cover(probe))
    let results = await withTaskGroup(of: Data?.self) { group in
      for _ in 0..<10 { group.addTask { await net.data(key: "same", hosts: self.hosts, url: self.url) } }
      return await group.reduce(into: [Data?]()) { $0.append($1) }
    }
    XCTAssertEqual(results.compactMap { $0 }.count, 10)
    let calls = await probe.calls
    XCTAssertEqual(calls.count, 1)
  }

  /// Many different covers never exceed the global limit.
  func testCoverConcurrencyIsCapped() async {
    let probe = Probe()
    let net = CoverNetwork(limit: 3, hedgeDelay: .seconds(5), fetch: cover(probe))
    await withTaskGroup(of: Void.self) { group in
      for i in 0..<20 { group.addTask { _ = await net.data(key: "k\(i)", hosts: self.hosts, url: self.url) } }
    }
    let peak = await probe.peak
    let calls = await probe.calls
    XCTAssertLessThanOrEqual(peak, 3)
    XCTAssertEqual(calls.count, 20, "one request per cover when hosts answer in time")
  }

  /// A slow host brings in one more host after the delay, not all of them at once,
  /// and the host that answered is tried first next time.
  func testCoverFallbackIsStaggeredAndLearns() async {
    let probe = Probe()
    let net = CoverNetwork(hedgeDelay: .milliseconds(300), fetch: cover(probe, slow: ["p1.music.126.net"]))
    let clock = ContinuousClock()
    let start = clock.now
    let data = await net.data(key: "a", hosts: hosts, url: url)
    let took = start.duration(to: clock.now)
    XCTAssertEqual(data.map { String(decoding: $0, as: UTF8.self) }, "p2.music.126.net")
    XCTAssertLessThan(took, .seconds(2), "did not wait for the slow host")
    let calls = await probe.calls
    XCTAssertEqual(calls, ["p1.music.126.net", "p2.music.126.net"], "staggered, not six at once")
    let preferred = await net.preferred
    XCTAssertEqual(preferred, "p2.music.126.net")
    _ = await net.data(key: "b", hosts: hosts, url: url)
    let after = await probe.calls
    XCTAssertEqual(after.last, "p2.music.126.net", "learned host goes first")
    XCTAssertEqual(after.count, 3)
  }

  /// A host that fails outright is skipped at once, and every host failing ends with nil.
  func testCoverFailingHostsMoveOnAndEnd() async {
    let probe = Probe()
    let net = CoverNetwork(hedgeDelay: .seconds(5), fetch: cover(probe, failing: ["p1.music.126.net", "p2.music.126.net"]))
    let data = await net.data(key: "a", hosts: hosts, url: url)
    XCTAssertEqual(data.map { String(decoding: $0, as: UTF8.self) }, "p3.music.126.net")
    let none = CoverNetwork(hedgeDelay: .seconds(5), fetch: cover(Probe(), failing: Set(hosts)))
    let empty = await none.data(key: "x", hosts: hosts, url: url)
    XCTAssertNil(empty)
  }
}

extension RoundTests {
  func testCloudDiskMixedUploadRows() throws {
    let data = Data(#"""
    {"code":200,"size":12345678912,"maxSize":"549755813888","count":"6","hasMore":1,
     "data":[{"simpleSong":{"id":12,"name":"原曲","ar":[{"name":"歌手"}],"al":{"name":"专辑"}}},
             {"songId":"34","songName":"我的歌","artist":"我","simpleSong":null},
             {"simpleSong":{"id":"56","name":"录音","ar":[{"name":null}],"dt":"30000"}},
             {"songId":78,"fileName":"Demo.mp3"},null]}
    """#.utf8)
    let page = try JSONDecoder().decode(CloudDiskPage.self, from: data)
    XCTAssertEqual(page.used, 12345678912)
    XCTAssertEqual(page.capacity, 549755813888)
    XCTAssertEqual(page.tracks.map(\.title), ["原曲", "我的歌", "录音", "Demo.mp3"])
    XCTAssertEqual(page.tracks[0].artist, "歌手")
    XCTAssertEqual(page.tracks[2].durationMS, 30000)
    var pager = Pager<MusicTrack>()
    pager.absorb(page.tracks, serverHasMore: try XCTUnwrap(page.hasMore), rawCount: page.rawCount)
    XCTAssertEqual(pager.cursor, 5)
    XCTAssertTrue(pager.more)
  }

  func testCloudDiskEmptyAndInvalid() throws {
    let data = Data(#"{"data":[],"size":"0","maxSize":123,"hasMore":false}"#.utf8)
    let empty = try JSONDecoder().decode(CloudDiskPage.self, from: data)
    XCTAssertEqual(empty.capacity, 123)
    XCTAssertEqual(empty.hasMore, false)
    XCTAssertThrowsError(try JSONDecoder().decode(CloudDiskPage.self, from: Data("{}".utf8)))
  }
}

@MainActor private final class HomeFixture: LibraryFeeds {
  var error: Error?
  var picksCalls = 0
  var chartCalls = 0
  var chartError: Error?
  var listID: Int64 = 321
  var delay = Duration.zero
  let track = MusicTrack(id: TrackID(platform: .cloud, origin: .online, rawID: "801347"),
                         title: "离线测试", artist: "测试", album: nil, artwork: nil, durationMS: 2000, isrc: nil)
  func favorites(for user: Int64) async throws -> [MusicTrack] { try await dailySongs() }
  func dailySongs() async throws -> [MusicTrack] {
    if let error { throw error }
    return [track]
  }
  func playlists(for account: MusicAccount) async throws -> [CloudList] { [] }
  func recommendedLists(limit: Int) async throws -> [CloudList] {
    picksCalls += 1
    try? await Task.sleep(for: delay)
    if let error { throw error }
    return [CloudList(id: listID, name: "上次推荐")]
  }
  func charts() async throws -> [CloudList] {
    chartCalls += 1
    if let error = chartError ?? error { throw error }
    return [CloudList(id: 234, name: "上次榜单")]
  }
}

extension RoundTests {
  func testHomeSnapshotSurvivesFailureAndSeparatesOwners() async {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let feeds = HomeFixture()
    let owner = MusicAccount(platform: .cloud, userID: "935", nickname: "A", membership: nil)
    let first = CloudConnection(cacheRoot: root)
    await first.loadSections(for: owner, from: feeds)
    await first.loadCharts(from: feeds)
    let next = CloudConnection(cacheRoot: root)
    feeds.error = URLError(.timedOut)
    await next.loadSections(for: owner, from: feeds)
    await next.loadCharts(from: feeds)
    XCTAssertEqual(next.daily, first.daily)
    XCTAssertEqual(next.liked, first.liked)
    XCTAssertEqual(next.charts.first?.id, 234)
    XCTAssertEqual(next.recommended.first?.id, 321)
    XCTAssertTrue(next.cacheLabel?.contains("每日推荐") == true)
    XCTAssertTrue(next.cacheLabel?.contains("排行榜") == true)
    let second = MusicAccount(platform: .cloud, userID: "936", nickname: "B", membership: nil)
    await next.loadSections(for: second, from: feeds)
    XCTAssertTrue(next.daily.isEmpty && next.liked.isEmpty && next.charts.isEmpty && next.recommended.isEmpty)
    XCTAssertNil(next.cacheLabel)
    await next.loadSections(for: owner, from: feeds)
    XCTAssertFalse(next.daily.isEmpty)
    next.signedOut()
    XCTAssertTrue(next.daily.isEmpty && next.charts.isEmpty && next.recommended.isEmpty && next.liked.isEmpty)
    XCTAssertNil(next.cacheLabel)
  }

  func testConcurrentRefreshSharesWorkAndSignOutDropsLateReply() async {
    let feeds = HomeFixture()
    feeds.delay = .milliseconds(100)
    let model = CloudConnection(feeds: feeds)
    async let a: Void = model.refresh()
    async let b: Void = model.refresh()
    _ = await (a, b)
    XCTAssertEqual(feeds.picksCalls, 1)
    XCTAssertEqual(model.recommended.first?.id, 321)
    let pending = Task { await model.refresh() }
    while feeds.picksCalls < 2 { await Task.yield() }
    model.signedOut()
    await pending.value
    XCTAssertTrue(model.recommended.isEmpty && model.charts.isEmpty && model.pending.isEmpty)
  }

  func testRefusalAndLoginAreNeverNetworkRetries() async {
    for (code, word) in [(301, "重新登录"), (-461, "拒绝"), (429, "拒绝")] {
      let feeds = HomeFixture()
      feeds.error = LoginIssue.server(code)
      let model = CloudConnection(feeds: feeds)
      await model.refresh()
      XCTAssertTrue(model.problem?.contains(word) == true)
      XCTAssertFalse(model.canRecover)
      XCTAssertThrowsError(try model.service.check(Data("{\"code\":\(code)}".utf8))) { error in
        XCTAssertEqual(PlaybackErrors.classify(error).1, code)
      }
    }
  }
}

extension RoundTests {
  func testHomeNetworkChangeAfterExhaustedRetryCoalescesAndSkipsRefusal() async throws {
    let network = NetworkMonitor(monitoring: false)
    let feeds = HomeFixture()
    let model = CloudConnection(feeds: feeds, network: network, recoveryInterval: .milliseconds(700))
    network.onRestore = { [weak model] in model?.pathRestored() }
    network.update(.wifi)
    feeds.error = URLError(.timedOut)
    feeds.chartError = LoginIssue.server(-460)
    await model.refresh()
    model.recoverIfNeeded()
    await waitFor(2) { feeds.picksCalls == 2 && model.pending.isEmpty }
    XCTAssertEqual(feeds.picksCalls, 2)
    XCTAssertFalse(model.canRecover)
    model.recoverIfNeeded()
    network.update(.wifi, constrained: true)
    XCTAssertFalse(model.canRecover)
    feeds.error = nil
    network.update(.offline)
    network.update(.wifi)
    network.update(.cellular, expensive: true)
    network.update(.wifi)
    try await Task.sleep(for: .milliseconds(420))
    XCTAssertEqual(feeds.picksCalls, 2)
    await waitFor(2) { model.recommended.first?.id == 321 }
    XCTAssertEqual(feeds.picksCalls, 3)
    XCTAssertEqual(feeds.chartCalls, 1)
    XCTAssertEqual(model.failures, [.charts])
    XCTAssertFalse(model.canRecover)
    XCTAssertTrue(model.problem?.contains("-460") == true)
  }

  func testHomePathChangeDuringRequestIsRememberedWithoutRetryingExpiredLogin() async {
    let network = NetworkMonitor(monitoring: false)
    let feeds = HomeFixture()
    let model = CloudConnection(feeds: feeds, network: network, recoveryInterval: .milliseconds(100))
    network.onRestore = { [weak model] in model?.pathRestored() }
    network.update(.wifi)
    feeds.delay = .milliseconds(180)
    feeds.chartError = LoginIssue.http(401)
    feeds.error = URLError(.networkConnectionLost)
    let initial = Task { await model.refresh() }
    await waitFor(2) { feeds.picksCalls == 1 }
    network.update(.cellular)
    await initial.value
    feeds.error = nil
    await waitFor(2) { !model.recommended.isEmpty }
    XCTAssertEqual(feeds.picksCalls, 2)
    XCTAssertEqual(feeds.chartCalls, 1)
    XCTAssertEqual(model.failures, [.charts])
    XCTAssertTrue(model.problem?.contains("重新登录") == true)
  }

  func testHomeCacheFIFOAndReadAfterSignOut() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = MusicAccount(platform: .cloud, userID: "201", nickname: "A", membership: nil)
    let feeds = HomeFixture()
    let first = CloudConnection(cacheRoot: root)
    await first.loadSections(for: owner, from: feeds)
    feeds.listID = 900
    await first.loadSections(for: owner, from: feeds)
    first.signedOut()
    feeds.error = URLError(.timedOut)
    let latest = CloudConnection(cacheRoot: root)
    await latest.loadSections(for: owner, from: feeds)
    XCTAssertEqual(latest.recommended.first?.id, 900)
    let cold = CloudConnection(cacheRoot: root)
    CloudConnection.cacheQueue.suspend()
    let pending = Task { await cold.loadSections(for: owner, from: feeds) }
    await Task.yield()
    try? await Task.sleep(for: .milliseconds(50))
    cold.signedOut()
    CloudConnection.cacheQueue.resume()
    await pending.value
    XCTAssertTrue(cold.recommended.isEmpty && cold.daily.isEmpty && cold.liked.isEmpty)
    XCTAssertNil(cold.cacheLabel)
    XCTAssertTrue(cold.pending.isEmpty)
  }
}

extension RoundTests {
  func testOrderedIndexWritesAndImmediateSwitch() async throws {
    let (center, dir, prefs, name) = tempCenter()
    defer { try? FileManager.default.removeItem(at: dir); prefs.removePersistentDomain(forName: name) }
    center.use(account: "111")
    for i in 1...12 { try center.adopt(tempAudio(), track: track(String(i)), resource: nil) }
    center.delete(["4", "7", "12"])
    let ids = center.completed.map(\.id)
    center.use(account: "222")
    XCTAssertTrue(center.completed.isEmpty)
    center.use(account: "111")
    XCTAssertEqual(center.completed.map(\.id), ids)
    center.delete(Set(ids))
    await center.flushIndex()
    let data = try Data(contentsOf: dir.appendingPathComponent("u111/index.json"))
    XCTAssertTrue(try JSONDecoder().decode([DownloadRecord].self, from: data).isEmpty)
  }

  func testPauseBeforeDownloadURLArrives() async throws {
    let (center, dir, prefs, name) = tempCenter()
    defer { try? FileManager.default.removeItem(at: dir); prefs.removePersistentDomain(forName: name) }
    prefs.set(false, forKey: DownloadCenter.wifiOnlyKey)
    var started = false
    center.resolve = { _ in
      started = true
      try await Task.sleep(for: .milliseconds(200))
      throw URLError(.timedOut)
    }
    let songs = OnlineCatalog.shared.songs(for: [track("fixture-paused")])
    XCTAssertEqual(center.enqueue(songs), 1)
    await waitFor { started }
    center.pause("fixture-paused")
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(center.jobs.first?.state, .paused)
    center.cancel("fixture-paused")
    XCTAssertTrue(center.jobs.isEmpty)
  }
}

extension RoundTests {
  func testWiFiOnlySuspendsActiveResolutionAndHonorsManualPause() async throws {
    let (center, dir, prefs, name) = tempCenter()
    defer { try? FileManager.default.removeItem(at: dir); prefs.removePersistentDomain(forName: name) }
    let network = NetworkMonitor(monitoring: false)
    center.isMetered = { network.expensive }
    network.onCostChange = { [weak center] in center?.pump() }
    network.update(.wifi)
    var calls = 0
    center.resolve = { _ in
      calls += 1
      try await Task.sleep(for: .milliseconds(300))
      throw URLError(.timedOut)
    }
    let songs = OnlineCatalog.shared.songs(for: [track("fixture-wifi")])
    XCTAssertEqual(center.enqueue(songs), 1)
    await waitFor { calls == 1 }
    network.update(.cellular, expensive: true)
    XCTAssertEqual(center.jobs.first?.state, .waitingForWiFi)
    network.update(.wifi)
    await waitFor { calls == 2 }
    XCTAssertEqual(center.active, 1)
    center.pause("fixture-wifi")
    network.update(.cellular, expensive: true)
    network.update(.wifi)
    try await Task.sleep(for: .milliseconds(350))
    XCTAssertEqual(calls, 2)
    XCTAssertEqual(center.jobs.first?.state, .paused)
    center.cancel("fixture-wifi")
  }

  func testBluetoothOffsetOnlyAffectsBluetoothLyrics() throws {
    let name = UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { prefs.removePersistentDomain(forName: name) }
    prefs.set(0.35, forKey: LyricSettings.offsetKey)
    prefs.set(-0.2, forKey: LyricSettings.bluetoothKey)
    let timing = LyricTiming(times: [1, 3.25], count: 2, interval: 0, duration: 10)
    for bluetooth in [true, false] {
      let offset = LyricSettings.offset(bluetooth: bluetooth, prefs: prefs)
      XCTAssertEqual(offset, bluetooth ? 0.15 : 0.35, accuracy: 0.00001)
      let target = try XCTUnwrap(timing.target(1, offset: offset))
      XCTAssertEqual(timing.focus(at: target + offset), 1)
    }
  }
}

extension RoundTests {
  func testQueueUndoAndSongCalibration() throws {
    let name = UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { prefs.removePersistentDomain(forName: name) }
    let player = Player(prefs: prefs)
    player.accountChanged()
    player.volume = 0
    let songs = makeSongs(4, base: 845000)
    player.select(songs[1], in: songs, from: "测试专辑")
    player.pauseIfPlaying()
    player.seek(12.5)
    player.calibrateSong(-0.347)
    player.clearUpcoming()
    XCTAssertEqual(player.queue.count, 2)
    player.undoClear()
    XCTAssertEqual(player.queue, songs)
    player.clearQueue()
    XCTAssertTrue(player.canRestoreClearedQueue)
    player.undoClear()
    XCTAssertFalse(player.playbackRequested)
    XCTAssertEqual(player.current, songs[1])
    XCTAssertEqual(player.queueSource, "测试专辑")
    XCTAssertEqual(player.position, 12.5, accuracy: 0.01)
    XCTAssertEqual(player.songOffset, -0.35, accuracy: 0.001)
    player.move(1)
    player.pauseIfPlaying()
    XCTAssertEqual(player.songOffset, 0)
    player.clearQueue()
    player.accountChanged()
    XCTAssertFalse(player.canRestoreClearedQueue)
  }

  func testAdaptiveTransitions() {
    var t = TransitionSettings()
    t.mode = .crossfade
    t.adaptive = true
    func overlap(_ length: Double, _ end: Double?, _ start: Double?, preview: Bool = false) -> Double {
      t.overlap(outgoing: 180, incoming: length, lastWordEnd: end, firstWord: start, preview: preview)
    }
    XCTAssertEqual(overlap(200, 177, 2), 2)
    XCTAssertEqual(overlap(200, 179.9, nil), 0)
    XCTAssertEqual(overlap(25, nil, nil), 2.5)
    XCTAssertEqual(overlap(200, nil, nil, preview: true), 0)
    XCTAssertEqual(overlap(200, nil, nil), 6)
    t.adaptive = false
    XCTAssertEqual(overlap(200, 179.9, 1), 6)
    XCTAssertEqual(overlap(4, nil, nil), 0)
    XCTAssertEqual(overlap(15, nil, nil), 0)
    XCTAssertEqual(overlap(16, nil, nil), 6)
  }
}

extension RoundTests {
  func testRadioPreservesOrderWithinRecentAndFreshGroups() {
    let songs = makeSongs(5)
    let order = RadioSelection.prioritize(songs, avoiding: [songs[2].id, songs[0].id])
    XCTAssertEqual(order, [songs[1], songs[3], songs[4], songs[0], songs[2]])
  }

  func testDiskRefreshAndOffset() async throws {
    let model = DiskPages()
    let decoder = JSONDecoder()
    let first = try decoder.decode(CloudDiskPage.self, from: Data(#"{"data":[{"songId":871001,"songName":"甲"},null],"hasMore":true}"#.utf8))
    let second = try decoder.decode(CloudDiskPage.self, from: Data(#"{"data":[{"songId":871001,"songName":"甲"},{"songId":871002,"songName":"乙"}],"hasMore":false}"#.utf8))
    await model.load { _ in first }
    await model.load { offset in
      XCTAssertEqual(offset, 2)
      return second
    }
    XCTAssertEqual(model.skipped, 1)
    XCTAssertEqual(model.songs.map(\.title), ["甲", "乙"])
    await model.load(refresh: true) { _ in throw URLError(.timedOut) }
    XCTAssertNotNil(model.failure)
    XCTAssertTrue(model.retryRefresh)
    XCTAssertEqual(model.songs.count, 2)
    await model.load(refresh: true) { _ in
      await model.load(refresh: true) { _ in second }
      return first
    }
    XCTAssertNil(model.failure)
    XCTAssertEqual(model.skipped, 0)
    XCTAssertFalse(model.pager.more)
    XCTAssertEqual(model.songs.count, 2)
  }

  func testPlaylistCollaboratorsAndLibraryAlbumSearch() {
    var item = MusicTrack(id: track("872001").id, title: "歌曲", artist: "甲 / 乙", album: "春日",
                          artwork: nil, durationMS: nil, isrc: nil)
    item.artists = [ArtistRef(id: 1, name: "甲"), ArtistRef(id: 2, name: "乙"), ArtistRef(id: 0, name: "未知")]
    item.albumID = 12
    let index = PlaylistIndex([item, item])
    XCTAssertEqual(index.artists.map(\.id), [1, 2])
    XCTAssertEqual(index.albums.map(\.id), [12])
    let songs = OnlineCatalog.shared.songs(for: [item])
    XCTAssertEqual(LibrarySongs.match(songs + songs, query: " 春日 ").map(\.title), ["歌曲"])
  }
}

extension RoundTests {
  func testRadioTailStaysInQueueUntilRefill() async {
    let songs = makeSongs(6, base: 886000)
    let player = Player()
    player.volume = 0
    defer { player.pauseIfPlaying(); player.restoreQueue() }
    player.startRoaming(songs[1], in: Array(songs.prefix(2)), source: "探索新歌", autoplay: false) {
      Array(songs.dropFirst())
    }
    XCTAssertEqual(player.queueSource, "探索新歌")
    XCTAssertFalse(player.playbackRequested)
    player.skipRoaming(songs[1])
    XCTAssertTrue(player.queue.contains(player.current))
    await waitFor { player.current == songs[2] }
    XCTAssertEqual(player.current, songs[2])
    XCTAssertFalse(player.queue.contains(songs[1]))
    XCTAssertEqual(player.queue.count, 5)
  }
}

extension RoundTests {
  func testLatestSearchWinsAndReturningKeepsPages() async {
    let state = SearchResults()
    let old = SearchResults.Request(term: "甲", category: "歌曲", owner: nil, retry: 0)
    let new = SearchResults.Request(term: "乙", category: "歌曲", owner: nil, retry: 0)
    await state.load(old) {
      await state.load(new) { .init(songs: [track("901")], cursor: 1) }
      return .init(songs: [track("900")])
    }
    XCTAssertEqual(state.page?.songs.first?.id.rawID, "901")
    await state.append(new) { offset in
      XCTAssertEqual(offset, 1)
      return .init(songs: [track("902")], cursor: 2)
    }
    await state.load(new) { XCTFail("返回时不应重置列表"); return .init() }
    XCTAssertEqual(state.page?.count, 2)
    await state.append(new) { _ in
      await state.load(old) { .init(songs: [track("903")], cursor: 1) }
      await state.load(new) { .init(songs: [track("904")], cursor: 1) }
      return .init(songs: [track("905")], cursor: 3)
    }
    XCTAssertEqual(state.page?.songs.map { $0.id.rawID }, ["904"])
    XCTAssertFalse(state.loadingMore)
  }

  func testSearchPaginationRetryKeepsCursor() async {
    let state = SearchResults()
    let input = SearchResults.Request(term: "甲", category: "歌曲", owner: nil, retry: 0)
    await state.load(input) { .init(songs: [track("906")], cursor: 2) }
    await state.append(input) { _ in throw URLError(.timedOut) }
    XCTAssertNotNil(state.moreFailure)
    XCTAssertEqual(state.page?.count, 1)
    await state.append(input) { offset in
      XCTAssertEqual(offset, 2)
      return .init(songs: [track("906"), track("907")], cursor: 4, more: false)
    }
    XCTAssertNil(state.moreFailure)
    XCTAssertEqual(state.page?.count, 2)
    XCTAssertEqual(state.page?.cursor, 4)
  }

  func testPlayNextBatchKeepsOrderAndCurrent() {
    let player = Player()
    player.volume = 0
    let mode = player.mode
    defer { player.setMode(mode) }
    let songs = makeSongs(6, base: 887000)
    player.setMode(.sequence)
    player.select(songs[1], in: Array(songs.prefix(4)), from: "歌单")
    player.pauseIfPlaying()
    player.playNext([songs[3], songs[1], songs[4], songs[3], songs[0]])
    XCTAssertEqual(player.queue, [songs[1], songs[3], songs[4], songs[0], songs[2]])
    XCTAssertEqual(player.current, songs[1])
    XCTAssertEqual(player.queueSource, "歌单")
    XCTAssertFalse(player.playbackRequested)
    let ordered = player.queue
    player.setMode(.shuffle)
    player.playNext([songs[5], songs[3]])
    XCTAssertEqual(Array(player.queue.prefix(3)), [songs[1], songs[5], songs[3]])
    player.setMode(.sequence)
    XCTAssertEqual(player.queue, ordered + [songs[5]])
  }
}

extension RoundTests {
  func testCoverThumbnailPixelBudget() throws {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let data = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 600), format: format).pngData { ctx in
      UIColor.red.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 1200, height: 600))
    }
    let small = try XCTUnwrap(OnlineCatalog.decodeCover(data, size: 160)?.cgImage)
    XCTAssertEqual(small.width, 160)
    XCTAssertEqual(small.height, 80)
    XCTAssertEqual(OnlineCatalog.decodeCover(data, size: 600)?.cgImage?.width, 600)
    XCTAssertNil(OnlineCatalog.decodeCover(Data(), size: 160))
  }

  func testLeavingCoverCancelsUnusedFetchWithoutHostPenalty() async {
    let probe = Probe()
    let net = CoverNetwork(limit: 1, hedgeDelay: .seconds(5), fetch: cover(probe, slow: [hosts[0]]))
    let list = hosts
    let request = Task { await net.data(key: "gone", hosts: list) { URL(string: "https://" + $0) } }
    for _ in 0..<100 {
      if await net.started > 0 { break }
      try? await Task.sleep(for: .milliseconds(10))
    }
    request.cancel()
    let result = await request.value
    XCTAssertNil(result)
    let order = await net.ordered(list)
    XCTAssertEqual(order, list)
    let started = await net.started
    XCTAssertEqual(started, 1)
  }

  func testLeavingOneCoverKeepsOtherReader() async {
    let probe = Probe()
    let net = CoverNetwork(fetch: cover(probe, delay: .milliseconds(300)))
    let list = hosts
    let first = Task { await net.data(key: "shared", hosts: list) { URL(string: "https://" + $0) } }
    let second = Task { await net.data(key: "shared", hosts: list) { URL(string: "https://" + $0) } }
    try? await Task.sleep(for: .milliseconds(80))
    first.cancel()
    let firstResult = await first.value
    let secondResult = await second.value
    XCTAssertNil(firstResult)
    XCTAssertNotNil(secondResult)
    let started = await net.started
    XCTAssertEqual(started, 1)
  }

  func testCatalogSkipsWritingRepeatedViews() async throws {
    let name = UUID().uuidString
    let file = URL.temporaryDirectory.appendingPathComponent(name + ".json")
    let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { prefs.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: file) }
    let item = track("9501")
    try JSONEncoder().encode([item]).write(to: file)
    let stamp = Date(timeIntervalSince1970: 1_700_000_000)
    try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
    let catalog = OnlineCatalog(defaults: prefs, file: file)
    for _ in 0..<50 { _ = catalog.songs(for: [item]) }
    try await Task.sleep(for: .milliseconds(1250))
    XCTAssertEqual(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, stamp)
    var richer = item
    richer.albumID = 123
    _ = catalog.song(for: richer)
    await waitFor(4) { OnlineCatalog(defaults: prefs, file: file).track(-9501)?.albumID == 123 }
    XCTAssertEqual(OnlineCatalog(defaults: prefs, file: file).track(-9501)?.albumID, 123)
  }
}

extension RoundTests {
  func testLibraryShelfOrderAndAccountIsolation() throws {
    let name = UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { prefs.removePersistentDomain(forName: name) }
    let first = LibraryShelf(owner: "u1", defaults: prefs)
    let album = ShelfItem.album(CloudAlbum(id: 8, name: "专辑"))
    let artist = ShelfItem.artist(CloudArtist(id: 8, name: "艺人"))
    let list = ShelfItem.list(CloudList(id: 8, name: "歌单"))
    let merged = LibraryShelf.merged([[album, list], [artist], [album]])
    XCTAssertEqual(merged.map(\.id), ["album/8","artist/8","list/8"])
    first.observe(merged.map(\.id), complete: true)
    first.observe(["song/netease/-2", list.id], complete: false)
    XCTAssertEqual(first.order, ["song/netease/-2", album.id, artist.id, list.id])
    first.setPins([album.id, artist.id, list.id, album.id], on: true)
    first.move(IndexSet(integer: 1), to: 0, visible: [album.id, list.id])
    let again = LibraryShelf(owner: "u1", defaults: prefs)
    XCTAssertEqual(again.arranged(merged, pinned: true).map(\.id), [list.id, artist.id, album.id])
    again.setPins([artist.id, list.id], on: false)
    XCTAssertEqual(again.pins, [album.id])
    XCTAssertTrue(LibraryShelf(owner: "u2", defaults: prefs).pins.isEmpty)
    XCTAssertTrue(LibraryShelf(owner: "guest", defaults: prefs).order.isEmpty)
  }

  func testLibrarySongIndexPartialAndColdRestore() throws {
    let name = UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { prefs.removePersistentDomain(forName: name) }
    let shelf = LibraryShelf(owner: "u1", defaults: prefs)
    let songs = OnlineCatalog.shared.songs(for: [track("832901"),track("832902")])
    shelf.observe(["list/9","album/3"], complete: true)
    shelf.update("list/9", songs: songs, complete: true)
    shelf.update("album/3", songs: songs, complete: true)
    shelf.update("album/3", songs: [songs[1]], complete: false)
    XCTAssertTrue(shelf.retry.contains("album/3"))
    XCTAssertEqual(shelf.indexed["album/3"]?.count, 2)
    XCTAssertEqual(LibrarySongs.match(shelf.indexed.values.flatMap { $0 }, query: "").count, 2)
    shelf.saveIndex()
    let restored = LibraryShelf(owner: "u1", defaults: prefs)
    restored.restoreIndex()
    XCTAssertEqual(restored.indexed["list/9"], songs)
    XCTAssertEqual(restored.indexed["album/3"]?.count, 2)
    XCTAssertTrue(restored.retry.contains("album/3"))
    restored.failed("list/9")
    restored.update("album/3", songs: songs, complete: true)
    restored.saveIndex()
    let afterFailure = LibraryShelf(owner: "u1", defaults: prefs)
    afterFailure.restoreIndex()
    XCTAssertEqual(afterFailure.indexed["list/9"], songs)
    XCTAssertEqual(afterFailure.retry, ["list/9"])
    restored.observe([], complete: false)
    XCTAssertNotNil(restored.indexed["list/9"])
    restored.observe([], complete: true)
    XCTAssertTrue(restored.indexed.isEmpty)
    let other = LibraryShelf(owner: "u2", defaults: prefs)
    other.restoreIndex()
    XCTAssertTrue(other.indexed.isEmpty)
  }
}

extension RoundTests {
  func testThemeOrderCoversEveryHour() {
    for hour in 0..<24 {
      let themes = MusicTheme.ordered(hour: hour)
      XCTAssertEqual(themes.count, 6)
      XCTAssertEqual(Set(themes.map(\.id)), Set(MusicTheme.scenes.map(\.id)))
    }
    XCTAssertEqual(MusicTheme.ordered(hour: 7).first?.id, "清晨")
    XCTAssertEqual(MusicTheme.ordered(hour: 0).first?.id, "夜晚")
  }

  func testRadioChannelsPreserveSavedIndices() {
    for index in -1...4 { XCTAssertNil(RadioSelection.category(index)) }
    XCTAssertEqual(RadioSelection.standard[3], "心动模式")
    XCTAssertEqual(RadioSelection.standard[4], "我喜欢的音乐")
    let themes = MusicTheme.scenes.map(\.id) + MusicTheme.styles
    XCTAssertEqual((5..<(5 + themes.count)).compactMap(RadioSelection.category), themes)
    XCTAssertNil(RadioSelection.category(5 + themes.count))
  }
}

extension RoundTests {
  private func comment(_ id: Int64) throws -> ThreadComment {
    try JSONDecoder().decode(ThreadComment.self, from: Data("{\"commentId\":\(id)}".utf8))
  }

  func testReplyPagesDeduplicateAndStopOnStaleCursor() throws {
    var feed = CommentFeed()
    let root = try comment(1), a = try comment(2), b = try comment(3)
    feed.append(.init(comments: [root, a, a], total: 0, more: true, cursor: "9"), requiresCursor: true, parentID: 1)
    XCTAssertEqual(feed.items.map(\.id), [2])
    XCTAssertTrue(feed.more)
    feed.append(.init(comments: [a], total: 0, more: true, cursor: "8"), requiresCursor: true, parentID: 1)
    XCTAssertTrue(feed.more)
    feed.append(.init(comments: [a, b], total: 0, more: true, cursor: "8"), requiresCursor: true, parentID: 1)
    XCTAssertEqual(feed.items.map(\.id), [2, 3])
    XCTAssertFalse(feed.more)
  }

  func testCommentsLocalChangesSurvivePageOverlap() throws {
    var feed = CommentFeed()
    let root = try comment(1), reply = try comment(2)
    feed.append(.init(comments: [root], total: 1, more: true, cursor: nil), requiresCursor: false)
    feed.posted(reply, target: 1, insert: true)
    XCTAssertEqual(feed.items.first?.id, 2)
    XCTAssertEqual(feed.items.last?.replies, 1)
    feed.remove(2)
    feed.adjustReplies(1, by: -1)
    feed.append(.init(comments: [root, reply], total: 1, more: false, cursor: nil), requiresCursor: false)
    XCTAssertEqual(feed.items.map(\.id), [1])
    XCTAssertEqual(feed.items.first?.replies, 0)
    XCTAssertEqual(feed.total, 1)
  }
}

extension RoundTests {
  func testFloorOmitsOnlyDuplicateRootQuote() throws {
    func decode(_ json: String) throws -> ThreadComment {
      try JSONDecoder().decode(ThreadComment.self, from: Data(json.utf8))
    }
    let parent = try decode(#"{"commentId":1,"user":{"userId":4},"content":"原文"}"#)
    let direct = try decode(#"{"commentId":2,"beReplied":[{"user":{"userId":4},"content":"原文"}]}"#)
    let nested = try decode(#"{"commentId":3,"beReplied":[{"user":{"userId":4},"content":"补充"}]}"#)
    XCTAssertNil(direct.visibleQuote(under: parent))
    XCTAssertEqual(direct.visibleQuote(under: nil)?.content, "原文")
    XCTAssertEqual(nested.visibleQuote(under: parent)?.content, "补充")
  }
}

extension RoundTests {
  func testAlbumOrderingAndDiscNormalization() throws {
    let rows = try JSONDecoder().decode([CloudSong].self, from: Data(#"""
      [{"id":3,"cd":2,"no":"1","al":{"id":5}},
       {"id":2,"cd":"CD 01","no":2,"al":{"id":5}},
       {"id":1,"disc":"Disc 1","position":"1","al":{"id":5}}]
      """#.utf8))
    let tracks = AlbumDisc.ordered(rows.map(\.track))
    XCTAssertEqual(tracks.map(\.id.rawID), ["1", "2", "3"])
    XCTAssertTrue(TransitionSettings.continuesAlbum(tracks[0], tracks[1]))
    XCTAssertTrue(TransitionSettings.continuesAlbum(tracks[1], tracks[2]))
    var next = tracks[2]
    next.disc = "CD 3"
    XCTAssertFalse(TransitionSettings.continuesAlbum(tracks[1], next))
    next.disc = "2"
    next.trackNumber = 3
    XCTAssertTrue(TransitionSettings.continuesAlbum(tracks[1], next))
  }

  func testIncompleteAlbumRetainsPublisherOrder() throws {
    let rows = try JSONDecoder().decode([CloudSong].self, from: Data(#"""
      [{"id":1,"cd":"B","no":2},{"id":2,"cd":"B"},{"id":3,"cd":"B","no":1},
       {"id":4,"cd":"A","no":2},{"id":5,"cd":"A","no":2},{"id":6,"cd":"A","no":1}]
      """#.utf8))
    let tracks = rows.map(\.track)
    XCTAssertEqual(AlbumDisc.ordered(tracks).map(\.id), tracks.map(\.id))
  }
}

extension RoundTests {
  func testWordLyricsKeepPlainCreditsWithoutDuplicates() {
    let lyrics = RichLyrics.build(lrc: "[00:00]作曲：甲\n[00:01]作词：乙\n[00:03]春",
                                  yrc: "[0,1000](0,1000,0)作曲：甲\n[3000,500](3000,500,0)春",
                                  translation: nil, romaji: nil)
    XCTAssertEqual(lyrics.credits, [.init(role: "作曲", names: "甲"), .init(role: "作词", names: "乙")])
    XCTAssertEqual(lyrics.lines.map(\.text), ["春"])
    XCTAssertTrue(lyrics.hasWords)
  }
}

extension RoundTests {
  func testQueueBatchMovesAndUndoKeepPlaybackPosition() {
    let player = Player()
    player.volume = 0
    let mode = player.mode
    defer { player.setMode(mode) }
    player.setMode(.sequence)
    let songs = makeSongs(6, base: 901000)
    player.select(songs[2], in: songs, from: "队列测试")
    player.pauseIfPlaying()
    player.seek(27)
    player.moveToEnd([songs[4].id, songs[0].id, songs[2].id])
    XCTAssertEqual(player.queue, [1,2,3,5,0,4].map { songs[$0] })
    XCTAssertEqual(player.queueUndoTitle, "撤销排序")
    player.undoQueueEdit()
    XCTAssertEqual(player.queue, songs)
    player.playNext([songs[0], songs[5]])
    XCTAssertEqual(player.queue, [1,2,0,5,3,4].map { songs[$0] })
    player.undoQueueEdit()
    XCTAssertEqual(player.queue, songs)
    XCTAssertEqual(player.current, songs[2])
    XCTAssertEqual(player.position, 27, accuracy: 0.01)
    XCTAssertEqual(player.queueSource, "队列测试")
    XCTAssertFalse(player.playbackRequested)
    XCTAssertNil(player.queueUndoTitle)
  }

  func testRemoveUndoDoesNotInterruptReplacementTrack() {
    let player = Player()
    player.volume = 0
    let mode = player.mode
    defer { player.setMode(mode) }
    player.setMode(.sequence)
    let songs = makeSongs(5, base: 902000)
    player.select(songs[1], in: songs)
    player.pauseIfPlaying()
    player.remove([songs[1].id, songs[2].id])
    XCTAssertEqual(player.current, songs[3])
    XCTAssertEqual(player.queueUndoTitle, "撤销移除")
    player.seek(19)
    player.remove([songs[2].id])
    player.undoQueueEdit()
    XCTAssertEqual(player.current, songs[3])
    XCTAssertEqual(player.position, 19, accuracy: 0.01)
    XCTAssertEqual(player.queue, songs)
    XCTAssertFalse(player.playbackRequested)
  }

  func testQueueUndoRestoresShuffleAndRespectsAccountChange() {
    let player = Player()
    player.volume = 0
    let mode = player.mode
    defer { player.setMode(mode) }
    let songs = makeSongs(5, base: 903000)
    player.setMode(.sequence)
    player.select(songs[2], in: songs)
    player.pauseIfPlaying()
    player.setMode(.shuffle)
    let shuffled = player.queue
    player.remove([songs[3].id])
    player.undoQueueEdit()
    XCTAssertEqual(player.queue, shuffled)
    player.setMode(.sequence)
    XCTAssertEqual(player.queue, songs)
    player.reorder(IndexSet(integer: 3), to: 5)
    XCTAssertNotNil(player.queueUndoTitle)
    player.accountChanged()
    XCTAssertNil(player.queueUndoTitle)
  }
}

extension RoundTests {
  func testPendingDownloadsSurviveRelaunchAndSwitch() async throws {
    let (center, dir, prefs, name) = tempCenter()
    defer { try? FileManager.default.removeItem(at: dir); prefs.removePersistentDomain(forName: name) }
    center.use(account: "12")
    center.isConnected = { false }
    var unavailable = track("9133")
    unavailable.unplayable = "暂不可用"
    let songs = OnlineCatalog.shared.songs(for: [track("9131"), track("9132"), unavailable])
    XCTAssertEqual(center.enqueue(songs), 2)
    center.pause("9132")
    await center.flushIndex()
    let fresh = DownloadCenter(base: dir, prefs: prefs)
    fresh.isMetered = { false }
    var calls = [String]()
    fresh.resolve = { id in calls.append(id.rawID); throw URLError(.timedOut) }
    fresh.use(account: "13")
    XCTAssertTrue(fresh.jobs.isEmpty)
    fresh.use(account: "12", offlineOnly: true)
    XCTAssertEqual(fresh.jobs.map(\.state), [.waitingForNetwork, .paused, .failed("暂不可用")])
    fresh.use(account: "12")
    await waitFor { !calls.isEmpty }
    XCTAssertEqual(calls, ["9131"])
    fresh.clearFailed()
    fresh.cancel("9132")
    await fresh.flushIndex()
    fresh.use(account: nil)
    fresh.use(account: "12")
    XCTAssertTrue(fresh.jobs.isEmpty)
  }

  func testDownloadDisconnectedAndBatchPause() async throws {
    let (center, dir, prefs, name) = tempCenter()
    defer { try? FileManager.default.removeItem(at: dir); prefs.removePersistentDomain(forName: name) }
    let network = NetworkMonitor(monitoring: false)
    network.update(.wifi)
    center.isConnected = { network.connected }
    center.isMetered = { network.expensive }
    network.onCostChange = { [weak center] in center?.pump() }
    var calls = 0
    center.resolve = { _ in
      calls += 1
      try await Task.sleep(for: .milliseconds(200))
      throw URLError(.cancelled)
    }
    center.enqueue(makeSongs(4, base: 912000))
    await waitFor { calls == 2 }
    network.update(.offline)
    XCTAssertTrue(center.jobs.allSatisfy { $0.state == .waitingForNetwork })
    center.pause(center.jobs[0].id)
    network.update(.cellular, expensive: true)
    XCTAssertEqual(center.jobs[1].state, .waitingForWiFi)
    network.update(.wifi)
    await waitFor { calls == 4 }
    XCTAssertEqual(center.jobs[0].state, .paused)
    center.pauseAll()
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertTrue(center.jobs.allSatisfy { $0.state == .paused })
    XCTAssertEqual(calls, 4)
    await center.flushIndex()
  }

  func testDownloadTruncatedFileIsNotPlayable() async throws {
    let (center, dir, prefs, name) = tempCenter()
    defer { try? FileManager.default.removeItem(at: dir); prefs.removePersistentDomain(forName: name) }
    let t = track("9139")
    let r = try center.adopt(try tempAudio(), track: t, resource: nil)
    await center.flushIndex()
    let file = center.folder.appendingPathComponent(r.file)
    try Data([0]).write(to: file)
    XCTAssertNil(center.localResource(for: t.id))
    XCTAssertTrue(DownloadCenter(base: dir, prefs: prefs).records.isEmpty)
  }
}

extension RoundTests {
  func testDownloadFilterAndOrder() {
    let records = [2, 10, 21].map { id in
      DownloadRecord(track: track(String(id)), file: "audio", level: nil, format: nil,
                     size: id, date: Date(timeIntervalSince1970: Double(100 - id)))
    }
    XCTAssertEqual(DownloadOrder.largest.results(records, query: " T2 ").map(\.id), ["21", "2"])
    XCTAssertEqual(DownloadOrder.title.results(records.reversed(), query: "a").map(\.id), ["2", "10", "21"])
    XCTAssertEqual(DownloadOrder.recent.results(records, query: "").first?.id, "2")
  }

  func testStorageRescansEvictedAudioAndExpiresLyrics() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let cache = ListeningCache(root: dir)
    await cache.store(Data([1, 2]), "x", .audio, key: "a", version: 0)
    await cache.store(Data([3]), "x", .lyrics, key: "l", version: 0)
    let initial = await cache.usage("x")
    XCTAssertEqual(initial.lyrics, 1)
    let later = await cache.usage("x", now: Date().addingTimeInterval(8 * 86400))
    XCTAssertEqual(later.audio, 2)
    XCTAssertEqual(later.lyrics, 0)
    try FileManager.default.removeItem(at: dir)
    let evicted = await cache.usage("x")
    XCTAssertEqual(evicted.audio, 0)
  }
}

extension RoundTests {
  func testRemovingSearchResultsKeepsHiddenDownloads() async throws {
    let (center, dir, prefs, name) = tempCenter()
    defer { try? FileManager.default.removeItem(at: dir); prefs.removePersistentDomain(forName: name) }
    center.use(account: "111")
    for id in ["2", "21", "10"] {
      try center.adopt(try tempAudio(), track: track(id), resource: nil)
    }
    let visible = DownloadOrder.title.results(center.records, query: "t2")
    let file = try XCTUnwrap(center.localResource(for: track("2").id)?.url)
    try FileManager.default.removeItem(at: file)
    XCTAssertEqual(center.delete(Set(visible.map(\.id))), 0)
    await center.flushIndex()
    XCTAssertEqual(center.records.map(\.id), ["10"])
    XCTAssertNotNil(center.localResource(for: track("10").id))
  }
}

extension RoundTests {
  func testLyricFragments() throws {
    let font = UIFont.systemFont(ofSize: 28, weight: .bold)
    let mixed = try XCTUnwrap(LyricFragment.wrap("Wi", font: font, width: 200).first)
    XCTAssertGreaterThan(mixed.progress(at: 1), 0.65)
    let text = "等到🌇落下，I will follow the light 👨‍👩‍👧‍👦"
    let fragments = LyricFragment.wrap(text, font: font, width: 135)
    XCTAssertGreaterThan(fragments.count, 2)
    XCTAssertEqual(fragments.map(\.text).joined(), text)
    for piece in fragments {
      XCTAssertEqual(piece.edges.count, piece.text.count + 1)
      XCTAssertEqual(piece.progress(at: Double(piece.start)), 0)
      XCTAssertEqual(piece.progress(at: Double(piece.start + piece.text.count)), 1)
      XCTAssertGreaterThan(piece.edges.last ?? 0, 0)
    }
  }

  func testLyricAnchors() {
    let lines = ["Intro", "小巷里风吹过的声音，像一首很长很长的歌", "尾声"]
    let rich = lines.enumerated().map { LyricLine(time: Double($0.offset), text: $0.element,
      translation: $0.offset == 1 ? "A long line of translated lyrics in narrow space" : nil,
      romaji: $0.offset == 1 ? "romaji" : nil) }
    let layout = LyricLayout(.init(lines: lines, extras: rich, width: 230, size: 1.25, translation: true, romaji: true))
    XCTAssertGreaterThan(layout.rows[1].main.count, 1)
    XCTAssertGreaterThan(layout.rows[1].translated.count, 1)
    XCTAssertEqual(layout.rows[1].reading.count, 1)
    XCTAssertGreaterThan(layout.rows[1].height, layout.rows[0].height * 2)
    for (i, row) in layout.rows.enumerated() {
      XCTAssertEqual(layout.nearest(row.anchor), i)
      XCTAssertGreaterThan(row.anchor, row.top)
      XCTAssertLessThan(row.anchor, row.top + row.height)
    }
    XCTAssertEqual(layout.nearest(-500), 0)
    XCTAssertEqual(layout.nearest(5000), 2)
  }

  func testTallLyricCanBeReadToTheEnd() throws {
    let layout = LyricLayout(.init(lines: [String(repeating: "很长的歌词", count: 12)], extras: nil,
                                  width: 200, size: 1.25, translation: false, romaji: false))
    let row = try XCTUnwrap(layout.rows.first)
    XCTAssertEqual(layout.focusPoint(0, height: 200, progress: 0), 60, accuracy: 0.1)
    XCTAssertEqual(layout.focusPoint(0, height: 200, progress: 1), row.height - 80, accuracy: 0.1)
    XCTAssertEqual(layout.restingPoint(5000, height: 200), row.height - 80, accuracy: 0.1)
    XCTAssertEqual(layout.restingPoint(-100, height: 200), 60, accuracy: 0.1)
  }

  func testCloseLyricsDoNotShareOneTranslation() {
    let lyrics = RichLyrics.build(lrc: "[00:01.00]一\n[00:01.32]二", yrc: nil,
      translation: "[00:01.30]Two", romaji: "[00:01.00]yi\n[00:01.32]er")
    XCTAssertNil(lyrics.lines[0].translation)
    XCTAssertEqual(lyrics.lines[1].translation, "Two")
    XCTAssertEqual(lyrics.lines.map(\.romaji), ["yi", "er"])
  }

  func testWordTimingPreservesParenthesesAndInteriorSpaces() throws {
    let line = try XCTUnwrap(RichLyrics.build(lrc: nil,
      yrc: "[1000,2000](1000,1000,0)  Hi (live) (2000,1000,0)there", translation: nil, romaji: nil).lines.first)
    XCTAssertEqual(line.text, "Hi (live) there")
    XCTAssertEqual(line.words?.map(\.text).joined(), line.text)
    XCTAssertEqual(try XCTUnwrap(line.sweep(at: 2)), 10.0 / 15, accuracy: 0.001)
  }
}

extension RoundTests {
  func testPlaylistOrderSurvivesFilteringAndRefresh() {
    let songs = makeSongs(12, base: 923000)
    var rows = CloudPlaylist.Rows()
    rows.replace(songs.reversed().compactMap(\.remote))
    rows.sort = .title
    rows.filter = "1"
    XCTAssertEqual(rows.visible.map(\.title), ["1", "10", "11", "12"])
    XCTAssertEqual(rows.ordered.count, songs.count)
    rows.replace([songs[10], songs[2], songs[0]].compactMap(\.remote))
    XCTAssertEqual(rows.durationMS, 600_000)
    XCTAssertEqual(rows.visible.map(\.title), ["1", "11"])
    XCTAssertEqual(rows.visibleIDs, [songs[0].id, songs[10].id])
    rows.sort = .original
    XCTAssertEqual(rows.visible.map(\.title), ["11", "1"])
    rows.filter = ""
    XCTAssertEqual(rows.visible, rows.original)
    rows.replace([])
    XCTAssertTrue(rows.visibleIDs.isEmpty)
  }
}

extension RoundTests {
  func testOfflineAccountDoesNotSilentlyChangeFavorites() {
    let center = DownloadCenter.shared
    let player = Player()
    let song = makeSongs(1, base: 934122)[0]
    let old = center.owner
    let offline = center.offlineOnly
    defer { center.use(account: old == "guest" ? nil : String(old.dropFirst()), offlineOnly: offline) }
    center.use(account: "934122", offlineOnly: true)
    player.like(song)
    XCTAssertFalse(player.favorites.contains(song.id))
    XCTAssertTrue(player.notice?.contains("联网") == true)
  }
}

extension RoundTests {
  func testSoundOneNewsValidation() throws {
    let json = #"{"schema":1,"version":"0.1.15","build":16,"notes":"更新","announcements":[{"id":"a","title":"标题","body":"内容"}]}"#
    let news = try SoundOneNews.parse(Data(json.utf8))
    XCTAssertEqual(news.announcements.first?.title, "标题")
    XCTAssertThrowsError(try SoundOneNews.parse(Data(json.replacingOccurrences(of: "schema\":1", with: "schema\":2").utf8)))
    XCTAssertThrowsError(try SoundOneNews.parse(Data(json.replacingOccurrences(of: "[{", with: #"[{"id":"a","title":"重复","body":"内容"},{"#).utf8)))
  }
}

extension RoundTests {
  func testSoundOneNewsSignature() throws {
    let signed = #"{"schema": 1, "version": "0.1.15", "build": 16, "notes": "测试", "announcements": [], "signedPayload": "eyJzY2hlbWEiOiAxLCAidmVyc2lvbiI6ICIwLjEuMTUiLCAiYnVpbGQiOiAxNiwgIm5vdGVzIjogIua1i+ivlSIsICJhbm5vdW5jZW1lbnRzIjogW10sICJyZXZpc2lvbiI6IDF9", "signature": "0H8mKIO6fhfFPFnHJ+8DoKF7SAjwGV4JCwrSTle0Vh5h3fz3QTMnB+s4+cKxzY3/mHYgFPkKkZnpXao0b5FIAg=="}"#
    let data = Data(signed.utf8)
    let newer = Data(#"{"schema": 1, "version": "0.1.15", "build": 16, "notes": "测试", "announcements": [], "signedPayload": "eyJzY2hlbWEiOiAxLCAidmVyc2lvbiI6ICIwLjEuMTUiLCAiYnVpbGQiOiAxNiwgIm5vdGVzIjogIua1i+ivlSIsICJhbm5vdW5jZW1lbnRzIjogW10sICJyZXZpc2lvbiI6IDJ9", "signature": "jY00Rzv1bP/9Ft9jj97qjPUiwYXzsBr7hikzqrXE9qZFyJP7juuUxPA/M6Qs71wVA00d7eUmm9z3M2nXVAfFCg=="}"#.utf8)
    XCTAssertEqual(try SoundOneNews.verified(data).build, 16)
    XCTAssertNoThrow(try SoundOneNews.verified(newer, previous: data))
    XCTAssertThrowsError(try SoundOneNews.verified(data, previous: newer))
    XCTAssertThrowsError(try SoundOneNews.verified(Data(signed.replacingOccurrences(of: "测试", with: "篡改").utf8)))
    var invalid = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    invalid["signature"] = Data(repeating: 0, count: 64).base64EncodedString()
    XCTAssertThrowsError(try SoundOneNews.verified(JSONSerialization.data(withJSONObject: invalid)))
    invalid.removeValue(forKey: "signature")
    XCTAssertThrowsError(try SoundOneNews.verified(JSONSerialization.data(withJSONObject: invalid)))
  }
}

extension RoundTests {
  func testSearchErrorsAreNotEmptyResults() async {
    let service = CloudService()
    let state = SearchResults()
    for (index, json) in [
      #"{"code":-460,"result":{"songCount":0}}"#,
      #"{"code":301}"#,
      #"{"code":200}"#,
      #"{"code":200,"result":{}}"#,
      #"{"code":200,"result":{"songCount":3,"songs":[]}}"#
    ].enumerated() {
      let request = SearchResults.Request(term: "枪花", category: "歌曲", owner: nil, retry: index)
      await state.load(request) {
        try await service.decodeSearchPage(Data(json.utf8), term: request.term, type: .songs, offset: 0) { _ in
          XCTFail("不应加载详情")
          return []
        }
      }
      XCTAssertNil(state.page)
      XCTAssertNotNil(state.failure)
      XCTAssertTrue(state.needsRetry(request))
      if index == 0 { XCTAssertTrue(state.failure?.contains("-460") == true) }
    }
  }

  func testSearchEmptyCanResubmitAndIncompleteDetailsKeepHits() async {
    let service = CloudService()
    let state = SearchResults()
    let first = SearchResults.Request(term: "涅槃", category: "综合", owner: nil, retry: 0)
    await state.load(first) {
      try await service.decodeSearchPage(Data(#"{"code":200,"result":{"songCount":0}}"#.utf8),
        term: first.term, type: .songs, offset: 0) { _ in [] }
    }
    XCTAssertNil(state.failure)
    XCTAssertEqual(state.page?.count, 0)
    XCTAssertTrue(state.needsRetry(first))
    let next = SearchResults.Request(term: first.term, category: first.category, owner: nil, retry: 1)
    await state.load(next) {
      let json = #"{"code":200,"result":{"songCount":2,"songs":[{"id":101,"name":"A"},{"id":102,"name":"B"}]}}"#
      return try await service.decodeSearchPage(Data(json.utf8), term: next.term, type: .songs, offset: 0) { ids in
        XCTAssertEqual(ids, [101, 102])
        return [self.track("102")]
      }
    }
    XCTAssertEqual(state.page?.songs.map { $0.id.rawID }, ["101", "102"])
    XCTAssertFalse(state.needsRetry(next))
  }
}

extension RoundTests {
  func testOriginalRankingUsesLinkedSongAndRespectsVersionRequests() throws {
    let data = Data("""
    [
      {"id":1,"name":"十年","ar":[{"name":"翻唱歌手"}],"originCoverType":2,"originSongSimpleData":{"songId":4}},
      {"id":2,"name":"十年 (Live)","ar":[{"name":"陈奕迅"}]},
      {"id":3,"name":"十年","ar":[{"name":"同名作品歌手"}],"originCoverType":1},
      {"id":4,"name":"十年","ar":[{"name":"陈奕迅"}],"originCoverType":1},
      {"id":5,"name":"十年（伴奏）","ar":[{"name":"乐队"}]},
      {"id":6,"name":"十年人间","ar":[{"name":"十年"}],"originCoverType":1}
    ]
    """.utf8)
    let songs = try JSONDecoder().decode([CloudSong].self, from: data).map(\.track)
    func first(_ term: String) -> String? {
      SongSearchOrder.ranked(songs, term: term).first?.id.rawID
    }
    XCTAssertEqual(first("十年"), "4")
    XCTAssertEqual(first(" 陈奕迅 十年 "), "4")
    XCTAssertEqual(first("十年 翻唱歌手"), "1")
    XCTAssertEqual(first("十年 LIVE"), "2")
    XCTAssertEqual(first("十年 伴奏"), "5")
    XCTAssertEqual(first("十年人间"), "6")
    XCTAssertEqual(SongSearchOrder.ranked(songs, term: "陈奕迅"), songs)
    XCTAssertEqual(SongSearchOrder.ranked(songs, term: "十年").count, songs.count)
  }

  func testOriginalRankingStableWhenMetadataIsIncomplete() throws {
    let data = Data("""
    [
      {"id":1,"name":"Live Forever (Live)"},
      {"id":2,"name":"Live Forever","originCoverType":2},
      {"id":3,"name":"Live Forever","originCoverType":1},
      {"id":4,"name":"Live Forever","originCoverType":1}
    ]
    """.utf8)
    let songs = try JSONDecoder().decode([CloudSong].self, from: data).map(\.track)
    XCTAssertEqual(SongSearchOrder.ranked(songs, term: "live forever").map { $0.id.rawID }, ["3","4","2","1"])
    XCTAssertEqual(SongSearchOrder.ranked(songs, term: "Oasis"), songs)
  }
}

extension RoundTests {
  func testCoverLightSurvivesCacheEvictionOnWake() async throws {
    let path = "/\(UUID().uuidString).png"
    let url = try XCTUnwrap(URL(string: "https://p1.music.126.net" + path))
    let key = try XCTUnwrap((path + "@600").addingPercentEncoding(withAllowedCharacters: .alphanumerics))
    let file = OnlineCatalog.coverFolder.appendingPathComponent(key + ".img")
    try FileManager.default.createDirectory(at: OnlineCatalog.coverFolder, withIntermediateDirectories: true)
    let data = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).pngData { context in
      UIColor.green.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
    }
    try data.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let item = MusicTrack(id: track(UUID().uuidString).id, title: "Wake", artist: "Test",
                          album: nil, artwork: url, durationMS: nil, isrc: nil)
    let id = try XCTUnwrap(OnlineCatalog.shared.songs(for: [item]).first?.id)
    let image = await OnlineCatalog.shared.loadImage(id)
    XCTAssertNotNil(image)
    try FileManager.default.removeItem(at: file)
    func light(_ phase: ScenePhase, song: Int, playing: Bool = true) -> some View {
      CoverLight(id: song, playing: playing).environment(\.scenePhase, phase)
    }
    let host = UIHostingController(rootView: light(.active, song: id))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.isHidden = false
    defer { window.isHidden = true }
    func checkColor(green: Bool) async throws {
      try await Task.sleep(for: .milliseconds(350))
      let view = try XCTUnwrap(host.view)
      let preview = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { _ in
        view.drawHierarchy(in: CGRect(x: 0, y: 0, width: 40, height: 40), afterScreenUpdates: true)
      }
      let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
        bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      context.draw(try XCTUnwrap(preview.cgImage), in: CGRect(x: 0, y: 0, width: 1, height: 1))
      let rgba = Array(UnsafeBufferPointer(start: try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self), count: 4))
      let difference = Int(rgba[1]) - Int(rgba[0])
      XCTAssertGreaterThan(green ? difference : -difference, 60, "background pixel: \(rgba)")
    }
    try await checkColor(green: true)
    host.rootView = light(.background, song: id)
    try await Task.sleep(for: .milliseconds(100))
    OnlineCatalog.releaseCoverMemory()
    XCTAssertNil(OnlineCatalog.cachedImage(id))
    host.rootView = light(.active, song: id)
    try await checkColor(green: true)

    // Switch songs in the background. Even paused, the next foreground
    // frame should use the new artwork from disk, not the previous song.
    let nextURL = try XCTUnwrap(URL(string: "https://p2.music.126.net/\(UUID().uuidString).png"))
    let nextKey = try XCTUnwrap((nextURL.path + "@600").addingPercentEncoding(withAllowedCharacters: .alphanumerics))
    let nextFile = OnlineCatalog.coverFolder.appendingPathComponent(nextKey + ".img")
    let next = MusicTrack(id: track(UUID().uuidString).id, title: "Next", artist: "Test",
                          album: nil, artwork: nextURL, durationMS: nil, isrc: nil)
    let nextID = try XCTUnwrap(OnlineCatalog.shared.songs(for: [next]).first?.id)
    let red = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).pngData { context in
      UIColor.red.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
    }
    try red.write(to: nextFile)
    defer { try? FileManager.default.removeItem(at: nextFile) }
    host.rootView = light(.background, song: nextID, playing: false)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertNil(OnlineCatalog.cachedImage(nextID))
    host.rootView = light(.active, song: nextID, playing: false)
    try await checkColor(green: false)
  }
}

extension RoundTests {
  func testCombinedSearchDecodesOverviewAndRejects405() throws {
    let service = CloudService()
    let data = Data("""
    {"code":200,"result":{"code":200,
      "song":{"songs":[{"id":5,"name":"龙的传人","mv":123,"ar":[{"id":7,"name":"李建复"}]},
                       {"id":5,"name":"龙的传人"},{"id":"bad"}]},
      "album":{"albums":[{"id":6,"name":"专辑"}]},
      "artist":{"artists":[{"id":7,"name":"李建复"}]},
      "playList":{"playLists":[{"id":8,"name":"歌单"}]}}}
    """.utf8)
    let page = try service.decodeCombinedSearch(data, term: "龙的传人")
    XCTAssertEqual(page.songs.map(\.artist), ["李建复"])
    XCTAssertEqual(page.artists.map(\.id), [7])
    XCTAssertEqual(page.albums.map(\.id), [6])
    XCTAssertEqual(page.lists.map(\.id), [8])
    XCTAssertEqual(page.mvs.map(\.id), [123])
    for json in [#"{"code":405}"#, #"{"code":200,"result":{"code":405}}"#] {
      XCTAssertThrowsError(try service.decodeCombinedSearch(Data(json.utf8), term: "龙的传人")) {
        guard case LoginIssue.server(405) = $0 else { return XCTFail("错误码丢失") }
      }
    }
  }

  func testSearch405KeepsLocalHitsAndScopesRecentResults() async throws {
    let state = SearchResults()
    let input = SearchResults.Request(term: "龙的传人", category: "综合", owner: "a", retry: 0)
    let song = try XCTUnwrap(OnlineCatalog.shared.song(for: MusicTrack(id: track("dragon-local").id,
      title: input.term, artist: "演唱者", album: nil, artwork: nil, durationMS: nil, isrc: nil)))
    await state.load(input, local: { [song, song] }) { throw LoginIssue.server(405) }
    XCTAssertTrue(state.needsRetry(input))
    XCTAssertTrue(state.localFallback)
    XCTAssertEqual(state.songs, [song])
    let retry = SearchResults.Request(term: input.term, category: "综合", owner: "a", retry: 1)
    await state.load(retry) { .init(songs: [track("online")]) }
    XCTAssertFalse(state.localFallback)
    await state.load(.init(term: "", category: "综合", owner: "a", retry: 1)) { .init() }
    await state.load(retry) { XCTFail("已有本账号的结果"); return .init() }
    XCTAssertEqual(state.page?.songs.first?.id.rawID, "online")
    await state.load(.init(term: input.term, category: "综合", owner: "b", retry: 0)) {
      throw LoginIssue.http(405)
    }
    XCTAssertTrue(state.failure?.contains("405") == true)
    XCTAssertTrue(state.songs.isEmpty)
  }
}

extension RoundTests {
  func testPlatformDownloadsSurviveReloadAndIndependentRemoval() async throws {
    let (center, dir, prefs, suite) = tempCenter()
    defer { try? FileManager.default.removeItem(at: dir); prefs.removePersistentDomain(forName: suite) }
    let cloud = track("9001")
    let qq = MusicTrack(id: TrackID(platform: .qq, origin: .online, rawID: "9001"),
                        title: "QQ", artist: "乙", album: nil, artwork: nil, durationMS: nil, isrc: nil)
    let a = try center.adopt(try tempAudio(), track: cloud, resource: nil)
    let b = try center.adopt(try tempAudio(), track: qq, resource: nil)
    await center.flushIndex()
    XCTAssertEqual(a.file, "9001.mp3")
    XCTAssertNotEqual(a.file, b.file)
    let restored = DownloadCenter(base: dir, prefs: prefs)
    XCTAssertEqual(restored.record(for: cloud.id)?.track, cloud)
    XCTAssertEqual(restored.record(for: qq.id)?.track, qq)
    XCTAssertEqual(restored.delete([b.id]), 0)
    await restored.flushIndex()
    XCTAssertNotNil(restored.localResource(for: cloud.id))
    XCTAssertNil(restored.localResource(for: qq.id))
  }
}

extension RoundTests {
  func testCoverFailureBackoffEndsOnReconnectOrPlayerPriority() async {
    let network = CoverNetwork(fetch:{ _ in nil })
    func request(_ priority:Bool = false,_ recovery:Int = 0) async {
      _ = await network.data(key:"cover",hosts:["p1.music.126.net"],priority:priority,recovery:recovery) {
        URL(string:"https://\($0)/fixture.jpg")
      }
    }
    await request()
    await request()
    let first = await network.started
    XCTAssertEqual(first,1)
    await request(true)
    let promoted = await network.started
    XCTAssertEqual(promoted,2)
    await request(false,1)
    let restored = await network.started
    XCTAssertEqual(restored,3)
  }

  func testCoverKeyRejectsForeignAddressesEvenOnDiskHit() throws {
    let path = "/fixture.jpg"
    for host in ["p1.music.126.net","p2.music.126.net"] {
      XCTAssertEqual(OnlineCatalog.coverPath(try XCTUnwrap(URL(string:"https://"+host+path))),path)
    }
    for host in ["example.org","p1.music.126.net.example.org","name@p1.music.126.net","y.gtimg.cn:8000"] {
      XCTAssertNil(OnlineCatalog.coverPath(try XCTUnwrap(URL(string:"https://"+host+path))))
    }
  }

  func testCoverPreviewReadsOnlySavedThumbnail() async throws {
    let path = "/test-" + UUID().uuidString
    let url = try XCTUnwrap(URL(string:"https://p1.music.126.net"+path))
    let filename = try XCTUnwrap((path+"@160").addingPercentEncoding(withAllowedCharacters:.alphanumerics))
    let file = OnlineCatalog.coverFolder.appendingPathComponent(filename+".img")
    try FileManager.default.createDirectory(at:OnlineCatalog.coverFolder,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:file) }
    let before = await OnlineCatalog.cachedPreview(url)
    XCTAssertNil(before)
    let bytes = UIGraphicsImageRenderer(size:CGSize(width:24,height:24)).pngData { context in
      UIColor.blue.setFill()
      context.fill(CGRect(x:0,y:0,width:24,height:24))
    }
    try bytes.write(to:file)
    let hit = await OnlineCatalog.cachedPreview(url)
    XCTAssertNotNil(hit)
  }

  func testVisibleArtworkReconnectOnlyOnNewOnlinePath() {
    let monitor = NetworkMonitor(monitoring:false)
    monitor.update(.wifi)
    monitor.update(.wifi,expensive:true)
    monitor.update(.offline)
    XCTAssertEqual(monitor.recovery,0)
    monitor.update(.wifi)
    monitor.update(.wifi)
    XCTAssertEqual(monitor.recovery,1)
    monitor.update(.cellular)
    XCTAssertEqual(monitor.recovery,2)
  }
}
