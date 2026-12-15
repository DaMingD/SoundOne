import XCTest

@testable import MusicStudio

/// Live checks of the NetEase feeds behind 新发现, 漫游 and search.
@MainActor final class FeedTests: XCTestCase {
  func testPublicFeeds() async throws {
    let service = CloudService()
    let songs = try await service.newSongs()
    XCTAssertFalse(songs.isEmpty)
    XCTAssertTrue(songs.prefix(5).allSatisfy { $0.artwork != nil })
    let albums = try await service.newAlbums(limit: 5)
    let album = try XCTUnwrap(albums.first)
    let (_, tracks) = try await service.album(album.id)
    XCTAssertFalse(tracks.isEmpty)
    XCTAssertTrue(tracks.allSatisfy { $0.artwork != nil })
    let charts = try await service.toplists()
    XCTAssertTrue(charts.contains { $0.id == 19_723_756 })
    let hot = try await service.hotLists(limit: 3)
    XCTAssertFalse(hot.isEmpty)
  }

  func testSearchFeeds() async throws {
    let service = CloudService()
    let trending = try await service.hotSearches()
    XCTAssertFalse(trending.isEmpty)
    let hints = try await service.suggestions("周杰")
    print("FEED hints", hints)
    XCTAssertFalse(hints.isEmpty, "suggestions")
    let songs = try await service.search("周杰伦", .songs, limit: 5).songs
    XCTAssertFalse(songs.isEmpty)
    XCTAssertTrue(songs.allSatisfy { $0.artwork != nil }, "song covers")
    let artists = try await service.search("周杰伦", .artists, limit: 1).artists
    let artist = try XCTUnwrap(artists.first)
    XCTAssertEqual(artist.name, "周杰伦")
    let (_, hot) = try await service.artist(artist.id)
    XCTAssertFalse(hot.isEmpty)
    let lists = try await service.search("周杰伦", .lists, limit: 3).lists
    XCTAssertFalse(lists.isEmpty)
    let comments = try await service.comments(
      TrackID(platform: .cloud, origin: .online, rawID: "186016"))
    XCTAssertFalse(comments.isEmpty)
  }

  func testSignedRadio() async throws {
    let accounts = MusicAccounts()
    let cloud = CloudConnection()
    cloud.attach(accounts)
    await cloud.refresh()
    guard cloud.account != nil else { throw XCTSkip("No NetEase sign-in on this simulator") }
    for mode in CloudRadioMode.allCases {
      let songs = try await cloud.service.radio(mode)
      XCTAssertFalse(songs.isEmpty, mode.rawValue)
      XCTAssertTrue(songs.allSatisfy { $0.artwork != nil }, mode.rawValue)
    }
    if let list = cloud.lists.first(where: \.isLikedList), let seed = cloud.liked.first?.remote {
      let similar = try await cloud.service.heartMode(seed: seed.id, list: list.id)
      XCTAssertFalse(similar.isEmpty)
    }
  }

  func testRoamingTopsUp() async throws {
    let player = Player()
    let start = OnlineCatalog.shared.songs(for: [
      MusicTrack(
        id: TrackID(platform: .cloud, origin: .online, rawID: "186016"), title: "晴天",
        artist: "周杰伦", album: nil, artwork: nil, durationMS: 269_000, isrc: nil)
    ])
    let more = OnlineCatalog.shared.songs(for: [
      MusicTrack(
        id: TrackID(platform: .cloud, origin: .online, rawID: "185811"), title: "稻香",
        artist: "周杰伦", album: nil, artwork: nil, durationMS: 223_000, isrc: nil)
    ])
    player.startRoaming(start[0], in: start, feed: { more })
    player.pauseIfPlaying()
    for _ in 0..<20 where player.queue.count < 2 { try await Task.sleep(for: .milliseconds(50)) }
    XCTAssertEqual(player.queue.map(\.id), (start + more).map(\.id))
    player.restoreQueue()
    XCTAssertFalse(player.roaming)
  }
}

extension FeedTests {
  func testOldChannelCannotAppendAfterSwitch() async throws {
    let player = Player()
    let songs = OnlineCatalog.shared.songs(for: ["186016", "185811", "185809"].map {
      MusicTrack(id: TrackID(platform: .cloud, origin: .online, rawID: $0),
                 title: $0, artist: "测试", album: nil, artwork: nil, durationMS: 220000, isrc: nil)
    })
    let started = expectation(description: "old feed started")
    var continuation: CheckedContinuation<[Song], Never>?
    player.startRoaming(songs[0], in: [songs[0]]) {
      await withCheckedContinuation {
        continuation = $0
        started.fulfill()
      }
    }
    player.pauseIfPlaying()
    await fulfillment(of: [started], timeout: 2)
    player.startRoaming(songs[1], in: [songs[1]], feed: { [] })
    player.pauseIfPlaying()
    continuation?.resume(returning: [songs[2]])
    try await Task.sleep(for: .milliseconds(60))
    XCTAssertEqual(player.queue, [songs[1]])
    player.restoreQueue()
  }
}
