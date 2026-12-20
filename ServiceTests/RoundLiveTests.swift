import AVFoundation
import XCTest

@testable import MusicStudio

private typealias MusicTrack = MusicStudio.MusicTrack

/// Read-only live checks against public NetEase routes. They never sign in or write.
@MainActor final class RoundLiveTests: XCTestCase {
  func testChartDetailIsCompleteWithRanks() async throws {
    let service = CloudService()
    let detail = try await service.playlistDetail(3_778_678)
    print("LIVE chart", detail.tracks.count, detail.trackIDs.count, detail.lastRanks.count, detail.list.updateFrequency ?? "-")
    XCTAssertFalse(detail.tracks.isEmpty)
    XCTAssertEqual(detail.tracks.count, detail.trackIDs.count)
    XCTAssertNotNil(detail.list.cover)
    XCTAssertTrue(detail.tracks.prefix(10).allSatisfy { $0.albumID != nil })
  }

  func testChartsHaveCovers() async throws {
    let charts = try await CloudService().toplists()
    XCTAssertTrue(charts.prefix(4).allSatisfy { $0.cover != nil })
    XCTAssertTrue(charts.contains { $0.updateFrequency != nil })
  }
}

extension RoundLiveTests {
  /// Plays two public tracks with a 3 s crossfade near the end of the first; read-only.
  func testCrossfadeHandsOver() async throws {
    let prefs = UserDefaults.musicPreferences
    let savedMode = prefs.object(forKey: "transition.mode")
    let savedSeconds = prefs.object(forKey: "transition.seconds")
    let savedPlayback = prefs.object(forKey: "playback.v1")
    let savedPlayMode = prefs.object(forKey: "playMode")
    defer {
      prefs.set(savedMode, forKey: "transition.mode")
      prefs.set(savedSeconds, forKey: "transition.seconds")
      prefs.set(savedPlayback, forKey: "playback.v1")
      prefs.set(savedPlayMode, forKey: "playMode")
    }
    prefs.set(TransitionSettings.Mode.crossfade.rawValue, forKey: "transition.mode")
    prefs.set(3.0, forKey: "transition.seconds")
    let service = CloudService()
    let found = try await service.search("Pianoboy")
    var playable = [MusicTrack]()
    for track in found {
      if playable.count >= 2 { break }
      let media = try? await service.playback(for: track.id, preferred: .high)
      if let media, !media.isPreview { playable.append(track) }
    }
    guard playable.count >= 2 else { throw XCTSkip("Not enough freely playable tracks") }
    let songs = OnlineCatalog.shared.songs(for: playable)
    let player = Player()
    player.volume = 0
    player.setMode(.sequence)
    player.select(songs[0], in: songs)
    for _ in 0..<80 where player.position < 0.5 { try await Task.sleep(for: .milliseconds(250)) }
    XCTAssertNil(player.problem)
    player.seek(player.duration - 22)
    var sawFade = false
    for _ in 0..<300 where player.current == songs[0] {
      if player.crossfading { sawFade = true }
      try await Task.sleep(for: .milliseconds(100))
    }
    try await Task.sleep(for: .seconds(1))
    print("LIVE crossfade", sawFade, player.current.title, player.position)
    XCTAssertTrue(sawFade)
    XCTAssertEqual(player.current, songs[1])
    XCTAssertTrue(player.playing)
    XCTAssertGreaterThan(player.position, 1, "incoming kept playing from its start")
    player.pauseIfPlaying()
  }
}

// MARK: Round 5 (public, read-only)

extension RoundLiveTests {
  func testSearchKindsAndPaging() async throws {
    let s = CloudService()
    let first = try await s.searchPage("周杰伦", .songs, offset: 0, limit: 10)
    let second = try await s.searchPage("周杰伦", .songs, offset: 10, limit: 10)
    XCTAssertEqual(first.songs.count, 10)
    XCTAssertTrue(Set(first.songs.map(\.id)).isDisjoint(with: second.songs.map(\.id)))
    XCTAssertGreaterThan(first.total ?? 0, 20)
    let lyrics = try await s.searchPage("故事的小黄花", .lyrics, offset: 0, limit: 5)
    let mvs = try await s.searchPage("周杰伦", .mvs, offset: 0, limit: 5)
    let users = try await s.searchPage("周杰伦", .users, offset: 0, limit: 5)
    let radios = try await s.searchPage("故事", .radios, offset: 0, limit: 5)
    print("LIVE search", lyrics.lyrics.count, lyrics.lyrics.first?.lines ?? [], mvs.mvs.count, users.users.count, radios.radios.count)
    XCTAssertFalse(lyrics.lyrics.isEmpty)
    XCTAssertFalse(mvs.mvs.isEmpty)
    XCTAssertFalse(users.users.isEmpty)
    XCTAssertFalse(radios.radios.isEmpty)
  }

  func testArtistAndAlbumPages() async throws {
    let s = CloudService()
    let info = try await s.artistInfo(6452)
    XCTAssertFalse(info.hot.isEmpty)
    let page = try await s.artistSongs(6452, newest: true, offset: 0, limit: 20)
    XCTAssertEqual(page.songs.count, 20)
    var albumCount = -1
    do {
      let albums = try await s.artistAlbums(6452, limit: 5)
      XCTAssertFalse(albums.albums.isEmpty)
      albumCount = albums.albums.count
    } catch LoginIssue.server(let code) where (-462 ... -460).contains(code) {
      // Platform refusal: recorded as 待验证, not worked around.
      print("PENDING artist albums refused by platform", code)
    }
    let intro = try await s.artistIntro(6452)
    XCTAssertFalse((intro.brief ?? "").isEmpty && intro.sections.isEmpty)
    let mvs = try await s.artistMVs(6452, limit: 5)
    print("LIVE artist", info.hot.count, albumCount, intro.sections.count, mvs.count)
    let album = try await s.albumInfo(18905)
    XCTAssertTrue(album.tracks.allSatisfy { $0.trackNumber != nil })
    XCTAssertNotNil(album.album.released)
    print("LIVE album", album.album.name, album.album.company ?? "-", album.tracks.compactMap(\.maxLevel).first ?? "-")
  }

  func testMVStreamResolves() async throws {
    let s = CloudService()
    let mvs = try await s.searchPage("周杰伦", .mvs, offset: 0, limit: 3).mvs
    let mv = try XCTUnwrap(mvs.first)
    let url = try await s.mvURL(mv.id)
    XCTAssertEqual(url.scheme, "https")
    let detail = try await s.mvDetail(mv.id)
    print("LIVE mv", detail.name, url.host ?? "")
  }

  func testRadioEpisodesPlayable() async throws {
    let s = CloudService()
    let radios = try await s.searchPage("故事", .radios, offset: 0, limit: 3).radios
    let radio = try XCTUnwrap(radios.first)
    let episodes = try await s.radioPrograms(radio.id, limit: 5)
    XCTAssertFalse(episodes.tracks.isEmpty)
  }

  /// Live rankings can shift between requests, so raw pages may overlap. What must hold is
  /// what the screen shows: no repeats, and a cursor that follows the raw rows.
  func testDiscoverCatalogue() async throws {
    let s = CloudService()
    let cats = try await s.playlistCategories()
    XCTAssertFalse(cats.isEmpty)
    var pager = Pager<CloudList>()
    var raw = 0
    var overlap = 0
    var pages = 0
    while pager.more && pages < 4 {
      let page = try await s.categoryLists("华语", offset: pager.cursor, limit: 10)
      let before = Set(pager.items.map(\.id))
      overlap += page.lists.filter { before.contains($0.id) }.count
      raw += page.lists.count
      pager.absorb(page.lists, serverHasMore: page.more)
      pages += 1
      XCTAssertEqual(pager.cursor, raw, "cursor is the raw offset")
    }
    XCTAssertFalse(pager.items.isEmpty)
    XCTAssertEqual(Set(pager.items.map(\.id)).count, pager.items.count, "shown lists have no repeats")
    XCTAssertGreaterThan(pager.items.count, 10, "paging moved past the first page despite overlap")
    let quality = try await s.qualityLists(limit: 5)
    let artists = try await s.hotArtists(limit: 5)
    print("LIVE discover cats", cats.count, "pages", pages, "raw", raw, "shown", pager.items.count,
          "overlap", overlap, "quality", quality.count, "artists", artists.count)
    XCTAssertFalse(artists.isEmpty)
  }


  func testRichLyricsLive() async throws {
    let s = CloudService()
    let id = TrackID(platform: .cloud, origin: .online, rawID: "185811")  // 晴天
    let rich = try await s.richLyrics(for: id)
    XCTAssertGreaterThan(rich.lines.count, 10)
    XCTAssertEqual(rich.lines.map(\.time), rich.lines.map(\.time).sorted())
    print("LIVE lyric lines", rich.lines.count, "words", rich.hasWords, "trans", rich.hasTranslation,
          "roma", rich.hasRomaji, "credits", rich.credits.map(\.role))
  }

  /// Read-only: hot pages and the newest-first cursor both page without showing repeats.
  func testCommentsPageLive() async throws {
    let s = CloudService()
    let thread = CommentThread.song(185811)
    let hot1 = try await s.comments(thread, sort: .hot, page: 1, cursor: nil)
    XCTAssertFalse(hot1.comments.isEmpty)
    XCTAssertGreaterThan(hot1.total, 0)
    let new1 = try await s.comments(thread, sort: .new, page: 1, cursor: nil)
    let new2 = try await s.comments(thread, sort: .new, page: 2, cursor: new1.cursor)
    var shown = [Int64]()
    var seen = Set<Int64>()
    for c in new1.comments + new2.comments where seen.insert(c.id).inserted { shown.append(c.id) }
    XCTAssertEqual(Set(shown).count, shown.count)
    XCTAssertGreaterThan(shown.count, new1.comments.count, "cursor moved on")
    if let parent = hot1.comments.first(where: { $0.replies > 0 }) {
      let floor = try await s.floor(thread, parent: parent.id)
      XCTAssertFalse(floor.comments.isEmpty)
    }
    print("LIVE comments total", hot1.total, "hot", hot1.comments.count, "new", new1.comments.count, new2.comments.count,
          "cursor", new1.cursor ?? "-")
  }

  /// A real download of a freely playable song into a temporary folder; then plays from disk.
  func testDownloadAndPlayOfflineLive() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dl-live-\(UUID().uuidString)")
    let name = "dl-live-\(UUID().uuidString)"
    let prefs = UserDefaults(suiteName: name)!
    defer { try? FileManager.default.removeItem(at: dir); prefs.removePersistentDomain(forName: name) }
    prefs.set(false, forKey: DownloadCenter.wifiOnlyKey)
    let service = CloudService()
    var free: MusicTrack?
    for t in try await service.search("Pianoboy") {
      if let m = try? await service.playback(for: t.id, levels: ["standard"]), !m.isPreview { free = t; break }
    }
    guard let free else { throw XCTSkip("no freely playable track") }
    let center = DownloadCenter(base: dir, prefs: prefs)
    center.resolve = { id in try await service.playback(for: id, levels: ["standard"]) }
    center.lyrics = { id in try await service.richLyrics(for: id) }
    center.enqueue(OnlineCatalog.shared.songs(for: [free]))
    let end = Date().addingTimeInterval(90)
    while center.records.isEmpty && Date() < end {
      if case .failed(let why)? = center.jobs.first?.state { return XCTFail(why) }
      try await Task.sleep(for: .milliseconds(200))
    }
    let record = try XCTUnwrap(center.records.first)
    XCTAssertGreaterThan(record.size, 100_000)
    let local = try XCTUnwrap(center.localResource(for: free.id))
    XCTAssertTrue(local.isLocal && local.url.isFileURL)
    let item = AVPlayerItem(url: local.url)
    let player = AVPlayer(playerItem: item)
    let ready = Date().addingTimeInterval(10)
    while item.status == .unknown && Date() < ready { try await Task.sleep(for: .milliseconds(100)) }
    XCTAssertEqual(item.status, AVPlayerItem.Status.readyToPlay, "downloaded file plays")
    _ = player
    print("LIVE download", free.title, record.size, record.level ?? "-", record.format ?? "-")
  }
}

extension RoundLiveTests {
  func testLiveOrderedAlbumTransition() async throws {
    let service = CloudService()
    let tracks = try await service.albumInfo(3121318).tracks
    let pair = try XCTUnwrap(zip(tracks, tracks.dropFirst()).first {
      $0.unplayable == nil && $1.unplayable == nil && TransitionSettings.continuesAlbum($0, $1)
    })
    func deck(_ track: MusicTrack) -> StreamDeck {
      let deck = StreamDeck(track: track) { id in
        try await service.playback(for: id, levels: ["standard"])
      }
      deck.volume = 0
      return deck
    }
    let first = deck(pair.0), second = deck(pair.1)
    defer { first.stop(); second.stop() }
    first.enableContinuousQueue()
    first.preload()
    second.prefetch()
    let deadline = ContinuousClock.now + .seconds(25)
    while (!first.isReady || second.resource == nil) && ContinuousClock.now < deadline {
      if let failure = first.failure ?? second.failure { return XCTFail(failure) }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertTrue(first.isReady)
    XCTAssertNotNil(second.resource)
    guard first.resource?.isPreview == false && second.resource?.isPreview == false else {
      throw XCTSkip("Need two full, publicly available album tracks")
    }
    let length = try XCTUnwrap(first.duration)
    var handedOver = false
    first.onEnd = { [weak first] in handedOver = first?.transferQueue(to: second) == true }
    first.play(from: max(0, length - 6))
    let seekDeadline = ContinuousClock.now + .seconds(10)
    while first.seeking && ContinuousClock.now < seekDeadline { try await Task.sleep(for: .milliseconds(50)) }
    XCTAssertFalse(first.seeking)
    XCTAssertTrue(first.enqueue(second))
    let end = ContinuousClock.now + .seconds(16)
    while (!handedOver || second.currentTime < 0.3) && ContinuousClock.now < end {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertTrue(handedOver)
    XCTAssertGreaterThanOrEqual(second.currentTime, 0.3)
    XCTAssertNil(second.failure)
  }
}

extension RoundLiveTests {
  func testThemeAndReleasePages() async throws {
    let service = CloudService()
    let categories = try await service.playlistCategories()
    let missing = Set(RadioSelection.themes).subtracting(categories.map(\.name))
    XCTAssertTrue(missing.isEmpty, "未返回的分类 \(missing)")
    let picks = try await MusicTheme.picks("民谣", service: service)
    XCTAssertFalse(picks.songs.isEmpty)
    XCTAssertEqual(Set(picks.songs.map(\.id)).count, picks.songs.count)
    let songs = try await service.newSongs(area: 7)
    XCTAssertFalse(songs.isEmpty)
    let albums = try await service.newAlbumPage(offset: 0, area: "JP", limit: 5)
    XCTAssertFalse(albums.isEmpty)
    let first = try await service.hotArtists(offset: 0, limit: 5)
    let next = try await service.hotArtists(offset: 5, limit: 5)
    XCTAssertFalse(first.isEmpty)
    XCTAssertFalse(Set(next.map(\.id)).subtracting(first.map(\.id)).isEmpty)
  }
}

extension RoundLiveTests {
  func testCombinedSearchByChineseBandName() async throws {
    let service = CloudService()
    for (term, artist) in [("枪花", "Guns N' Roses"), ("涅槃", "Nirvana")] {
      let page = try await service.combinedSearch(term)
      print("LIVE", term, page.songs.count, page.artists.map(\.name), page.unavailable)
      XCTAssertTrue(page.artists.contains { $0.name == artist })
      XCTAssertFalse(page.songs.isEmpty)
    }
  }
}

extension RoundLiveTests {
  func testCombinedSearchSongTitle() async throws {
    let page = try await CloudService().combinedSearch("龙的传人")
    XCTAssertTrue(page.songs.contains { $0.title.contains("龙的传人") })
  }

  func testPublicTrackStartupAndProgress() async throws {
    let prefs = UserDefaults.musicPreferences
    let prior = prefs.object(forKey: "quality.wifi")
    defer { prefs.set(prior, forKey: "quality.wifi") }
    prefs.set("standard", forKey: "quality.wifi")
    let suite = "StartupTests." + UUID().uuidString
    let temporary = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { temporary.removePersistentDomain(forName: suite) }
    let player = Player(prefs: temporary)
    player.volume = 0
    defer { player.pauseIfPlaying() }
    let service = player.cloud.service
    let tracks = try await service.searchPage("Pianoboy", .songs, offset: 0, limit: 10).songs
    let songs = OnlineCatalog.shared.songs(for: tracks.filter { $0.unplayable == nil })
    guard songs.count >= 3 else { throw XCTSkip("公开可播曲目不足") }
    for song in songs.prefix(3) {
      let start = ContinuousClock.now
      player.select(song, in: [song])
      var link: Duration?
      for _ in 0..<400 {
        if player.streamMedia != nil && link == nil { link = start.duration(to: .now) }
        if player.advancing || player.problem != nil { break }
        try await Task.sleep(for: .milliseconds(50))
      }
      print("TAP", song.title, "link", link ?? .zero, "clock", start.duration(to: .now),
            "ok", player.advancing, player.streamMedia?.level ?? "-")
      guard player.advancing else { return XCTFail("公开曲目未起播") }
      let pos = player.position
      try await Task.sleep(for: .seconds(4))
      let progress = player.position - pos
      print("CONTINUED", song.title, progress)
      XCTAssertGreaterThan(progress, 3.4)
    }
  }
}
