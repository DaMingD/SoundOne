import Foundation
import UIKit
import ImageIO

/// Online tracks join the app as ordinary `Song`s with negative IDs, so queues, history,
/// favorites, artwork and the player treat them like catalog songs. Metadata is kept on
/// disk so a restored queue can show titles and covers before any network request.
final class OnlineCatalog: @unchecked Sendable {
  static let shared = OnlineCatalog()
  private let lock = NSLock()
  private var tracks = [Int: MusicTrack]()
  private var ids = [TrackID: Int]()
  private var order = [Int]()
  private var byTitle = [String: Set<Int>]()
  private var paired = [Int: Int]()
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
    dirty = false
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
    guard old == nil || old?.id == track.id else { return nil }
    // Keep known artwork, album and details when a lighter record (search hit) arrives later.
    if old == track { return slot }
    let merged = track.merged(over: old)
    guard old != merged else { return slot }
    dirty = true
    if let old { removeTitle(old.title, slot:slot) }
    let title = UnifiedSearch.key(merged.title)
    for member in byTitle[title] ?? [] { paired[member] = nil }
    byTitle[title,default:[]].insert(slot)
    tracks[slot] = merged
    if let old, old.artwork != merged.artwork { Self.images.removeObject(forKey: NSNumber(value: slot)) }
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
    guard !tracks.isEmpty else { return [] }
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

  private func removeTitle(_ title:String, slot:Int) {
    let key = UnifiedSearch.key(title)
    paired[slot] = nil
    byTitle[key]?.remove(slot)
    if byTitle[key]?.isEmpty == true { byTitle[key] = nil }
    for member in byTitle[key] ?? [] { paired[member] = nil }
  }

  // Only accept a unique match in both directions. A title alone never authorizes
  // changing a favorite or adding a track to a different service's playlist.
  func counterpart(of id:Int) -> Song? {
    lock.lock()
    defer { lock.unlock() }
    guard let track = tracks[id] else { return nil }
    if paired[id] == nil {
      let ids = byTitle[UnifiedSearch.key(track.title)] ?? []
      func matches(_ source:MusicTrack) -> [Int] {
        ids.filter { other in tracks[other].map { UnifiedSearch.sameRecording(source,$0) } == true }
      }
      let candidates = matches(track)
      if candidates.count == 1, let first = candidates.first, let other = tracks[first],
         matches(other) == [id] {
        paired[id] = first
        paired[first] = id
      } else {
        paired[id] = id
      }
    }
    guard let other = paired[id], other != id, let match = tracks[other] else { return nil }
    return Song(id:other,title:match.title,artist:match.artist,platform:match.id.platform)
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

  func clearLyricMemory() {
    lock.lock()
    lyrics.removeAll()
    lock.unlock()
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

  private var dirty = false
  private var pending = false
  private func persistSoon() {
    lock.lock()
    guard dirty, !pending else {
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
        dirty = false
        trim(keeping: keep)
        let snapshot = order.compactMap { tracks[$0] }
        lock.unlock()
        do {
          let data = try JSONEncoder().encode(snapshot)
          try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
          try data.write(to: file, options: .atomic)
        } catch {
          lock.lock()
          dirty = true
          lock.unlock()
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
      if let t = tracks.removeValue(forKey: slot) {
        ids[t.id] = nil
        removeTitle(t.title,slot:slot)
      }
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
  private static let coverLock = NSLock()
  private static var coverGeneration = 0
  static func clearCovers() -> Bool {
    let discarded = coverFolder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    do {
      try coverLock.withLock {
        coverGeneration += 1
        releaseCoverMemory()
        if FileManager.default.fileExists(atPath: coverFolder.path) {
          try FileManager.default.moveItem(at: coverFolder, to: discarded)
        }
      }
      if FileManager.default.fileExists(atPath: discarded.path) { try FileManager.default.removeItem(at: discarded) }
      return true
    } catch { return false }
  }
  static func releaseCoverMemory() {
    images.removeAllObjects()
    byURL.removeAllObjects()
  }
  /// Bytes of saved song details (titles, covers' addresses, lyrics).
  var infoBytes: Int { (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }

  static func cachedImage(_ id: Int) -> UIImage? { images.object(forKey: NSNumber(value: id)) }

  func loadImage(_ id: Int, thumbnail: Bool = false) async -> UIImage? {
    guard !Task.isCancelled else { return nil }
    if let hit = Self.cachedImage(id) { return hit }
    let generation = Self.coverLock.withLock { Self.coverGeneration }
    guard let item = track(id) else { return nil }
    let size = thumbnail ? 160 : 600
    let local = await DownloadCenter.center(item.id.platform).coverURL(for: item.id)
    guard !Task.isCancelled else { return nil }
    let image: UIImage
    if let local, let saved = Self.localCover(local, size: size) {
      guard await DownloadCenter.center(item.id.platform).coverURL(for: item.id) == local else { return nil }
      image = saved
    } else if let base = item.artwork, let fetched = await Self.image(base, size: size, priority: !thumbnail) {
      image = fetched
    } else { return nil }
    guard !Task.isCancelled, track(id)?.artwork == item.artwork else { return nil }
    if !thumbnail {
      Self.coverLock.withLock {
        if Self.coverGeneration == generation {
          Self.images.setObject(image, forKey: NSNumber(value: id), cost: Int(image.size.width * image.size.height * 4))
        }
      }
    }
    return image
  }

  private static func localCover(_ url: URL, size: Int) -> UIImage? {
    let key = ("local:" + url.path + "@\(size)") as NSString
    if let image = byURL.object(forKey: key) { return image }
    guard let data = try? Data(contentsOf: url), let image = decodeCover(data, size: size) else { return nil }
    byURL.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height * 4))
    return image
  }

  private static let byURL: NSCache<NSString, UIImage> = {
    let cache = NSCache<NSString, UIImage>()
    cache.totalCostLimit = 24 * 1024 * 1024
    return cache
  }()

  /// Decode at the requested pixel size even when a host returns an original image.
  static func decodeCover(_ data: Data, size: Int) -> UIImage? {
    guard size > 0, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: size,
      kCGImageSourceShouldCacheImmediately: true
    ]
    guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    return UIImage(cgImage: thumbnail)
  }

  /// Downloads a NetEase cover at a given size. Every pN image host serves the same paths,
  /// but from some networks individual hosts time out or lack newer covers. Requests go
  /// through `CoverNetwork`: identical requests share one fetch, the total number in flight is
  /// capped, and other hosts are tried one by one after a short delay instead of all at once.
  /// `cached: false` skips the memory and disk caches (tests use it to exercise the network).
  private static let qqHosts: Set<String> = ["y.gtimg.cn","y.qq.com","qpic.y.qq.com","music-file.y.qq.com","p.qpic.cn","qlogo1.store.qq.com"]

  static func coverPath(_ url:URL) -> String? {
    guard let parts = URLComponents(url:url,resolvingAgainstBaseURL:false),
          let host = parts.host?.lowercased(), parts.user == nil, parts.password == nil,
          parts.port == nil || parts.port == 443 else { return nil }
    if qqHosts.contains(host) { return host + parts.path }
    return host.hasSuffix(".music.126.net") ? parts.path : nil
  }

  func thumbnailPreview(_ id:Int) -> UIImage? {
    guard let base = track(id)?.artwork, let path = Self.coverPath(base) else { return nil }
    return Self.byURL.object(forKey:(path + "@160") as NSString)
  }

  // Reuse a small disk cover immediately after relaunch, without another request.
  static func cachedPreview(_ url:URL) async -> UIImage? {
    guard !Task.isCancelled, let path = coverPath(url) else { return nil }
    let key = path + "@160"
    if let hit = byURL.object(forKey:key as NSString) { return hit }
    let generation = coverLock.withLock { coverGeneration }
    guard let data = try? Data(contentsOf:coverFile(key)), !Task.isCancelled,
          let ready = decodeCover(data,size:160) else { return nil }
    return coverLock.withLock {
      guard generation == coverGeneration else { return nil }
      byURL.setObject(ready,forKey:key as NSString,cost:160 * 160 * 4)
      return ready
    }
  }

  static func qqThumbnail(_ url:URL, size:Int) -> URL? {
    guard size <= 160, url.host == "y.gtimg.cn", var parts = URLComponents(url:url,resolvingAgainstBaseURL:false),
          parts.path.hasPrefix("/music/photo_new/T002R") else { return nil }
    let original = parts.path
    parts.path = original.replacingOccurrences(of:"T002R(300x300|500x500|800x800)M000",with:"T002R150x150M000",options:.regularExpression)
    return parts.path == original ? nil : parts.url
  }

  static func image(_ base: URL, size: Int, cached: Bool = true, priority: Bool = false) async -> UIImage? {
    guard !Task.isCancelled, size > 0, var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
    parts.scheme = "https"
    let host = parts.host?.lowercased() ?? ""
    let qq = qqHosts.contains(host)
    guard let cachePath = coverPath(base) else { return nil }
    if !qq { parts.queryItems = [URLQueryItem(name: "param", value: "\(size)y\(size)")] }
    let key = (cachePath + "@\(size)") as NSString
    let file = coverFile(key as String)
    let generation = coverLock.withLock { coverGeneration }
    if cached {
      if let hit = byURL.object(forKey: key) { return hit }
      var files = [file]
      if size < 600 { files.append(coverFile(cachePath + "@600")) }
      for source in files {
        guard !Task.isCancelled else { return nil }
        if let data = try? Data(contentsOf: source), let ready = decodeCover(data, size: size) {
          return coverLock.withLock {
            guard generation == coverGeneration else { return nil }
            byURL.setObject(ready, forKey: key, cost: Int(ready.size.width * ready.size.height * 4))
            return ready
          }
        }
      }
    }
    guard !Task.isCancelled else { return nil }
    guard qq || host.hasSuffix(".music.126.net") else { return nil }
    var hosts = [parts.host ?? ""] + (1...6).map { "p\($0).music.126.net" }
    hosts = hosts.enumerated().filter { hosts.firstIndex(of: $0.element) == $0.offset }.map(\.element)
      .filter { $0.hasSuffix(".music.126.net") }
    if qq { hosts = [host] }
    guard !hosts.isEmpty else { return nil }
    let path = parts
    let network = qq ? CoverNetwork.qq : CoverNetwork.shared
    let recovery = await NetworkMonitor.shared.recovery
    var found: Data?
    if let original = path.url, let small = qqThumbnail(original,size:size) {
      found = await network.data(key:small.absoluteString,hosts:hosts,recovery:recovery) { _ in small }
    }
    if found == nil && !Task.isCancelled {
      found = await network.data(key: key as String, hosts: hosts, priority:priority, recovery:recovery) { host in
        var copy = path
        copy.host = host
        return copy.url
      }
    }
    guard !Task.isCancelled, let found else { return nil }
    if cached, let hit = byURL.object(forKey: key) { return hit }
    guard let ready = decodeCover(found, size: size), !Task.isCancelled else { return nil }
    guard cached else { return ready }
    coverLock.withLock {
      guard generation == coverGeneration else { return }
      try? FileManager.default.createDirectory(at: coverFolder, withIntermediateDirectories: true)
      try? found.write(to: file, options: .atomic)
      byURL.setObject(ready, forKey: key, cost: Int(ready.size.width * ready.size.height * 4))
    }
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
  var recordingPeer: Song? { OnlineCatalog.shared.counterpart(of:id) }
  var remote: MusicTrack? { isOnline ? OnlineCatalog.shared.track(id) : nil }
  /// An online song this device has seen.
  static func find(_ id: Int) -> Song? { OnlineCatalog.shared.song(id) }
}


/// Cover downloads, shared by the whole app.
actor CoverNetwork {
  static let shared = CoverNetwork(hedgeDelay:.milliseconds(800),fetch: { await OnlineCatalog.fetch($0) })
  // A slow NetEase mirror must not block the currently playing QQ cover.
  static let qq = CoverNetwork(limit:3,fetch:{ await OnlineCatalog.fetch($0) })

  /// Requests in flight at once, across all covers.
  let limit: Int
  /// How long to wait for a host before also asking the next one.
  let hedgeDelay: Duration
  /// At most this many hosts are tried for one cover.
  let maxHosts: Int
  private let fetch: @Sendable (URL) async -> Data?
  private struct Request {
    let task: Task<Data?, Never>
    var readers: Set<UUID>
  }
  private var inflight = [String: Request]()
  private var failures = [String:ContinuousClock.Instant]()
  private var recovery = 0
  private var running = 0
  private var waiting = [(id: UUID, priority: Bool, continuation: CheckedContinuation<Bool, Never>)]()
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
  func data(key: String, hosts: [String], priority:Bool = false, recovery:Int = 0, url: @escaping @Sendable (String) -> URL?) async -> Data? {
    guard !Task.isCancelled else { return nil }
    if recovery > self.recovery {
      self.recovery = recovery
      failures.removeAll()
      resting.removeAll()
    }
    if !priority, let until = failures[key], until > .now { return nil }
    let reader = UUID()
    let task: Task<Data?, Never>
    if let existing = inflight[key] {
      task = existing.task
      inflight[key]?.readers.insert(reader)
    } else {
      let order = Array(ordered(hosts).prefix(maxHosts))
      task = Task { await self.hedged(order, priority:priority, url: url) }
      inflight[key] = Request(task: task, readers: [reader])
    }
    return await withTaskCancellationHandler {
      let result = await task.value
      if !Task.isCancelled, !task.isCancelled, recovery == self.recovery {
        if result == nil {
          if failures.count >= 128 { failures.removeAll() }
          failures[key] = .now.advanced(by:.seconds(8))
        } else { failures[key] = nil }
      }
      detach(reader, key: key)
      return Task.isCancelled ? nil : result
    } onCancel: {
      Task { await self.detach(reader, key: key) }
    }
  }

  private func detach(_ reader: UUID, key: String) {
    guard inflight[key]?.readers.remove(reader) != nil, inflight[key]?.readers.isEmpty == true else { return }
    inflight.removeValue(forKey: key)?.task.cancel()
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
  private func hedged(_ hosts: [String], priority:Bool, url: @escaping @Sendable (String) -> URL?) async -> Data? {
    var rest = hosts[...]
    let delay = hedgeDelay
    return await withTaskGroup(of: Outcome.self) { group in
      var pending = 0
      func launch() -> Bool {
        guard !Task.isCancelled, let host = rest.popFirst(), let target = url(host) else { return false }
        pending += 1
        group.addTask { [self] in
          guard await self.acquire(priority:priority) else { return .done(host, nil) }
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
        guard !Task.isCancelled else { return nil }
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

  private func acquire(priority:Bool) async -> Bool {
    guard !Task.isCancelled else { return false }
    if running < limit {
      running += 1
      return true
    }
    let id = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { waiting.append((id, priority, $0)) }
    } onCancel: {
      Task { await self.cancelWaiter(id) }
    }
  }

  private func cancelWaiter(_ id: UUID) {
    guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
    waiting.remove(at: index).continuation.resume(returning: false)
  }

  private func release() {
    if waiting.isEmpty {
      running -= 1
    } else {
      // Hand the slot straight to the next waiter.
      let index = waiting.firstIndex(where: { $0.priority }) ?? 0
      waiting.remove(at:index).continuation.resume(returning:true)
    }
  }
}
