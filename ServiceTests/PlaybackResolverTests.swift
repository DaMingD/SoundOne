import AVFoundation
import MediaPlayer
import XCTest

@testable import MusicStudio

/// P0–P2: link requests, refusals, concurrency, account switches and cancellation. All offline:
/// fetches are fakes, nothing reaches NetEase.
@MainActor final class PlaybackResolverTests: XCTestCase {
  /// Records every fake fetch. Main-actor bound so the counts are exact.
  @MainActor final class Server {
    var calls = [String]()
    var live = 0
    var peak = 0
    var cancelled = 0
    var delay: Duration = .milliseconds(50)
    var reply: (TrackID, Int) throws -> PlaybackResource = { id, _ in Server.ok(id) }
    static func ok(_ id: TrackID, expires: Date = .now.addingTimeInterval(20 * 60)) -> PlaybackResource {
      PlaybackResource(url: URL(string: "https://m.example/\(id.rawID).mp3")!, quality: .high, expiresAt: expires,
                       isPreview: false, level: "exhigh")
    }
    func fetch(_ id: TrackID, _ ladder: [String]) async throws -> PlaybackResource {
      calls.append(id.rawID + "@" + (ladder.first ?? ""))
      live += 1
      peak = max(peak, live)
      defer { live -= 1 }
      do { try await Task.sleep(for: delay) } catch {
        cancelled += 1
        throw error
      }
      return try reply(id, calls.count)
    }
  }

  private var clock = Date(timeIntervalSince1970: 1_800_000_000)
  private func make(_ server: Server, limit: Int = 2, retries: [Duration] = [.milliseconds(10), .milliseconds(20)])
    -> (PlaybackResolver, PlaybackDiagnostics)
  {
    let diagnostics = PlaybackDiagnostics()
    let resolver = PlaybackResolver(limit: limit, cooldown: 60, retryDelays: retries, diagnostics: diagnostics,
                                    now: { [unowned self] in self.clock }, fetch: { try await server.fetch($0, $1) })
    return (resolver, diagnostics)
  }
  private func track(_ raw: String, artwork: URL? = nil, max: String? = nil, unplayable: String? = nil) -> MusicStudio.MusicTrack {
    var t = MusicTrack(id: TrackID(platform: .cloud, origin: .online, rawID: raw), title: raw, artist: "a",
                       album: nil, artwork: artwork, durationMS: 30_000, isrc: nil)
    t.maxLevel = max
    t.unplayable = unplayable
    return t
  }
  private let ladder = ["lossless", "exhigh", "standard"]

  // MARK: Merging and concurrency

  func testIdenticalRequestsShareOneFetch() async throws {
    let server = Server()
    let (resolver, diag) = make(server)
    let t = track("1")
    let urls = try await withThrowingTaskGroup(of: URL.self) { group in
      for i in 0..<5 {
        group.addTask { @MainActor in
          try await resolver.resolve(t, levels: self.ladder, priority: i == 0 ? .current : .prefetch).url
        }
      }
      return try await group.reduce(into: [URL]()) { $0.append($1) }
    }
    XCTAssertEqual(Set(urls).count, 1)
    XCTAssertEqual(server.calls.count, 1)
    XCTAssertEqual(diag.counts[.merged], 4)
    XCTAssertEqual(diag.requests, 1)
  }

  func testConcurrencyIsCappedAndCurrentGoesFirst() async throws {
    let server = Server()
    server.delay = .milliseconds(150)
    let (resolver, _) = make(server, limit: 2)
    var tasks = [Task<Void, Never>]()
    for i in 1...5 {
      tasks.append(Task { _ = try? await resolver.resolve(self.track("p\(i)"), levels: self.ladder, priority: .prefetch) })
    }
    try await Task.sleep(for: .milliseconds(30))
    tasks.append(Task { _ = try? await resolver.resolve(self.track("now"), levels: self.ladder, priority: .current) })
    for t in tasks { await t.value }
    XCTAssertLessThanOrEqual(server.peak, 2)
    XCTAssertEqual(server.calls.count, 6)
    let order = server.calls.map { String($0.split(separator: "@")[0]) }
    XCTAssertEqual(order.firstIndex(of: "now"), 2, "the song to play takes the first free slot: \(order)")
  }

  func testPromotedPrefetchJumpsTheQueue() async throws {
    let server = Server()
    server.delay = .milliseconds(150)
    let (resolver, _) = make(server, limit: 1)
    var tasks = [Task<Void, Never>]()
    for i in 1...3 {
      tasks.append(Task { _ = try? await resolver.resolve(self.track("p\(i)"), levels: self.ladder, priority: .prefetch) })
    }
    try await Task.sleep(for: .milliseconds(30))
    resolver.promote(track("p3").id)
    for t in tasks { await t.value }
    XCTAssertEqual(server.calls.map { String($0.split(separator: "@")[0]) }, ["p1", "p3", "p2"])
  }

  // MARK: Refusal

  /// -460: one request, no automatic retry, then a cooldown with no requests at all.
  func testRefusalStartsCooldownWithoutRetry() async throws {
    let server = Server()
    server.reply = { _, _ in throw LoginIssue.server(-460) }
    let (resolver, diag) = make(server)
    do {
      _ = try await resolver.resolve(track("1"), levels: ladder, priority: .current)
      XCTFail("expected refusal")
    } catch LoginIssue.server(let code) { XCTAssertEqual(code, -460) }
    XCTAssertEqual(server.calls.count, 1, "no retry after a refusal")
    XCTAssertEqual(diag.events.first?.level, "lossless")
    XCTAssertTrue(resolver.coolingDown)
    for raw in ["1", "2", "3"] {
      do {
        _ = try await resolver.resolve(track(raw), levels: ladder, priority: .current)
        XCTFail("expected cooldown")
      } catch let issue as PlaybackIssue {
        guard case .cooldown(let code, _) = issue else { return XCTFail("\(issue)") }
        XCTAssertEqual(code, -460)
      }
    }
    XCTAssertEqual(server.calls.count, 1, "nothing sent during the cooldown")
    XCTAssertEqual(diag.requests, 1)
    XCTAssertEqual(diag.counts[.refused], 4)
    // Changing account does not lift it.
    resolver.use(account: "other")
    XCTAssertTrue(resolver.coolingDown)
    clock = clock.addingTimeInterval(61)
    XCTAssertFalse(resolver.coolingDown)
    server.reply = { id, _ in Server.ok(id) }
    _ = try await resolver.resolve(track("2"), levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.count, 2, "one request again once the cooldown is over")
  }

  func testRefusalDuringQueueCancelsWaitingRequests() async throws {
    let server = Server()
    server.delay = .milliseconds(100)
    server.reply = { _, n in if n == 1 { throw LoginIssue.server(-461) }; return Server.ok(TrackID(platform: .cloud, origin: .online, rawID: "x")) }
    let (resolver, _) = make(server, limit: 1)
    let a = Task { try await resolver.resolve(self.track("a"), levels: self.ladder, priority: .current) }
    try await Task.sleep(for: .milliseconds(10))
    let b = Task { try await resolver.resolve(self.track("b"), levels: self.ladder, priority: .prefetch) }
    _ = await a.result
    let result = await b.result
    guard case .failure(let error) = result, case PlaybackIssue.cooldown(let code, _)? = error as? PlaybackIssue else {
      return XCTFail("queued request should stop at the cooldown: \(result)")
    }
    XCTAssertEqual(code, -461)
    XCTAssertEqual(server.calls.count, 1)
  }

  // MARK: Errors and limited backoff

  func testOnlyTransientNetworkErrorsAreRetried() async throws {
    let server = Server()
    server.reply = { _, _ in throw URLError(.timedOut) }
    let (resolver, diag) = make(server)
    _ = try? await resolver.resolve(track("1"), levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.count, 3, "first try + 2 backoff retries")
    XCTAssertEqual(diag.counts[.network], 3)

    let s2 = Server()
    s2.reply = { _, n in if n < 2 { throw URLError(.networkConnectionLost) }; return Server.ok(TrackID(platform: .cloud, origin: .online, rawID: "2")) }
    let (r2, d2) = make(s2)
    _ = try await r2.resolve(track("2"), levels: ladder, priority: .current)
    XCTAssertEqual(s2.calls.count, 2)
    XCTAssertEqual(d2.counts[.ok], 1)

    for error: Error in [LoginIssue.server(-1), ServiceError.invalidSession, CloudError.noAudio, URLError(.notConnectedToInternet)] {
      let s = Server()
      s.reply = { _, _ in throw error }
      let (r, _) = make(s)
      _ = try? await r.resolve(track("3"), levels: ladder, priority: .current)
      XCTAssertEqual(s.calls.count, 1, "\(error) is not retried")
    }
  }

  func testClassification() {
    XCTAssertEqual(PlaybackErrors.classify(LoginIssue.server(-460)).0, .refused)
    XCTAssertEqual(PlaybackErrors.classify(LoginIssue.server(-462)).1, -462)
    XCTAssertEqual(PlaybackErrors.classify(ServiceError.invalidSession).0, .login)
    XCTAssertEqual(PlaybackErrors.classify(LoginIssue.server(301)).0, .login)
    XCTAssertEqual(PlaybackErrors.classify(URLError(.timedOut)).0, .network)
    XCTAssertEqual(PlaybackErrors.classify(CloudError.noAudio).0, .unavailable)
    XCTAssertEqual(PlaybackErrors.classify(LoginIssue.server(-2)).0, .server)
    XCTAssertEqual(PlaybackErrors.classify(CancellationError()).0, .cancelled)
    XCTAssertEqual(StreamDeck.kind(of: LoginIssue.server(-460)), .refused)
    XCTAssertEqual(StreamDeck.kind(of: ServiceError.invalidSession), .login)
    XCTAssertTrue(PlaybackErrors.isTransient(URLError(.timedOut)))
    XCTAssertFalse(PlaybackErrors.isTransient(URLError(.notConnectedToInternet)), "offline waits for the network")
    XCTAssertFalse(PlaybackErrors.isTransient(LoginIssue.server(-460)))
  }

  // MARK: Cache, accounts, quality

  func testLinksCachedPerAccountUntilNearExpiry() async throws {
    let server = Server()
    let (resolver, diag) = make(server)
    resolver.use(account: "100")
    let t = track("1")
    server.reply = { id, _ in Server.ok(id, expires: self.clock.addingTimeInterval(20 * 60)) }
    _ = try await resolver.resolve(t, levels: ladder, priority: .current)
    _ = try await resolver.resolve(t, levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.count, 1)
    XCTAssertEqual(diag.counts[.cached], 1)
    clock = clock.addingTimeInterval(18.5 * 60)
    _ = try await resolver.resolve(t, levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.count, 2, "within two minutes of expiry: fetch a fresh link")
    resolver.use(account: "200")
    _ = try await resolver.resolve(t, levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.count, 3, "another account never reuses the link")
    resolver.use(account: "100")
    _ = try await resolver.resolve(t, levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.count, 4, "switching back starts clean")
    resolver.invalidate(t.id)
    _ = try await resolver.resolve(t, levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.count, 5, "a failed link is not reused")
  }

  func testAccountSwitchDropsInFlightRequest() async throws {
    let server = Server()
    server.delay = .milliseconds(300)
    let (resolver, _) = make(server)
    resolver.use(account: "100")
    let t = track("1")
    let old = Task { try await resolver.resolve(t, levels: self.ladder, priority: .current) }
    try await Task.sleep(for: .milliseconds(30))
    resolver.use(account: "200")
    let result = await old.result
    if case .success = result { XCTFail("old account's request must not complete into the new one") }
    XCTAssertEqual(server.cancelled, 1)
    _ = try await resolver.resolve(t, levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.count, 2)
  }

  func testManualQualityHasItsOwnLinkAndMetadataCapsTheLadder() async throws {
    let server = Server()
    let (resolver, _) = make(server)
    let t = track("1", max: "exhigh")
    _ = try await resolver.resolve(t, levels: ["hires", "lossless", "exhigh", "standard"], priority: .current)
    XCTAssertEqual(server.calls.last, "1@exhigh", "no point asking above what the song offers")
    _ = try await resolver.resolve(t, levels: ["standard"], priority: .current)
    XCTAssertEqual(server.calls.last, "1@standard", "a hand-picked level is fetched, not served from another level")
    XCTAssertEqual(PlaybackResolver.ladder(["hires", "lossless"], maxLevel: "higher").first, "exhigh", "rounds up")
    XCTAssertEqual(PlaybackResolver.ladder(["exhigh"], maxLevel: "hires").first, "exhigh", "never above the choice")
    XCTAssertEqual(PlaybackResolver.ladder(["lossless"], maxLevel: nil).first, "lossless")
  }

  func testUnplayableMetadataSendsNothing() async {
    let server = Server()
    let (resolver, diag) = make(server)
    do {
      _ = try await resolver.resolve(track("1", unplayable: "暂无版权"), levels: ladder, priority: .current)
      XCTFail("expected")
    } catch {
      XCTAssertEqual(PlaybackErrors.classify(error).0, .unavailable)
    }
    XCTAssertTrue(server.calls.isEmpty)
    XCTAssertEqual(diag.requests, 0)
  }

  // MARK: Cancellation

  func testCancellingTheOnlyWaiterCancelsTheFetch() async throws {
    let server = Server()
    server.delay = .seconds(2)
    let (resolver, _) = make(server)
    let task = Task { try await resolver.resolve(self.track("1"), levels: self.ladder, priority: .current) }
    try await Task.sleep(for: .milliseconds(50))
    task.cancel()
    _ = await task.result
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(server.cancelled, 1)
  }

  func testCancellingOneOfTwoWaitersKeepsTheFetch() async throws {
    let server = Server()
    server.delay = .milliseconds(200)
    let (resolver, _) = make(server)
    let t = track("1")
    let a = Task { try await resolver.resolve(t, levels: self.ladder, priority: .prefetch) }
    let b = Task { try await resolver.resolve(t, levels: self.ladder, priority: .current) }
    try await Task.sleep(for: .milliseconds(30))
    a.cancel()
    let url = try await b.value.url
    XCTAssertEqual(url.lastPathComponent, "1.mp3")
    XCTAssertEqual(server.calls.count, 1)
    XCTAssertEqual(server.cancelled, 0)
  }

  func testCancelledWhileQueuedSendsNothing() async throws {
    let server = Server()
    server.delay = .milliseconds(200)
    let (resolver, _) = make(server, limit: 1)
    let first = Task { _ = try? await resolver.resolve(self.track("1"), levels: self.ladder, priority: .current) }
    try await Task.sleep(for: .milliseconds(20))
    let queued = Task { try await resolver.resolve(self.track("2"), levels: self.ladder, priority: .prefetch) }
    try await Task.sleep(for: .milliseconds(20))
    queued.cancel()
    _ = await queued.result
    await first.value
    XCTAssertEqual(server.calls, ["1@lossless"])
  }

  // MARK: Diagnostics

  func testDiagnosticsCarryNoSensitiveText() {
    let diag = PlaybackDiagnostics()
    diag.record(song: "1", stage: .resolve, .refused, code: -460, requests: 1,
                note: "https://m.example/a.mp3?MUSIC_U=secret")
    diag.record(song: "2", stage: .play, .login, note: "Cookie: __csrf=x")
    let text = diag.report
    for bad in ["http", "MUSIC_U", "secret", "__csrf", "Cookie"] { XCTAssertFalse(text.contains(bad), bad) }
    XCTAssertTrue(text.contains("码 -460"))
    XCTAssertTrue(text.contains("请求 1 次"))
    for _ in 0..<(PlaybackDiagnostics.keep + 20) { diag.record(song: "x", stage: .resolve, .ok) }
    XCTAssertEqual(diag.events.count, PlaybackDiagnostics.keep, "bounded")
  }

  // MARK: Player (offline, local silent audio)

  private func wav(seconds: Int = 40) throws -> URL {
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

  private func until(_ seconds: Double, _ condition: () -> Bool) async {
    let end = Date().addingTimeInterval(seconds)
    while !condition() && Date() < end { try? await Task.sleep(for: .milliseconds(50)) }
  }

  /// Counts debug-resolver calls per song for player tests.
  final class Calls: @unchecked Sendable {
    var ids = [String]()
    var cancelled = [String]()
  }

  private func withPlayer(_ body: (Player, [Song], Calls) async throws -> Void,
                          delay: Duration = .milliseconds(200),
                          fail: (@Sendable (String) -> Error?)? = nil) async throws {
    let prefs = UserDefaults.musicPreferences
    let keys = ["playback.v1", "playMode", "transition.mode", "autoRecommend", "preload.next", "preload.cellular",
                "quality.wifi", "quality.cellular", "quality.degrade", "quality.wifiOnlyHigh"]
    let saved = keys.map { prefs.object(forKey: $0) }
    defer {
      Player.debugResolver = nil
      for (k, v) in zip(keys, saved) { prefs.set(v, forKey: k) }
    }
    prefs.set(TransitionSettings.Mode.gapless.rawValue, forKey: "transition.mode")
    prefs.set(false, forKey: "autoRecommend")
    // Local fixtures need deterministic preloading even when the host uses a hotspot.
    prefs.set(true, forKey: "preload.cellular")
    // The stub always supplies exhigh. Do not cache its reply under a metered-network default.
    prefs.set("exhigh", forKey: "quality.wifi")
    prefs.set("exhigh", forKey: "quality.cellular")
    prefs.set(false, forKey: "quality.degrade")
    prefs.set(false, forKey: "quality.wifiOnlyHigh")
    let file = try wav()
    let calls = Calls()
    Player.debugResolver = { id in
      await MainActor.run { calls.ids.append(id.rawID) }
      do { try await Task.sleep(for: delay) } catch {
        await MainActor.run { calls.cancelled.append(id.rawID) }
        throw error
      }
      if let error = fail?(id.rawID) { throw error }
      return PlaybackResource(url: file, quality: .high, expiresAt: .now.addingTimeInterval(1200), isPreview: false,
                              level: "exhigh")
    }
    let songs = OnlineCatalog.shared.songs(for: (1...4).map { track("97\($0)") })
    let suite = UUID().uuidString
    let isolated = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { isolated.removePersistentDomain(forName: suite) }
    let player = Player(prefs: isolated)
    player.accountChanged()
    player.volume = 0
    player.setMode(.sequence)
    try await body(player, songs, calls)
    player.pauseIfPlaying()
  }

  func testStallRequiresContinuousLackOfProgress() {
    var watch = StreamDeck.ProgressWatch()
    let now = ContinuousClock.now
    XCTAssertFalse(watch.stalled(at: 4, now: now))
    XCTAssertFalse(watch.stalled(at: 4, now: now + .seconds(14)))
    XCTAssertFalse(watch.stalled(at: 5, now: now + .seconds(15)))
    XCTAssertTrue(watch.stalled(at: 5, now: now + .seconds(30)))
  }

  func testNetworkRecoveryWithNoPathChangeAndBoundedRetry() async throws {
    try await withPlayer { player, songs, calls in
      player.select(songs[0], in: songs)
      await until(5) { player.position > 0.1 }
      player.seek(7)
      await until(3) { player.position > 7.1 }
      player.debugFail(incoming: false, kind: .network)
      await until(2) { player.waitingForNetwork }
      XCTAssertTrue(player.waitingForNetwork)
      let at = player.position
      await until(7) { player.playing && player.position > at + 0.1 }
      XCTAssertTrue(player.playing)
      XCTAssertGreaterThan(player.position, at)
      XCTAssertEqual(calls.ids.filter { $0 == "971" }.count, 2)
      player.debugFail(incoming: false, kind: .network)
      await until(2) { !player.playing }
      XCTAssertFalse(player.waitingForNetwork)
      XCTAssertFalse(player.playing)
    }
  }

  func testPauseCancelsNetworkRecovery() async throws {
    try await withPlayer { player, songs, calls in
      player.select(songs[0], in: songs)
      await until(5) { player.position > 0.1 }
      player.debugFail(incoming: false, kind: .network)
      await until(2) { player.waitingForNetwork }
      XCTAssertTrue(player.waitingForNetwork)
      player.pauseIfPlaying()
      try await Task.sleep(for: .milliseconds(3300))
      XCTAssertFalse(player.playing)
      XCTAssertFalse(player.waitingForNetwork)
      XCTAssertEqual(calls.ids.filter { $0 == "971" }.count, 1)
    }
  }

  func testSeekBeforeReadyAndRapidRetarget() async throws {
    try await withPlayer { player, songs, _ in
      player.select(songs[0], in: songs)
      player.duration = 0
      XCTAssertNil(player.remainingSeconds(at: 0))
      player.seek(12)
      XCTAssertEqual(player.playbackTime, 12)
      await until(5) { player.position > 12.1 }
      XCTAssertEqual(player.duration, 40, accuracy: 0.01)
      XCTAssertGreaterThan(player.position, 12)
      XCTAssertEqual(player.remainingSeconds(at: 39.9), 1)
      player.seek(21)
      player.seek(4)
      player.seek(16.125)
      await until(4) { player.playbackTime > 16.2 && player.playbackTime < 18 }
      XCTAssertEqual(player.playbackTime, 16.3, accuracy: 0.3)
      player.pauseIfPlaying()
      player.seek(6)
      try await Task.sleep(for: .milliseconds(300))
      XCTAssertFalse(player.playing)
      player.toggle()
      await until(3) { player.playbackTime > 6.1 }
      XCTAssertEqual(player.playbackTime, 6.2, accuracy: 0.3)
    }
  }

  func testPausedLyricJumpsLandAtLastTimestamp() async throws {
    let file = try wav()
    defer { try? FileManager.default.removeItem(at: file) }
    let deck = StreamDeck(track: track("977")) { _ in
      PlaybackResource(url: file, quality: .high, expiresAt: nil, isPreview: false, level: "exhigh")
    }
    defer { deck.stop() }
    deck.volume = 0
    deck.preload()
    await until(4) { deck.isReady }
    XCTAssertTrue(deck.isReady)
    let lines = RichLyrics.build(lrc: nil,
      yrc: "[3210,700](3210,700,0)甲\n[10080,700]乙\n[29045,500](29045,500,0)丙",
      translation: nil, romaji: nil).lines
    XCTAssertEqual(lines.map(\.text), ["甲", "乙", "丙"])
    let timing = LyricTiming(times: lines.map(\.time), count: 3, interval: 0, duration: 40)
    for i in [0, 2, 1] { deck.seek(try XCTUnwrap(timing.target(i))) }
    await until(4) { !deck.seeking }
    XCTAssertFalse(deck.seeking)
    XCTAssertTrue(deck.isSilent)
    XCTAssertEqual(deck.currentTime, 10.08, accuracy: 0.01)
    XCTAssertEqual(timing.focus(at: deck.currentTime), 1)
  }

  func testTimingOffsetAndIncompleteWords() throws {
    let lrc = "[offset:+250]\n[00:03.500]甲\n[00:15]乙\n[00:35]丙"
    let rich = RichLyrics.build(lrc: lrc, yrc: "[3250,500](3250,500,0)甲", translation: nil, romaji: nil)
    XCTAssertEqual(rich.lines.map(\.time), [3.25,14.75,34.75])
    let times = try XCTUnwrap(LRC.parse([lrc])).times
    let timing = LyricTiming(times: times, count: 3, interval: 0, duration: 0)
    let target = try XCTUnwrap(timing.target(1))
    XCTAssertEqual(target, 14.75)
    XCTAssertEqual(timing.focus(at: 0), -1)
    XCTAssertEqual(timing.focus(at: target - 0.01), 0)
    XCTAssertEqual(timing.focus(at: target), 1)
    XCTAssertNil(LyricTiming(times: nil, count: 3, interval: 30, duration: 90).target(1))
    XCTAssertEqual(LyricTiming(times: nil, count: 3, interval: 0, duration: 0).locate(0).0, 0)
  }

  /// Fast skipping cancels the links nobody needs and plays the last choice.
  func testFastSwitchingCancelsAbandonedRequests() async throws {
    try await withPlayer { player, songs, calls in
      player.select(songs[0], in: songs)
      try await Task.sleep(for: .milliseconds(60))
      player.move(1)
      try await Task.sleep(for: .milliseconds(60))
      player.move(1)
      await until(5) { player.current == songs[2] && player.position > 0.2 }
      XCTAssertEqual(player.current, songs[2])
      XCTAssertTrue(player.playing)
      XCTAssertEqual(calls.ids.filter { $0 == "973" }.count, 1)
      for left in ["971", "972"] {
        XCTAssertLessThanOrEqual(calls.ids.filter { $0 == left }.count, 1)
        XCTAssertTrue(!calls.ids.contains(left) || calls.cancelled.contains(left),
                      "\(left): fetch for an abandoned song is cancelled: \(calls.ids) \(calls.cancelled)")
      }
      XCTAssertTrue(calls.cancelled.contains("971"), "the first song's fetch had started and was cancelled")
    }
  }

  /// Skipping before the lookup even starts sends nothing for that song.
  func testImmediateSkipSendsNothingForSkippedSong() async throws {
    try await withPlayer { player, songs, calls in
      player.select(songs[0], in: songs)
      player.move(1)
      await until(5) { player.current == songs[1] && player.position > 0.2 }
      XCTAssertLessThanOrEqual(calls.ids.filter { $0 == "971" }.count, 1)
      XCTAssertTrue(!calls.ids.contains("971") || calls.cancelled.contains("971"))
      XCTAssertEqual(calls.ids.filter { $0 == "972" }.count, 1)
    }
  }

  /// A refusal stops playback with a banner (no alert), no skipping, and no requests while cooling down.
  func testRefusalStopsQuietlyWithoutSkippingOrRetrying() async throws {
    try await withPlayer({ player, songs, calls in
      player.select(songs[0], in: songs)
      await until(5) { !player.playing && player.notice != nil }
      XCTAssertEqual(player.current, songs[0], "did not skip ahead into more refusals")
      XCTAssertFalse(player.playing)
      XCTAssertNil(player.problem, "no blocking alert")
      XCTAssertTrue(player.notice?.contains("-460") == true, player.notice ?? "-")
      XCTAssertEqual(calls.ids, ["971"])
      player.move(1)
      try await Task.sleep(for: .milliseconds(400))
      XCTAssertEqual(calls.ids, ["971"], "next song during the cooldown: nothing sent")
      XCTAssertFalse(player.playing)
    }, delay: .milliseconds(20), fail: { _ in LoginIssue.server(-460) })
  }

  /// The next song's prefetched link is used when the listener skips to it: one request.
  func testPrefetchIsReusedWhenSkipping() async throws {
    try await withPlayer { player, songs, calls in
      player.select(songs[0], in: songs)
      await until(5) { player.position > 0.3 }
      player.seek(player.duration - 20)
      await until(5) { player.debugNext != nil && calls.ids.contains("972") }
      try await Task.sleep(for: .milliseconds(300))
      player.move(1)
      await until(5) { player.current == songs[1] && player.position > 0.2 }
      XCTAssertEqual(calls.ids.filter { $0 == "972" }.count, 1)
      XCTAssertTrue(player.playing)
    }
  }

  /// Going back within the window reuses the paused deck: no second request.
  func testGoingBackReusesTheRecentDeck() async throws {
    try await withPlayer { player, songs, calls in
      player.select(songs[0], in: songs)
      await until(5) { player.position > 0.3 }
      player.move(1)
      await until(5) { player.current == songs[1] && player.position > 0.2 }
      XCTAssertEqual(player.debugRecentSong, songs[0])
      player.move(-1)
      await until(5) { player.current == songs[0] && player.position > 0.2 }
      XCTAssertEqual(calls.ids.filter { $0 == "971" }.count, 1)
      XCTAssertTrue(player.playing)
    }
  }

  /// Switching account forgets links and the paused deck.
  func testAccountSwitchForgetsLinksAndRecentDeck() async throws {
    try await withPlayer { player, songs, calls in
      player.select(songs[0], in: songs)
      await until(5) { player.position > 0.3 }
      player.move(1)
      await until(5) { player.current == songs[1] && player.position > 0.2 }
      // As the app does: the account's download folder switches first, then the player.
      let before = DownloadCenter.shared.owner
      DownloadCenter.shared.use(account: "r11switch")
      defer { DownloadCenter.shared.use(account: before == "guest" ? nil : String(before.dropFirst())) }
      let fetchedB = calls.ids.filter { $0 == "972" }.count
      player.accountChanged()
      XCTAssertNil(player.debugRecentSong)
      XCTAssertNil(player.debugNext)
      XCTAssertFalse(player.playbackRequested)
      XCTAssertTrue(player.queue.isEmpty)
      XCTAssertEqual(player.current, .idle)
      XCTAssertNil(player.streamMedia)
      XCTAssertEqual(calls.ids.filter { $0 == "972" }.count, fetchedB)
      player.volume = 0
      player.select(songs[1], in: songs)
      await until(5) { calls.ids.filter { $0 == "972" }.count > fetchedB && player.position > 0.2 }
      XCTAssertEqual(calls.ids.filter { $0 == "972" }.count, fetchedB + 1, "current song re-fetched for the new account")
      XCTAssertTrue(player.playing)
      player.move(-1)
      await until(5) { player.current == songs[0] && player.position > 0.2 }
      XCTAssertEqual(calls.ids.filter { $0 == "971" }.count, 2, "previous song fetched again, not reused")
    }
  }

  // MARK: Review fixes

  /// A request that waited for a slot stops if the account changed meanwhile.
  func testQueuedRequestStopsWhenAccountChanges() async throws {
    let server = Server()
    server.delay = .milliseconds(200)
    let (resolver, diag) = make(server, limit: 1)
    resolver.use(account: "100")
    let first = Task { _ = try? await resolver.resolve(self.track("1"), levels: self.ladder, priority: .current) }
    try await Task.sleep(for: .milliseconds(20))
    let queued = Task { try await resolver.resolve(self.track("2"), levels: self.ladder, priority: .prefetch) }
    try await Task.sleep(for: .milliseconds(20))
    resolver.use(account: "200")
    let result = await queued.result
    await first.value
    if case .success = result { XCTFail("queued request of the old account must not be sent or delivered") }
    XCTAssertFalse(server.calls.contains("2@lossless"), "\(server.calls)")
    XCTAssertEqual(resolver.fetches, server.calls.count, "one fetch is one network attempt")
    XCTAssertEqual(diag.requests, server.calls.count, "every attempt is counted, cancelled ones included")
  }

  /// HTTP statuses are server answers: 401 is login, 429 is a refusal with cooldown, none is "offline".
  func testHTTPStatusesAreNotTreatedAsOffline() async throws {
    XCTAssertEqual(PlaybackErrors.classify(LoginIssue.http(401)).0, .login)
    XCTAssertEqual(PlaybackErrors.classify(LoginIssue.http(429)).0, .refused)
    XCTAssertEqual(PlaybackErrors.classify(LoginIssue.http(403)).0, .server)
    XCTAssertEqual(PlaybackErrors.classify(LoginIssue.http(404)).0, .server)
    XCTAssertEqual(PlaybackErrors.classify(URLError(.badServerResponse)).0, .server)
    XCTAssertEqual(StreamDeck.kind(of: LoginIssue.http(401)), .login)
    XCTAssertNotEqual(StreamDeck.kind(of: LoginIssue.http(429)), .network)
    for status in [401, 403, 404, 429] { XCTAssertFalse(PlaybackErrors.isTransient(LoginIssue.http(status))) }
    let server = Server()
    server.reply = { _, _ in throw LoginIssue.http(429) }
    let (resolver, _) = make(server)
    _ = try? await resolver.resolve(track("1"), levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.count, 1, "429 is not retried")
    XCTAssertTrue(resolver.coolingDown)
  }

  /// The cache is bounded and keeps links only for the time the server granted.
  func testCacheIsBoundedAndHonoursServerExpiry() async throws {
    let server = Server()
    let (resolver, _) = make(server)
    server.reply = { id, _ in Server.ok(id, expires: self.clock.addingTimeInterval(300)) }
    for i in 0..<(resolver.capacity + 10) {
      _ = try await resolver.resolve(track("c\(i)"), levels: ladder, priority: .prefetch)
    }
    XCTAssertEqual(resolver.cachedCount, resolver.capacity)
    // A link the server granted only 90 s (inside the safety margin) is never reused.
    server.reply = { id, _ in Server.ok(id, expires: self.clock.addingTimeInterval(90)) }
    _ = try await resolver.resolve(track("short"), levels: ladder, priority: .current)
    _ = try await resolver.resolve(track("short"), levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.filter { $0.hasPrefix("short") }.count, 2)
    // No stated expiry, no caching.
    server.reply = { id, _ in
      PlaybackResource(url: URL(string: "https://m.example/x.mp3")!, quality: .high, expiresAt: nil, isPreview: false)
    }
    _ = try await resolver.resolve(track("noexp"), levels: ladder, priority: .current)
    _ = try await resolver.resolve(track("noexp"), levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.filter { $0.hasPrefix("noexp") }.count, 2)
  }

  /// The link lifetime comes from NetEase's `expi`; without it a short default is used.
  func testLinkLifetimeFromServer() throws {
    func reply(_ extra: String) -> Data {
      Data(#"{"code":200,"data":[{"id":5,"code":200,"url":"http://m701.music.126.net/a.mp3","br":320000,"level":"exhigh"\#(extra)}]}"#.utf8)
    }
    let stated = try XCTUnwrap(CloudSongURL.decode(reply(#","expi":300"#), id: 5)).resource()
    XCTAssertEqual(try XCTUnwrap(stated.expiresAt).timeIntervalSinceNow, 300, accuracy: 5)
    let unstated = try XCTUnwrap(CloudSongURL.decode(reply(""), id: 5)).resource()
    XCTAssertEqual(try XCTUnwrap(unstated.expiresAt).timeIntervalSinceNow, CloudSongURL.fallbackLifetime, accuracy: 5)
  }

  /// The song's own entry is checked: a refusal there is a refusal; an empty link is
  /// "unavailable" and is not retried at another level.
  func testPerSongCodeInReply() throws {
    func reply(code: Int, url: String?) -> Data {
      let u = url.map { "\"\($0)\"" } ?? "null"
      return Data(#"{"code":200,"data":[{"id":5,"code":\#(code),"url":\#(u),"level":"lossless"}]}"#.utf8)
    }
    XCTAssertThrowsError(try CloudSongURL.decode(reply(code: -460, url: nil), id: 5)) { error in
      XCTAssertEqual(PlaybackErrors.classify(error).0, .refused)
      XCTAssertEqual(PlaybackErrors.classify(error).1, -460)
    }
    XCTAssertThrowsError(try CloudSongURL.decode(reply(code: 404, url: nil), id: 5)) { error in
      XCTAssertNotEqual(PlaybackErrors.classify(error).0, .network)
    }
    XCTAssertNil(try CloudSongURL.decode(reply(code: 200, url: nil), id: 5), "no link: unavailable, caller throws noAudio")
    XCTAssertNotNil(try CloudSongURL.decode(reply(code: 200, url: "http://m701.music.126.net/a.flac"), id: 5))
    // noAudio is not retried by the resolver either.
    XCTAssertFalse(PlaybackErrors.isTransient(CloudError.noAudio))
  }
}

extension PlaybackResolverTests {
  func testActivationFailureNeverStartsDeckOrNetworkRecovery() async throws {
    try await withPlayer { player, songs, calls in
      player.activateSession = { throw NSError(domain: "AVAudioSession", code: 17) }
      player.select(songs[0], in: songs)
      XCTAssertFalse(player.playing || player.buffering || player.advancing || player.waitingForNetwork)
      XCTAssertTrue(calls.ids.isEmpty)
      XCTAssertEqual(PlaybackDiagnostics.shared.events.first?.category, .audio)
      XCTAssertEqual(PlaybackDiagnostics.shared.events.first?.code, 17)
    }
  }

  func testInterruptionResumeRequiresUnchangedIntent() async throws {
    try await withPlayer { player, songs, _ in
      player.select(songs[0], in: songs)
      XCTAssertFalse(player.advancing)
      await until(5) { player.advancing }
      XCTAssertTrue(player.advancing)
      player.interruption(began: true, shouldResume: false)
      XCTAssertFalse(player.advancing)
      player.interruption(began: false, shouldResume: true)
      XCTAssertTrue(player.playing)
      player.interruption(began: true, shouldResume: false)
      player.pauseIfPlaying()
      player.interruption(began: false, shouldResume: true)
      XCTAssertFalse(player.playing)
      player.toggle()
      player.interruption(began: true, shouldResume: false)
      player.interruption(began: false, shouldResume: false)
      player.interruption(began: false, shouldResume: true)
      XCTAssertFalse(player.playing)
    }
  }

  func testRouteLossAndMediaResetStaySilent() async throws {
    try await withPlayer { player, songs, _ in
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.routeChanged(.oldDeviceUnavailable)
      player.foregrounded()
      XCTAssertFalse(player.playing || player.waitingForNetwork)
      player.toggle()
      player.seek(6)
      player.mediaServicesReset()
      XCTAssertFalse(player.playing || player.buffering || player.waitingForNetwork)
      XCTAssertNil(player.debugNext)
      XCTAssertNil(player.debugRecentSong)
      XCTAssertEqual(player.position, 6, accuracy: 0.1)
      player.toggle()
      await until(5) { player.advancing && player.position > 6 }
      XCTAssertTrue(player.advancing)
    }
  }

  func testDeadlineCancelsWorkAndPreservesCancellation() async {
    var cancelled = false
    do {
      try await CloudDeadline.run(.milliseconds(30)) {
        defer { cancelled = Task.isCancelled }
        try await Task.sleep(for: .seconds(5))
      }
      XCTFail("deadline missed")
    } catch { XCTAssertEqual(PlaybackErrors.classify(error).1, NSURLErrorTimedOut) }
    await until(1) { cancelled }
    XCTAssertTrue(cancelled)
    let task = Task { try await CloudDeadline.run(.seconds(5)) { try await Task.sleep(for: .seconds(5)) } }
    task.cancel()
    do { try await task.value; XCTFail("cancellation lost") }
    catch { XCTAssertEqual(PlaybackErrors.classify(error).0, .cancelled) }
  }

  func testPersistentDiagnosticsOnlyStoreAllowlistedFields() throws {
    let name = UUID().uuidString
    let store = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { store.removePersistentDomain(forName: name) }
    let log = PlaybackDiagnostics(store: store)
    for i in 0...PlaybackDiagnostics.keep {
      log.record(song: "secret", stage: .daily, .refused, code: i, level: "secret", note: "token=secret")
    }
    let bytes = try XCTUnwrap(store.data(forKey: "diagnostics.v1"))
    XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("secret"))
    let restored = PlaybackDiagnostics(store: store)
    XCTAssertEqual(restored.events.count, PlaybackDiagnostics.keep)
    XCTAssertEqual(restored.events.first?.code, PlaybackDiagnostics.keep)
    XCTAssertEqual(restored.events.last?.code, 1)
    XCTAssertEqual(restored.events.first?.stage, .daily)
    XCTAssertEqual(restored.events.first?.date, log.events.first?.date)
    restored.clear()
    XCTAssertTrue(PlaybackDiagnostics(store: store).events.isEmpty)
  }
}

extension PlaybackResolverTests {
  func testPauseDuringLookupCancelsItAndForegroundDoesNotRestart() async throws {
    try await withPlayer({ player, songs, calls in
      player.select(songs[0], in: songs)
      await until(2) { calls.ids.count == 1 }
      player.pauseIfPlaying()
      player.foregrounded()
      await until(2) { calls.cancelled.contains("971") }
      XCTAssertTrue(calls.cancelled.contains("971"))
      XCTAssertFalse(player.playing || player.waitingForNetwork || player.advancing)
      XCTAssertEqual(calls.ids, ["971"])
    }, delay: .seconds(3))
  }
}

extension PlaybackResolverTests {
  func testExpiredRecoveryCannotResumeAfterLongSuspension() async throws {
    try await withPlayer { player, songs, calls in
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.debugFail(incoming: false, kind: .network)
      await until(2) { player.waitingForNetwork }
      XCTAssertTrue(player.playbackRequested)
      player.networkRestored(now: .now.advanced(by: .seconds(31)))
      player.foregrounded()
      XCTAssertFalse(player.playbackRequested)
      XCTAssertEqual(calls.ids, ["971"])
    }
  }

  func testDisconnectDuringOfflineCrossfadeMutesBothDecks() async throws {
    try await withPlayer { player, songs, _ in
      let prefs = UserDefaults.musicPreferences
      let seconds = prefs.object(forKey: "transition.seconds")
      defer { prefs.set(seconds, forKey: "transition.seconds") }
      prefs.set(TransitionSettings.Mode.crossfade.rawValue, forKey: "transition.mode")
      prefs.set(5.0, forKey: "transition.seconds")
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.seek(player.duration - 6)
      await until(5) { player.crossfading }
      let incoming = try XCTUnwrap(player.debugIncoming)
      player.routeChanged(.oldDeviceUnavailable)
      player.foregrounded()
      XCTAssertFalse(player.playbackRequested || player.crossfading)
      XCTAssertTrue(incoming.isSilent)
      XCTAssertEqual(incoming.volume, 0)
      XCTAssertEqual(player.current, songs[0])
    }
  }
}

extension PlaybackResolverTests {
  func testMovingClockWithMissingOutputOnlyRecordsEvidence() async throws {
    try await withPlayer { player, songs, calls in
      player.outputState = { (.none, false) }
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.background = true
      let event = try XCTUnwrap(PlaybackDiagnostics.shared.events.first)
      XCTAssertEqual(event.category, .noOutput)
      XCTAssertEqual(event.sample?.motion, .advancing)
      XCTAssertEqual(event.sample?.session, .activated)
      XCTAssertEqual(event.sample?.phase, .background)
      XCTAssertEqual(event.sample?.quality, .exhigh)
      XCTAssertEqual(event.sample?.output, AudioSample.Output.none)
      let position = player.position
      player.outputState = { (.bluetooth, true) }
      player.background = false
      XCTAssertEqual(PlaybackDiagnostics.shared.events.first?.sample?.volume, .systemZero)
      player.routeChanged(.newDeviceAvailable)
      player.foregrounded()
      await until(2) { player.position > position + 0.1 }
      XCTAssertGreaterThan(player.position, position)
      XCTAssertEqual(calls.ids, ["971"])
      player.interruption(began: true, shouldResume: false)
      player.routeChanged(.oldDeviceUnavailable)
      player.interruption(began: false, shouldResume: true)
      player.networkRestored()
      XCTAssertFalse(player.playbackRequested)
    }
  }

  func testAudioContextPersistsOnlyEnumsAndClears() throws {
    let name = UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { prefs.removePersistentDomain(forName: name) }
    let log = PlaybackDiagnostics(store: prefs)
    let sample = AudioSample(motion: .buffering, output: .airplay, volume: .nonzero, session: .activated,
                             network: .cellular, phase: .foreground, quality: .lossless, format: .flac)
    log.record(song: "secret", stage: .load, .stalled, code: -1001, level: "secret", note: "secret", sample: sample)
    let again = PlaybackDiagnostics(store: prefs)
    XCTAssertEqual(again.events.first?.sample, sample)
    XCTAssertNil(again.events.first?.level)
    XCTAssertFalse(again.report.contains("secret"))
    XCTAssertTrue(again.report.contains("flac"))
    again.clear()
    XCTAssertTrue(PlaybackDiagnostics(store: prefs).events.isEmpty)
  }

  func testAccountShelvesColdRestoreAndLegacyDataStaySeparate() throws {
    let suite = UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
    let center = DownloadCenter.shared
    let old = center.owner
    defer {
      prefs.removePersistentDomain(forName: suite)
      center.use(account: old == "guest" ? nil : String(old.dropFirst()))
    }
    let songs = OnlineCatalog.shared.songs(for: [track("971"), track("972"), track("973")])
    let legacy = Data(#"{"ids":[-971],"current":-971,"seconds":77,"volume":0.1}"#.utf8)
    prefs.set(legacy, forKey: "playback.v1")
    prefs.set([-971], forKey: "liked")
    prefs.set(-971, forKey: "song")
    prefs.set(77, forKey: "time")
    prefs.set(PlayMode.shuffle.rawValue, forKey: "playMode")
    let player = Player(prefs: prefs)
    player.save()
    XCTAssertTrue(player.queue.isEmpty && player.favorites.isEmpty)
    for (i, owner) in ([nil, "101", "102"] as [String?]).enumerated() {
      center.use(account: owner)
      player.accountChanged()
      XCTAssertTrue(player.queue.isEmpty && player.favorites.isEmpty)
      XCTAssertEqual(player.mode, .sequence)
      player.volume = 0
      player.select(songs[i], in: songs, from: "source-\(i)")
      player.pauseIfPlaying()
      player.seek(Double(i + 2))
      player.setMode(.repeatAll)
      player.like(songs[i])
    }
    player.cloud.signedOut()
    XCTAssertEqual(player.current, songs[0])
    XCTAssertEqual(player.favorites, [songs[0].id])
    XCTAssertEqual(player.position, 2)
    let cold = Player(prefs: prefs)
    XCTAssertTrue(cold.queue.isEmpty && cold.favorites.isEmpty)
    center.use(account: "101")
    cold.accountChanged()
    XCTAssertFalse(cold.playbackRequested)
    XCTAssertEqual(cold.queue, songs)
    XCTAssertEqual(cold.current, songs[1])
    XCTAssertEqual(cold.position, 3)
    XCTAssertEqual(cold.queueSource, "source-1")
    XCTAssertEqual(cold.mode, .repeatAll)
    XCTAssertEqual(cold.favorites, [songs[1].id])
    XCTAssertEqual(prefs.data(forKey: "playback.v1"), legacy)
    XCTAssertEqual(prefs.array(forKey: "liked") as? [Int], [-971])
    XCTAssertEqual(prefs.integer(forKey: "song"), -971)
    XCTAssertEqual(prefs.integer(forKey: "time"), 77)
    XCTAssertEqual(prefs.integer(forKey: "playMode"), PlayMode.shuffle.rawValue)
  }

  func testSignOutCancelsPendingRecoveryAndRoaming() async throws {
    try await withPlayer { player, songs, _ in
      let before = DownloadCenter.shared.owner
      defer { DownloadCenter.shared.use(account: before == "guest" ? nil : String(before.dropFirst())) }
      DownloadCenter.shared.use(account: "734")
      player.accountChanged()
      player.volume = 0
      player.select(songs[0], in: songs)
      player.seek(4)
      player.startRoaming(songs[1], in: songs)
      await until(5) { player.advancing }
      player.debugFail(incoming: false, kind: .network)
      await until(2) { player.waitingForNetwork }
      XCTAssertTrue(player.waitingForNetwork)
      player.cloud.signedOut()
      player.networkRestored()
      player.foregrounded()
      player.restoreQueue()
      XCTAssertFalse(player.playbackRequested || player.roaming)
      XCTAssertTrue(player.queue.isEmpty)
      DownloadCenter.shared.use(account: "734")
      player.accountChanged()
      XCTAssertEqual(player.current, songs[0])
      XCTAssertEqual(player.position, 4, accuracy: 0.2)
      XCTAssertFalse(player.playbackRequested)
    }
  }
}

extension PlaybackResolverTests {
  func testSuspensionGapIsNotObservedStalling() {
    var watch = StreamDeck.ProgressWatch()
    let start = ContinuousClock.now
    XCTAssertFalse(watch.stalled(at: 2, now: start, maximumGap: .seconds(4)))
    for second in 40..<55 {
      XCTAssertFalse(watch.stalled(at: 2, now: start + .seconds(second), maximumGap: .seconds(4)))
    }
    XCTAssertTrue(watch.stalled(at: 2, now: start + .seconds(55), maximumGap: .seconds(4)))
    XCTAssertFalse(watch.stalled(at: 3, now: start + .seconds(56), maximumGap: .seconds(4)))
  }

  func testRoamingSnapshotKeepsOriginalOrderAfterColdStart() throws {
    let suite = UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let songs = OnlineCatalog.shared.songs(for: [track("971"), track("972"), track("973")])
    let player = Player(prefs: prefs)
    player.accountChanged()
    player.volume = 0
    player.setMode(.shuffle)
    player.select(songs[1], in: songs, from: "原歌单")
    player.pauseIfPlaying()
    player.seek(8)
    player.startRoaming(songs[2], in: songs)
    player.pauseIfPlaying()
    let cold = Player(prefs: prefs)
    cold.accountChanged()
    XCTAssertEqual(cold.current, songs[1])
    XCTAssertEqual(cold.position, 8)
    XCTAssertEqual(cold.queueSource, "原歌单")
    XCTAssertFalse(cold.playbackRequested || cold.roaming)
    cold.setMode(.sequence)
    XCTAssertEqual(cold.queue, songs)
  }
}

// MARK: P1 playback timing probes (local synthesized audio only)
extension PlaybackResolverTests {
  private func fixture(_ ext: String, rate: Double = 44100) throws -> URL {
    let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
    let codec = ext == "m4a" ? kAudioFormatMPEG4AAC : ext == "flac" ? kAudioFormatFLAC : kAudioFormatLinearPCM
    var settings: [String: Any] = [AVFormatIDKey: codec, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1]
    if ext == "wav" { settings[AVLinearPCMBitDepthKey] = 16 }
    if ext == "flac" { settings[AVEncoderBitDepthHintKey] = 16 }
    let writer = try AVAudioFile(forWriting: url, settings: settings)
    let count = AVAudioFrameCount(rate * 4)
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: count))
    buffer.frameLength = count
    let samples = try XCTUnwrap(buffer.floatChannelData)[0]
    for i in 0..<Int(count) { samples[i] = Float(0.2 * cos(Double(i) * 880 * .pi / rate)) }
    try writer.write(from: buffer)
    return url
  }

  private func probeDeck(_ url: URL, album: Bool = false) -> StreamDeck {
    let deck = StreamDeck(track: track("973")) { _ in
      PlaybackResource(url: url, quality: .high, expiresAt: nil, isPreview: false, level: "exhigh")
    }
    deck.volume = 0
    if album { deck.enableContinuousQueue() }
    deck.preload()
    return deck
  }

  func testP1LyricClock() async throws {
    for ext in ["wav", "m4a", "flac"] {
      let url = try fixture(ext)
      let deck = probeDeck(url)
      defer { deck.stop(); try? FileManager.default.removeItem(at: url) }
      await until(4) { deck.duration != nil }
      let duration = try XCTUnwrap(deck.duration)
      let times = [0.123, 0.947, 1.571, 2.731, 3.819]
      let timing = LyricTiming(times: times, count: times.count, interval: 0, duration: duration)
      var errors = [Double]()
      var misses = 0
      for i in [3, 0, 2, 4, 1] {
        let target = try XCTUnwrap(timing.target(i))
        deck.seek(target)
        await until(2) { !deck.seeking }
        XCTAssertFalse(deck.seeking)
        let actual = deck.currentTime
        errors.append((actual - target) * 1000)
        if timing.focus(at: actual) != i { misses += 1 }
      }
      print("P1Bench seek", ext, "duration", duration, "errorMS", errors, "focusMisses", misses)
      XCTAssertEqual(duration, 4, accuracy: 0.06)
      XCTAssertLessThan(errors.map { abs($0) }.max() ?? 999, 50)
      XCTAssertEqual(misses, 0, ext)
    }
  }

  // Compare media clock discontinuity, not speaker silence. Include startup only for item B.
  private func clockStep(_ sample: () -> (Bool, Double)) async throws -> Double {
    let start = ContinuousClock.now
    var before: Double?
    while start.duration(to: .now) < .seconds(5) {
      let (second, time) = sample()
      let wall = start.duration(to: .now) / .seconds(1)
      if !second && time > 3.6 && time < 3.85 { before = wall + (4 - time) }
      if second && time > 0.12, let before { return (wall - time - before) * 1000 }
      try await Task.sleep(for: .milliseconds(5))
    }
    throw URLError(.timedOut)
  }

  func testP1Handoff() async throws {
    for ext in ["wav", "m4a", "flac"] {
      let url = try fixture(ext)
      defer { try? FileManager.default.removeItem(at: url) }
      let other = try fixture(ext)
      defer { try? FileManager.default.removeItem(at: other) }
      let a = probeDeck(url), b = probeDeck(other)
      defer { a.stop(); b.stop() }
      await until(5) { a.isReady && b.isReady }
      XCTAssertTrue(a.isReady && b.isReady)
      a.onEnd = { b.play(from: 0) }
      a.play(from: 3.25)
      let dual = try await clockStep { (a.ended, a.ended ? b.currentTime : a.currentTime) }
      b.pause()
      let items = [url, other].map { url in
        AVPlayerItem(asset: AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]))
      }
      let queue = AVQueuePlayer(items: items)
      queue.isMuted = true
      defer { queue.pause(); queue.removeAllItems() }
      await until(4) { queue.status == .readyToPlay }
      let ready = await queue.seek(to: CMTime(seconds: 3.25, preferredTimescale: 60000),
                                   toleranceBefore: .zero, toleranceAfter: .zero)
      XCTAssertTrue(ready)
      queue.play()
      let queued = try await clockStep { (queue.currentItem === items[1], queue.currentTime().seconds) }
      queue.pause()
      let first = probeDeck(url, album: true)
      let second = StreamDeck(track: track("974")) { _ in
        PlaybackResource(url: other, quality: .high, expiresAt: nil, isPreview: false)
      }
      defer { first.stop(); second.stop() }
      second.prefetch()
      await until(4) { first.isReady && second.resource != nil }
      var transferred = false
      first.onEnd = { [weak first] in transferred = first?.transferQueue(to: second) == true }
      first.play(from: 3.0)
      await until(2) { !first.seeking }
      XCTAssertTrue(first.enqueue(second))
      let actual = try await clockStep { (transferred, transferred ? second.currentTime : first.currentTime) }
      XCTAssertTrue(transferred)
      print("P1Bench handoff", ext, "dualMS", dual, "queueMS", queued, "albumMS", actual)
    }
  }
}

extension PlaybackResolverTests {
  // Render two consecutive decoded segments through one sample clock. Compare the entire
  // result to direct decoding so a click, inserted silence or lost frames cannot hide at the join.
  func testP1SampleJoin() throws {
    for ext in ["wav", "m4a", "flac"] {
      let url = try fixture(ext)
      defer { try? FileManager.default.removeItem(at: url) }
      let file = try AVAudioFile(forReading: url)
      let format = file.processingFormat
      let reference = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 180000))
      try file.read(into: reference)
      let samples = try XCTUnwrap(reference.floatChannelData)[0]
      let engine = AVAudioEngine()
      let node = AVAudioPlayerNode()
      engine.attach(node)
      engine.connect(node, to: engine.outputNode, format: format)
      try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
      try engine.start()
      defer { node.stop(); engine.stop() }
      let length = 8191
      let starts = [Int(reference.frameLength) - length, 0]
      for start in starts {
        let chunk = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)))
        chunk.frameLength = chunk.frameCapacity
        try XCTUnwrap(chunk.floatChannelData)[0].update(from: samples + start, count: length)
        node.scheduleBuffer(chunk)
      }
      node.play()
      let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
      var cursor = 0
      var peak: Float = 0
      while cursor < length * 2 {
        let n = AVAudioFrameCount(min(4096, length * 2 - cursor))
        let status = try engine.renderOffline(n, to: output)
        guard status == .success, output.frameLength == n else { return XCTFail("Incomplete offline render") }
        let data = try XCTUnwrap(output.floatChannelData)[0]
        for i in 0..<Int(n) {
          peak = max(peak, abs(data[i] - samples[starts[cursor / length] + cursor % length]))
          cursor += 1
        }
      }
      print("P1Bench PCM", ext, "frames", cursor, "maxError", peak)
      XCTAssertLessThan(peak, 0.0001)
    }
  }
}

extension PlaybackResolverTests {
  func testP1CrossfadeKeepsIncomingPosition() async throws {
    try await withPlayer { player, songs, _ in
      let prefs = UserDefaults.musicPreferences
      let seconds = prefs.object(forKey: "transition.seconds")
      defer { prefs.set(seconds, forKey: "transition.seconds") }
      prefs.set(TransitionSettings.Mode.crossfade.rawValue, forKey: "transition.mode")
      prefs.set(3.0, forKey: "transition.seconds")
      prefs.set(true, forKey: "preload.next")
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      XCTAssertTrue(player.advancing)
      player.seek(player.duration - 4)
      await until(5) { player.crossfading }
      let incoming = try XCTUnwrap(player.debugIncoming)
      await until(4) { incoming.currentTime > 1 || !player.crossfading }
      XCTAssertTrue(player.crossfading)
      let overlap = incoming.currentTime
      XCTAssertGreaterThan(overlap, 1)
      await until(5) { player.current == songs[1] && !player.crossfading && player.advancing }
      XCTAssertEqual(player.current, songs[1])
      XCTAssertFalse(player.crossfading)
      XCTAssertTrue(player.advancing)
      XCTAssertGreaterThanOrEqual(player.position, overlap)
      print("P1Bench crossfade incomingSeconds", player.position)
    }
  }
}

extension PlaybackResolverTests {
  func testAlbumQueue() async throws { try await checkAlbumQueue(.crossfade) }
  func testAutoMixAlbumQueue() async throws { try await checkAlbumQueue(.autoMix) }

  private func checkAlbumQueue(_ transition: TransitionSettings.Mode) async throws {
    try await withPlayer { player, _, calls in
      let prefs = UserDefaults.musicPreferences
      prefs.set(true, forKey: "preload.next")
      let keep = prefs.object(forKey: "transition.album")
      defer { prefs.set(keep, forKey: "transition.album") }
      prefs.set(true, forKey: "transition.album")
      prefs.set(transition.rawValue, forKey: "transition.mode")
      let songs = OnlineCatalog.shared.songs(for: (1...3).map { i in
        var t = track("fixture-album-\(i)", artwork: URL(fileURLWithPath: "/fixture-cover"))
        t.albumID = 9800
        t.trackNumber = i
        return t
      })
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.seek(player.duration - 8)
      await until(3) { player.debugQueued }
      XCTAssertTrue(player.debugQueued)
      player.pauseIfPlaying()
      XCTAssertFalse(player.playing)
      player.requestPlay()
      player.setMode(.repeatOne)
      XCTAssertFalse(player.debugQueued)
      player.setMode(.sequence)
      await until(3) { player.debugQueued }
      XCTAssertTrue(player.debugQueued)
      for i in 1...2 {
        player.seek(player.duration - 1.6)
        await until(1) { player.debugQueued }
        XCTAssertTrue(player.debugQueued, "step \(i) next \(String(describing: player.debugNext?.preloadRequested)) calls \(calls.ids)")
        await until(4) { player.current == songs[i] && player.advancing }
        XCTAssertEqual(player.current, songs[i])
        XCTAssertEqual(player.debugQueueTransfers, i)
        XCTAssertTrue(player.advancing)
        XCTAssertLessThan(player.playbackTime, 2)
      }
      XCTAssertEqual(calls.ids, ["fixture-album-1", "fixture-album-2", "fixture-album-3"])
      XCTAssertFalse(player.debugQueued)
      let auto = prefs.object(forKey: "autoRecommend")
      defer { prefs.set(auto, forKey: "autoRecommend") }
      prefs.set(false, forKey: "autoRecommend")
      player.seek(player.duration - 0.8)
      await until(3) { !player.playing }
      XCTAssertFalse(player.playing)
      XCTAssertEqual(player.current, songs[2])
      XCTAssertEqual(player.position, 0)
    }
  }

  func testAdjustedLyricClock() throws {
    let timing = LyricTiming(times: [0.1, 2.357, 4.01], count: 3, interval: 0, duration: 10)
    for offset in [-0.65, 0, 0.35] {
      let audio = try XCTUnwrap(timing.target(1, offset: offset))
      XCTAssertEqual(audio, 2.357 - offset, accuracy: 0.00001)
      XCTAssertEqual(timing.focus(at: audio + offset - 0.00001), 1)
      XCTAssertEqual(timing.focus(at: audio + offset - 0.01), 0)
    }
    XCTAssertEqual(timing.target(0, offset: 1), 0)
  }
}

extension PlaybackResolverTests {
  func testPartialWordLyricsDoNotLoseFinalVerse() {
    let lyrics = RichLyrics.build(
      lrc: "[00:01]甲\n[00:05]乙\n[00:08]丙\n[00:15]丁\n[00:21]戊\n[00:30]己",
      yrc: "[1000,800]甲\n[5000,800]乙\n[8000,800]丙", translation: nil, romaji: nil)
    XCTAssertEqual(lyrics.lines.map(\.time), [1, 5, 8, 15, 21, 30])
  }
}

extension PlaybackResolverTests {
  func testSustainedMissingOutputReactivatesOnceAndStopsIfStillMissing() async throws {
    try await withPlayer { player, songs, calls in
      var activations = 0
      var connected = false
      player.activateSession = { activations += 1; connected = activations == 2 }
      player.outputState = { (connected ? .bluetooth : .none, false) }
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      let now = ContinuousClock.now
      player.volume = 0.1
      defer { player.volume = 0 }
      player.checkOutput(now: now)
      player.checkOutput(now: now.advanced(by: .seconds(1)))
      XCTAssertEqual(activations, 1)
      player.checkOutput(now: now.advanced(by: .seconds(4)))
      XCTAssertEqual(activations, 2)
      XCTAssertTrue(player.playing)
      connected = false
      player.checkOutput(now: now.advanced(by: .seconds(5)))
      player.checkOutput(now: now.advanced(by: .seconds(9)))
      XCTAssertFalse(player.playbackRequested)
      XCTAssertEqual(activations, 2)
      XCTAssertEqual(calls.ids, ["971"])
    }
  }

  func testOrdinaryQueueSurvivesPathChangeAndBackground() async throws {
    try await withPlayer { player, songs, calls in
      UserDefaults.musicPreferences.set(true, forKey: "preload.next")
      let network = NetworkMonitor(monitoring: false)
      network.onRestore = { player.pathRestored() }
      network.update(.wifi)
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.seek(player.duration - 8)
      await until(4) { player.debugQueued }
      XCTAssertTrue(player.debugQueued)
      player.background = true
      network.update(.cellular, expensive: true)
      network.update(.offline)
      network.update(.wifi)
      player.seek(player.duration - 1)
      await until(5) { player.current == songs[1] && player.advancing }
      player.background = false
      player.foregrounded()
      XCTAssertEqual(player.debugQueueTransfers, 1)
      XCTAssertEqual(player.current, songs[1])
      XCTAssertTrue(player.advancing)
      XCTAssertEqual(calls.ids, ["971", "972"])
      player.pauseIfPlaying()
      network.update(.cellular, expensive: true)
      XCTAssertFalse(player.playbackRequested)
    }
  }
}

extension PlaybackResolverTests {
  func testManualSkipConsumesQueuedItemOnce() async throws {
    try await withPlayer { player, songs, calls in
      UserDefaults.musicPreferences.set(true, forKey: "preload.next")
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.seek(player.duration - 12)
      await until(4) { player.debugQueued }
      XCTAssertTrue(player.debugQueued)
      player.move(1)
      await until(4) { player.current == songs[1] && player.advancing }
      XCTAssertEqual(player.debugQueueTransfers, 1)
      XCTAssertEqual(player.current, songs[1])
      XCTAssertTrue(player.advancing)
      XCTAssertEqual(calls.ids, ["971", "972"])
    }
  }

  func testShortStallWindowRequiresObservedContinuousStall() {
    var watch = StreamDeck.ProgressWatch()
    let start = ContinuousClock.now
    for seconds in [0, 2, 4, 5, 15] {
      let stalled = watch.stalled(at: 7, now: start + .seconds(seconds),
                                  maximumGap: .seconds(4), threshold: .seconds(5))
      XCTAssertEqual(stalled, seconds == 5)
    }
  }
}

extension PlaybackResolverTests {
  func testRecentDeckBound() async throws {
    try await withPlayer { player, songs, _ in
      for song in songs.prefix(4) {
        player.select(song, in: songs)
        await until(4) { player.advancing }
        XCTAssertTrue(player.advancing)
      }
      XCTAssertEqual(player.debugBufferedSongs, Array(songs[1...2]))
      player.releasePlaybackCaches()
      XCTAssertTrue(player.debugBufferedSongs.isEmpty)
      XCTAssertTrue(player.advancing)
    }
  }
}

extension PlaybackResolverTests {
  func testStaleScrubCannotSeekAnotherTrack() async throws {
    try await withPlayer { player, songs, _ in
      player.select(songs[0], in: songs)
      let origin = player.current.id
      player.move(1)
      player.pauseIfPlaying()
      player.seek(5, for: songs[1].id)
      player.seek(22, for: origin)
      XCTAssertEqual(player.current, songs[1])
      XCTAssertEqual(player.position, 5, accuracy: 0.01)
      XCTAssertFalse(player.playbackRequested)
    }
  }

  func testInterruptedPreloadRestartsAfterResume() async throws {
    try await withPlayer({ player, songs, calls in
      let prefs = UserDefaults.musicPreferences
      prefs.set(TransitionSettings.Mode.crossfade.rawValue, forKey: "transition.mode")
      prefs.set(true, forKey: "preload.next")
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.seek(player.duration - 20)
      await until(4) { calls.ids.contains("972") }
      let next = try XCTUnwrap(player.debugNext)
      XCTAssertTrue(next.preloadRequested)
      player.interruption(began: true, shouldResume: false)
      XCTAssertFalse(next.preloadRequested)
      XCTAssertFalse(player.playbackRequested)
      player.interruption(began: false, shouldResume: true)
      await until(5) { next.isReady }
      XCTAssertTrue(next.isReady)
      XCTAssertTrue(next.isSilent)
      XCTAssertTrue(player.advancing)
      XCTAssertEqual(player.current, songs[0])
    }, delay: .milliseconds(500))
  }

  func testLyricFocusChoosesLastCueAtBoundary() {
    let timing = LyricTiming(times: [1, 2, 2, 5], count: 4, interval: 0, duration: 6)
    XCTAssertEqual(timing.focus(at: 0), -1)
    XCTAssertEqual(timing.focus(at: 1.99), 0)
    XCTAssertEqual(timing.focus(at: 2), 2)
    XCTAssertEqual(timing.focus(at: 5.999), 3)
    XCTAssertEqual(timing.focus(at: 1.01), 0)
  }
}

private final class AudioRangeStub: URLProtocol {
  static var bytes = Data()
  static var calls = 0
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    Self.calls += 1
    let range = request.value(forHTTPHeaderField: "Range")?.dropFirst(6).split(separator: "-").compactMap { Int($0) } ?? []
    let data = Self.bytes
    guard range.count == 2, range[1] < data.count else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    let response = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil,
      headerFields: ["Content-Range": "bytes \(range[0])-\(range[1])/\(data.count)"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data[range[0]...range[1]])
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

extension PlaybackResolverTests {
  func testCacheLifecycle() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = ListeningCache(root: root)
    for owner in ["a", "b"] {
      for key in ["1","2"] {
        await cache.store(Data([1,2]), owner, .audio, key: key, version: 0)
        try await Task.sleep(for: .milliseconds(10))
      }
      await cache.store(Data([5]), owner, .lyrics, key: "1", version: 0)
    }
    _ = await cache.read("a", .audio, key: "1")
    await cache.trim("a", limit: 2, oldest: false)
    let kept = await cache.read("a", .audio, key: "1")
    let removed = await cache.read("a", .audio, key: "2")
    XCTAssertNotNil(kept)
    XCTAssertNil(removed)
    _ = await cache.clear("a", .audio)
    await cache.store(Data([9]), "a", .audio, key: "stale", version: 0)
    let cold = ListeningCache(root: root)
    let a = await cold.bytes("a", .audio)
    let b = await cold.bytes("b", .audio)
    let lyrics = await cold.bytes("a", .lyrics)
    XCTAssertEqual(a, 0)
    XCTAssertEqual(b, 4)
    XCTAssertEqual(lyrics, 1)
    _ = await cold.read("b", .audio, key: "1")
    await cold.trim("b", limit: 2, oldest: true)
    let oldest = await cold.read("b", .audio, key: "1")
    let newest = await cold.read("b", .audio, key: "2")
    XCTAssertNil(oldest)
    XCTAssertNotNil(newest)
    await cold.store(Data([1]), "b", .audio, key: "2", version: 0)
    let replaced = await cold.bytes("b", .audio)
    XCTAssertEqual(replaced, 1)
  }

  func testCachePlayback() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AudioRangeStub.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    for ext in ["m4a","flac"] {
      let file = try fixture(ext)
      defer { try? FileManager.default.removeItem(at: file) }
      AudioRangeStub.bytes = try Data(contentsOf: file)
      AudioRangeStub.calls = 0
      var media = PlaybackResource(url: URL(string: "https://example.invalid/song.\(ext)")!, quality: .high,
        expiresAt: nil, isPreview: false, format: ext, size: AudioRangeStub.bytes.count)
      for _ in 0..<2 {
        let loader = try XCTUnwrap(ListeningLoader(media, owner: "a", track: "5", session: session, cache: ListeningCache(root: root)))
        let duration = try await loader.asset.load(.duration)
        XCTAssertEqual(duration.seconds, 4, accuracy: 0.1)
        let item = AVPlayerItem(asset: loader.asset)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()
        await until(4) { player.currentTime().seconds > 0.1 }
        XCTAssertTrue(player.currentTime().seconds > 0.1)
        player.pause()
        withExtendedLifetime(loader) {}
        let remainder = max(0, AudioRangeStub.bytes.count - ListeningLoader.opening)
        let blocks = 1 + (remainder + ListeningLoader.block - 1) / ListeningLoader.block
        XCTAssertEqual(AudioRangeStub.calls, blocks, ext)
      }
      media = PlaybackResource(url: media.url, quality: .high, expiresAt: nil, isPreview: true, format: ext, size: media.size)
      XCTAssertNil(ListeningLoader(media, owner: "a", track: "5"))
    }
  }
}

extension PlaybackResolverTests {
  func testCacheSeekAndInvalidRange() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AudioRangeStub.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let tail = ListeningLoader.opening + ListeningLoader.block
    AudioRangeStub.bytes = Data(repeating: 9, count: tail) + Data([1,2,3])
    AudioRangeStub.calls = 0
    let cache = ListeningCache(root: root)
    var media = PlaybackResource(url: URL(string: "https://example.invalid/test.mp3")!, quality: .high,
      expiresAt: nil, isPreview: false, format: "mp3", size: AudioRangeStub.bytes.count)
    let loader = try XCTUnwrap(ListeningLoader(media, owner: "a", track: "4", session: session, cache: cache))
    for pos in [tail+1, 0, tail, tail-1] {
      let start = ListeningLoader.start(for: pos)
      let block = try await loader.block(at: start)
      XCTAssertEqual(block[pos-start], AudioRangeStub.bytes[pos])
    }
    XCTAssertEqual(AudioRangeStub.calls, 3)
    media.size = tail+2
    let invalid = try XCTUnwrap(ListeningLoader(media, owner: "b", track: "4", session: session, cache: cache))
    do { _ = try await invalid.block(at: tail); XCTFail("invalid total accepted") } catch {}
    let bytes = await cache.bytes("b", .audio)
    XCTAssertEqual(bytes, 0)
  }
}

extension PlaybackResolverTests {
  func testAutoMixGridAndVocalLimits() throws {
    func profile(_ interval: Int) -> MixProfile {
      MixProfile.analyze((0..<1200).map { $0 % interval == 10 ? 0.8 : 0.05 })
    }
    let a = profile(50), b = profile(51)
    XCTAssertEqual(try XCTUnwrap(a.pulse).bpm, 120, accuracy: 0.1)
    let plan = MixPlan.make(limit: 6, duration: 12.25, tail: a, head: b)
    XCTAssertTrue(plan.matched)
    XCTAssertEqual(plan.rate, 1.02, accuracy: 0.001)
    let grid = (12.25 - plan.seconds + 0.1 / plan.rate - 0.1) / 0.5
    XCTAssertEqual(grid, grid.rounded(), accuracy: 0.001)
    XCTAssertLessThanOrEqual(plan.seconds * plan.rate, 6)
    XCTAssertEqual(MixPlan.make(limit: 6, duration: 12, tail: a, head: profile(65)).seconds, 0)
    let silent = MixProfile.analyze([Double](repeating: 0, count: 1200))
    XCTAssertNil(silent.gain)
    XCTAssertNil(silent.pulse)
    XCTAssertEqual(MixPlan.make(limit: 6, duration: 12, tail: a, head: silent).seconds, 0)
    let loud = MixProfile.analyze([Double](repeating: 0.5, count: 1200))
    XCTAssertEqual(loud.gain, -9)
    XCTAssertNil(loud.pulse)
    var settings = TransitionSettings()
    settings.mode = .autoMix
    XCTAssertEqual(settings.overlap(outgoing: 180, incoming: 150, lastWordEnd: 176, firstWord: 2, preview: false), 2)
    XCTAssertEqual(settings.overlap(outgoing: 180, incoming: 150, lastWordEnd: 179.8, firstWord: 2, preview: false), 0)
    XCTAssertEqual(settings.overlap(outgoing: 180, incoming: 150, lastWordEnd: nil, firstWord: nil, preview: true), 0)
  }

  private func beatFile(_ period: Int) throws -> URL {
    let url = try wav()
    var data = try Data(contentsOf: url)
    for i in 0..<(8000 * 40) {
      let amplitude = i % period < 240 ? 24500.0 : 1200.0
      let value = UInt16(bitPattern: Int16(amplitude * sin(Double(i) * .pi / 10)))
      data[44 + i*2] = UInt8(truncatingIfNeeded: value)
      data[45 + i*2] = UInt8(value >> 8)
    }
    try data.write(to: url)
    return url
  }

  func testAutoMixDeckHandoff() async throws { try await checkMixHandoff(.cloud) }
  func testAutoMixAcrossPlatforms() async throws { try await checkMixHandoff(.qq) }
  private func checkMixHandoff(_ platform: MusicPlatform) async throws {
    let a = try beatFile(4000), b = try beatFile(4080)
    defer { for url in [a,b] { try? FileManager.default.removeItem(at: url) } }
    try await withPlayer { player, _, _ in
      let prefs = UserDefaults.musicPreferences
      let seconds = prefs.object(forKey: "transition.seconds")
      defer { prefs.set(seconds, forKey: "transition.seconds") }
      prefs.removeObject(forKey: "transition.mode")
      XCTAssertEqual(TransitionSettings.current.mode, .autoMix)
      prefs.set(3.0, forKey: "transition.seconds")
      prefs.set(true, forKey: "preload.next")
      let second = MusicTrack(id:.init(platform:platform, origin:.online, rawID:"auto-b"), title:"auto-b",
                              artist:"a", album:nil, artwork:nil, durationMS:30000, isrc:nil)
      let songs = OnlineCatalog.shared.songs(for: [track("auto-a"), second])
      Player.debugResolver = { id in
        PlaybackResource(url: id.rawID == "auto-a" ? a : b, quality: .high, expiresAt: nil, isPreview: false)
      }
      player.select(songs[0], in: songs)
      await until(5) { player.advancing && player.duration > 39 }
      player.seek(34)
      await until(7) { player.crossfading }
      let incoming = try XCTUnwrap(player.debugIncoming)
      XCTAssertEqual(player.mixLabel, "AutoMix · 节拍同步")
      await until(2) { incoming.currentTime > 0.35 }
      XCTAssertEqual(incoming.debugRate, 1.02, accuracy: 0.001)
      await until(5) { player.current == songs[1] && player.advancing }
      XCTAssertEqual(player.current, songs[1])
      XCTAssertGreaterThan(player.position, 1.5)
      XCTAssertEqual(incoming.debugRate, 1, accuracy: 0.001)
      XCTAssertNil(player.mixLabel)
    }
  }
}

extension PlaybackResolverTests {
  func testAutoMixUsesCacheOnly() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let file = try fixture("m4a")
    defer {
      try? FileManager.default.removeItem(at: root)
      try? FileManager.default.removeItem(at: file)
    }
    AudioRangeStub.bytes = try Data(contentsOf: file)
    AudioRangeStub.calls = 0
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AudioRangeStub.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let cache = ListeningCache(root: root)
    let media = PlaybackResource(url: URL(string: "https://example.invalid/beat.m4a")!, quality: .high,
      expiresAt: nil, isPreview: false, format: "m4a", size: AudioRangeStub.bytes.count)
    let probe = try XCTUnwrap(ListeningLoader(media, owner: "a", track: "5", session: session, cache: cache, cacheOnly: true))
    do { _ = try await probe.block(at: 0); XCTFail("cache miss fetched audio") } catch {}
    XCTAssertEqual(AudioRangeStub.calls, 0)
    let reader = try XCTUnwrap(ListeningLoader(media, owner: "a", track: "5", session: session, cache: cache))
    // Cache the full analysis window even when it spans multiple ranges.
    var offset = 0
    while offset < AudioRangeStub.bytes.count {
      let bytes = try await reader.block(at: offset)
      offset += bytes.count
    }
    let requests = AudioRangeStub.calls
    XCTAssertGreaterThan(requests, 0)
    let profile = try await MixProfile.read(probe.asset, start: 0, length: 4)
    XCTAssertNotNil(profile?.gain)
    XCTAssertEqual(AudioRangeStub.calls, requests)
    withExtendedLifetime(probe) {}
  }
}

extension PlaybackResolverTests {
  func testTailAppendKeepsBufferedSuccessorUntilNextActuallyChanges() async throws {
    try await withPlayer { player, songs, calls in
      UserDefaults.musicPreferences.set(true, forKey: "preload.next")
      player.select(songs[0], in: Array(songs.prefix(2)))
      await until(5) { player.advancing }
      player.seek(player.duration - 12)
      await until(4) { player.debugQueued }
      XCTAssertTrue(player.debugQueued)
      player.enqueue([songs[2]])
      XCTAssertTrue(player.debugQueued)
      player.playNext(songs[3])
      XCTAssertFalse(player.debugQueued)
      await until(4) { player.debugQueued }
      player.move(1)
      XCTAssertEqual(player.current, songs[3])
      XCTAssertEqual(player.debugQueueTransfers, 1)
      XCTAssertEqual(calls.ids, ["971", "972", "974"])
    }
  }

  func testCrossfadeIntoAlbumPreservesNextSegue() async throws {
    try await withPlayer { player, songs, _ in
      let prefs = UserDefaults.musicPreferences
      let keys = ["transition.seconds", "transition.album", "transition.adaptive"]
      let saved = keys.map { prefs.object(forKey: $0) }
      defer { for (key, value) in zip(keys, saved) { prefs.set(value, forKey: key) } }
      prefs.set(TransitionSettings.Mode.crossfade.rawValue, forKey: "transition.mode")
      prefs.set(true, forKey: "preload.next")
      prefs.set(true, forKey: "transition.album")
      prefs.set(false, forKey: "transition.adaptive")
      prefs.set(3.0, forKey: "transition.seconds")
      let album = OnlineCatalog.shared.songs(for: (1...2).map { i in
        var t = track("segue-\(i)", artwork: URL(fileURLWithPath: "/fixture-cover"))
        t.albumID = 9810
        t.trackNumber = i
        return t
      })
      player.select(songs[0], in: [songs[0]] + album)
      await until(5) { player.advancing }
      player.seek(player.duration - 4)
      await until(5) { player.crossfading }
      XCTAssertTrue(player.crossfading)
      await until(6) { player.current == album[0] && player.advancing }
      XCTAssertEqual(player.current, album[0])
      player.seek(player.duration - 7)
      await until(4) { player.debugQueued }
      XCTAssertTrue(player.debugQueued)
      player.seek(player.duration - 1.5)
      await until(5) { player.current == album[1] && player.advancing }
      XCTAssertEqual(player.current, album[1])
      XCTAssertEqual(player.debugQueueTransfers, 1)
    }
  }

  func testReconnectWhilePausedDiscardsOnlyFailedNextSong() async throws {
    try await withPlayer { player, songs, calls in
      UserDefaults.musicPreferences.set(true, forKey: "preload.next")
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.seek(player.duration - 12)
      await until(4) { player.debugQueued }
      let next = try XCTUnwrap(player.debugNext)
      player.pauseIfPlaying()
      next.debugFail(.network)
      player.pathRestored()
      XCTAssertNil(player.debugNext)
      XCTAssertFalse(player.playbackRequested)
      player.requestPlay()
      await until(4) { player.debugQueued && player.advancing }
      XCTAssertTrue(player.debugQueued)
      XCTAssertFalse(player.debugNext === next)
      XCTAssertEqual(calls.ids.filter { $0 == "971" }.count, 1)
    }
  }
}

extension PlaybackResolverTests {
  func testShortTrackUsesQueueInsteadOfOpeningAnUnusableFade() async throws {
    try await withPlayer { player, songs, _ in
      let prefs = UserDefaults.musicPreferences
      let seconds = prefs.object(forKey: "transition.seconds")
      defer { prefs.set(seconds, forKey: "transition.seconds") }
      prefs.set(TransitionSettings.Mode.crossfade.rawValue, forKey: "transition.mode")
      prefs.set(6.0, forKey: "transition.seconds")
      prefs.set(true, forKey: "preload.next")
      let short = MusicStudio.MusicTrack(id: track("short-intro").id, title: "Intro", artist: "a",
                                         album: nil, artwork: nil, durationMS: 9000, isrc: nil)
      let intro = try XCTUnwrap(OnlineCatalog.shared.song(for: short))
      player.select(songs[0], in: [songs[0], intro])
      await until(5) { player.advancing }
      player.seek(player.duration - 8)
      await until(4) { player.debugQueued }
      XCTAssertTrue(player.debugQueued)
      XCTAssertFalse(player.debugNext?.preloadRequested ?? true)
      player.seek(player.duration - 1.5)
      await until(5) { player.current == intro && player.advancing }
      XCTAssertEqual(player.debugQueueTransfers, 1)
      XCTAssertEqual(player.current, intro)
    }
  }
}

extension PlaybackResolverTests {
  func testQualityHandoff() async throws {
    try await withPlayer { player, songs, calls in
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.switchQuality(to: "exhigh")
      XCTAssertNil(player.pendingLevel)
      XCTAssertEqual(calls.ids, ["971"])
      let file = try wav()
      defer { try? FileManager.default.removeItem(at: file) }
      Player.debugResolver = { _ in
        try await Task.sleep(for: .milliseconds(500))
        return PlaybackResource(url: file, quality: .standard, expiresAt: nil, isPreview: false, level: "standard")
      }
      player.switchQuality(to: "standard")
      XCTAssertEqual(player.pendingLevel, "standard")
      XCTAssertTrue(player.advancing)
      player.pauseIfPlaying()
      player.seek(9)
      await until(5) { player.pendingLevel == nil }
      XCTAssertEqual(player.streamMedia?.level, "standard")
      XCTAssertEqual(player.position, 9, accuracy: 0.1)
      XCTAssertFalse(player.playing)
      player.requestPlay()
      await until(4) { player.advancing && player.position > 9.1 }
      XCTAssertTrue(player.advancing)
      XCTAssertGreaterThan(player.position, 9)
    }
  }

  func testQualityFailure() async throws {
    try await withPlayer { player, songs, _ in
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      let before = player.playbackTime
      Player.debugResolver = { _ in throw CloudError.noAudio }
      player.switchQuality(to: "standard")
      await until(4) { player.pendingLevel == nil }
      XCTAssertEqual(player.streamMedia?.level, "exhigh")
      XCTAssertNil(player.manualLevel)
      XCTAssertTrue(player.advancing)
      XCTAssertGreaterThan(player.playbackTime, before)
    }
  }

  func testQualityCancelled() async throws {
    try await withPlayer { player, songs, _ in
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.switchQuality(to: "standard")
      player.move(1)
      XCTAssertNil(player.pendingLevel)
      await until(5) { player.advancing }
      XCTAssertEqual(player.current, songs[1])
      XCTAssertNil(player.manualLevel)
      XCTAssertEqual(player.streamMedia?.level, "exhigh")
    }
  }

  func testOutputCorrection() async throws {
    try await withPlayer { player, songs, _ in
      let prefs = UserDefaults.musicPreferences
      let keys = [LyricSettings.bluetoothKey, LyricSettings.airPlayKey]
      let saved = keys.map { prefs.object(forKey: $0) }
      defer { for (key, value) in zip(keys, saved) { prefs.set(value, forKey: key) } }
      prefs.set(-0.25, forKey: LyricSettings.bluetoothKey)
      prefs.set(-1.5, forKey: LyricSettings.airPlayKey)
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      let base = prefs.double(forKey: LyricSettings.offsetKey) + player.songOffset
      for (port, correction) in [(AVAudioSession.Port.bluetoothA2DP, -0.25), (.airPlay, -1.5), (.builtInSpeaker, 0)] {
        player.outputState = { (AudioSample.Output(port), false) }
        player.routeChanged(.newDeviceAvailable)
        XCTAssertEqual(player.lyricOffset, base + correction, accuracy: 0.001)
        XCTAssertTrue(player.playing)
      }
      player.routeChanged(.oldDeviceUnavailable)
      player.outputState = { (.airplay, false) }
      player.foregrounded()
      XCTAssertEqual(player.audioOutput, .airplay)
      XCTAssertFalse(player.playing)
    }
  }
}

extension PlaybackResolverTests {
  func testQualitySwitchKeepsPlayingAtLatestClock() async throws {
    try await withPlayer { player, songs, _ in
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      let file = try wav()
      defer { try? FileManager.default.removeItem(at: file) }
      Player.debugResolver = { _ in
        try await Task.sleep(for: .milliseconds(700))
        return PlaybackResource(url: file, quality: .standard, expiresAt: nil, isPreview: false, level: "standard")
      }
      player.switchQuality(to: "standard")
      player.seek(6)
      await until(6) { player.pendingLevel == nil && player.advancing }
      XCTAssertEqual(player.streamMedia?.level, "standard")
      XCTAssertTrue(player.advancing)
      XCTAssertGreaterThan(player.position, 6.2)
      XCTAssertEqual(player.current, songs[0])
    }
  }

  func testQualityPreviewDoesNotReplaceFullSong() async throws {
    try await withPlayer { player, songs, _ in
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      let file = try wav()
      defer { try? FileManager.default.removeItem(at: file) }
      Player.debugResolver = { _ in
        PlaybackResource(url: file, quality: .standard, expiresAt: nil, isPreview: true, level: "standard")
      }
      player.switchQuality(to: "standard")
      await until(5) { player.pendingLevel == nil }
      XCTAssertEqual(player.streamMedia?.isPreview, false)
      XCTAssertEqual(player.streamMedia?.level, "exhigh")
      XCTAssertTrue(player.advancing)
    }
  }

  func testNormalizationRamp() {
    var factor: Float = 1
    for target: Float in [0.25, 1, 0.507] {
      for _ in 0..<26 {
        let step = TransitionSettings.ramp(from: factor, to: target)
        XCTAssertLessThanOrEqual(abs(20 * log10(step / factor)), 0.501)
        XCTAssertTrue((min(factor, target)...max(factor, target)).contains(step))
        factor = step
      }
      XCTAssertEqual(factor, target)
    }
  }
}

extension PlaybackResolverTests {
  func testRemoteClock() async throws {
    try await withPlayer { player, songs, _ in
      let center = MPNowPlayingInfoCenter.default()
      let controls = MPRemoteCommandCenter.shared()
      let remote = player.remote
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1)
      XCTAssertEqual(remote.perform(.pause, for: songs[0].id), .success)
      XCTAssertEqual(remote.perform(.seek(8), for: songs[0].id), .success)
      XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
      XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 8)
      XCTAssertEqual(remote.perform(.previous, for: songs[0].id), .success)
      XCTAssertEqual(player.position, 0)
      XCTAssertEqual(remote.perform(.next, for: songs[0].id), .success)
      XCTAssertFalse(player.playbackRequested)
      XCTAssertEqual(player.current, songs[1])
      XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, songs[1].title)
      XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackQueueIndex] as? Int, 1)
      XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackQueueCount] as? Int, songs.count)
      XCTAssertEqual(remote.perform(.seek(5), for: songs[0].id), .commandFailed)
      XCTAssertEqual(remote.perform(.seek(.nan), for: songs[1].id), .commandFailed)
      XCTAssertEqual(player.position, 0)
      XCTAssertEqual(remote.perform(.play, for: songs[1].id), .success)
      await until(5) { player.advancing }
      XCTAssertTrue(player.advancing)
      player.clearQueue()
      XCTAssertNil(center.nowPlayingInfo)
      XCTAssertFalse(controls.playCommand.isEnabled || controls.nextTrackCommand.isEnabled || controls.likeCommand.isEnabled)
      XCTAssertEqual(remote.perform(.toggle, for: songs[1].id), .noActionableNowPlayingItem)
    }
  }

  func testRemoteFeedback() async throws {
    try await withPlayer { player, songs, _ in
      player.select(songs[0], in: songs)
      let id = songs[0].id
      let original = player.favorites
      defer { player.favorites = original }
      let controls = MPRemoteCommandCenter.shared()
      for desired in [true, true, false, false] {
        XCTAssertEqual(player.remote.perform(.like(desired), for: id), .success)
        XCTAssertEqual(player.favorite, desired)
        XCTAssertEqual(controls.likeCommand.isActive, desired)
      }
      XCTAssertEqual(player.remote.perform(.like(true), for: songs[1].id), .commandFailed)
      XCTAssertFalse(player.favorite)
      _ = player.remote.perform(.repeatMode(.one), for: id)
      _ = player.remote.perform(.shuffle(false), for: id)
      XCTAssertEqual(player.mode, .repeatOne)
      XCTAssertEqual(controls.changeRepeatModeCommand.currentRepeatType, .one)
      _ = player.remote.perform(.shuffle(true), for: id)
      _ = player.remote.perform(.repeatMode(.off), for: id)
      XCTAssertEqual(player.mode, .shuffle)
      XCTAssertEqual(controls.changeShuffleModeCommand.currentShuffleType, .items)
    }
  }

  func testRemoteCover() async throws {
    try await withPlayer { player, songs, _ in
      let center = MPNowPlayingInfoCenter.default()
      var release = false
      player.remote.imageLoader = { _ in
        while !release && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
        return UIImage(systemName: "music.note")
      }
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.remote.refresh(player)
      let before = player.playbackTime
      await until(3) { player.playbackTime > before + 0.8 }
      release = true
      await until(2) { center.nowPlayingInfo?[MPMediaItemPropertyArtwork] != nil }
      XCTAssertNotNil(center.nowPlayingInfo?[MPMediaItemPropertyArtwork])
      let elapsed = try XCTUnwrap(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double)
      XCTAssertGreaterThan(elapsed, before + 0.6)
      XCTAssertEqual(elapsed, player.playbackTime, accuracy: 0.35)
      player.remote.imageLoader = { _ in nil }
      player.move(1)
      XCTAssertNil(center.nowPlayingInfo?[MPMediaItemPropertyArtwork])
      XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, songs[1].title)
    }
  }

  func testRemoteRoaming() async throws {
    try await withPlayer { player, songs, _ in
      let controls = MPRemoteCommandCenter.shared()
      player.startRoaming(songs[0], in: [songs[0]], autoplay: false) {
        try? await Task.sleep(for: .milliseconds(200))
        return [songs[1]]
      }
      XCTAssertTrue(controls.nextTrackCommand.isEnabled)
      XCTAssertFalse(controls.changeShuffleModeCommand.isEnabled)
      XCTAssertEqual(player.remote.perform(.shuffle(true), for: songs[0].id), .commandFailed)
      XCTAssertEqual(player.remote.perform(.next, for: songs[0].id), .success)
      await until(3) { player.current == songs[1] }
      XCTAssertEqual(player.current, songs[1])
      XCTAssertFalse(player.playbackRequested)
      player.restoreQueue()
    }
  }

  func testRemoteInterrupted() async throws {
    try await withPlayer { player, songs, _ in
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.interruption(began: true, shouldResume: false)
      XCTAssertEqual(player.remote.perform(.pause, for: songs[0].id), .success)
      player.interruption(began: false, shouldResume: true)
      XCTAssertFalse(player.playbackRequested)
      player.activateSession = { throw NSError(domain: "test", code: 1) }
      XCTAssertEqual(player.remote.perform(.play, for: songs[0].id), .commandFailed)
      XCTAssertFalse(player.playbackRequested)
    }
  }
}

extension PlaybackResolverTests {
  func testRemoteScan() async throws {
    try await withPlayer { player, songs, _ in
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.pauseIfPlaying()
      let id = player.current.id
      player.seek(10)
      let remote = player.remote
      XCTAssertEqual(remote.perform(.scan(forward: true, began: true), for: id), .success)
      await until(2) { player.position >= 20 }
      _ = remote.perform(.scan(forward: true, began: false), for: id)
      let at = player.position
      XCTAssertGreaterThanOrEqual(at, 20)
      try await Task.sleep(for: .milliseconds(650))
      XCTAssertEqual(player.position, at)
      XCTAssertFalse(player.playing)
      _ = remote.perform(.scan(forward: false, began: true), for: id)
      await until(1) { player.position < at }
      player.routeChanged(.oldDeviceUnavailable)
      let stopped = player.position
      XCTAssertLessThan(stopped, at)
      try await Task.sleep(for: .milliseconds(650))
      XCTAssertEqual(player.position, stopped)
      _ = remote.perform(.scan(forward: true, began: true), for: id)
      _ = remote.perform(.next, for: id)
      try await Task.sleep(for: .milliseconds(650))
      XCTAssertEqual(player.current, songs[1])
      XCTAssertFalse(player.playing)
      XCTAssertEqual(player.position, 0)
    }
  }
}

extension PlaybackResolverTests {
  func testRemoteOwnerReload() async throws {
    try await withPlayer { player, songs, _ in
      let center = MPNowPlayingInfoCenter.default()
      var started = false
      var release = false
      player.remote.imageLoader = { _ in
        started = true
        while !release { try? await Task.sleep(for: .milliseconds(25)); if Task.isCancelled { break } }
        return UIImage(systemName: "music.note")
      }
      player.select(songs[0], in: songs)
      await until(4) { started && player.advancing }
      XCTAssertTrue(started)
      player.seek(5)
      player.remote.imageLoader = { _ in nil }
      player.accountChanged()
      release = true
      try await Task.sleep(for: .milliseconds(180))
      XCTAssertFalse(player.playing)
      XCTAssertEqual(player.current, songs[0])
      XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
      XCTAssertNil(center.nowPlayingInfo?[MPMediaItemPropertyArtwork])
      XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 5)
    }
  }
}

extension PlaybackResolverTests {
  func testInterruptionWhileWaitingForNetwork() async throws {
    try await withPlayer { player, songs, calls in
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.seek(9)
      await until(3) { player.position > 9 }
      player.debugFail(incoming: false, kind: .network)
      await until(2) { player.waitingForNetwork }
      XCTAssertTrue(player.waitingForNetwork)
      let stoppedAt = player.position
      player.interruption(began: true, shouldResume: false)
      player.pathRestored()
      player.foregrounded()
      XCTAssertFalse(player.playing)
      XCTAssertEqual(calls.ids, ["971"])
      player.interruption(began: false, shouldResume: true)
      await until(4) { player.advancing && player.position > stoppedAt }
      XCTAssertTrue(player.advancing)
      XCTAssertGreaterThan(player.position, stoppedAt)
      XCTAssertEqual(calls.ids, ["971", "971"])
    }
  }
}

extension PlaybackResolverTests {
  func testInterruptionRecoveryHonorsPauseAndSystemDenial() async throws {
    for manualPause in [true, false] {
      try await withPlayer { player, songs, calls in
        player.select(songs[0], in: songs)
        await until(5) { player.advancing }
        player.debugFail(incoming: false, kind: .network)
        await until(2) { player.waitingForNetwork }
        XCTAssertTrue(player.waitingForNetwork)
        player.interruption(began: true, shouldResume: false)
        if manualPause { player.pauseIfPlaying() }
        player.interruption(began: false, shouldResume: manualPause)
        player.pathRestored()
        XCTAssertFalse(player.playbackRequested)
        XCTAssertEqual(calls.ids, ["971"])
      }
    }
  }
}

extension PlaybackResolverTests {
  func testRecoveryCancelsPendingQualityAndIgnoresNewSwitchUntilRestored() async throws {
    try await withPlayer({ player, songs, calls in
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      XCTAssertTrue(player.advancing)
      player.switchQuality(to: "standard")
      XCTAssertEqual(player.pendingLevel, "standard")
      player.debugFail(incoming: false, kind: .network)
      await until(2) { player.waitingForNetwork }
      XCTAssertTrue(player.waitingForNetwork)
      XCTAssertNil(player.pendingLevel)
      let count = calls.ids.count
      player.switchQuality(to: "lossless")
      XCTAssertNil(player.pendingLevel)
      XCTAssertTrue(player.playbackRequested)
      player.toggle()
      player.pathRestored()
      XCTAssertFalse(player.playbackRequested)
      XCTAssertEqual(calls.ids.count, count)
    }, delay: .milliseconds(800))
  }
}

extension PlaybackResolverTests {
  func testSilentPreloadFallsBackOnceWhenCacheItemFails() async throws {
    let media = PlaybackResource(url: URL(string: "https://example.invalid/audio.mp3")!,
      quality: .high, expiresAt: nil, isPreview: false, format: "mp3", size: 4096)
    let deck = StreamDeck(track: track("fixture-preload")) { _ in media }
    defer { deck.stop() }
    deck.preload()
    await until(3) { deck.resource != nil }
    XCTAssertNotNil(deck.resource)
    XCTAssertTrue(deck.debugCacheItemFailure())
    XCTAssertTrue(deck.isSilent)
    XCTAssertNil(deck.failure)
    XCTAssertFalse(deck.debugCacheItemFailure())
  }

  func testRapidSeekDuringQualityChangeKeepsLastPausedTarget() async throws {
    try await withPlayer { player, songs, _ in
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      let file = try wav()
      defer { try? FileManager.default.removeItem(at: file) }
      Player.debugResolver = { _ in
        try await Task.sleep(for: .milliseconds(200))
        return PlaybackResource(url: file, quality: .standard, expiresAt: nil, isPreview: false, level: "standard")
      }
      player.switchQuality(to: "standard")
      player.seek(12)
      player.pauseIfPlaying()
      player.seek(4)
      player.seek(18.25)
      await until(5) { player.pendingLevel == nil }
      XCTAssertFalse(player.playing)
      XCTAssertEqual(player.streamMedia?.level, "standard")
      XCTAssertEqual(player.playbackTime, 18.25, accuracy: 0.05)
      player.requestPlay()
      await until(3) { player.advancing }
      XCTAssertTrue(player.advancing)
      XCTAssertGreaterThanOrEqual(player.playbackTime, 18.2)
    }
  }
}

extension PlaybackResolverTests {
  func testRejectedSongNeverEntersHistory() async throws {
    try await withPlayer({ player, songs, _ in
      player.activity.use(account: UUID().uuidString)
      player.select(songs[0], in: songs)
      await until(5) { !player.playing && player.notice != nil }
      XCTAssertTrue(player.notice?.contains("-460") == true)
      XCTAssertTrue(player.activity.recentIDs.isEmpty)
      XCTAssertTrue(player.activity.stats.topSongs(1).isEmpty)
    }, delay: .milliseconds(20), fail: { _ in LoginIssue.server(-460) })
  }

  func testHistoryStartsOnAdvancementAndUsesStableQueueIdentity() async throws {
    try await withPlayer { player, songs, _ in
      player.activity.use(account: UUID().uuidString)
      player.select(songs[0], in: songs)
      XCTAssertTrue(player.activity.recentIDs.isEmpty)
      await until(5) { player.advancing }
      XCTAssertEqual(player.activity.recentIDs, [songs[0].id])
      player.pauseIfPlaying()
      let alias = Song(id: songs[0].id, title: "另一种标题", artist: songs[0].artist, platform: songs[0].platform)
      player.playNext([alias, songs[2]])
      XCTAssertEqual(player.queue.map(\.id), [songs[0].id, songs[2].id, songs[1].id, songs[3].id])
      player.activity.clearPlays()
      player.requestPlay()
      await until(5) { player.advancing }
      XCTAssertTrue(player.activity.recentIDs.isEmpty)
    }
  }

  func testNetworkPolicyDiscardsSilentQueueWithoutStoppingCurrentSong() async throws {
    try await withPlayer { player, songs, _ in
      let prefs = UserDefaults.musicPreferences
      prefs.set(true, forKey: "preload.next")
      player.networkPolicyChanged(.make(prefs: prefs, cellular: false, constrained: false))
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.seek(24)
      await until(5) { player.debugQueued }
      XCTAssertTrue(player.debugQueued)
      let suite = UUID().uuidString
      let isolated = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { isolated.removePersistentDomain(forName: suite) }
      isolated.set(true, forKey: "quality.wifiOnlyHigh")
      let cell = QualityPolicy.make(prefs: isolated, cellular: true, constrained: false)
      XCTAssertEqual(cell.levels(manual: "hires").first, "exhigh")
      XCTAssertEqual(cell.levels(manual: "standard").first, "standard")
      player.networkPolicyChanged(cell)
      XCTAssertFalse(player.debugQueued)
      XCTAssertNil(player.debugNext)
      XCTAssertTrue(player.playing)
      XCTAssertEqual(player.current, songs[0])
      XCTAssertGreaterThanOrEqual(player.playbackTime, 24)
      let low = QualityPolicy.make(prefs: isolated, cellular: true, constrained: true)
      XCTAssertEqual(low.levels(manual: "lossless"), ["standard"])
    }
  }
}

extension PlaybackResolverTests {
  func testPausedSeekMissCorrectsDisplayedPosition() async throws {
    try await withPlayer { player, songs, _ in
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.pauseIfPlaying()
      player.seek(15)
      player.debugSeekMiss(at: 7.25)
      XCTAssertEqual(player.playbackTime, 7.25, accuracy: 0.01)
      XCTAssertFalse(player.playbackRequested)
      XCTAssertTrue(player.notice?.contains("实际进度") == true)
    }
  }
}

extension PlaybackResolverTests {
  func testMediaLossThenResetPreservesClockAndDoesNotReplayHistory() async throws {
    try await withPlayer { player, songs, _ in
      player.activity.use(account: UUID().uuidString)
      player.select(songs[0], in: songs)
      await until(5) { player.advancing }
      player.activity.clearPlays()
      player.seek(5)
      player.mediaServicesLost()
      player.mediaServicesReset()
      XCTAssertEqual(player.current, songs[0])
      XCTAssertEqual(player.position, 5, accuracy: 0.1)
      XCTAssertFalse(player.playing || player.buffering)
      XCTAssertTrue(player.notice?.contains("音频") == true)
      player.toggle()
      await until(5) { player.advancing && player.position > 5 }
      XCTAssertTrue(player.advancing)
      XCTAssertTrue(player.activity.recentIDs.isEmpty)
    }
  }
}

extension PlaybackResolverTests {
  func testRecentTrackDefersFurtherRangesUntilReused() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AudioRangeStub.self]
    let session = URLSession(configuration: config)
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      session.invalidateAndCancel()
      try? FileManager.default.removeItem(at: root)
    }
    AudioRangeStub.bytes = Data(repeating: 7, count: ListeningLoader.opening + 1024)
    AudioRangeStub.calls = 0
    let media = PlaybackResource(url: URL(string: "https://example.invalid/park.mp3")!, quality: .standard,
      expiresAt: nil, isPreview: false, format: "mp3", size: AudioRangeStub.bytes.count)
    let loader = try XCTUnwrap(ListeningLoader(media, owner: "test", track: "1",
      session: session, cache: ListeningCache(root: root)))
    defer { loader.cancel() }
    loader.setParked(true)
    let read = Task { try await loader.block(at: 0) }
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(AudioRangeStub.calls, 0)
    loader.setParked(false)
    let first = try await read.value
    XCTAssertEqual(first.count, ListeningLoader.opening)
    XCTAssertEqual(AudioRangeStub.calls, 1)
    loader.setParked(true)
    let discarded = Task { try await loader.block(at: ListeningLoader.opening) }
    try await Task.sleep(for: .milliseconds(100))
    loader.cancel()
    do { _ = try await discarded.value; XCTFail("discarded deck requested bytes") } catch is CancellationError {}
    XCTAssertEqual(AudioRangeStub.calls, 1)
  }
}

extension PlaybackResolverTests {
  private func qqTrack(_ raw: String) -> MusicStudio.MusicTrack {
    MusicTrack(id: TrackID(platform: .qq, origin: .online, rawID: raw), title: raw, artist: "b",
               album: nil, artwork: nil, durationMS: 30_000, isrc: nil)
  }

  func testSameIDOnTwoPlatformsDoesNotMergeOrEvictOtherLink() async throws {
    let cloud = track("42"), qq = qqTrack("42")
    let server = Server()
    server.reply = { id, _ in
      var media = Server.ok(id, expires: .distantFuture)
      media.level = id.platform.rawValue
      return media
    }
    let (resolver, _) = make(server)
    let first = Task { try await resolver.resolve(cloud, levels: ladder, priority: .prefetch) }
    let second = try await resolver.resolve(qq, levels: ladder, priority: .current)
    let result = try await first.value
    XCTAssertEqual(result.level, "netease")
    XCTAssertEqual(second.level, "qq")
    XCTAssertEqual(resolver.cachedCount, 2)
    resolver.invalidate(qq.id)
    _ = try await resolver.resolve(cloud, levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.count, 2)
    _ = try await resolver.resolve(qq, levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.count, 3)
  }

  func testRefusalIsScopedToIssuingPlatform() async throws {
    let server = Server()
    server.reply = { id, _ in
      if id.platform == .cloud { throw LoginIssue.server(-460) }
      return Server.ok(id)
    }
    let (resolver, _) = make(server)
    do {
      _ = try await resolver.resolve(track("42"), levels: ladder, priority: .current)
      XCTFail("Expected refusal")
    } catch LoginIssue.server(-460) {}
    XCTAssertTrue(resolver.coolingDown(for: .cloud))
    XCTAssertFalse(resolver.coolingDown(for: .qq))
    _ = try await resolver.resolve(qqTrack("42"), levels: ladder, priority: .prefetch)
    XCTAssertEqual(server.calls.count, 2)
  }
}

extension PlaybackResolverTests {
  func testSessionChangePreservesOtherPlatformAndCancelsOldFetch() async throws {
    let server = Server()
    server.reply = { id, _ in Server.ok(id, expires: .distantFuture) }
    let (resolver, _) = make(server)
    _ = try await resolver.resolve(track("42"), levels: ladder, priority: .current)
    _ = try await resolver.resolve(qqTrack("42"), levels: ladder, priority: .current)
    server.delay = .seconds(2)
    let previous = Task { try await resolver.resolve(qqTrack("43"), levels: ladder, priority: .prefetch) }
    await until(1) { server.calls.count == 3 }
    resolver.sessionChanged(for: .qq)
    do {
      _ = try await previous.value
      XCTFail("A stale session returned a link")
    } catch is CancellationError {}
    server.delay = .zero
    XCTAssertEqual(resolver.cachedCount, 1)
    _ = try await resolver.resolve(track("42"), levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.count, 3)
    _ = try await resolver.resolve(qqTrack("42"), levels: ladder, priority: .current)
    XCTAssertEqual(server.calls.count, 4)
  }
}

extension PlaybackResolverTests {
  func testMixedQueueTransfersBothWays() async throws {
    try await withPlayer { player, songs, calls in
      UserDefaults.musicPreferences.set(true, forKey:"preload.next")
      let qq = MusicTrack(id:.init(platform:.qq,origin:.online,rawID:"971"),title:"QQ test",
                          artist:"a",album:nil,artwork:nil,durationMS:30000,isrc:nil)
      let middle = try XCTUnwrap(OnlineCatalog.shared.song(for:qq))
      let queue = [songs[0], middle, songs[1]]
      XCTAssertNotEqual(queue[0].id, middle.id)
      player.select(queue[0], in:queue)
      await until(5) { player.advancing }
      for i in 1...2 {
        player.seek(player.duration - 7)
        await until(4) { player.debugQueued }
        XCTAssertTrue(player.debugQueued)
        player.seek(player.duration - 1.5)
        await until(5) { player.current == queue[i] && player.advancing }
        XCTAssertEqual(player.current,queue[i])
        XCTAssertEqual(player.debugQueueTransfers,i)
      }
      XCTAssertEqual(calls.ids, ["971","971","972"])
    }
  }

  func testQQSessionChangeUnqueuesOnlyQQ() async throws {
    try await withPlayer { player, songs, _ in
      UserDefaults.musicPreferences.set(true, forKey:"preload.next")
      let track = MusicTrack(id:.init(platform:.qq,origin:.online,rawID:"X123"),title:"QQ",
                             artist:"Test",album:nil,artwork:nil,durationMS:30000,isrc:nil)
      let next = try XCTUnwrap(OnlineCatalog.shared.song(for:track))
      player.select(songs[0],in:[songs[0],next])
      await until(5) { player.advancing }
      player.seek(player.duration - 10)
      await until(4) { player.debugQueued }
      XCTAssertTrue(player.debugQueued)
      player.sessionChanged(for:.qq)
      XCTAssertFalse(player.debugQueued)
      XCTAssertEqual(player.current,songs[0])
      XCTAssertTrue(player.playing)
      XCTAssertNotEqual(DownloadCenter.qq.cacheOwner,DownloadCenter.shared.cacheOwner)
    }
  }
}

extension PlaybackResolverTests {
  private func pairedSong(_ song: Song, qqFirst: Bool = true) throws -> Song {
    let cloud = try XCTUnwrap(song.remote)
    let qq = MusicTrack(id:.init(platform:.qq,origin:.online,rawID:"pair" + cloud.id.rawID),
                        title:cloud.title,artist:cloud.artist,album:nil,artwork:nil,durationMS:cloud.durationMS,isrc:nil)
    _ = OnlineCatalog.shared.song(for:qq)
    return try XCTUnwrap(UnifiedSearch.selection([cloud,qq],manual:nil) { ($0.id.platform == .qq) == qqFirst ? 20 : 10 })
  }

  func testAlternateOnStartBeforeSkippingAndShuffleRestore() async throws {
    try await withPlayer({ player,songs,calls in
      let first = try self.pairedSong(songs[0])
      player.setMode(.shuffle)
      player.select(first,in:[first,songs[1]],from:"测试队列")
      await self.until(6) { player.advancing }
      XCTAssertEqual(player.current,songs[0])
      XCTAssertTrue(player.advancing)
      XCTAssertEqual(player.queueSource,"测试队列")
      XCTAssertNil(player.current.alternateID)
      XCTAssertEqual(player.replacedSourceID,first.id)
      player.setMode(.sequence)
      XCTAssertEqual(player.queue,[songs[0],songs[1]])
      XCTAssertEqual(Array(calls.ids.prefix(2)),["pair971","971"])
    },fail:{ $0 == "pair971" ? ServiceError.unavailable : nil })
  }

  func testAlternateKeepsPositionAndDoesNotBounceBack() async throws {
    try await withPlayer { player,songs,calls in
      let first = try self.pairedSong(songs[0])
      player.select(first,in:[first])
      await self.until(5) { player.advancing }
      player.seek(8)
      await self.until(3) { player.position > 8.1 }
      player.debugFail(incoming:false,kind:.network)
      await self.until(5) { player.current == songs[0] && player.advancing }
      XCTAssertEqual(player.current,songs[0])
      XCTAssertGreaterThan(player.position,8)
      player.debugFail(incoming:false,kind:.unavailable)
      await self.until(2) { !player.playing }
      XCTAssertFalse(player.playing)
      XCTAssertEqual(calls.ids,["pair971","971"])
    }
  }

  func testAlternateCancelledByPause() async throws {
    try await withPlayer({ player,songs,calls in
      let first = try self.pairedSong(songs[0])
      player.select(first,in:[first])
      await self.until(4) { calls.ids.contains("971") }
      XCTAssertTrue(calls.ids.contains("971"))
      player.pauseIfPlaying()
      try await Task.sleep(for:.milliseconds(850))
      XCTAssertEqual(player.current,first)
      XCTAssertFalse(player.playing)
    },delay:.milliseconds(600),fail:{ $0 == "pair971" ? ServiceError.unavailable : nil })
  }

  func testAlternateCancelledByAccountChange() async throws {
    try await withPlayer({ player,songs,calls in
      let first = try self.pairedSong(songs[0])
      player.select(first,in:[first])
      await self.until(4) { calls.ids.contains("971") }
      XCTAssertTrue(calls.ids.contains("971"))
      player.sessionChanged(for:.qq)
      try await Task.sleep(for:.milliseconds(650))
      XCTAssertFalse(player.playing)
      XCTAssertEqual(player.current,first)
      XCTAssertEqual(calls.ids,["pair971","971"])
    },delay:.milliseconds(400),fail:{ $0 == "pair971" ? ServiceError.unavailable : nil })
  }

  func testAlternateRejectsPreview() async throws {
    try await withPlayer { player,songs,_ in
      let first = try self.pairedSong(songs[0])
      let url = try self.wav()
      Player.debugResolver = { id in
        if id.platform == .qq { throw ServiceError.unavailable }
        return PlaybackResource(url:url,quality:.high,expiresAt:nil,isPreview:true,level:"exhigh")
      }
      player.select(first,in:[first])
      await self.until(4) { !player.playing }
      XCTAssertFalse(player.playing)
      XCTAssertEqual(player.current,first)
      XCTAssertEqual(player.queue,[first])
    }
  }

  func testAlternatePrefersFullOverTrialAndRetainsTrialIfNeeded() async throws {
    for fullAvailable in [true,false] {
      try await withPlayer { player,songs,_ in
        let first = try self.pairedSong(songs[0])
        let url = try self.wav()
        Player.debugResolver = { id in
          if id.platform == .cloud && !fullAvailable { throw ServiceError.unavailable }
          return PlaybackResource(url:url,quality:.high,expiresAt:nil,isPreview:id.platform == .qq,level:"exhigh")
        }
        player.select(first,in:[first])
        await self.until(5) { player.advancing }
        XCTAssertTrue(player.advancing)
        XCTAssertEqual(player.current,fullAvailable ? songs[0] : first)
        XCTAssertEqual(player.streamMedia?.isPreview,!fullAvailable)
      }
    }
  }

  func testAlternateDoesNotOverrideNextTrack() async throws {
    try await withPlayer({ player,songs,calls in
      let first = try self.pairedSong(songs[0])
      player.select(first,in:[first,songs[1]])
      await self.until(4) { calls.ids.contains("971") }
      XCTAssertTrue(calls.ids.contains("971"))
      player.move(1)
      await self.until(4) { player.advancing }
      XCTAssertTrue(player.advancing)
      XCTAssertEqual(player.current,songs[1])
      XCTAssertEqual(player.queue.first?.id,first.id)
    },delay:.milliseconds(400),fail:{ $0 == "pair971" ? ServiceError.unavailable : nil })
  }

  func testAlternateSurvivesQueueUndoAndRestore() async throws {
    try await withPlayer { player,songs,_ in
      let first = try self.pairedSong(songs[0])
      player.select(first,in:[first,songs[1]])
      player.pauseIfPlaying()
      player.clearQueue()
      player.undoClear()
      XCTAssertEqual(player.current.alternateID,songs[0].id)
      player.accountChanged()
      XCTAssertEqual(player.queue.first?.alternateID,songs[0].id)
      XCTAssertFalse(player.playing)
    }
  }

  func testAlternateRechecksQQLoginAndRecording() async throws {
    try await withPlayer({ player,songs,calls in
      let cloud = try self.pairedSong(songs[0],qqFirst:false)
      player.select(cloud,in:[cloud])
      await self.until(3) { !player.playing }
      XCTAssertEqual(calls.ids,["971"])
      var wrong = try self.pairedSong(songs[0])
      wrong.alternateID = songs[1].id
      player.select(wrong,in:[wrong])
      await self.until(3) { !player.playing }
      XCTAssertEqual(calls.ids,["971","pair971"])
    },fail:{ _ in ServiceError.unavailable })
  }

  func testAlternateCloudToQQWithVerifiedSession() async throws {
    struct Verifier: AccountVerifier {
      let platform = MusicPlatform.qq
      func verify(session:Data) async throws -> MusicAccount {
        MusicAccount(platform:.qq,userID:"77",nickname:"Fixture",membership:nil)
      }
    }
    let store = SessionStore(service:UUID().uuidString)
    defer { try? store.remove(.qq) }
    let accounts = MusicAccounts(store:store)
    try await accounts.connect(JSONEncoder().encode(QQSession(method:.qq,user:"77",key:"fixture")),using:Verifier())
    try await withPlayer({ player,songs,calls in
      player.musicAccounts = accounts
      let first = try self.pairedSong(songs[0],qqFirst:false)
      player.select(first,in:[first])
      await self.until(5) { player.advancing }
      XCTAssertTrue(player.advancing)
      XCTAssertEqual(player.current.platform,.qq)
      XCTAssertEqual(calls.ids,["971","pair971"])
    },fail:{ $0 == "971" ? ServiceError.unavailable : nil })
  }
}
