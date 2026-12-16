import AVFoundation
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
    let keys = ["playback.v1", "playMode", "transition.mode", "autoRecommend", "preload.next"]
    let saved = keys.map { prefs.object(forKey: $0) }
    defer {
      Player.debugResolver = nil
      for (k, v) in zip(keys, saved) { prefs.set(v, forKey: k) }
    }
    prefs.set(TransitionSettings.Mode.gapless.rawValue, forKey: "transition.mode")
    prefs.set(false, forKey: "autoRecommend")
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
    if album { deck.enableAlbumQueue() }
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
  func testAlbumQueue() async throws {
    try await withPlayer { player, _, calls in
      let prefs = UserDefaults.musicPreferences
      prefs.set(true, forKey: "preload.next")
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
