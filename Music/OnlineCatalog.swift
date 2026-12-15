import Foundation
import UIKit

/// Online tracks join the app as ordinary `Song`s with negative IDs, so queues, history,
/// favorites, artwork and the player treat them like catalog songs. Metadata is kept on
/// disk so a restored queue can show titles and covers before any network request.
final class OnlineCatalog: @unchecked Sendable {
  static let shared = OnlineCatalog()
  private let lock = NSLock()
  private var tracks = [Int: MusicTrack]()
  private var ids = [TrackID: Int]()
  private var order = [Int]()
  private var lyrics = [Int: (lines: [String], times: [Double]?)]()
  private let key = "onlineTracks.v1"
  /// Songs remembered on this device. Songs in use are never the ones dropped (see `protected`).
  static let limit = 10_000
  /// Last use of each slot, for least-recently-used eviction.
  private var lastUse = [Int: UInt64]()
  private var clock: UInt64 = 0
  private let file: URL
  private let defaults: UserDefaults
  private let writer = DispatchQueue(label: "dev.daming.MusicStudio.catalog", qos: .utility)
  /// Slots that must survive eviction: the queue, likes, history, downloads. Set by the player.
  @MainActor var protected: (() -> Set<Int>)?

  static let defaultFile: URL = {
    #if DEBUG
      if let suite = ProcessInfo.processInfo.environment["MUSIC_TEST_SUITE"] {
        return URL.temporaryDirectory.appending(path: suite + "-tracks.json")
      }
    #endif
    return URL.applicationSupportDirectory.appending(path: "onlineTracks.v1.json")
  }()

  init(defaults: UserDefaults = .musicPreferences, file: URL = OnlineCatalog.defaultFile) {
    self.file = file
    self.defaults = defaults
    var saved = [MusicTrack]()
    if let data = try? Data(contentsOf: file) {
      do { saved = try JSONDecoder().decode([MusicTrack].self, from: data) }
      catch { NSLog("online catalog unreadable, starting fresh: \(error.localizedDescription)") }
    } else if let data = defaults.data(forKey: key) {
      // Older builds kept this in preferences; move it to its own file.
      saved = (try? JSONDecoder().decode([MusicTrack].self, from: data)) ?? []
      if !saved.isEmpty, let encoded = try? JSONEncoder().encode(saved) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? encoded.write(to: file, options: .atomic)) != nil { defaults.removeObject(forKey: key) }
      }
    }
    for track in saved { insert(track) }
  }

  private func slot(for id: TrackID) -> Int? {
    // NetEase numeric IDs map one-to-one onto negative slots; other platforms get hashed slots.
    if id.platform == .cloud, let n = Int(id.rawID), n > 0 { return -n }
    var hash: UInt64 = 1_469_598_103_934_665_603
    for byte in (id.platform.rawValue + ":" + id.rawID).utf8 {
      hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
    }
    return -Int(hash % (1 << 52)) - (1 << 53)
  }

  @discardableResult private func insert(_ track: MusicTrack) -> Int? {
    guard track.id.origin == .online, let slot = slot(for: track.id) else { return nil }
    if tracks[slot] == nil { order.append(slot) }
    clock += 1
    lastUse[slot] = clock
    let old = tracks[slot]
    // Keep known artwork, album and details when a lighter record (search hit) arrives later.
    tracks[slot] = track.merged(over: old)
    ids[track.id] = slot
    return slot
  }

  func song(for track: MusicTrack) -> Song? {
    lock.lock()
    let slot = insert(track)
    lock.unlock()
    guard let slot else { return nil }
    persistSoon()
    return Song(id: slot, title: track.title, artist: track.artist, platform: track.id.platform)
  }

  func songs(for tracks: [MusicTrack]) -> [Song] {
    lock.lock()
    let slots = tracks.map { insert($0) }
    lock.unlock()
    persistSoon()
    var seen = Set<Int>()
    return zip(tracks, slots).compactMap { track, slot in
      guard let slot, seen.insert(slot).inserted else { return nil }
      return Song(id: slot, title: track.title, artist: track.artist, platform: track.id.platform)
    }
  }

  func slot(of id: TrackID) -> Int? {
    lock.lock()
    defer { lock.unlock() }
    return ids[id]
  }

  func track(_ id: Int) -> MusicTrack? {
    lock.lock()
    defer { lock.unlock() }
    return tracks[id]
  }

  func song(_ id: Int) -> Song? {
    track(id).map {
      Song(id: id, title: $0.title, artist: $0.artist, platform: $0.id.platform)
    }
  }

  func cachedLyrics(_ id: Int) -> [String]? {
    lock.lock()
    defer { lock.unlock() }
    return lyrics[id]?.lines
  }

  func cachedLyricTimes(_ id: Int) -> [Double]? {
    lock.lock()
    defer { lock.unlock() }
    return lyrics[id]?.times
  }

  /// Keeps timed lines when the source is LRC, plain lines otherwise.
  func store(rawLyrics raw: [String], for id: Int) {
    let parsed = LRC.parse(raw)
    lock.lock()
    lyrics[id] = parsed.map { ($0.lines, $0.times) } ?? (raw, nil)
    lock.unlock()
  }

  private var pending = false
  private func persistSoon() {
    lock.lock()
    guard !pending else {
      lock.unlock()
      return
    }
    pending = true
    lock.unlock()
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
      // Gather what is in use on the main actor; trim and write in the background.
      let keep = MainActor.assumeIsolated { protected?() } ?? []
      writer.async { [self] in
        lock.lock()
        pending = false
        trim(keeping: keep)
        let snapshot = order.compactMap { tracks[$0] }
        lock.unlock()
        do {
          let data = try JSONEncoder().encode(snapshot)
          try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
          try data.write(to: file, options: .atomic)
        } catch {
          NSLog("online catalog save failed: \(error.localizedDescription)")
        }
      }
    }
  }

  /// Drops the least recently used songs beyond the limit, never one in `keep`. Lock held.
  private func trim(keeping keep: Set<Int>) {
    guard order.count > Self.limit else { return }
    let candidates = order.filter { !keep.contains($0) }.sorted { (lastUse[$0] ?? 0) < (lastUse[$1] ?? 0) }
    let drop = Set(candidates.prefix(order.count - Self.limit))
    for slot in drop {
      if let t = tracks.removeValue(forKey: slot) { ids[t.id] = nil }
      lastUse[slot] = nil
      lyrics[slot] = nil
    }
    order.removeAll { drop.contains($0) }
  }

  /// For tests: trims now, as the background save would.
  func trimNow(keeping keep: Set<Int>) {
    lock.lock()
    trim(keeping: keep)
    lock.unlock()
  }
  var count: Int {
    lock.lock()
    defer { lock.unlock() }
    return order.count
  }

  // MARK: Artwork

  private static let images: NSCache<NSNumber, UIImage> = {
    let cache = NSCache<NSNumber, UIImage>()
    cache.totalCostLimit = 48 * 1024 * 1024
    return cache
  }()
  private static let fetcher: URLSession = {
    let config = URLSessionConfiguration.default
    config.httpShouldSetCookies = false
    config.urlCache = nil
    // Time counts from when a request actually starts; queueing happens in CoverNetwork.
    config.timeoutIntervalForRequest = 8
    config.httpMaximumConnectionsPerHost = 4
    return URLSession(configuration: config)
  }()

  /// Covers kept on disk, so they show again without the network (image hosts are flaky abroad).
  static let coverFolder: URL = {
    #if DEBUG
      if let suite = ProcessInfo.processInfo.environment["MUSIC_TEST_SUITE"] {
        return URL.temporaryDirectory.appending(path: suite + "-covers", directoryHint: .isDirectory)
      }
    #endif
    return URL.cachesDirectory.appending(path: "OnlineCovers", directoryHint: .isDirectory)
  }()
  private static func coverFile(_ key: String) -> URL {
    coverFolder.appending(path: (key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? key) + ".img")
  }
  /// Bytes of covers on disk.
  nonisolated static func coverBytes() -> Int {
    let files = (try? FileManager.default.contentsOfDirectory(
      at: coverFolder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
    return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
  }
  static func clearCovers() {
    try? FileManager.default.removeItem(at: coverFolder)
    images.removeAllObjects()
    byURL.removeAllObjects()
  }
  /// Bytes of saved song details (titles, covers' addresses, lyrics).
  var infoBytes: Int { (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }

  static func cachedImage(_ id: Int) -> UIImage? { images.object(forKey: NSNumber(value: id)) }

  func loadImage(_ id: Int) async -> UIImage? {
    if let hit = Self.cachedImage(id) { return hit }
    guard let base = track(id)?.artwork, let image = await Self.image(base, size: 600) else {
      return nil
    }
    Self.images.setObject(
      image, forKey: NSNumber(value: id), cost: Int(image.size.width * image.size.height * 4))
    return image
  }

  private static let byURL: NSCache<NSString, UIImage> = {
    let cache = NSCache<NSString, UIImage>()
    cache.totalCostLimit = 24 * 1024 * 1024
    return cache
  }()

  /// Downloads a NetEase cover at a given size. Every pN image host serves the same paths,
  /// but from some networks individual hosts time out or lack newer covers. Requests go
  /// through `CoverNetwork`: identical requests share one fetch, the total number in flight is
  /// capped, and other hosts are tried one by one after a short delay instead of all at once.
  /// `cached: false` skips the memory and disk caches (tests use it to exercise the network).
  static func image(_ base: URL, size: Int, cached: Bool = true) async -> UIImage? {
    guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
    parts.scheme = "https"
    parts.queryItems = [URLQueryItem(name: "param", value: "\(size)y\(size)")]
    let key = (parts.path + "@\(size)") as NSString
    let file = coverFile(key as String)
    if cached {
      if let hit = byURL.object(forKey: key) { return hit }
      if let data = try? Data(contentsOf: file), let saved = UIImage(data: data) {
        let ready = await saved.byPreparingForDisplay() ?? saved
        byURL.setObject(ready, forKey: key, cost: Int(ready.size.width * ready.size.height * 4))
        return ready
      }
    }
    var hosts = [parts.host ?? ""] + (1...6).map { "p\($0).music.126.net" }
    hosts = hosts.enumerated().filter { hosts.firstIndex(of: $0.element) == $0.offset }.map(\.element)
      .filter { $0.hasSuffix(".music.126.net") }
    guard !hosts.isEmpty else { return nil }
    let path = parts
    let found = await CoverNetwork.shared.data(key: key as String, hosts: hosts) { host in
      var copy = path
      copy.host = host
      return copy.url
    }
    guard let found, let image = UIImage(data: found) else { return nil }
    try? FileManager.default.createDirectory(at: coverFolder, withIntermediateDirectories: true)
    try? found.write(to: file, options: .atomic)
    let ready = await image.byPreparingForDisplay() ?? image
    byURL.setObject(ready, forKey: key, cost: Int(ready.size.width * ready.size.height * 4))
    return ready
  }

  fileprivate static func fetch(_ url: URL) async -> Data? {
    guard let (data, response) = try? await fetcher.data(from: url),
      (response as? HTTPURLResponse)?.statusCode == 200, UIImage(data: data) != nil
    else { return nil }
    return data
  }

}

extension Song {
  var isOnline: Bool { id < 0 }
  var remote: MusicTrack? { isOnline ? OnlineCatalog.shared.track(id) : nil }
  /// An online song this device has seen.
  static func find(_ id: Int) -> Song? { OnlineCatalog.shared.song(id) }
}


/// Cover downloads, shared by the whole app.
actor CoverNetwork {
  static let shared = CoverNetwork(fetch: { await OnlineCatalog.fetch($0) })

  /// Requests in flight at once, across all covers.
  let limit: Int
  /// How long to wait for a host before also asking the next one.
  let hedgeDelay: Duration
  /// At most this many hosts are tried for one cover.
  let maxHosts: Int
  private let fetch: @Sendable (URL) async -> Data?
  private var inflight = [String: Task<Data?, Never>]()
  private var running = 0
  private var waiting = [CheckedContinuation<Void, Never>]()
  /// The host that answered last; tried first next time.
  private(set) var preferred: String?
  /// Hosts that just failed, tried last for a while.
  private var resting = [String: ContinuousClock.Instant]()
  private(set) var started = 0
  private(set) var peak = 0

  init(limit: Int = 6, hedgeDelay: Duration = .milliseconds(1500), maxHosts: Int = 4,
       fetch: @escaping @Sendable (URL) async -> Data?) {
    self.limit = limit
    self.hedgeDelay = hedgeDelay
    self.maxHosts = maxHosts
    self.fetch = fetch
  }

  /// One fetch per key, however many views ask for it at the same time.
  func data(key: String, hosts: [String], url: @escaping @Sendable (String) -> URL?) async -> Data? {
    if let task = inflight[key] { return await task.value }
    let order = Array(ordered(hosts).prefix(maxHosts))
    let task = Task { await self.hedged(order, url: url) }
    inflight[key] = task
    let result = await task.value
    inflight[key] = nil
    return result
  }

  /// Known-good host first, resting hosts last, otherwise the given order.
  func ordered(_ hosts: [String]) -> [String] {
    let now = ContinuousClock.now
    var list = hosts
    if let preferred, let i = list.firstIndex(of: preferred) { list.insert(list.remove(at: i), at: 0) }
    let tired = list.filter { (resting[$0].map { $0 > now }) ?? false }
    return list.filter { !tired.contains($0) } + tired
  }

  private enum Outcome: Sendable { case done(String, Data?), timer }

  /// Asks one host; when it is slow (`hedgeDelay`) or fails, asks the next one too.
  private func hedged(_ hosts: [String], url: @escaping @Sendable (String) -> URL?) async -> Data? {
    var rest = hosts[...]
    let delay = hedgeDelay
    return await withTaskGroup(of: Outcome.self) { group in
      var pending = 0
      func launch() -> Bool {
        guard let host = rest.popFirst(), let target = url(host) else { return false }
        pending += 1
        group.addTask { [self] in
          await self.acquire()
          defer { Task { await self.release() } }
          guard !Task.isCancelled else { return .done(host, nil) }
          await self.count()
          return .done(host, await self.fetch(target))
        }
        group.addTask {
          try? await Task.sleep(for: delay)
          return .timer
        }
        return true
      }
      guard launch() else { return nil }
      while let outcome = await group.next() {
        switch outcome {
        case .timer:
          // Slow host: bring in the next one, keeping the slow one going.
          _ = launch()
        case .done(let host, let data):
          pending -= 1
          if let data {
            preferred = host
            resting[host] = nil
            group.cancelAll()
            return data
          }
          resting[host] = .now + .seconds(120)
          if preferred == host { preferred = nil }
          // Failed outright: try the next host at once.
          if !launch() && pending == 0 {
            group.cancelAll()
            return nil
          }
        }
      }
      return nil
    }
  }

  private func count() {
    started += 1
    peak = max(peak, running)
  }

  private func acquire() async {
    if running < limit {
      running += 1
      return
    }
    await withCheckedContinuation { waiting.append($0) }
  }

  private func release() {
    if waiting.isEmpty {
      running -= 1
    } else {
      // Hand the slot straight to the next waiter.
      waiting.removeFirst().resume()
    }
  }
}
