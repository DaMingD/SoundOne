import Foundation

enum MusicPlatform: String, Codable, CaseIterable, Identifiable, Sendable {
  case cloud = "netease"
  case qq
  // Stable values used by the original local profile and accessibility identifiers.
  var id: Int { self == .cloud ? 1 : 2 }
  var title: String { self == .cloud ? "网易云音乐" : "QQ音乐" }
  var displayName: String { self == .cloud ? title : "QQ 音乐" }
  /// The platform logo in the app bundle.
  var logo: String { self == .cloud ? "netease" : "qq" }
}

// Keep opaque platform IDs (including leading zeroes) as the platform gives them.
struct TrackID: Hashable, Codable, Sendable {
  enum Origin: String, Codable, Sendable { case online }
  let platform: MusicPlatform
  let origin: Origin
  let rawID: String
}

struct ArtistRef: Hashable, Codable, Sendable {
  let id: Int64?
  let name: String
  var qqMID: String? = nil
}

struct MusicTrack: Identifiable, Hashable, Codable, Sendable {
  let id: TrackID
  let title: String
  let artist: String
  let album: String?
  let artwork: URL?
  let durationMS: Int?
  let isrc: String?
  // Richer details. All optional: older saved records and lighter routes leave them out.
  var artists: [ArtistRef]? = nil
  var albumID: Int64? = nil
  var trackNumber: Int? = nil
  var disc: String? = nil
  /// Release time in milliseconds since 1970.
  var publishTime: Double? = nil
  /// NetEase fee flag: 1 VIP, 4 paid album, 8 free at low quality, 0 free.
  var fee: Int? = nil
  var mvID: Int64? = nil
  var aliases: [String]? = nil
  var translated: String? = nil
  /// Highest quality NetEase lists for the track (e.g. hires, lossless, exhigh).
  var maxLevel: String? = nil
  /// Why the track cannot play for this account, when NetEase says so.
  var unplayable: String? = nil
  var genre: String? = nil
  var originCoverType: Int? = nil
  var originalSongID: Int64? = nil
  var qqAlbumMID: String? = nil
  var qqMediaMID: String? = nil
  var qqSongID: Int? = nil
  var qqType: Int? = nil
  var qqSizes: [String:Int]? = nil
}

extension MusicTrack {
  var isVIP: Bool { fee == 1 || fee == 4 }
  var released: Date? { publishTime.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0 / 1000) : nil } }
  /// Version marks drawn from the title and aliases: Live, 伴奏, 翻唱, Remix and so on.
  var versionTags: [String] {
    let text = ([title] + (aliases ?? []) + [translated ?? ""]).joined(separator: " ").lowercased()
    var tags = [String]()
    if text.contains("live") || text.contains("现场") || text.contains("演唱会") { tags.append("Live") }
    if text.contains("伴奏") || text.contains("instrumental") || text.contains("karaoke") { tags.append("伴奏") }
    if text.contains("翻唱") || text.contains("cover") { tags.append("翻唱") }
    if text.contains("remix") || text.contains("混音") { tags.append("Remix") }
    if text.contains("demo") { tags.append("Demo") }
    if text.contains("钢琴版") || text.contains("piano ver") || text.contains("acoustic") { tags.append("改编") }
    return tags
  }
  /// Keeps known details when a lighter record of the same song arrives later.
  func merged(over old: MusicTrack?) -> MusicTrack {
    guard let old, old.id == id else { return self }
    var t = MusicTrack(
      id: id, title: title, artist: artist, album: album ?? old.album, artwork: artwork ?? old.artwork,
      durationMS: durationMS ?? old.durationMS, isrc: isrc ?? old.isrc)
    t.artists = artists ?? old.artists
    t.albumID = albumID ?? old.albumID
    t.trackNumber = trackNumber ?? old.trackNumber
    t.disc = disc ?? old.disc
    t.publishTime = publishTime ?? old.publishTime
    t.fee = fee ?? old.fee
    t.mvID = mvID ?? old.mvID
    t.aliases = aliases ?? old.aliases
    t.translated = translated ?? old.translated
    t.maxLevel = maxLevel ?? old.maxLevel
    t.unplayable = unplayable ?? old.unplayable
    t.genre = genre ?? old.genre
    t.originCoverType = originCoverType ?? old.originCoverType
    t.originalSongID = originalSongID ?? old.originalSongID
    t.qqAlbumMID = qqAlbumMID ?? old.qqAlbumMID
    if id.platform == .qq, let prior = old.artists {
      t.artists = t.artists?.map { artist in
        guard artist.qqMID == nil else { return artist }
        let matches = prior.filter { $0.name == artist.name }
        return matches.count == 1 ? matches[0] : artist
      }
    }
    t.qqMediaMID = qqMediaMID ?? old.qqMediaMID
    t.qqSongID = qqSongID ?? old.qqSongID
    t.qqType = qqType ?? old.qqType
    t.qqSizes = qqSizes ?? (t.qqMediaMID == old.qqMediaMID ? old.qqSizes : nil)
    return t
  }
}

struct ServicePlaylist: Sendable {
  let platform: MusicPlatform
  let rawID: String
  let title: String
  let tracks: [MusicTrack]
}

enum MusicQuality: String, Sendable { case unknown, standard, high, lossless, hiRes }
struct PlaybackResource: Sendable {
  let url: URL
  let quality: MusicQuality
  let expiresAt: Date?
  let isPreview: Bool
  /// NetEase level actually delivered (standard, exhigh, lossless, hires…).
  var level: String? = nil
  var bitrate: Int? = nil
  /// Container or codec NetEase reports (mp3, flac…).
  var format: String? = nil
  var size: Int? = nil
  /// Loudness adjustment in dB that NetEase sends with the link, when it does.
  var gain: Double? = nil
  var peak: Double? = nil
  /// Measured from the audio once it starts.
  var sampleRate: Double? = nil
  var bitDepth: Int? = nil
  var channels: Int? = nil
  /// Played from a downloaded file on this device.
  var isLocal = false
}

enum ServiceError: Error, Equatable {
  case wrongSource, unavailable, invalidSession, superseded
}

@MainActor protocol MusicService {
  var platform: MusicPlatform { get }
  func search(_ text: String) async throws -> [MusicTrack]
  func playlists() async throws -> [ServicePlaylist]
  func lyrics(for id: TrackID) async throws -> [String]
  func playback(for id: TrackID, preferred: MusicQuality) async throws -> PlaybackResource
}

extension Song {
  @MainActor var lyricLines: [String] { OnlineCatalog.shared.cachedLyrics(id) ?? [] }
}

extension TrackID {
  /// Keep existing NetEase filenames. Encode opaque, case-sensitive MIDs for case-insensitive volumes.
  var storageKey: String {
    switch platform {
    case .cloud: return rawID
    case .qq: return "qq-" + rawID.utf8.map { String(format: "%02x", $0) }.joined()
    }
  }

  var netEaseNumber: Int64? {
    guard platform == .cloud, let n = Int64(rawID), n > 0 else { return nil }
    return n
  }

  var shareURL: URL? {
    switch platform {
    case .cloud:
      guard let n = netEaseNumber else { return nil }
      return URL(string: "https://music.163.com/song?id=\(n)")
    case .qq:
      guard QQCatalog.valid(rawID) else { return nil }
      return URL(string: "https://y.qq.com/n/ryqq/songDetail/\(rawID)")
    }
  }
}

/// Media operations are independent of account management and library mutations.
@MainActor protocol TrackProvider {
  var platform: MusicPlatform { get }
  func detail(_ id: TrackID) async throws -> MusicTrack
  func richLyrics(for id: TrackID) async throws -> RichLyrics
  func playback(for id: TrackID, levels: [String]) async throws -> PlaybackResource
}

extension CloudService: TrackProvider {
  func detail(_ id: TrackID) async throws -> MusicTrack {
    guard let n = id.netEaseNumber else { throw ServiceError.wrongSource }
    guard let track = try await songs([n]).first else { throw ServiceError.unavailable }
    return track
  }
}

extension QQCatalog: TrackProvider {
  var platform: MusicPlatform { .qq }
  func richLyrics(for id: TrackID) async throws -> RichLyrics { try await lyrics(id) }
  func playback(for id: TrackID, levels: [String]) async throws -> PlaybackResource {
    guard id.platform == .qq else { throw ServiceError.wrongSource }
    return try await audio(id, levels: levels)
  }
}

@MainActor struct TrackServices {
  private let providers: [MusicPlatform: any TrackProvider]

  init(_ services: [any TrackProvider]) {
    providers = Dictionary(uniqueKeysWithValues: services.map { ($0.platform, $0) })
  }

  private func provider(_ id: TrackID) throws -> any TrackProvider {
    guard let provider = providers[id.platform] else { throw ServiceError.unavailable }
    return provider
  }

  func detail(_ id: TrackID) async throws -> MusicTrack {
    let track = try await provider(id).detail(id)
    guard track.id == id else { throw ServiceError.wrongSource }
    return track
  }

  func richLyrics(for id: TrackID) async throws -> RichLyrics {
    try await provider(id).richLyrics(for: id)
  }

  func playback(for id: TrackID, levels: [String]) async throws -> PlaybackResource {
    try await provider(id).playback(for: id, levels: levels)
  }
}
