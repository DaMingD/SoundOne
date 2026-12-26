import UIKit
import WebKit
import AVFoundation
import XCTest

@testable import MusicStudio

private typealias MusicTrack = MusicStudio.MusicTrack

/// Read-only live checks against public music catalogs. They never sign in or write.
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

extension RoundLiveTests {
  func testQQPublicCatalog() async throws {
    let catalog = QQCatalog()
    for (title, artist) in [("七里香", "周杰伦"), ("十年", "陈奕迅"), ("海阔天空", "Beyond")] {
      let matches = try await catalog.suggestions(title)
      print("LIVE QQ", title, matches.count, matches.map(\.artist))
      let hit = try XCTUnwrap(matches.first { $0.title == title && $0.artist.lowercased() == artist.lowercased() })
      let router = TrackServices([CloudService(), catalog])
      let detail = try await router.detail(hit.id)
      print("LIVE QQ detail", detail.title, detail.artist, detail.album ?? "-", detail.durationMS ?? 0)
      let lyrics = try await router.richLyrics(for: hit.id)
      print("LIVE QQ timed lines", lyrics.lines.count)
      XCTAssertGreaterThan(lyrics.lines.count, 5)
      XCTAssertTrue(lyrics.lines.contains { $0.time > 0 })
      XCTAssertEqual(detail.id, hit.id)
      XCTAssertEqual(detail.title, title)
      XCTAssertGreaterThan(detail.durationMS ?? 0, 0)
    }
  }
}

extension RoundLiveTests {
  func testQQLoginChallenges() async throws {
    for method in QQLoginMethod.allCases {
      let service = QQAccountService()
      let qr = try await service.challenge(method)
      XCTAssertNotNil(UIImage(data: qr.image))
      XCTAssertFalse(qr.identifier.isEmpty)
      if method == .qq {
        let status = try await service.poll(qr)
        XCTAssertEqual(status, .waiting)
      }
    }
  }
}

// Manual opt-in smoke test. Uses a separate Keychain service and removes it on exit.
extension RoundLiveTests {
  func testQQWebPrompt() async throws {
    let parts = try XCTUnwrap(URLComponents(string: "https://graph.qq.com/oauth2.0/show"))
    let page = try QQAccountService.consentURL(parts, state: UUID().uuidString)
    let task = Task { try await QQConsentController.authorize(page, cookies: []) }
    defer { task.cancel() }
    var loaded = false
    for _ in 0..<38 {
      try await Task.sleep(for: .seconds(1))
      var current = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        .first(where: { $0.activationState == .foregroundActive })?.keyWindow?.rootViewController
      while let next = current?.presentedViewController { current = next }
      guard let web = (current as? UINavigationController)?.topViewController?.viewIfLoaded as? WKWebView,
            let url = web.url, QQConsentController.allowed(url) else { continue }
      XCTAssertFalse(web.configuration.websiteDataStore.isPersistent)
      if web.subviews.contains(where: { $0.accessibilityIdentifier == "qqConsentUnavailable" && !$0.isHidden }) {
        break
      }
      if await QQConsentController.hasContent(web) {
        loaded = true
        break
      }
    }
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("Unexpected callback without a login")
    } catch is CancellationError {}
    XCTAssertTrue(loaded, "QQ authorization page did not render")
  }

  // Explicitly requested only by the playback option in the local login tester.
  private func verifyQQPlayback(_ accounts: MusicAccounts) async throws {
    let catalog = QQCatalog(login: { accounts.qqSession })
    let router = TrackServices([catalog])
    var song: MusicTrack?
    do {
      let page = try await catalog.searchPage("七里香", offset: 0)
      print("SO30 results", page.songs.count)
      song = page.songs.first { $0.title == "七里香" && $0.artist.contains("周杰伦") }
      XCTAssertNotNil(song)
    } catch {
      try Task.checkCancellation()
      if let issue = error as? QQCatalog.Failure { print("SO30 search", issue) }
      else { print("SO30 search failed", (error as NSError).code) }
      XCTFail("QQ search incomplete")
    }
    if song == nil {
      let hits = try await catalog.suggestions("七里香")
      song = hits.first { $0.title == "七里香" && $0.artist.contains("周杰伦") }
    }
    let track = try XCTUnwrap(song)
    do {
      let lyrics = try await router.richLyrics(for: track.id)
      print("SO30 lyrics", lyrics.lines.count)
      XCTAssertTrue(lyrics.lines.contains { $0.time > 0 })
    } catch {
      try Task.checkCancellation()
      print("SO30 lyrics failed", (error as NSError).code)
      XCTFail("QQ lyrics incomplete")
    }
    for requested in ["standard", "exhigh", "lossless"] {
      let resource = try await router.playback(for: track.id, levels: QualityPolicy.ladder(from: requested))
      print("SO30 quality", requested, resource.level ?? "unknown")
      let deck = StreamDeck(track: track) { _ in resource }
      defer { deck.stop() }
      deck.volume = 0
      deck.play(from: 0)
      let deadline = ContinuousClock.now.advanced(by: .seconds(25))
      while deck.currentTime < 1 && deck.failure == nil && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(100))
      }
      if deck.currentTime < 1 {
        print("SO30 stream failed", deck.failureCode ?? 0)
        throw ServiceError.unavailable
      }
      print("SO30 playing", resource.level ?? "unknown")
      XCTAssertEqual(resource.level, requested)
    }
  }

  func testQQInteractiveRestore() async throws {
    let directory = URL.temporaryDirectory
    let flag = directory.appendingPathComponent("soundone-login-test")
    guard let mode = try? String(contentsOf: flag, encoding: .utf8), ["qq", "wx", "music", "compat", "wxplay", "wxlib", "wxmix"].contains(mode)
    else { throw XCTSkip("Manual scan required") }
    try FileManager.default.removeItem(at: flag)
    let method: QQLoginMethod = mode.hasPrefix("wx") ? .wechat : .qq
    let path = directory.appendingPathComponent("soundone-scan." + (method == .qq ? "png" : "jpg"))
    let store = SessionStore(service: "dev.daming.MusicStudio.loginTest")
    defer {
      try? store.remove(.qq)
      if FileManager.default.fileExists(atPath: path.path) { try? FileManager.default.removeItem(at: path) }
    }
    let service = QQAccountService(includeAppFriends: mode == "compat")
    service.stage = { print("SO29", $0) }
    func verifyLogin(_ session: Data) async throws {
      print("SO29 exchanged")
      let first = MusicAccounts(store: store)
      try await first.connect(session, using: service)
      let account = try XCTUnwrap(first.verified[.qq])
      print("SO29 connected", account.membership ?? "no badge")
      let fresh = MusicAccounts(store: store)
      await fresh.restoreQQ()
      XCTAssertTrue(fresh.verified[.qq]?.userID == account.userID)
      if mode == "wxmix" {
        do { try await verifyMixedPlayback(fresh) }
        catch {
          if let issue = error as? QQCatalog.Failure { print("SO33 catalog", issue) }
          else { print("SO33 failed", (error as NSError).code) }
          XCTFail("Mixed playback incomplete")
        }
      }
      if mode == "wxlib" {
        let catalog = QQCatalog(login: { fresh.qqSession })
        let sections: [QQSection] = [.liked, .created, .saved, .albums, .singers, .daily, .guess]
        for section in sections {
          do {
            let page = try await catalog.library(section)
            print("SO31", section, page.items.count, page.tracks.count, page.next != nil)
            if let item = page.items.first {
              let detail = try await catalog.library(item.id)
              print("SO31 detail", section, detail.tracks.count)
            }
          } catch {
            if let issue = error as? QQCatalog.Failure { print("SO31", section, issue) }
            else if let issue = error as? QQCatalog.LibraryIssue { print("SO31", section, issue) }
            else { print("SO31", section, "error", (error as NSError).code) }
            XCTFail("QQ library check failed")
          }
        }
      }
      if mode == "wxplay" {
        do { try await verifyQQPlayback(fresh) }
        catch {
          if let issue = error as? QQCatalog.Failure { print("SO30 catalog", issue) }
          else if let issue = error as? QQCatalog.PlaybackFailure { print("SO30 playback", issue) }
          else { print("SO30 failed", (error as NSError).code) }
          XCTFail("QQ playback verification incomplete")
        }
      }
      try fresh.disconnect(.qq)
      XCTAssertTrue(try store.read(.qq) == nil)
      print("SO29 cleanup")
    }
    if mode == "music" {
      let flow = QQMusicAppScan()
      defer { flow.close() }
      do {
        let image = try await flow.start()
        try image.write(to: path, options: .atomic)
        print("SO29 waiting")
        let session = try await flow.waitForLogin()
        try FileManager.default.removeItem(at: path)
        try await verifyLogin(session)
      } catch {
        print("SO29 music failure", (error as? QQMusicAppScan.Failure).map { String(describing: $0) } ?? String((error as NSError).code))
        throw QQAccountService.Failure.exchange
      }
      return
    }
    service.presentConsent = { page, cookies in
      print("SO29 webConsent")
      return try await QQConsentController.authorize(page, cookies: cookies)
    }
    let code = try await service.challenge(method)
    try code.image.write(to: path, options: .atomic)
    print("SO29 waiting")
    let deadline = ContinuousClock.now.advanced(by: .seconds(165))
    while ContinuousClock.now < deadline {
      switch try await service.poll(code) {
      case .waiting: break
      case .scanned: print("SO29 scanned")
      case .authorized(let value):
        try? FileManager.default.removeItem(at: path)
        print("SO29 confirmed")
        let session: Data
        do {
          session = try await service.exchange(value, method: method)
        } catch {
          if let failure = error as? QQAccountService.Failure { print("SO29 exchange", failure) }
          else { print("SO29 exchange error", (error as NSError).code) }
          throw error
        }
        try await verifyLogin(session)
        return
      }
      try await Task.sleep(for: .seconds(2))
    }
    throw QQAccountService.Failure.expired
  }
}

extension RoundLiveTests {
  func testQQMusicAppEvents() throws {
    let flow = QQMusicAppScan()
    defer { flow.close() }
    flow.id = "test"
    let properties = flow.sized(flow.user("type", "scanned"))
    let body = flow.string(flow.topic) + properties + [123, 125]
    XCTAssertEqual(try flow.event(body).0, "scanned")
    XCTAssertThrowsError(try flow.event(flow.string("other") + properties))
    XCTAssertThrowsError(try flow.event(flow.string(flow.topic) + [128, 128, 128, 128]))
    XCTAssertThrowsError(try flow.event(flow.string(flow.topic) + [1, 38]))
  }

  func testQQMusicAppChallenge() async throws {
    let flow = QQMusicAppScan()
    defer { flow.close() }
    let image = try await flow.start()
    XCTAssertNotNil(UIImage(data: image))
  }
}

// Isolated live probe for the QR displayed by QQ Music, without web authorization.
@MainActor private final class QQMusicAppScan {
  let session = URLSession(configuration: .ephemeral)
  var socket: URLSessionWebSocketTask?
  var id = ""
  var topic: String { "management.qrcode_login/" + id }
  enum Failure: Error {
    case qr, handshake, subscription, packet, expired, refused, login, invalidTopic, properties
  }
  func close() {
    socket?.cancel(with: .normalClosure, reason: nil)
    session.invalidateAndCancel()
  }

  func request(_ method: String, params: [String: Any]) async throws -> [String: Any] {
    var req = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    var comm: [String: Any] = ["ct": 23, "cv": 0, "format": "json", "uin": "0"]
    if method == "Login" { comm["tmeLoginType"] = 6 }
    let rpc: [String: Any] = [
      "module": "music.login.LoginServer", "method": method, "param": params,
    ]
    req.httpBody = try JSONSerialization.data(withJSONObject: ["comm": comm, "req_0": rpc])
    let (data, _) = try await session.data(for: req)
    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      root["code"] as? Int == 0, let reply = root["req_0"] as? [String: Any],
      reply["code"] as? Int == 0, let result = reply["data"] as? [String: Any]
    else { throw method == "Login" ? Failure.login : Failure.qr }
    return result
  }

  func start() async throws -> Data {
    let result = try await request(
      "CreateQRCode", params: ["tmeAppID": "qqmusic", "ct": 24, "cv": 4_747_474])
    guard let key = result["qrcodeID"] as? String, !key.isEmpty, key.utf8.count < 256,
      key.rangeOfCharacter(from: CharacterSet(charactersIn: "/+#")) == nil,
      let raw = result["qrcode"] as? String, let base64 = raw.split(separator: ",").last,
      let image = Data(base64Encoded: String(base64)), UIImage(data: image) != nil
    else { throw Failure.qr }
    id = key
    print("SO29 QR ready")
    var path = "/ws/handshake"
    for _ in 0..<3 {
      var req = URLRequest(url: URL(string: "wss://mu.y.qq.com" + path)!, timeoutInterval: 20)
      req.setValue("mqtt", forHTTPHeaderField: "Sec-WebSocket-Protocol")
      req.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
      req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
      let ws = session.webSocketTask(with: req)
      socket = ws
      ws.resume()
      var properties = [UInt8(0x15)] + string("pass")
      for (name, value) in [
        ("tmeAppID", "qqmusic"), ("business", "management"), ("hashTag", id),
        ("clientTag", "management.user"), ("userID", id),
      ] {
        properties += user(name, value)
      }
      let client =
        String(Int64(Date.now.timeIntervalSince1970 * 1000)) + String(Int.random(in: 1000...9999))
      let body = string("MQTT") + [5, 2, 0, 45] + sized(properties) + string(client)
      try await ws.send(.data(Data([0x10] + sized(body))))
      let ack = try await receive(0x20)
      guard ack.count >= 3 else { throw Failure.handshake }
      print("SO29 handshake", ack[1])
      if ack[1] == 0 {
        let props = user("authorization", "tmelogin") + user("pubsub", "unicast")
        let sub: [UInt8] = [0, 1] + sized(props) + string(topic) + [0]
        try await ws.send(.data(Data([0x82] + sized(sub))))
        let reply = try await receive(0x90)
        guard reply.starts(with: [0, 1]), reply.count >= 4, reply.last == 0 else {
          throw Failure.subscription
        }
        print("SO29 subscribed")
        return image
      }
      guard [156, 157].contains(ack[1]), let pos = ack.dropFirst(3).firstIndex(of: 28),
        pos + 3 <= ack.count
      else { throw Failure.handshake }
      let end = pos + 3 + Int(ack[pos + 1]) * 256 + Int(ack[pos + 2])
      guard end <= ack.count, let node = String(bytes: ack[pos + 3..<end], encoding: .utf8),
        node.range(of: "^[a-zA-Z0-9.:-]+$", options: .regularExpression) != nil
      else { throw Failure.handshake }
      path = "/ws/handshake/" + node
      ws.cancel(with: .normalClosure, reason: nil)
    }
    throw Failure.handshake
  }

  func string(_ text: String) -> [UInt8] {
    let count = text.utf8.count
    return [UInt8(count >> 8), UInt8(count & 255)] + text.utf8
  }
  func user(_ k: String, _ v: String) -> [UInt8] { [38] + string(k) + string(v) }
  func sized(_ bytes: [UInt8]) -> [UInt8] {
    var n = bytes.count
    var result = [UInt8]()
    repeat {
      result.append(UInt8(n % 128) | (n >= 128 ? 128 : 0))
      n /= 128
    } while n > 0
    return result + bytes
  }
  func receive(_ kind: UInt8) async throws -> [UInt8] {
    guard let socket else { throw Failure.packet }
    var data: Data
    repeat {
      guard case .data(let frame) = try await socket.receive() else { throw Failure.packet }
      data = frame
    } while data == Data([208, 0])
    guard data.first == kind else { throw Failure.packet }
    var count = 0
    for i in 1..<min(data.count, 5) {
      count |= Int(data[i] & 127) << (7 * (i - 1))
      if data[i] < 128 {
        guard data.count == i + 1 + count else { throw Failure.packet }
        return Array(data.dropFirst(i + 1))
      }
    }
    throw Failure.packet
  }

  // Parse MQTT 5 QoS 0 notifications only for the QR created by this test.
  func event(_ bytes: [UInt8]) throws -> (String, Data) {
    var i = 0
    func field(_ end: Int) throws -> String {
      guard i + 2 <= end else { throw Failure.packet }
      let n = Int(bytes[i]) * 256 + Int(bytes[i + 1])
      i += 2
      guard i + n <= end, let s = String(bytes: bytes[i..<i + n], encoding: .utf8) else {
        throw Failure.packet
      }
      i += n
      return s
    }
    func number() throws -> Int {
      var n = 0
      for shift in [0, 7, 14, 21] {
        guard i < bytes.count else { throw Failure.packet }
        let b = bytes[i]
        i += 1
        n |= Int(b & 127) << shift
        if b < 128 { return n }
      }
      throw Failure.packet
    }
    guard try field(bytes.count) == topic else { throw Failure.invalidTopic }
    let length = try number()
    let end = i + length
    guard end <= bytes.count else { throw Failure.packet }
    var kind: String?
    while i < end {
      let prop = bytes[i]
      i += 1
      switch prop {
      case 38:
        let name = try field(end)
        let value = try field(end)
        if name == "type" { kind = value }
      case 1: i += 1
      case 2: i += 4
      case 3, 8, 9: _ = try field(end)
      case 11: _ = try number()
      default: throw Failure.properties
      }
    }
    guard i == end, let kind else { throw Failure.properties }
    return (kind, Data(bytes[end...]))
  }

  func waitForLogin() async throws -> Data {
    guard let ws = socket else { throw Failure.handshake }
    let watchdog = Task {
      do {
        for _ in 0..<5 {
          try await Task.sleep(for: .seconds(25))
          try await ws.send(.data(Data([192, 0])))
        }
        try await Task.sleep(for: .seconds(25))
        ws.cancel(with: .normalClosure, reason: nil)
      } catch {}
    }
    defer { watchdog.cancel() }
    while !Task.isCancelled {
      let (kind, body) = try event(await receive(0x30))
      switch kind {
      case "scanned": print("SO29 scanned")
      case "canceled", "loginFailed": throw Failure.refused
      case "timeout": throw Failure.expired
      case "cookies":
        print("SO29 confirmed")
        guard let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
          let values = json["cookies"] as? [String: [String: Any]],
          let user = values["qqmusic_uin"]?["value"] as? String, let uid = Int64(user), uid > 0,
          let token = values["qqmusic_key"]?["value"] as? String, !token.isEmpty
        else { throw Failure.login }
        let reply = try await request(
          "Login", params: ["musicid": uid, "qrCodeID": id, "token": token])
        let returned = (reply["musicid"] as? NSNumber)?.stringValue ?? reply["musicid"] as? String
        guard returned == user, let key = reply["musickey"] as? String else { throw Failure.login }
        let account = QQSession(method: .qq, user: user, key: key)
        guard account.valid else { throw Failure.login }
        return try JSONEncoder().encode(account)
      default: continue
      }
    }
    throw CancellationError()
  }
}

extension RoundLiveTests {
  func testUnifiedPublicSearch() async throws {
    for title in ["七里香","十年","海阔天空"] {
      let cloud = try await CloudService().combinedSearch(title)
      let qq = try await QQCatalog().searchPage(title, offset:0)
      let matches = UnifiedSearch.matches(cloud.songs + qq.songs, term:title)
      print("SO32", title, cloud.songs.count, qq.songs.count, matches.filter { $0.alternate != nil }.count,
            matches.prefix(4).map { $0.primary.title + " " + $0.primary.artist })
      let ids = matches.flatMap { [$0.primary.id, $0.alternate?.id].compactMap { $0 } }
      XCTAssertEqual(Set(ids), Set((cloud.songs + qq.songs).map(\.id)))
      XCTAssertEqual(ids.count, Set(ids).count)
      XCTAssertFalse(qq.songs.isEmpty)
      XCTAssertFalse(cloud.songs.isEmpty)
    }
  }
}

extension RoundLiveTests {
  private func verifyMixedPlayback(_ accounts: MusicAccounts) async throws {
    let suite = "MixedPlayback." + UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName:suite))
    defer { prefs.removePersistentDomain(forName:suite) }
    let player = Player(prefs:prefs)
    player.volume = 0
    player.musicAccounts = accounts
    player.setMode(.sequence)
    let center = DownloadCenter.qq
    guard center.owner == "guest" else { throw ServiceError.superseded }
    center.use(account:try XCTUnwrap(accounts.qqSession?.user), offlineOnly:true)
    defer {
      player.pauseIfPlaying()
      center.use(account:nil, offlineOnly:true)
    }
    let cloud = try await player.cloud.service.searchPage("Pianoboy", .songs, offset:0, limit:10).songs
      .filter { $0.unplayable == nil }
    let hits = try await player.qqCatalog.suggestions("七里香")
    let hit = try XCTUnwrap(hits.first { $0.title == "七里香" && $0.artist.contains("周杰伦") })
    let middle = try await player.qqCatalog.detail(hit.id)
    guard cloud.count >= 2 else { throw ServiceError.unavailable }
    let songs = OnlineCatalog.shared.songs(for:[cloud[0],middle,cloud[1]])
    guard songs.count == 3 else { throw ServiceError.unavailable }
    do {
      let link = try await player.qqCatalog.download(middle.id, levels:["standard"])
      print("SO33 download eligible", link.level ?? "-")
    } catch DownloadIssue.restricted {
      print("SO33 download restricted")
    } catch {
      print("SO33 download check error", (error as NSError).code)
      XCTFail("Download eligibility check incomplete")
    }
    player.select(songs[0], in:songs)
    for (index, song) in songs.enumerated() {
      var mixed = false
      let deadline = ContinuousClock.now.advanced(by:.seconds(45))
      while ContinuousClock.now < deadline {
        mixed = mixed || player.crossfading
        if player.current == song && player.advancing && player.playbackTime > 1 && player.duration > 25 { break }
        try await Task.sleep(for:.milliseconds(100))
      }
      guard player.current == song, player.advancing, player.playbackTime > 1, player.duration > 25 else {
        print("SO33 did not advance", index, player.current.platform.rawValue)
        throw ServiceError.unavailable
      }
      print("SO33 playing", index, song.platform.rawValue, player.streamMedia?.level ?? "-", "mixed", mixed,
            "queue transfers", player.debugQueueTransfers)
      if index < 2 { player.seek(player.duration - 15) }
    }
    let usage = await ListeningCache.shared.usage(center.cacheOwner)
    print("SO33 QQ cache bytes",usage.audio)
  }
}

extension RoundLiveTests {
  func testQQArtworkCommentsAndDiscovery() async throws {
    let catalog = QQCatalog()
    let matches = try await catalog.suggestions("红色高跟鞋 白允y")
    let hit = try XCTUnwrap(matches.first { $0.title == "红色高跟鞋" && $0.artist == "白允y" })
    let song = try await catalog.detail(hit.id)
    let cover = try XCTUnwrap(song.artwork)
    let image = await OnlineCatalog.image(cover,size:600,cached:false)
    XCTAssertNotNil(image)
    let id = try XCTUnwrap(song.qqSongID)
    for hot in [true,false] {
      let page = try await catalog.comments(song.id,songID:id,hot:hot,page:0,cursor:nil)
      print("QQ LIVE comments",hot,page.items.count)
      XCTAssertFalse(page.items.isEmpty)
      if let cursor = page.next {
        let more = try await catalog.comments(song.id,songID:id,hot:hot,page:1,cursor:cursor)
        XCTAssertTrue(more.items.contains { item in !page.items.contains { $0.id == item.id } })
      }
    }
    let lists = try await catalog.recommendedLists()
    print("QQ LIVE playlists",lists.count)
    let url = try XCTUnwrap(lists.first?.cover)
    let art = await OnlineCatalog.image(url,size:160,cached:false)
    XCTAssertNotNil(art)
  }
}

extension RoundLiveTests {
  func testQQArtistAndAlbumJourney() async throws {
    let catalog = QQCatalog()
    let singer = QQSection.singer("000hNnWC3kko2c")
    let album = QQSection.album("002dOge41xlS8x")
    async let profile = catalog.profileInfo(singer)
    async let info = catalog.profileInfo(album)
    async let tracks = catalog.detailPage(album,tab:.hot,offset:0)
    let (bio,release,disc) = try await (profile,info,tracks)
    XCTAssertFalse(bio.summary.isEmpty)
    XCTAssertEqual(release.artists.first?.id,singer)
    XCTAssertTrue(release.facts.contains("2009-08-19"))
    XCTAssertEqual(disc.tracks.count,10)
    XCTAssertNil(disc.next)
    let song = try XCTUnwrap(disc.tracks.first { $0.title == "红色高跟鞋" })
    XCTAssertEqual(song.trackNumber,4)
    XCTAssertEqual(song.qqAlbumMID,"002dOge41xlS8x")
    XCTAssertEqual(song.artists?.first?.qqMID,"000hNnWC3kko2c")
    XCTAssertEqual(disc.tracks.compactMap(\.trackNumber),Array(1...10))
    XCTAssertTrue(zip(disc.tracks,disc.tracks.dropFirst()).allSatisfy { TransitionSettings.continuesAlbum($0,$1) })
    async let hot = catalog.detailPage(singer,tab:.hot,offset:0)
    async let latest = catalog.detailPage(singer,tab:.latest,offset:0)
    async let albums = catalog.detailPage(singer,tab:.albums,offset:0)
    let (hits,new,first) = try await (hot,latest,albums)
    XCTAssertFalse(hits.tracks.isEmpty)
    XCTAssertFalse(new.tracks.isEmpty)
    let offset = try XCTUnwrap(first.next)
    let rest = try await catalog.detailPage(singer,tab:.albums,offset:offset)
    XCTAssertTrue((first.items + rest.items).contains { $0.id == album })
    print("QQ detail pages",hits.tracks.count,new.tracks.count,first.items.count,rest.items.count)
  }
}

extension RoundLiveTests {
  func testQQArtistSearchAndAlbums() async throws {
    let catalog = QQCatalog()
    for name in ["陈奕迅","Linkin Park"] {
      let search = try await catalog.searchPage(name,offset:0,category:"艺人")
      let artist = try XCTUnwrap(search.qqItems.first { $0.name.lowercased() == name.lowercased() })
      async let profile = catalog.profileInfo(artist.id)
      async let albums = catalog.detailPage(artist.id,tab:.albums,offset:0)
      let (bio,page) = try await (profile,albums)
      let first = try XCTUnwrap(page.items.first)
      let detail = try await catalog.profileInfo(first.id)
      print("QQ artist live",name,bio.summary.count,page.items.count,detail.facts.count)
      XCTAssertFalse(detail.facts.isEmpty)
    }
  }
}

extension RoundLiveTests {
  func testQQPlaylistAndDiscussion() async throws {
    let catalog = QQCatalog()
    let picks = try await catalog.recommendedLists()
    guard case .playlist(let id) = picks.first?.id else { return XCTFail("缺少推荐歌单") }
    let (info,first) = try await catalog.playlist(id,offset:0)
    XCTAssertFalse(try XCTUnwrap(info).title.isEmpty)
    XCTAssertFalse(first.tracks.isEmpty)
    var page = first
    var count = page.tracks.count
    for _ in 0..<3 {
      guard let next = page.next else { break }
      let (_,more) = try await catalog.playlist(id,offset:next)
      XCTAssertFalse(more.tracks.isEmpty)
      XCTAssertNotEqual(page.tracks.first?.id,more.tracks.first?.id)
      if let offset = more.next { XCTAssertGreaterThan(offset,next) }
      count += more.tracks.count
      page = more
    }
    for hot in [true,false] {
      _ = try await catalog.comments(.playlist(id),hot:hot,page:0,cursor:nil)
    }
    let hot = try await catalog.comments(.song(97773),hot:true,page:0,cursor:nil)
    XCTAssertFalse(hot.items.isEmpty)
    print("QQ playlist",id,count,info?.total ?? 0,"reply previews",hot.items.flatMap(\.preview).count)
  }
}

extension RoundLiveTests {
  func testNanQuanArtistCatalog() async throws {
    let name = "南拳妈妈"
    let qq = QQCatalog()
    let page = try await qq.searchPage(name,offset:0,category:"艺人")
    let net = CloudService()
    let result = try await net.combinedSearch(name)
    let artist = try XCTUnwrap(result.artists.first { $0.name == name })
    let match = try XCTUnwrap(ArtistCatalog.match(artist,page.qqItems))
    let hot = try await qq.detailPage(match,tab:.hot,offset:0)
    let info = try await net.artistInfo(artist.id)
    let groups = UnifiedSearch.grouped(ArtistCatalog.merge(info.hot,hot.tracks))
    for title in ["下雨天","牡丹江","你不像她"] {
      let songs = groups.filter { $0.primary.title == title }
      let choices = songs.flatMap { [$0.primary,$0.alternate].compactMap { $0 } }
      print("ARTCHECK",title,songs.count,choices.map { ($0.id.platform.rawValue,$0.unplayable != nil,$0.durationMS ?? 0,$0.album ?? "") })
      XCTAssertTrue(choices.contains { $0.id.platform == .qq && $0.unplayable == nil })
    }
  }
}

extension RoundLiveTests {
  func testDualArtistAlbumMetadata() async throws {
    let net = CloudService()
    let qq = QQCatalog()
    let singer = QQPage.Item.artist("000hNnWC3kko2c","蔡健雅")
    let match = try await ArtistCatalog.cloudArtist(singer,service:net)
    let artist = try XCTUnwrap(match)
    let hot = try await net.artistInfo(artist.id).hot
    let albums = CloudService.albums(from:hot)
    let b = try await qq.detailPage(singer.id,tab:.albums,offset:0)
    let merged = ArtistCatalog.releases(albums,b.items)
    print("FUSION partial releases",albums.count,b.items.count,merged.count,b.items.first?.subtitle ?? "-")
    XCTAssertFalse(albums.isEmpty)
    XCTAssertFalse(b.items.isEmpty)
    XCTAssertEqual(merged.compactMap(\.qq).count,b.items.count)
    XCTAssertEqual(merged.compactMap(\.cloud).count,albums.count)
  }

  func testDualAlbumRecordings() async throws {
    let net = CloudService()
    let qq = QQCatalog()
    let disc = try await qq.detailPage(.album("002dOge41xlS8x"),tab:.hot,offset:0)
    let cloud = try await AlbumFusion.cloudTracks("若你碰到他",tracks:disc.tracks,service:net)
    print("FUSION tracks",cloud.count,cloud.map(\.title))
    XCTAssertTrue(cloud.contains { $0.title == "红色高跟鞋" })
    let id = try XCTUnwrap(cloud.first?.albumID)
    let original = try await net.albumInfo(id)
    let qqTracks = try await AlbumFusion.qqTracks(original,known:nil)
    print("FUSION reverse",qqTracks.count)
    XCTAssertTrue(qqTracks.contains { $0.title == "红色高跟鞋" })
  }
}
