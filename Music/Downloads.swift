import SwiftUI

/// A song saved on this device for offline playback, with its cover and lyrics.
struct DownloadRecord: Codable, Identifiable, Equatable, Sendable {
  let track: MusicTrack
  /// File names inside the account's download folder.
  let file: String
  var cover: String?
  var lyrics: RichLyrics?
  let level: String?
  let format: String?
  let size: Int
  let date: Date
  var id: String { track.id.storageKey }
}

struct DownloadJob: Identifiable, Equatable, Sendable {
  enum State: Equatable, Sendable {
    case queued
    /// Waiting for Wi-Fi because downloads are limited to it.
    case waitingForWiFi
    case waitingForNetwork
    case running(Double)
    case paused
    case failed(String)
  }
  let track: MusicTrack
  var state: State
  var resumeData: Data?
  var id: String { track.id.storageKey }
}

/// Persist intent only. Temporary URLs and URLSession resume blobs stay in memory.
private struct SavedDownload: Codable, Equatable, Sendable {
  let track: MusicTrack
  let paused: Bool
  let failure: String?
  init(_ job: DownloadJob) {
    track = job.track
    paused = job.state == .paused
    if case .failed(let why) = job.state { failure = why } else { failure = nil }
  }
  var job: DownloadJob {
    DownloadJob(track: track, state: failure.map(DownloadJob.State.failed) ?? (paused ? .paused : .queued))
  }
}

/// Moves URLSession's delegate callbacks onto the main actor.
private final class DownloadTransport: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  var progress: (@MainActor (Int, Double) -> Void)?
  var finished: (@MainActor (Int, Result<URL, Error>) -> Void)?
  let staging: URL
  init(staging: URL) { self.staging = staging }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                  totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
    guard totalBytesExpectedToWrite > 0 else { return }
    let id = downloadTask.taskIdentifier
    let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
    Task { @MainActor in self.progress?(id, fraction) }
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    let id = downloadTask.taskIdentifier
    // The system removes `location` when this returns: move it now.
    let target = staging.appendingPathComponent(UUID().uuidString)
    let result: Result<URL, Error>
    let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
    let range = (downloadTask.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range")
    let expected = range?.split(separator: "/").last.flatMap { Int64($0) }
    let size = (try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
    if status != 200 && !(status == 206 && expected != nil && size == expected) {
      result = .failure(LoginIssue.http(status))
    } else {
      do {
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: location, to: target)
        result = .success(target)
      } catch { result = .failure(error) }
    }
    Task { @MainActor in self.finished?(id, result) }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let error else { return }
    let id = task.taskIdentifier
    Task { @MainActor in self.finished?(id, .failure(error)) }
  }
}

/// Downloads, kept apart per account: one account never sees or plays another's files.
@MainActor @Observable final class DownloadCenter {
  static let shared: DownloadCenter = {
    let center = DownloadCenter()
    center.offlineOnly = true
    return center
  }()
  static let qq = DownloadCenter(base: URL.applicationSupportDirectory.appendingPathComponent("QQDownloads"))
  static func center(_ platform: MusicPlatform) -> DownloadCenter { platform == .qq ? qq : shared }
  static var currentRecords: [DownloadRecord] { shared.records + qq.records }
  static var bytesUsed: Int { shared.totalBytes + qq.totalBytes }
  static var owners: [String] { [shared.owner, qq.cacheOwner] }
  var cacheOwner: String { self === Self.qq ? "qq." + owner : owner }
  static func pumpAll() {
    shared.pump()
    if qq.owner != "guest" { qq.pump() }
  }

  static let wifiOnlyKey = "download.wifiOnly"
  static let autoLikedKey = "download.autoLiked"

  private(set) var records: [DownloadRecord] = [] {
    didSet {
      recordIndex = Dictionary(records.indices.map { (records[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
    }
  }
  @ObservationIgnored private var recordIndex = [String: Int]()
  private(set) var jobs: [DownloadJob] = []
  @ObservationIgnored private var lastSaved: [SavedDownload] = []
  private var queueFile: URL { folder.appendingPathComponent("queue.json") }
  @ObservationIgnored var isConnected: () -> Bool = { NetworkMonitor.shared.connected }
  private(set) var offlineOnly = false
  /// Folder name of the account whose downloads are showing ("guest" when signed out).
  private(set) var owner = "guest"
  var completed: [DownloadRecord] { records }
  var totalBytes: Int { records.reduce(0) { $0 + $1.size } }
  var active: Int { jobs.filter { if case .running = $0.state { true } else { false } }.count }

  @ObservationIgnored let base: URL
  @ObservationIgnored private let prefs: UserDefaults
  @ObservationIgnored private var transport: DownloadTransport
  @ObservationIgnored private var session: URLSession
  @ObservationIgnored private var running = [String: URLSessionDownloadTask]()
  // Preserve snapshot order across rapid downloads, deletion and account switches.
  @ObservationIgnored private let indexIO = DispatchQueue(label: "SoundOne.download.index", qos: .utility)
  @ObservationIgnored private var attempts = [String: UUID]()
  @ObservationIgnored private var taskOwner = [Int: String]()
  /// Bumped on account switch, so late results for the previous account are dropped.
  @ObservationIgnored private var generation = 0
  @ObservationIgnored var resolve: (@MainActor (TrackID) async throws -> PlaybackResource)?
  @ObservationIgnored var lyrics: (@MainActor (TrackID) async throws -> RichLyrics)?
  static let concurrent = 2

  init(base: URL = URL.applicationSupportDirectory.appendingPathComponent("Downloads"),
       prefs: UserDefaults = .musicPreferences) {
    self.base = base
    self.prefs = prefs
    transport = DownloadTransport(staging: base.appendingPathComponent(".staging"))
    session = URLSession(configuration: .default, delegate: transport, delegateQueue: nil)
    wire()
    load()
  }

  private func wire() {
    transport.progress = { [weak self] id, fraction in self?.progress(task: id, fraction) }
    transport.finished = { [weak self] id, result in self?.finish(task: id, result) }
  }

  var folder: URL { base.appendingPathComponent(owner, isDirectory: true) }
  private var index: URL { folder.appendingPathComponent("index.json") }

  static func folderName(for account: String?) -> String {
    guard let account, !account.isEmpty else { return "guest" }
    return "u" + account.filter { $0.isLetter || $0.isNumber }
  }

  /// Switches to an account's downloads. Running work for the previous account stops.
  func use(account: String?, offlineOnly: Bool = false) {
    self.offlineOnly = offlineOnly
    let name = Self.folderName(for: account)
    guard name != owner else { if resolve != nil { pump() }; return }
    for task in running.values { task.cancel() }
    running = [:]
    taskOwner = [:]
    attempts = [:]
    pending = [:]
    jobs = []
    generation += 1
    owner = name
    load()
    if resolve != nil { pump() }
  }

  private func saveQueue() {
    let snapshot = jobs.map(SavedDownload.init)
    guard snapshot != lastSaved else { return }
    lastSaved = snapshot
    let target = queueFile
    indexIO.async {
      do {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: target, options: .atomic)
      } catch { NSLog("download queue save failed: \(error.localizedDescription)") }
    }
  }

  private func load() {
    defer {
      let url = queueFile
      let data = indexIO.sync { try? Data(contentsOf: url) }
      lastSaved = data.flatMap { try? JSONDecoder().decode([SavedDownload].self, from: $0) } ?? []
      var seen = Set(records.map(\.id))
      jobs = lastSaved.map(\.job).filter { seen.insert($0.id).inserted }
    }
    let target = index
    guard let data = indexIO.sync(execute: { try? Data(contentsOf: target) }) else {
      records = []
      return
    }
    do {
      let saved = try JSONDecoder().decode([DownloadRecord].self, from: data)
      // Drop entries whose audio file has gone (removed by the system or by hand).
      records = saved.filter { Self.validFile(folder.appendingPathComponent($0.file), size: $0.size) }
    } catch {
      records = []
    }
  }

  private func save() {
    let snapshot = records
    let target = index
    let dir = folder
    indexIO.async {
      do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: target, options: .atomic)
      } catch {
        NSLog("download index save failed: \(error.localizedDescription)")
      }
    }
  }

  func flushIndex() async {
    await withCheckedContinuation { continuation in
      indexIO.async { continuation.resume() }
    }
  }

  // MARK: Queries

  func record(for id: TrackID) -> DownloadRecord? {
    let items = records
    return recordIndex[id.storageKey].map { items[$0] }
  }
  func isDownloaded(_ song: Song) -> Bool { song.remote.map { record(for: $0.id) != nil } ?? false }
  func job(for song: Song) -> DownloadJob? { song.remote.flatMap { t in jobs.first { $0.id == t.id.storageKey } } }

  /// The downloaded file for a song of the current account, ready to play offline.
  private static func validFile(_ url: URL, size: Int) -> Bool {
    size > 0 && (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == size
  }

  func localResource(for id: TrackID) -> PlaybackResource? {
    guard let r = record(for: id) else { return nil }
    let url = folder.appendingPathComponent(r.file)
    guard Self.validFile(url, size: r.size) else { return nil }
    return PlaybackResource(
      url: url, quality: CloudSongURL.quality(r.level), expiresAt: nil, isPreview: false, level: r.level,
      format: r.format, size: r.size, isLocal: true)
  }

  func coverURL(for id: TrackID) -> URL? {
    record(for: id)?.cover.map { folder.appendingPathComponent($0) }
  }

  // MARK: Queue

  var wifiOnly: Bool { prefs.object(forKey: Self.wifiOnlyKey) as? Bool ?? true }
  @ObservationIgnored var isMetered: () -> Bool = { NetworkMonitor.shared.expensive }
  private var blockedByNetwork: Bool { wifiOnly && isMetered() }

  /// Queues songs that are not saved or queued yet. Returns how many were added.
  @discardableResult
  func enqueue(_ songs: [Song]) -> Int {
    var added = 0
    var seen = Set(jobs.map(\.id))
    for song in songs {
      guard let track = song.remote, record(for: track.id) == nil, seen.insert(track.id.storageKey).inserted
      else { continue }
      if track.unplayable != nil {
        jobs.append(DownloadJob(track: track, state: .failed(track.unplayable ?? "暂时无法播放")))
        continue
      }
      jobs.append(DownloadJob(track: track, state: .queued))
      added += 1
    }
    pump()
    return added
  }

  /// Starts queued jobs up to the concurrency limit.
  func pump() {
    defer { saveQueue() }
    let waiting: DownloadJob.State? = offlineOnly || !isConnected() ? .waitingForNetwork :
      (blockedByNetwork ? .waitingForWiFi : nil)
    for i in jobs.indices {
      switch jobs[i].state {
      case .running:
        if let waiting { suspend(i, as: waiting) }
      case .queued, .waitingForWiFi, .waitingForNetwork:
        let state = waiting ?? .queued
        if jobs[i].state != state { jobs[i].state = state }
      default: break
      }
    }
    guard waiting == nil else { return }
    while active < Self.concurrent, let i = jobs.firstIndex(where: { $0.state == .queued }) {
      start(i)
    }
  }

  private func start(_ i: Int) {
    let job = jobs[i]
    jobs[i].state = .running(0)
    let attempt = UUID()
    attempts[job.id] = attempt
    if let data = job.resumeData {
      let task = session.downloadTask(withResumeData: data)
      jobs[i].resumeData = nil
      begin(task, for: job.id)
      return
    }
    Task {
      do {
        guard attempts[job.id] == attempt else { return }
        guard let resolve else { throw ServiceError.unavailable }
        let resource = try await resolve(job.track.id)
        guard attempts[job.id] == attempt, let at = index(of: job.id), case .running = jobs[at].state else { return }
        if resource.isPreview { throw DownloadIssue.previewOnly }
        if resource.isLocal { throw DownloadIssue.alreadySaved }
        pending[job.id] = resource
        begin(session.downloadTask(with: resource.url), for: job.id)
      } catch {
        guard attempts[job.id] == attempt else { return }
        fail(job.id, error)
      }
    }
  }
  @ObservationIgnored private var pending = [String: PlaybackResource]()

  private func begin(_ task: URLSessionDownloadTask, for id: String) {
    running[id] = task
    taskOwner[task.taskIdentifier] = id
    task.resume()
  }

  private func index(of id: String) -> Int? { jobs.firstIndex { $0.id == id } }

  private func progress(task: Int, _ fraction: Double) {
    guard let id = taskOwner[task], let i = index(of: id), case .running = jobs[i].state else { return }
    jobs[i].state = .running(fraction)
  }

  private func finish(task: Int, _ result: Result<URL, Error>) {
    guard let id = taskOwner.removeValue(forKey: task) else {
      if case .success(let temp) = result { try? FileManager.default.removeItem(at: temp) }
      return
    }
    running[id] = nil
    attempts[id] = nil
    switch result {
    case .failure(let error):
      // Pausing cancels with resume data; that is not a failure.
      if let i = index(of: id), jobs[i].state == .paused { break }
      fail(id, error)
    case .success(let temp):
      guard let i = index(of: id) else {
        try? FileManager.default.removeItem(at: temp)
        break
      }
      let job = jobs[i]
      let resource = pending.removeValue(forKey: id)
      do {
        let record = try adopt(temp, track: job.track, resource: resource)
        jobs.remove(at: i)
        extras(for: record)
      } catch {
        try? FileManager.default.removeItem(at: temp)
        fail(id, error)
      }
    }
    pump()
  }

  /// Files a finished download under the current account and records it.
  @discardableResult
  func adopt(_ temp: URL, track: MusicTrack, resource: PlaybackResource?) throws -> DownloadRecord {
    guard let bytes = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0,
          resource?.size.map({ $0 <= 0 || $0 == bytes }) ?? true else {
      throw DownloadIssue.incomplete
    }
    let ext = resource?.format?.lowercased() == "flac" ? "flac" : (resource?.url.pathExtension.isEmpty == false ? resource!.url.pathExtension : "mp3")
    let name = track.id.storageKey + "." + ext
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let target = folder.appendingPathComponent(name)
    if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
    try FileManager.default.moveItem(at: temp, to: target)
    let size = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? resource?.size ?? 0
    let record = DownloadRecord(track: track, file: name, cover: nil, lyrics: nil, level: resource?.level,
                                format: resource?.format, size: size, date: .now)
    records.removeAll { $0.id == record.id }
    records.insert(record, at: 0)
    save()
    return record
  }

  /// Cover and lyrics are best-effort: the song is playable without them.
  private func extras(for record: DownloadRecord) {
    let ticket = generation
    let dir = folder
    Task {
      var updated = record
      if let lyrics, let rich = try? await lyrics(record.track.id) { updated.lyrics = rich }
      if let art = record.track.artwork,
        let (data, response) = try? await URLSession.shared.data(from: art),
        (response as? HTTPURLResponse)?.statusCode == 200 {
        guard ticket == generation, records.contains(where: { $0.id == record.id && $0.date == record.date }) else { return }
        let name = record.id + ".jpg"
        if (try? data.write(to: dir.appendingPathComponent(name), options: .atomic)) != nil { updated.cover = name }
      }
      guard ticket == generation, let i = records.firstIndex(where: { $0.id == record.id && $0.date == record.date }) else { return }
      records[i] = updated
      save()
    }
  }

  private func fail(_ id: String, _ error: Error) {
    attempts[id] = nil
    pending[id] = nil
    running[id] = nil
    guard let i = index(of: id) else { return }
    if !isConnected(), PlaybackErrors.classify(error).0 == .network {
      jobs[i].state = .waitingForNetwork
    } else {
      jobs[i].state = .failed((error as? DownloadIssue)?.text ?? StreamDeck.describe(error))
    }
    pump()
  }

  func pause(_ id: String) {
    guard let i = index(of: id) else { return }
    pauseJob(i)
    pump()
  }

  private func pauseJob(_ i: Int) {
    switch jobs[i].state {
    case .running: suspend(i, as: .paused)
    case .queued, .waitingForWiFi, .waitingForNetwork: jobs[i].state = .paused
    default: break
    }
  }

  private func suspend(_ i: Int, as state: DownloadJob.State) {
    let id = jobs[i].id
    jobs[i].state = state
    let pauseID = UUID()
    attempts[id] = pauseID
    guard let task = running.removeValue(forKey: id) else { return }
    taskOwner[task.taskIdentifier] = nil
    task.cancel { [weak self] data in
      Task { @MainActor in
        guard let self, self.attempts[id] == pauseID, let i = self.index(of: id) else { return }
        self.jobs[i].resumeData = data
      }
    }
  }

  func resume(_ id: String) {
    guard let i = index(of: id) else { return }
    switch jobs[i].state {
    case .paused, .failed: jobs[i].state = .queued
    default: break
    }
    pump()
  }

  func cancel(_ id: String) {
    attempts[id] = nil
    if let task = running.removeValue(forKey: id) {
      taskOwner[task.taskIdentifier] = nil
      task.cancel()
    }
    pending[id] = nil
    jobs.removeAll { $0.id == id }
    pump()
  }

  func pauseAll() {
    for i in jobs.indices { pauseJob(i) }
    pump()
  }
  func resumeAll() {
    for i in jobs.indices where jobs[i].state == .paused { jobs[i].state = .queued }
    pump()
  }
  func retryFailed() {
    for i in jobs.indices { if case .failed = jobs[i].state { jobs[i].state = .queued } }
    pump()
  }
  func clearFailed() {
    jobs.removeAll { if case .failed = $0.state { true } else { false } }
    saveQueue()
  }

  @discardableResult
  func delete(_ ids: Set<String>) -> Int {
    var failed = Set<String>()
    for r in records where ids.contains(r.id) {
      let audio = folder.appendingPathComponent(r.file)
      do { try FileManager.default.removeItem(at: audio) }
      catch CocoaError.fileNoSuchFile { /* Already removed. */ }
      catch {
        failed.insert(r.id)
        continue
      }
      if let c = r.cover { try? FileManager.default.removeItem(at: folder.appendingPathComponent(c)) }
    }
    records.removeAll { ids.contains($0.id) && !failed.contains($0.id) }
    save()
    return failed.count
  }

  /// A newly liked song is saved automatically when the listener turned that on.
  func likedSong(_ song: Song) {
    guard prefs.bool(forKey: Self.autoLikedKey) else { return }
    enqueue([song])
  }
}

enum DownloadIssue: Error {
  case previewOnly, alreadySaved, incomplete, restricted
  var text: String {
    switch self {
    case .restricted: "未确认 QQ 音乐下载权限，请在线收听"
    case .previewOnly: "只能获取试听片段（需要会员或购买），未下载"
    case .alreadySaved: "已下载"
    case .incomplete: "下载文件不完整，请重试"
    }
  }
}

// MARK: Views

/// Download action for songs, used in menus and toolbars.
struct DownloadMenuItem: View {
  let songs: [Song]
  var compact = false
  @Environment(Player.self) private var player
  var body: some View {
    ForEach(MusicPlatform.allCases) { platform in
      let online = songs.filter { $0.platform == platform && $0.remote != nil }
      if !online.isEmpty && (platform == .cloud || DownloadCenter.qq.owner != "guest") {
        action(online, center:DownloadCenter.center(platform), mixed:online.count != songs.count)
      }
    }
  }
  @ViewBuilder private func action(_ online: [Song], center: DownloadCenter, mixed: Bool) -> some View {
    let missing = online.filter { !center.isDownloaded($0) }
    if !online.isEmpty {
      if missing.isEmpty {
        Label(online.count == 1 ? "已下载" : "已全部下载", systemImage: "arrow.down.circle.fill")
      } else {
        let prefix = mixed ? online[0].source + " · " : ""
        Button(prefix + (online.count == 1 ? "下载" : "下载 \(missing.count) 首"), systemImage: "arrow.down.circle") {
          let added = center.enqueue(missing)
          if added == 0 { player.show("没有新增下载，请查看下载任务"); return }
          if center.offlineOnly || !NetworkMonitor.shared.connected { player.show("已加入下载队列，等待网络恢复"); return }
          player.show(center.wifiOnly && NetworkMonitor.shared.expensive
                      ? "已加入下载队列，连接 Wi-Fi 后开始" : "已加入下载队列（\(added) 首）")
        }.accessibilityIdentifier("download")
      }
    }
  }
}

enum DownloadOrder: String, CaseIterable {
  case recent = "最近下载", largest = "文件大小", title = "歌曲名称", artist = "艺人"
  func results(_ records: [DownloadRecord], query: String) -> [DownloadRecord] {
    let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return records.filter {
      key.isEmpty || $0.track.title.localizedStandardContains(key) ||
        $0.track.artist.localizedStandardContains(key) || ($0.track.album?.localizedStandardContains(key) == true)
    }.sorted { first, second in
      switch self {
      case .recent: return first.date > second.date
      case .largest: return first.size > second.size
      case .title: return first.track.title.localizedStandardCompare(second.track.title) == .orderedAscending
      case .artist: return first.track.artist.localizedStandardCompare(second.track.artist) == .orderedAscending
      }
    }
  }
}

struct DownloadsView: View {
  @Environment(Player.self) private var player
  @State private var platform = MusicPlatform.cloud
  private var center: DownloadCenter { DownloadCenter.center(platform) }
  @State private var tab = 0
  @State private var query = ""
  @State private var editing = false
  @State private var picked = Set<String>()
  @State private var deletion = Set<String>()
  @State private var confirming = false
  @AppStorage("download.order") private var order = DownloadOrder.recent
  @AppStorage(DownloadCenter.wifiOnlyKey, store: .musicPreferences) private var wifiOnly = true
  @AppStorage(DownloadCenter.autoLikedKey, store: .musicPreferences) private var autoLiked = false

  private func bytes(_ records: [DownloadRecord]) -> String {
    ByteCountFormatter.string(fromByteCount: records.reduce(Int64(0)) { $0 + Int64($1.size) }, countStyle: .file)
  }

  private func confirm(_ ids: Set<String>) {
    deletion = ids
    confirming = !ids.isEmpty
  }

  private func reset() {
    editing = false
    picked = []
    deletion = []
    confirming = false
    query = ""
  }

  var body: some View {
    List {
      if DownloadCenter.qq.owner != "guest" {
        Picker("音乐平台", selection:$platform) {
          ForEach(MusicPlatform.allCases) { Text($0.displayName).tag($0) }
        }.pickerStyle(.segmented).disabled(editing)
      }
      if !NetworkMonitor.shared.connected || center.offlineOnly {
        Label("当前离线，可播放已下载的歌曲", systemImage: "wifi.slash").font(.footnote)
      }
      Picker("下载列表", selection: $tab) {
        Text("已下载 \(center.records.count)").tag(0)
        Text("任务 \(center.jobs.count)").tag(1)
      }.pickerStyle(.segmented).listRowBackground(Color.clear)
      if tab == 0 {
        downloaded
      } else if center.jobs.isEmpty {
        ContentUnavailableView("没有下载任务", systemImage: "checkmark.circle")
      } else {
        Section {
          ForEach(center.jobs) { job in JobRow(job: job, center: center) }
        } header: {
          Text("正在下载 \(center.active) 首 · 失败 \(failed) 首")
        } footer: {
          Text("网络恢复后自动继续，手动暂停的任务除外。重新打开应用时未完成的文件会重新下载。")
        }
      }
      if !editing {
        Section {
          Toggle("仅在 Wi-Fi 下下载", isOn: $wifiOnly).onChange(of: wifiOnly) { DownloadCenter.pumpAll() }
          Toggle("自动下载喜欢的歌曲", isOn: $autoLiked)
          NavigationLink("下载音质") { PlaybackPreferences() }
        } footer: {
          if platform == .qq {
            Text("仅保存 QQ 音乐允许免费下载的音质。付费、试听或未确认下载权限的歌曲不下载。")
          } else {
            Text("下载按账号保存在本机。清理播放缓存不会删除下载。只能试听的歌曲不会下载。")
          }
        }
      }
    }
    .environment(\.queueSource, "已下载")
    .navigationTitle("下载")
    .scrollDismissesKeyboard(.immediately)
    .onChange(of: platform) { tab = 0; reset() }
    .onChange(of: DownloadCenter.qq.owner) {
      if DownloadCenter.qq.owner == "guest" { platform = .cloud }
      reset()
    }
    .onChange(of: tab) { reset() }
    .onChange(of: center.owner) { reset() }
    .onChange(of: query) { picked = [] }
    .onChange(of: center.records.map(\.id)) {
      picked.formIntersection(center.records.map(\.id))
      if center.records.isEmpty { reset() }
    }
    .toolbar {
      if editing {
        Button("完成") { editing = false; picked = [] }
      } else {
        Menu("更多", systemImage: "ellipsis.circle") {
          if tab == 0 {
            Picker("排序", selection: $order) {
              ForEach(DownloadOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Button("批量选择", systemImage: "checklist") { editing = true }.disabled(center.records.isEmpty)
            Button("删除全部下载", systemImage: "trash", role: .destructive) {
              confirm(Set(center.records.map(\.id)))
            }.disabled(center.records.isEmpty || !query.isEmpty)
          } else {
            Button("全部暂停", systemImage: "pause.circle") { center.pauseAll() }.disabled(center.jobs.isEmpty)
            Button("继续已暂停任务", systemImage: "play.circle") { center.resumeAll() }
              .disabled(!center.jobs.contains { $0.state == .paused })
            Button("重试失败项", systemImage: "arrow.clockwise") { center.retryFailed() }.disabled(failed == 0)
            Button("清除失败项", systemImage: "xmark.circle") { center.clearFailed() }.disabled(failed == 0)
          }
        }.accessibilityIdentifier("downloadOptions")
      }
    }
    .safeAreaInset(edge: .bottom) {
      if editing {
        let selected = center.records.filter { picked.contains($0.id) }
        Button("删除 \(selected.count) 首 · " + bytes(selected), role: .destructive) { confirm(picked) }
          .disabled(selected.isEmpty).frame(maxWidth: .infinity).padding().background(.regularMaterial)
      }
    }
    .confirmationDialog("删除本机的 \(deletion.count) 首下载？", isPresented: $confirming, titleVisibility: .visible) {
      Button("删除下载", role: .destructive) {
        let failures = center.delete(deletion)
        if failures > 0 { player.show("\(failures) 首未能删除，请重试") }
        reset()
      }
    } message: {
      Text("音频占用 " + bytes(center.records.filter { deletion.contains($0.id) }) + "。歌单和喜欢记录会保留。")
    }
  }

  private var failed: Int {
    center.jobs.filter { if case .failed = $0.state { true } else { false } }.count
  }

  @ViewBuilder private var downloaded: some View {
    if center.records.isEmpty {
      ContentUnavailableView("还没有下载的歌曲", systemImage: "arrow.down.circle",
                             description: Text("在歌曲、专辑或歌单的菜单中选择「下载」。"))
    } else {
      let results = order.results(center.records, query: query)
      HStack {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField("歌曲、艺人或专辑", text: $query).autocorrectionDisabled()
        if !query.isEmpty {
          Button("清除", systemImage: "xmark.circle.fill") { query = "" }.labelStyle(.iconOnly)
        }
      }
      if results.isEmpty {
        ContentUnavailableView.search(text: query)
      } else {
        DownloadRows(records: results, editing: editing, picked: $picked, remove: confirm)
          .id(order.rawValue + query)
      }
    }
  }
}

private struct DownloadRows: View {
  let records: [DownloadRecord]
  let editing: Bool
  @Binding var picked: Set<String>
  let remove: (Set<String>) -> Void
  @State private var songs: [Song] = []
  var body: some View {
    Section {
      if !editing { PlayAllBar(songs: songs) }
      ForEach(songs) { song in
        if let r = song.remote.flatMap({ DownloadCenter.center($0.id.platform).record(for: $0.id) }) {
          let size = ByteCountFormatter.string(fromByteCount: Int64(r.size), countStyle: .file)
          if editing {
            Button {
              if !picked.insert(r.id).inserted { picked.remove(r.id) }
            } label: {
              HStack(spacing: 12) {
                Image(systemName: picked.contains(r.id) ? "checkmark.circle.fill" : "circle")
                  .foregroundStyle(picked.contains(r.id) ? Color.pink : .secondary)
                VStack(alignment: .leading) {
                  Text(song.title)
                  Text(song.artist).font(.caption).foregroundStyle(.secondary)
                }.lineLimit(1)
                Spacer()
                Text(size).font(.caption.monospacedDigit())
              }.contentShape(Rectangle())
            }.buttonStyle(.plain)
          } else {
            let detail = [song.artist, r.level.map(QualityLevel.label), size].compactMap { $0 }.joined(separator: " · ")
            SongRow(song: song, queue: songs, detail: detail)
              .swipeActions(allowsFullSwipe: false) { Button("删除") { remove([r.id]) }.tint(.red) }
          }
        }
      }
    } header: {
      HStack {
        Text("\(records.count) 首 · " + ByteCountFormatter.string(fromByteCount: records.reduce(0) { $0 + Int64($1.size) }, countStyle: .file))
        Spacer()
        if editing {
          Button(picked.count == records.count ? "取消全选" : "全选") {
            picked = picked.count == records.count ? [] : Set(records.map(\.id))
          }
        }
      }
    }
    .onChange(of: records.map(\.id), initial: true) { songs = OnlineCatalog.shared.songs(for: records.map(\.track)) }
  }
}

private struct JobRow: View {
  let job: DownloadJob
  let center: DownloadCenter
  var body: some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        Text(job.track.title).font(.body.weight(.medium)).lineLimit(1)
        switch job.state {
        case .queued: Text("等待中").font(.caption).foregroundStyle(.secondary)
        case .waitingForNetwork: Text(center.offlineOnly ? "等待账号恢复" : "等待网络连接").font(.caption).foregroundStyle(.secondary)
        case .waitingForWiFi: Text("等待 Wi-Fi").font(.caption).foregroundStyle(.secondary)
        case .paused: Text("已暂停").font(.caption).foregroundStyle(.secondary)
        case .failed(let why): Text(why).font(.caption).foregroundStyle(.red).lineLimit(2)
        case .running(let p):
          HStack {
            ProgressView(value: p).tint(.pink)
            Text(p, format: .percent.precision(.fractionLength(0))).font(.caption.monospacedDigit())
          }
        }
      }
      Spacer()
      switch job.state {
      case .running, .queued, .waitingForWiFi, .waitingForNetwork:
        Button("暂停", systemImage: "pause.circle") { center.pause(job.id) }.labelStyle(.iconOnly)
      case .paused, .failed:
        Button("继续", systemImage: "arrow.clockwise.circle") { center.resume(job.id) }.labelStyle(.iconOnly)
      }
      Button("取消", systemImage: "xmark.circle") { center.cancel(job.id) }.labelStyle(.iconOnly)
        .foregroundStyle(.secondary)
    }.buttonStyle(.borderless).font(.title3)
  }
}

// MARK: Cloud disk (read-only)

private extension KeyedDecodingContainer {
  func diskNumber(_ key: Key) -> Int64? {
    if let n = try? decode(Int64.self, forKey: key) { return n }
    guard let text = try? decode(String.self, forKey: key) else { return nil }
    return Int64(text)
  }
  func diskText(_ key: Key) -> String? {
    guard let s = try? decode(String.self, forKey: key).trimmingCharacters(in: .whitespacesAndNewlines),
          !s.isEmpty else { return nil }
    return s
  }
}

struct CloudDiskPage: Sendable, Decodable {
  let tracks: [MusicTrack]
  let used: Int64
  let capacity: Int64
  let count: Int
  let rawCount: Int
  let hasMore: Bool?

  private enum Keys: String, CodingKey { case data, count, size, maxSize, hasMore }
  private struct Row: Decodable {
    let track: MusicTrack?
    private enum Fields: String, CodingKey {
      case simpleSong, songId, songName, fileName, artist, album, id, name, dt
    }
    init(from decoder: Decoder) throws {
      guard let c = try? decoder.container(keyedBy: Fields.self) else { track = nil; return }
      let simple = try? c.decode(CloudSong.self, forKey: .simpleSong)
      let info = try? c.nestedContainer(keyedBy: Fields.self, forKey: .simpleSong)
      let innerID = info?.diskNumber(.id) ?? 0
      guard let id = innerID > 0 ? innerID : c.diskNumber(.songId), id > 0 else { track = nil; return }
      let name = info?.diskText(.name) ?? c.diskText(.songName) ?? c.diskText(.fileName)
      guard let name else { track = nil; return }
      let original = simple?.track
      if let original, simple?.id == id, original.title == name, !original.artist.isEmpty {
        track = original
        return
      }
      var item = MusicTrack(id: TrackID(platform: .cloud, origin: .online, rawID: String(id)),
        title: name, artist: c.diskText(.artist) ?? "未知艺人", album: original?.album ?? c.diskText(.album),
        artwork: original?.artwork, durationMS: original?.durationMS ?? info?.diskNumber(.dt).flatMap(Int.init(exactly:)), isrc: nil)
      item.albumID = original?.albumID
      item.fee = original?.fee
      track = simple?.privilege?.apply(item) ?? item
    }
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: Keys.self)
    let rows = try c.decode([Row].self, forKey: .data)
    rawCount = rows.count
    tracks = rows.compactMap(\.track)
    used = max(0, c.diskNumber(.size) ?? 0)
    capacity = max(0, c.diskNumber(.maxSize) ?? 0)
    count = c.diskNumber(.count).flatMap(Int.init(exactly:)) ?? rawCount
    if let flag = try? c.decode(Bool.self, forKey: .hasMore) { hasMore = flag }
    else if let flag = c.diskNumber(.hasMore) { hasMore = flag != 0 }
    else { hasMore = c.diskText(.hasMore).flatMap(Bool.init) }
  }
}

extension CloudService {
  func cloudDisk(offset: Int, limit: Int = 30) async throws -> CloudDiskPage {
    try await fetch(CloudDiskPage.self, "/api/v1/cloud/get", ["limit": limit, "offset": offset], needsLogin: true)
  }
}

struct CloudDiskView: View {
  @Environment(CloudConnection.self) private var cloud
  var body: some View {
    Group {
      if let user = cloud.account?.userID {
        DiskContents(owner: user).id(user)
      } else {
        CloudSignInPrompt(message: "登录后查看你上传到网易云音乐云盘的歌曲。")
      }
    }.navigationTitle("音乐云盘")
  }
}

@MainActor @Observable final class DiskPages {
  private(set) var pager = Pager<MusicTrack>()
  private(set) var songs = [Song]()
  private(set) var skipped = 0
  private(set) var summary: CloudDiskPage?
  private(set) var loading = false
  private(set) var failure: String?
  private(set) var retryRefresh = false
  private var generation = 0

  func load(refresh: Bool = false, fetch: (Int) async throws -> CloudDiskPage) async {
    guard refresh || (!loading && pager.more) else { return }
    generation += 1
    let token = generation
    loading = true
    failure = nil
    defer { if generation == token { loading = false } }
    do {
      let offset = refresh ? 0 : pager.cursor
      let page = try await fetch(offset)
      guard token == generation, !Task.isCancelled else { return }
      if refresh {
        pager = Pager()
        skipped = 0
        songs = []
      }
      skipped += page.rawCount - page.tracks.count
      let more = page.hasMore ?? (offset + page.rawCount < page.count)
      let added = pager.absorb(page.tracks, serverHasMore: more, rawCount: page.rawCount)
      songs += OnlineCatalog.shared.songs(for: Array(pager.items.suffix(added)))
      summary = page
    } catch {
      guard token == generation, !Task.isCancelled, !(error is CancellationError) else { return }
      retryRefresh = refresh
      failure = StreamDeck.describe(error)
    }
  }
}

private struct DiskContents: View {
  let owner: String
  @Environment(CloudConnection.self) private var cloud
  @State private var pages = DiskPages()
  @State private var query = ""
  @State private var order = Order.original
  private enum Order: String, CaseIterable { case original = "云盘顺序", title = "歌名", artist = "艺人" }

  private var visible: [Song] {
    let result = LibrarySongs.match(pages.songs, query: query)
    switch order {
    case .original: return result
    case .title: return result.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    case .artist: return result.sorted { $0.artist.localizedStandardCompare($1.artist) == .orderedAscending }
    }
  }

  var body: some View {
    let songs = visible
    List {
      if let info = pages.summary {
        VStack(alignment: .leading, spacing: 6) {
          if info.capacity > 0 {
            ProgressView(value: Double(min(info.used, info.capacity)), total: Double(info.capacity)).tint(.pink)
            Text("已用 \(bytes(info.used)) / \(bytes(info.capacity))")
          }
          Text("已加载 \(pages.pager.cursor) / \(max(info.count, pages.pager.cursor)) 个文件 · \(songs.count) 首歌曲")
          if pages.skipped > 0 { Text("有 \(pages.skipped) 个文件缺少可用的歌曲信息") }
        }.font(.footnote).foregroundStyle(.secondary)
      }
      if !songs.isEmpty { PlayAllBar(songs: songs) }
      ForEach(songs) { SongRow(song: $0, queue: songs) }
      if let failure = pages.failure {
        Button("加载失败：\(failure)，轻点重试") {
          Task { await load(refresh: pages.retryRefresh) }
        }.font(.footnote)
      } else if pages.pager.more {
        if pages.summary != nil && (!query.isEmpty || order != .original) {
          if songs.isEmpty { Text("已加载的歌曲中没有匹配项").foregroundStyle(.secondary) }
          Button(pages.loading ? "加载中…" : "继续加载云盘歌曲") { Task { await load() } }
            .disabled(pages.loading)
        } else {
          ProgressView().frame(maxWidth: .infinity).task(id: pages.pager.cursor) { await load() }
        }
      } else if songs.isEmpty && !pages.songs.isEmpty {
        ContentUnavailableView.search(text: query)
      } else if pages.songs.isEmpty && pages.skipped == 0 {
        ContentUnavailableView("云盘为空", systemImage: "icloud", description: Text("上传歌曲需要在网易云音乐电脑客户端中进行。"))
      }
    }
    .environment(\.queueSource, "音乐云盘")
    .refreshable { await load(refresh: true) }
    .searchable(text: $query, prompt: "搜索已加载的歌曲、艺人或专辑")
    .toolbar {
      Menu {
        Picker("排序", selection: $order) {
          ForEach(Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
      } label: { Label("排序", systemImage: "arrow.up.arrow.down") }
    }
  }

  private func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
  private func load(refresh: Bool = false) async {
    await pages.load(refresh: refresh) { offset in
      guard owner == cloud.account?.userID else { throw CancellationError() }
      let page = try await cloud.service.cloudDisk(offset: offset)
      guard owner == cloud.account?.userID else { throw CancellationError() }
      return page
    }
  }
}
