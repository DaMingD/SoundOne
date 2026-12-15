import XCTest

@testable import MusicStudio

/// Round 10: the player's edge cases against real, freely playable NetEase audio. Volume is 0;
/// nothing is written to any account.
@MainActor final class PlayerLiveTests: XCTestCase {
  private var saved = [String: Any?]()
  private let keys = ["transition.mode", "transition.seconds", "transition.normalize", "playback.v1", "playMode",
                      "preload.next", "autoRecommend"]

  override func setUp() async throws {
    let prefs = UserDefaults.musicPreferences
    for k in keys { saved[k] = prefs.object(forKey: k) }
  }
  override func tearDown() async throws {
    let prefs = UserDefaults.musicPreferences
    for k in keys { prefs.set(saved[k] ?? nil, forKey: k) }
  }

  private func freeTracks(_ n: Int, query: String = "Pianoboy", where test: (PlaybackResource) -> Bool = { _ in true })
    async throws -> [MusicTrack]
  {
    let service = CloudService()
    var out = [MusicTrack]()
    for t in try await service.search(query) where out.count < n {
      if let m = try? await service.playback(for: t.id, levels: ["standard"]), !m.isPreview, test(m) { out.append(t) }
    }
    guard out.count >= n else { throw XCTSkip("not enough freely playable tracks for \(query)") }
    return out
  }

  private func until(_ seconds: Double, _ condition: () -> Bool) async throws {
    let end = Date().addingTimeInterval(seconds)
    while !condition() && Date() < end { try await Task.sleep(for: .milliseconds(100)) }
  }

  /// Starts two songs with a 3 s crossfade and returns once they overlap.
  private func startCrossfade() async throws -> (Player, [Song]) {
    let prefs = UserDefaults.musicPreferences
    prefs.set(TransitionSettings.Mode.crossfade.rawValue, forKey: "transition.mode")
    prefs.set(3.0, forKey: "transition.seconds")
    prefs.set(false, forKey: "autoRecommend")
    let songs = OnlineCatalog.shared.songs(for: try await freeTracks(2))
    let player = Player()
    player.volume = 0
    player.setMode(.sequence)
    player.select(songs[0], in: songs)
    try await until(20) { player.position > 0.5 }
    player.seek(player.duration - 15)
    try await until(30) { player.crossfading || player.current != songs[0] }
    guard player.crossfading else { throw XCTSkip("crossfade did not start (incoming not buffered in time)") }
    return (player, songs)
  }

  /// 原歌网络失败：中止过渡，淡入声轨同时暂停、静音，不漏声。
  func testOutgoingNetworkFailureMidFadeSilencesIncoming() async throws {
    let (player, songs) = try await startCrossfade()
    let incoming = try XCTUnwrap(player.debugIncoming)
    player.debugFail(incoming: false, kind: .network)
    try await until(3) { !player.crossfading }
    XCTAssertFalse(player.crossfading)
    XCTAssertFalse(player.playing)
    XCTAssertTrue(player.waitingForNetwork)
    XCTAssertEqual(player.current, songs[0], "did not jump to the incoming song")
    XCTAssertTrue(incoming.isSilent, "incoming track is paused")
    XCTAssertEqual(incoming.volume, 0, "and muted")
    try await Task.sleep(for: .seconds(1))
    XCTAssertTrue(incoming.isSilent, "stays silent")
  }

  /// 淡入曲失败：撤销过渡，原歌继续，不再对同一首重试交叉渐变，结尾正常切到下一首。
  func testIncomingFailureUndoesTransition() async throws {
    let (player, songs) = try await startCrossfade()
    let incoming = try XCTUnwrap(player.debugIncoming)
    player.debugFail(incoming: true, kind: .network)
    try await until(3) { !player.crossfading }
    XCTAssertFalse(player.crossfading)
    XCTAssertTrue(player.playing, "the current song plays on")
    XCTAssertEqual(player.current, songs[0])
    XCTAssertTrue(incoming.isSilent)
    XCTAssertFalse(player.debugNext === incoming, "the failed deck is not reused")
    var refaded = false
    try await until(25) {
      if player.crossfading { refaded = true }
      return player.current == songs[1] && player.position > 0.5
    }
    XCTAssertFalse(refaded, "no second crossfade into the same failed ending")
    XCTAssertEqual(player.current, songs[1], "hands over at the end with a fresh deck")
    XCTAssertTrue(player.playing)
    XCTAssertNil(player.problem)
    player.pauseIfPlaying()
  }

  /// 资源（含 gain）在 prepare 之后才异步到达时，必须按到达的 gain 重新计算响度。
  func testLoudnessRecomputedWhenLinkArrives() async throws {
    UserDefaults.musicPreferences.set(true, forKey: "transition.normalize")
    var tracks = [MusicTrack]()
    for q in ["Pianoboy", "钢琴曲", "轻音乐", "纯音乐"] where tracks.isEmpty {
      tracks = (try? await freeTracks(1, query: q, where: { ($0.gain ?? 0) < -0.5 })) ?? []
    }
    guard !tracks.isEmpty else { throw XCTSkip("待验证：免费曲目的链接未返回负 gain，离线用例 testLoudnessRecomputedWhenResourceArrivesLate 覆盖此逻辑") }
    let song = try XCTUnwrap(OnlineCatalog.shared.songs(for: tracks).first)
    let player = Player()
    player.volume = 0
    player.select(song, in: [song])
    try await until(20) { player.streamMedia != nil && player.position > 0.3 }
    let gain = try XCTUnwrap(player.streamMedia?.gain)
    let expected = TransitionSettings.loudness(gain: gain)
    XCTAssertLessThan(expected, 1)
    XCTAssertEqual(player.appliedLoudness, expected, accuracy: 0.001, "levelled to the gain that arrived")
    print("LIVE loudness gain", gain, "factor", player.appliedLoudness)
    player.pauseIfPlaying()
  }

  /// 预加载关闭：只取链接不预缓冲；手动切音质后同一首继续、下一首按默认音质正常衔接。
  func testPreloadOffAndManualQualitySwitch() async throws {
    let prefs = UserDefaults.musicPreferences
    prefs.set(false, forKey: "preload.next")
    prefs.set(TransitionSettings.Mode.gapless.rawValue, forKey: "transition.mode")
    prefs.set(false, forKey: "autoRecommend")
    let songs = OnlineCatalog.shared.songs(for: try await freeTracks(2))
    let player = Player()
    player.volume = 0
    player.setMode(.sequence)
    player.select(songs[0], in: songs)
    try await until(20) { player.position > 0.5 }
    player.seek(player.duration - 20)
    try await until(10) { player.debugNext != nil }
    let next = try XCTUnwrap(player.debugNext)
    XCTAssertFalse(next.preloadRequested, "preloading off: link only, no buffering")
    // Switch the current song's quality by hand while the next one is prepared.
    player.switchQuality(to: "standard")
    try await until(15) { player.streamMedia?.level == "standard" && player.position > 0 }
    XCTAssertEqual(player.current, songs[0])
    XCTAssertEqual(player.manualLevel, "standard")
    XCTAssertTrue(player.playing)
    XCTAssertGreaterThan(player.position, player.duration - 25, "resumed near the same place")
    try await until(30) { player.current == songs[1] && player.position > 0.5 }
    XCTAssertEqual(player.current, songs[1], "advanced normally")
    XCTAssertNil(player.manualLevel, "manual choice applies to one song only")
    XCTAssertTrue(player.playing)
    XCTAssertNil(player.problem)
    player.pauseIfPlaying()
  }
}
