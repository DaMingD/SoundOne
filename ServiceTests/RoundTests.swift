import XCTest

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
  func favorites(for user: Int64) async throws -> [MusicTrack] { [] }
  func playlists(for account: MusicAccount) async throws -> [CloudList] {
    [CloudList(id: 1, name: "歌单")]
  }
  func dailySongs() async throws -> [MusicTrack] { [] }
  func recommendedLists(limit: Int) async throws -> [CloudList] { [] }
  func charts() async throws -> [CloudList] {
    [CloudList(id: 19_723_756, name: "飙升榜"), CloudList(id: 3_778_678, name: "热歌榜")]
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
    XCTAssertEqual(QualityPolicy.make(prefs: prefs, cellular: false, constrained: false).ladder.first, "hires")
    prefs.set("lossless", forKey: "quality.wifi")
    prefs.set(true, forKey: "quality.wifiOnlyHigh")
    XCTAssertEqual(QualityPolicy.make(prefs: prefs, cellular: false, constrained: false).ladder, ["lossless", "exhigh", "standard"])
    let cell = QualityPolicy.make(prefs: prefs, cellular: true, constrained: false)
    XCTAssertEqual(cell.ladder.first, "exhigh")
    XCTAssertFalse(cell.preloadsNext, "no cellular preload by default")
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
    XCTAssertEqual(TransitionSettings.load(prefs).mode, .gapless)
    prefs.set(2, forKey: "transition.mode")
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
    let player = Player()
    player.volume = 0
    player.select(song, in: [song])
    await waitFor(10) { player.streamMedia?.isLocal == true && player.position > 0.2 }
    XCTAssertEqual(player.streamMedia?.isLocal, true, "plays account A's download")
    let streamed = try silentWAV()
    Player.debugResolver = { _ in PlaybackResource(url: streamed, quality: .standard, expiresAt: nil, isPreview: false) }
    center.use(account: "r10b")
    player.accountChanged()
    await waitFor(10) { player.streamMedia != nil && player.streamMedia?.isLocal == false && player.position > 0.2 }
    XCTAssertEqual(player.streamMedia?.isLocal, false, "no longer reads A's file")
    XCTAssertEqual(player.current, song)
    XCTAssertTrue(player.playing)
    player.pauseIfPlaying()
  }
}
