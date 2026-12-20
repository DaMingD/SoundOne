import AVFoundation
import CryptoKit
import UniformTypeIdentifiers

/// Disposable media only. Each account has its own budget, independent of downloads.
actor ListeningCache {
  static let shared = ListeningCache(root: URL.cachesDirectory.appendingPathComponent("Listening-v1"))
  static let enabledKey = "cachePlayback", limitKey = "cachePlaybackMB", policyKey = "cacheOldestFirst"
  static let lyricsKey = "cacheRichLyrics"
  static func enabled(_ key: String) -> Bool { UserDefaults.musicPreferences.object(forKey: key) as? Bool ?? true }
  static func digest(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
  }
  enum Kind: String { case audio, lyrics }
  struct Entry {
    let size: Int
    var touched: Date
    let created: Date
  }
  private let root: URL
  private var files = [String: [URL: Entry]]()
  private var totals = [String: [Kind: Int]]()
  private var versions = [String: Int]()
  private let fm = FileManager.default
  init(root: URL) { self.root = root }

  private func directory(_ owner: String) -> URL { root.appendingPathComponent(Self.digest(owner)) }
  func version(_ owner: String, _ kind: Kind) -> Int { versions[owner + "/" + kind.rawValue, default: 0] }
  private func index(_ owner: String) {
    guard files[owner] == nil else { return }
    var entries = [URL: Entry]()
    var sums = [Kind: Int]()
    let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .creationDateKey]
    for url in (try? fm.contentsOfDirectory(at: directory(owner), includingPropertiesForKeys: Array(keys))) ?? [] {
      guard let v = try? url.resourceValues(forKeys: keys), let size = v.fileSize else { continue }
      guard let kind = Kind(rawValue: url.pathExtension) else { continue }
      sums[kind, default: 0] += size
      entries[url] = Entry(size: size, touched: v.contentModificationDate ?? .distantPast,
                           created: v.creationDate ?? .distantPast)
    }
    files[owner] = entries
    totals[owner] = sums
  }

  /// Rescan on storage inspection because iOS may evict cache files at any time.
  func usage(_ owner: String, now: Date = .now) -> (audio: Int, lyrics: Int) {
    files[owner] = nil
    index(owner)
    let expired = files[owner]?.filter {
      $0.key.pathExtension == Kind.lyrics.rawValue && now.timeIntervalSince($0.value.created) >= 7 * 86400
    } ?? [:]
    for url in expired.keys { _ = remove(url, owner) }
    return (bytes(owner, .audio), bytes(owner, .lyrics))
  }

  func bytes(_ owner: String, _ kind: Kind) -> Int {
    index(owner)
    return totals[owner]?[kind] ?? 0
  }
  private func remove(_ url: URL, _ owner: String) -> Bool {
    do { try fm.removeItem(at: url) }
    catch { if fm.fileExists(atPath: url.path) { return false } }
    if let kind = Kind(rawValue: url.pathExtension), let entry = files[owner]?.removeValue(forKey: url) {
      totals[owner]?[kind, default: 0] -= entry.size
    }
    return true
  }
  func clear(_ owner: String, _ kind: Kind) -> Bool {
    versions[owner + "/" + kind.rawValue, default: 0] += 1
    files[owner] = nil
    index(owner)
    let targets = files[owner]!.keys.filter { $0.pathExtension == kind.rawValue }
    var ok = true
    for url in targets where !remove(url, owner) { ok = false }
    return ok
  }
  func trim(_ owner: String, limit: Int? = nil, oldest: Bool? = nil) {
    let mb = UserDefaults.musicPreferences.integer(forKey: Self.limitKey)
    let cap = limit ?? ((mb > 0 ? min(mb, 10240) : 1000) * 1_000_000)
    let fifo = oldest ?? UserDefaults.musicPreferences.bool(forKey: Self.policyKey)
    for kind in [Kind.audio, .lyrics] {
      var excess = bytes(owner, kind) - (kind == .audio ? cap : 32_000_000)
      guard excess > 0 else { continue }
      // Leave headroom so a full cache doesn't sort thousands of files on every block.
      if kind == .audio && cap >= 100_000_000 { excess += min(cap / 20, 64_000_000) }
      let ordered = files[owner]!.filter { $0.key.pathExtension == kind.rawValue }.sorted {
        fifo ? $0.value.created < $1.value.created : $0.value.touched < $1.value.touched
      }
      for (url, entry) in ordered {
        if remove(url, owner) { excess -= entry.size }
        if excess <= 0 { break }
      }
    }
  }
  func read(_ owner: String, _ kind: Kind, key: String) -> Data? {
    index(owner)
    let url = directory(owner).appendingPathComponent(Self.digest(key)).appendingPathExtension(kind.rawValue)
    guard let entry = files[owner]?[url] else { return nil }
    guard kind != .lyrics || Date().timeIntervalSince(entry.created) < 7 * 86400,
          let data = try? Data(contentsOf: url), data.count == entry.size else {
      _ = remove(url, owner)
      return nil
    }
    files[owner]?[url]?.touched = .now
    try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    return data
  }
  func store(_ data: Data, _ owner: String, _ kind: Kind, key: String, version: Int) {
    guard !Task.isCancelled, !data.isEmpty, version == self.version(owner, kind),
          Self.enabled(kind == .audio ? Self.enabledKey : Self.lyricsKey) else { return }
    index(owner)
    let dir = directory(owner)
    let url = dir.appendingPathComponent(Self.digest(key)).appendingPathExtension(kind.rawValue)
    do {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      try data.write(to: url, options: .atomic)
      let previous = files[owner]?[url]?.size ?? 0
      totals[owner]?[kind, default: 0] += data.count - previous
      files[owner]?[url] = Entry(size: data.count, touched: .now, created: .now)
      trim(owner)
    } catch { /* A full or unavailable cache must not interrupt playback. */ }
  }
}

/// Feed AVFoundation the same bytes we save. No second download, including during seeks.
@MainActor final class ListeningLoader: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
  static let block = 512 * 1024
  static let opening = 64 * 1024
  static func start(for offset: Int) -> Int {
    offset < opening ? 0 : opening + (offset - opening) / block * block
  }
  // A retained, paused deck may still receive requests for the whole file.
  // Finish any in-flight block, but leave bandwidth for the newly selected song.
  private var parked = false
  private var waiting = [CheckedContinuation<Void, Never>]()
  func setParked(_ value: Bool) {
    parked = value
    if !value {
      let readers = waiting
      waiting.removeAll()
      for reader in readers { reader.resume() }
    }
  }
  func cancel() {
    for task in pending.values { task.cancel() }
    pending.removeAll()
    setParked(false)
    for task in jobs.values { task.cancel() }
    jobs.removeAll()
  }
  private static let network: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.httpShouldSetCookies = false
    config.timeoutIntervalForRequest = 12
    return URLSession(configuration: config)
  }()
  private let owner: String
  private let key: String
  private let url: URL
  private let type: UTType
  private let size: Int
  private let session: URLSession
  private let cacheOnly: Bool
  private let cache: ListeningCache
  private var pending = [Int: Task<Data, Error>]()
  private var jobs = [ObjectIdentifier: Task<Void, Never>]()
  let asset: AVURLAsset

  init?(_ media: PlaybackResource, owner: String, track: String, session: URLSession? = nil,
        cache: ListeningCache = .shared, cacheOnly: Bool = false) {
    self.cacheOnly = cacheOnly
    guard ListeningCache.enabled(ListeningCache.enabledKey), !media.isPreview, !media.isLocal,
          media.url.scheme == "https", let size = media.size, size > 0, size < 1_000_000_000,
          let ext = media.format?.lowercased(), ["flac","mp3","m4a"].contains(ext),
          let type = UTType(filenameExtension: ext),
          let proxy = URL(string: "soundone://stream/\(UUID().uuidString).\(ext)") else { return nil }
    self.owner = owner
    self.cache = cache
    self.session = session ?? Self.network
    self.size = size
    self.type = type
    url = media.url
    // Only reuse blocks for the exact resource returned by the normal playback resolver.
    key = ListeningCache.digest("\(track)|\(media.level ?? ext)|\(size)|\(media.url.absoluteString)")
    asset = AVURLAsset(url: proxy, options: [AVURLAssetPreferPreciseDurationAndTimingKey: ext == "flac"])
    super.init()
    asset.resourceLoader.setDelegate(self, queue: .main)
  }

  func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
    let id = ObjectIdentifier(request)
    jobs[id] = Task {
      defer { jobs[id] = nil }
      do {
        if let info = request.contentInformationRequest {
          info.contentType = type.identifier
          info.contentLength = Int64(size)
          info.isByteRangeAccessSupported = true
        }
        if let data = request.dataRequest {
          var offset = Int(data.currentOffset)
          let end = data.requestsAllDataToEndOfResource ? size : min(size, Int(data.requestedOffset) + data.requestedLength)
          guard offset >= 0, offset <= end else { throw URLError(.badServerResponse) }
          while offset < end {
            let start = Self.start(for: offset)
            let bytes = try await block(at: start)
            try Task.checkCancellation()
            let stop = min(end, start + bytes.count)
            data.respond(with: bytes.subdata(in: (offset-start)..<(stop-start)))
            offset = stop
          }
        }
        if !request.isCancelled { request.finishLoading() }
      } catch {
        if !request.isCancelled { request.finishLoading(with: error) }
      }
    }
    return true
  }
  func resourceLoader(_ loader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
    jobs.removeValue(forKey: ObjectIdentifier(request))?.cancel()
  }
  func block(at start: Int) async throws -> Data {
    try Task.checkCancellation()
    // The decoder can cancel its initial format probe and immediately request the same bytes.
    if let existing = pending[start] { return try await existing.value }
    let task = Task { try await fetchBlock(at: start) }
    pending[start] = task
    defer { pending[start] = nil }
    return try await task.value
  }
  private func fetchBlock(at start: Int) async throws -> Data {
    guard start >= 0, start < size else { throw URLError(.badServerResponse) }
    let end = min(start == 0 ? Self.opening : start + Self.block, size)
    let name = key + "-\(start)"
    let version = await cache.version(owner, .audio)
    if let bytes = await cache.read(owner, .audio, key: name), bytes.count == end-start { return bytes }
    try Task.checkCancellation()
    guard !cacheOnly else { throw URLError(.resourceUnavailable) }
    while parked {
      await withCheckedContinuation { waiting.append($0) }
      try Task.checkCancellation()
    }
    var request = URLRequest(url: url)
    request.setValue("bytes=\(start)-\(end-1)", forHTTPHeaderField: "Range")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    let range = RangeReader()
    let (bytes, http) = try await range.fetch(session, request, limit: end-start)
    guard http.statusCode == 206,
          http.value(forHTTPHeaderField: "Content-Range") == "bytes \(start)-\(end-1)/\(size)",
          bytes.count == end-start else { throw URLError(.badServerResponse) }
    if http.value(forHTTPHeaderField: "Cache-Control")?.lowercased().contains("no-store") != true {
      await cache.store(bytes, owner, .audio, key: name, version: version)
    }
    return bytes
  }
}

/// Reject servers ignoring Range before they can buffer a whole lossless track in memory.
/// Each reader owns one task. Its delegate callbacks run on the session's serial queue.
private final class RangeReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private var result: CheckedContinuation<(Data, HTTPURLResponse), Error>?
  private var buffer = Data()
  private var limit = 0
  func fetch(_ session: URLSession, _ request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
    self.limit = limit
    let task = session.dataTask(with: request)
    task.delegate = self
    let lock = NSLock()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        lock.withLock {
          guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
          result = continuation
          task.resume()
        }
      }
    } onCancel: { lock.withLock { task.cancel() } }
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    guard let safe = request.url.flatMap(CloudRedirect.allowed) else { completionHandler(nil); return }
    var next = request
    next.url = safe
    completionHandler(next)
  }
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                  completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
    completionHandler((response as? HTTPURLResponse)?.statusCode == 206 &&
                      response.expectedContentLength <= limit ? .allow : .cancel)
  }
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard data.count <= limit - buffer.count else { dataTask.cancel(); return }
    buffer.append(data)
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    defer { result = nil }
    if let error { result?.resume(throwing: error) }
    else if let response = task.response as? HTTPURLResponse { result?.resume(returning: (buffer, response)) }
    else { result?.resume(throwing: URLError(.badServerResponse)) }
  }
}
