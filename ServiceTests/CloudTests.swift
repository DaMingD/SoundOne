import XCTest

@testable import MusicStudio

@MainActor final class CloudTests: XCTestCase {
  func testSearchMapping() throws {
    let input =
      #"{"code":200,"result":{"songs":[{"id":4000000001,"name":"一","artists":[{"name":"甲"},{"name":"乙"}],"duration":15000}]}}"#
    let song = try XCTUnwrap(CloudService.decodeSearch(Data(input.utf8)).first)
    XCTAssertEqual(song.id, TrackID(platform: .cloud, origin: .online, rawID: "4000000001"))
    XCTAssertEqual(song.artist, "甲 / 乙")
    XCTAssertEqual(song.durationMS, 15000)
    XCTAssertThrowsError(try CloudService.decodeSearch(Data(#"{"code":403}"#.utf8)))
  }
  func testRedirect() {
    XCTAssertEqual(
      CloudRedirect.allowed(URL(string: "http://m801.music.126.net/a")!)?.scheme, "https")
    for url in [
      "https://music.163.com/404", "http://music.126.net.example.com",
      "https://x.music.126.net@other.org",
    ] {
      XCTAssertNil(CloudRedirect.allowed(URL(string: url)!))
    }
  }
  func testLivePublicLists() async throws {
    let browser = CloudBrowser(id: UUID())
    browser.start()
    do {
      _ = try await browser.identity()
      XCTFail("Guest should not be connected")
    } catch ServiceError.invalidSession {}
    let bytes = try await browser.request("/api/user/playlist?uid=1&limit=5&offset=0")
    struct Page: Decodable { let playlist: [CloudList] }
    let page = try JSONDecoder().decode(Page.self, from: bytes)
    XCTAssertFalse(page.playlist.isEmpty)
    XCTAssertTrue(page.playlist.allSatisfy { $0.id > 0 })
  }
  func testLive() async throws {
    // Keep the host app's saved playback untouched by this test.
    let prefs = UserDefaults.musicPreferences
    let saved = prefs.data(forKey: "playback.v1")
    let player = Player()
    player.volume = 0
    defer {
      player.pauseIfPlaying()
      prefs.set(saved, forKey: "playback.v1")
    }
    let service = player.cloud.service
    let results = try await service.search("Pianoboy")
    let song = try XCTUnwrap(results.first { $0.id.rawID == "139774" })
    let details = try await service.enrich(results)
    XCTAssertNotNil(details.first { $0.id == song.id }?.artwork)
    let hot = try await service.playlist(3_778_678)
    print("Cloud live tracks", results.count, hot.tracks.count)
    XCTAssertFalse(hot.tracks.isEmpty)
    let lyrics = try await service.lyrics(for: song.id)
    XCTAssertTrue(lyrics.isEmpty)
    let lines = try await service.lyrics(
      for: TrackID(platform: .cloud, origin: .online, rawID: "287398"))
    XCTAssertFalse(lines.isEmpty)
    player.stream(song, in: results)
    // Online songs join the main queue as ordinary songs.
    XCTAssertTrue(player.current.isOnline)
    XCTAssertEqual(player.current.remote?.id, song.id)
    XCTAssertEqual(player.queue.count, Set(results.map { $0.id }).count)
    for _ in 0..<150 {
      if player.problem != nil || player.position >= 1 { break }
      try await Task.sleep(for: .milliseconds(250))
    }
    print("Cloud live playback", player.position, player.duration, player.problem ?? "OK")
    XCTAssertNil(player.problem)
    XCTAssertGreaterThanOrEqual(player.position, 1)
    XCTAssertTrue(player.playing)
    player.toggle()
    XCTAssertFalse(player.playing)
    let held = player.position
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertEqual(player.position, held, accuracy: 0.01)
    // The next song in the queue streams through the same player.
    player.move(1)
    XCTAssertTrue(player.current.isOnline)
    XCTAssertNotEqual(player.current.remote?.id, song.id)
  }
}

extension CloudTests {
  func testQRStates() throws {
    XCTAssertEqual(try QRState(code: 800), .expired)
    XCTAssertEqual(try QRState(code: 801), .waiting)
    XCTAssertEqual(try QRState(code: 802), .scanned)
    XCTAssertEqual(try QRState(code: 803), .confirmed)
    XCTAssertThrowsError(try QRState(code: 503)) { error in
      XCTAssertTrue(error.localizedDescription.contains("503"))
    }
  }

  func testSessionIdentity() throws {
    let account = try CloudBrowser.decodeIdentity(Data(#"{"code":200,"accountId":123}"#.utf8))
    XCTAssertEqual(account.userID, "123")
    let full = try CloudBrowser.decodeIdentity(
      Data(#"{"code":200,"accountId":123,"userId":123,"nickname":"甲"}"#.utf8))
    XCTAssertEqual(full.nickname, "甲")
    for json in [
      #"{"code":200}"#, #"{"code":301}"#, #"{"code":200,"accountId":123,"userId":321}"#,
      #"{"code":200,"userId":123,"nickname":"乙"}"#,
    ] {
      XCTAssertThrowsError(try CloudBrowser.decodeIdentity(Data(json.utf8)))
    }
  }

  func testSignedSongURL() async throws {
    // A free track resolves through the signed in-app endpoint even without a session.
    let request = try CloudSongURL.request(id: 139774, level: "exhigh", session: [:])
    let (bytes, response) = try await URLSession.shared.data(for: request)
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    let source = try XCTUnwrap(try CloudSongURL.decode(bytes, id: 139774))
    print("Cloud signed url level", source.level ?? "-", source.bitrate ?? 0, source.isTrial)
    XCTAssertEqual(source.url.scheme, "https")
    XCTAssertTrue(source.url.host?.hasSuffix(".music.126.net") == true)
  }

  func testLRCParsing() {
    let parsed = LRC.parse([
      "[ti:晴天]", "[00:01.50]第一句", "[00:00.20]开头", "[00:03.00][00:05.25]重复", "[00:04.00]",
    ])
    XCTAssertEqual(parsed?.lines, ["开头", "第一句", "重复", "重复"])
    XCTAssertEqual((parsed?.times ?? []).map { ($0 * 100).rounded() }, [20, 150, 300, 525])
    let timing = LyricTiming(times: parsed?.times, count: 4, interval: 1, duration: 10)
    XCTAssertEqual(timing.locate(0).0, 0)
    XCTAssertEqual(timing.locate(2).0, 1)
    XCTAssertEqual(timing.locate(9).0, 3)
    XCTAssertEqual(timing.start(2), 3.0, accuracy: 0.001)
  }

  func testOnlineSongs() {
    let defaults = UserDefaults(suiteName: "online-\(UUID().uuidString)")!
    let catalog = OnlineCatalog(defaults: defaults)
    let track = MusicTrack(
      id: TrackID(platform: .cloud, origin: .online, rawID: "186016"), title: "晴天", artist: "周杰伦",
      album: "叶惠美", artwork: nil, durationMS: 269_000, isrc: nil)
    let song = catalog.song(for: track)
    XCTAssertEqual(song?.id, -186016)
    XCTAssertEqual(catalog.track(-186016)?.album, "叶惠美")
    // A lighter record keeps the details already known.
    _ = catalog.song(for: MusicTrack(
      id: track.id, title: "晴天", artist: "周杰伦", album: nil, artwork: nil, durationMS: nil,
      isrc: nil))
    XCTAssertEqual(catalog.track(-186016)?.durationMS, 269_000)
    let other = TrackID(platform: .qq, origin: .online, rawID: "0039MnYb0qxYhV")
    let qq = catalog.song(for: MusicTrack(
      id: other, title: "晴天", artist: "周杰伦", album: nil, artwork: nil, durationMS: nil, isrc: nil))
    XCTAssertNotNil(qq)
    XCTAssertLessThan(qq?.id ?? 0, -(1 << 52))
  }

  func testCoverFallback() async throws {
    let service = CloudService()
    let hot = try await service.playlist(3_778_678)
    let art = try XCTUnwrap(hot.tracks.compactMap(\.artwork).first)
    let start = Date()
    // Skip memory and disk caches: this must exercise the real network path.
    let startedBefore = await CoverNetwork.shared.started
    let image = await OnlineCatalog.image(art, size: 160, cached: false)
    let startedAfter = await CoverNetwork.shared.started
    let host = await CoverNetwork.shared.preferred
    print("Cloud cover", art.host ?? "-", "served by", host ?? "-", image?.size ?? .zero,
          Date().timeIntervalSince(start), "requests", startedAfter - startedBefore)
    XCTAssertGreaterThan(startedAfter, startedBefore, "went to the network")
    XCTAssertNotNil(image)
  }

  /// Uses the simulator's own NetEase sign-in when present; read-only.
  func testSignedSessionPlayback() async throws {
    let accounts = MusicAccounts()
    let cloud = CloudConnection()
    cloud.attach(accounts)
    await cloud.refresh()
    guard cloud.account != nil else { throw XCTSkip("No NetEase sign-in on this simulator") }
    print("Cloud session data", cloud.liked.count, cloud.lists.count, cloud.daily.count)
    XCTAssertTrue(cloud.likedLoaded)
    let song = try XCTUnwrap(cloud.daily.first ?? cloud.liked.first)
    let media: PlaybackResource
    do {
      media = try await cloud.service.playback(for: try XCTUnwrap(song.remote).id, preferred: .lossless)
    } catch {
      print("Cloud session playback error", type(of: error), String(reflecting: error))
      throw error
    }
    print("Cloud session playback", song.title, media.quality, media.isPreview)
    XCTAssertEqual(media.url.scheme, "https")
  }
}
