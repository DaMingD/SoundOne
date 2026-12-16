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
  var id: String { track.id.rawID }
}

struct DownloadJob: Identifiable, Equatable, Sendable {
  enum State: Equatable, Sendable {
    case queued
    /// Waiting for Wi-Fi because downloads are limited to it.
    case waitingForWiFi
    case running(Double)
    case paused
    case failed(String)
  }
  let track: MusicTrack
  var state: State
  var resumeData: Data?
  var id: String { track.id.rawID }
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
    if status != 200 {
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
  static let shared = DownloadCenter()
  static let wifiOnlyKey = "download.wifiOnly"
  static let autoLikedKey = "download.autoLiked"

  private(set) var records: [DownloadRecord] = []
  private(set) var jobs: [DownloadJob] = []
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
  func use(account: String?) {
    let name = Self.folderName(for: account)
    guard name != owner else { return }
    for task in running.values { task.cancel() }
    running = [:]
    taskOwner = [:]
    jobs = []
    generation += 1
    owner = name
    load()
  }

  private func load() {
    guard let data = try? Data(contentsOf: index) else {
      records = []
      return
    }
    do {
      let saved = try JSONDecoder().decode([DownloadRecord].self, from: data)
      // Drop entries whose audio file has gone (removed by the system or by hand).
      records = saved.filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.file).path) }
    } catch {
      records = []
    }
  }

  private func save() {
    let snapshot = records
    let target = index
    let dir = folder
    Task.detached(priority: .utility) {
      do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: target, options: .atomic)
      } catch {
        NSLog("download index save failed: \(error.localizedDescription)")
      }
    }
  }

  // MARK: Queries

  func record(for id: TrackID) -> DownloadRecord? { records.first { $0.id == id.rawID } }
  func isDownloaded(_ song: Song) -> Bool { song.remote.map { record(for: $0.id) != nil } ?? false }
  func job(for song: Song) -> DownloadJob? { song.remote.flatMap { t in jobs.first { $0.id == t.id.rawID } } }

  /// The downloaded file for a song of the current account, ready to play offline.
  func localResource(for id: TrackID) -> PlaybackResource? {
    guard let r = record(for: id) else { return nil }
    let url = folder.appendingPathComponent(r.file)
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    return PlaybackResource(
      url: url, quality: CloudSongURL.quality(r.level), expiresAt: nil, isPreview: false, level: r.level,
      format: r.format, size: r.size, isLocal: true)
  }

  func coverURL(for id: TrackID) -> URL? {
    record(for: id)?.cover.map { folder.appendingPathComponent($0) }
  }

  // MARK: Queue

  var wifiOnly: Bool { prefs.object(forKey: Self.wifiOnlyKey) as? Bool ?? true }
  private var blockedByNetwork: Bool { wifiOnly && NetworkMonitor.shared.expensive }

  /// Queues songs that are not saved or queued yet. Returns how many were added.
  @discardableResult
  func enqueue(_ songs: [Song]) -> Int {
    var added = 0
    for song in songs {
      guard let track = song.remote, record(for: track.id) == nil, !jobs.contains(where: { $0.id == track.id.rawID })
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
    for i in jobs.indices {
      if blockedByNetwork, jobs[i].state == .queued { jobs[i].state = .waitingForWiFi }
      if !blockedByNetwork, jobs[i].state == .waitingForWiFi { jobs[i].state = .queued }
    }
    while active < Self.concurrent, let i = jobs.firstIndex(where: { $0.state == .queued }) {
      start(i)
    }
  }

  private func start(_ i: Int) {
    let job = jobs[i]
    jobs[i].state = .running(0)
    let ticket = generation
    if let data = job.resumeData {
      let task = session.downloadTask(withResumeData: data)
      jobs[i].resumeData = nil
      begin(task, for: job.id)
      return
    }
    Task {
      do {
        guard let resolve else { throw ServiceError.unavailable }
        let resource = try await resolve(job.track.id)
        guard ticket == generation, let at = index(of: job.id), case .running = jobs[at].state else { return }
        if resource.isPreview { throw DownloadIssue.previewOnly }
        if resource.isLocal { throw DownloadIssue.alreadySaved }
        pending[job.id] = resource
        begin(session.downloadTask(with: resource.url), for: job.id)
      } catch {
        guard ticket == generation else { return }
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
        fail(id, error)
      }
    }
    pump()
  }

  /// Files a finished download under the current account and records it.
  @discardableResult
  func adopt(_ temp: URL, track: MusicTrack, resource: PlaybackResource?) throws -> DownloadRecord {
    let ext = resource?.format?.lowercased() == "flac" ? "flac" : (resource?.url.pathExtension.isEmpty == false ? resource!.url.pathExtension : "mp3")
    let name = track.id.rawID + "." + ext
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
        let name = record.id + ".jpg"
        if (try? data.write(to: dir.appendingPathComponent(name), options: .atomic)) != nil { updated.cover = name }
      }
      guard ticket == generation, let i = records.firstIndex(where: { $0.id == record.id }) else { return }
      records[i] = updated
      save()
    }
  }

  private func fail(_ id: String, _ error: Error) {
    pending[id] = nil
    running[id] = nil
    guard let i = index(of: id) else { return }
    jobs[i].state = .failed((error as? DownloadIssue)?.text ?? StreamDeck.describe(error))
    pump()
  }

  func pause(_ id: String) {
    guard let i = index(of: id) else { return }
    if case .running = jobs[i].state, let task = running[id] {
      jobs[i].state = .paused
      task.cancel { [weak self] data in
        Task { @MainActor in
          guard let self, let i = self.index(of: id) else { return }
          self.jobs[i].resumeData = data
        }
      }
      running[id] = nil
    } else if jobs[i].state == .queued || jobs[i].state == .waitingForWiFi {
      jobs[i].state = .paused
    }
    pump()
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
    running.removeValue(forKey: id)?.cancel()
    pending[id] = nil
    jobs.removeAll { $0.id == id }
    pump()
  }

  func pauseAll() { for job in jobs { pause(job.id) } }
  func resumeAll() { for job in jobs { resume(job.id) } }
  func retryFailed() {
    for i in jobs.indices { if case .failed = jobs[i].state { jobs[i].state = .queued } }
    pump()
  }
  func clearFailed() { jobs.removeAll { if case .failed = $0.state { true } else { false } } }

  func delete(_ ids: Set<String>) {
    for r in records where ids.contains(r.id) {
      try? FileManager.default.removeItem(at: folder.appendingPathComponent(r.file))
      if let c = r.cover { try? FileManager.default.removeItem(at: folder.appendingPathComponent(c)) }
    }
    records.removeAll { ids.contains($0.id) }
    save()
  }

  /// A newly liked song is saved automatically when the listener turned that on.
  func likedSong(_ song: Song) {
    guard prefs.bool(forKey: Self.autoLikedKey) else { return }
    enqueue([song])
  }
}

enum DownloadIssue: Error {
  case previewOnly, alreadySaved
  var text: String {
    switch self {
    case .previewOnly: "只能获取试听片段（需要会员或购买），未下载"
    case .alreadySaved: "已下载"
    }
  }
}

// MARK: Views

/// Download action for songs, used in menus and toolbars.
struct DownloadMenuItem: View {
  let songs: [Song]
  var compact = false
  @Environment(Player.self) private var player
  private var center: DownloadCenter { .shared }
  var body: some View {
    let online = songs.filter { $0.remote != nil }
    let missing = online.filter { !center.isDownloaded($0) }
    if !online.isEmpty {
      if missing.isEmpty {
        Label(online.count == 1 ? "已下载" : "已全部下载", systemImage: "arrow.down.circle.fill")
      } else {
        Button(online.count == 1 ? "下载" : "下载 \(missing.count) 首", systemImage: "arrow.down.circle") {
          let added = center.enqueue(missing)
          player.show(center.wifiOnly && NetworkMonitor.shared.expensive
                      ? "已加入下载队列，连接 Wi-Fi 后开始" : "已加入下载队列（\(added) 首）")
        }.accessibilityIdentifier("download")
      }
    }
  }
}

struct DownloadsView: View {
  @Environment(Player.self) private var player
  @State private var center = DownloadCenter.shared
  @State private var tab = 0
  @State private var confirmAll = false
  @AppStorage(DownloadCenter.wifiOnlyKey, store: .musicPreferences) private var wifiOnly = true
  @AppStorage(DownloadCenter.autoLikedKey, store: .musicPreferences) private var autoLiked = false
  var body: some View {
    let songs = OnlineCatalog.shared.songs(for: center.records.map(\.track))
    List {
      if !NetworkMonitor.shared.connected {
        Label("当前离线，可播放已下载的歌曲", systemImage: "wifi.slash").font(.footnote)
      }
      Picker("", selection: $tab) {
        Text("已下载 \(center.records.count)").tag(0)
        Text("下载中 \(center.jobs.count)").tag(1)
      }.pickerStyle(.segmented).listRowBackground(Color.clear)
      if tab == 0 {
        if songs.isEmpty {
          ContentUnavailableView("还没有下载的歌曲", systemImage: "arrow.down.circle",
                                 description: Text("在歌曲、专辑或歌单的菜单中选择「下载」。"))
        } else {
          Section {
            PlayAllBar(songs: songs)
            ForEach(songs) { song in
              SongRow(song: song, queue: songs, detail: detail(song))
                .swipeActions { Button("删除", role: .destructive) { remove(song) } }
            }
          } header: {
            Text("\(songs.count) 首 · " + ByteCountFormatter.string(fromByteCount: Int64(center.totalBytes), countStyle: .file))
          }
        }
      } else {
        if center.jobs.isEmpty {
          ContentUnavailableView("没有正在进行的下载", systemImage: "checkmark.circle")
        }
        ForEach(center.jobs) { job in JobRow(job: job, center: center) }
      }
      Section {
        Toggle("仅在 Wi-Fi 下下载", isOn: $wifiOnly).onChange(of: wifiOnly) { center.pump() }
        Toggle("自动下载喜欢的歌曲", isOn: $autoLiked)
        NavigationLink("下载音质") { PlaybackPreferences() }
      } footer: {
        Text("下载只保存在本机，并按账号分开存放：切换账号后只显示该账号的下载。只能试听的歌曲不会下载。")
      }
    }
    .environment(\.queueSource, "已下载")
    .navigationTitle("下载")
    .toolbar {
      Menu("更多", systemImage: "ellipsis.circle") {
        Button("全部暂停", systemImage: "pause.circle") { center.pauseAll() }
        Button("全部继续", systemImage: "play.circle") { center.resumeAll() }
        Button("重试失败项", systemImage: "arrow.clockwise") { center.retryFailed() }
        Button("清除失败项", systemImage: "xmark.circle") { center.clearFailed() }
        Button("删除全部下载", systemImage: "trash", role: .destructive) { confirmAll = true }
          .disabled(center.records.isEmpty)
      }
    }
    .confirmationDialog("删除全部 \(center.records.count) 首已下载歌曲？", isPresented: $confirmAll) {
      Button("删除全部", role: .destructive) { center.delete(Set(center.records.map(\.id))) }
    }
  }
  private func detail(_ song: Song) -> String? {
    guard let r = song.remote.flatMap({ center.record(for: $0.id) }) else { return nil }
    return [r.level.map(QualityLevel.label), ByteCountFormatter.string(fromByteCount: Int64(r.size), countStyle: .file)]
      .compactMap { $0 }.joined(separator: " · ")
  }
  private func remove(_ song: Song) {
    guard let id = song.remote?.id.rawID else { return }
    center.delete([id])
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
        case .waitingForWiFi: Text("等待 Wi-Fi").font(.caption).foregroundStyle(.secondary)
        case .paused: Text("已暂停").font(.caption).foregroundStyle(.secondary)
        case .failed(let why): Text(why).font(.caption).foregroundStyle(.red).lineLimit(2)
        case .running(let p): ProgressView(value: p).tint(.pink)
        }
      }
      Spacer()
      switch job.state {
      case .running, .queued, .waitingForWiFi:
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
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @State private var pager = Pager<MusicTrack>()
  @State private var skipped = 0
  @State private var used: Int64 = 0
  @State private var capacity: Int64 = 0
  @State private var count = 0
  @State private var loading = false
  @State private var failure: String?
  var body: some View {
    let songs = OnlineCatalog.shared.songs(for: pager.items)
    List {
      if cloud.account == nil {
        CloudSignInPrompt(message: "登录后查看你上传到网易云音乐云盘的歌曲。")
      } else {
        if capacity > 0 {
          VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: Double(used), total: Double(capacity)).tint(.pink)
            Text("已用 \(bytes(used)) / \(bytes(capacity)) · \(count) 首").font(.footnote).foregroundStyle(.secondary)
          }
        }
        if skipped > 0 {
          Text("有 \(skipped) 个文件缺少可用的歌曲信息").font(.footnote).foregroundStyle(.secondary)
        }
        if !songs.isEmpty { PlayAllBar(songs: songs) }
        ForEach(songs) { SongRow(song: $0, queue: songs) }
        if let failure {
          Button("加载失败：\(failure)，轻点重试") { self.failure = nil; load() }.font(.footnote)
        } else if pager.more {
          ProgressView().frame(maxWidth: .infinity).id(pager.cursor).onAppear { load() }
        } else if songs.isEmpty && skipped == 0 {
          ContentUnavailableView("云盘为空", systemImage: "icloud", description: Text("上传歌曲需要在网易云音乐电脑客户端中进行。"))
        }
      }
    }
    .environment(\.queueSource, "音乐云盘")
    .navigationTitle("音乐云盘")
  }
  private func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
  private func load() {
    guard !loading, pager.more else { return }
    loading = true
    let offset = pager.cursor
    Task {
      defer { loading = false }
      do {
        let page = try await player.cloud.service.cloudDisk(offset: offset)
        skipped += page.rawCount - page.tracks.count
        let more = page.hasMore ?? (offset + page.rawCount < page.count)
        pager.absorb(page.tracks, serverHasMore: more, rawCount: page.rawCount)
        used = page.used
        capacity = page.capacity
        count = page.count
      } catch {
        failure = StreamDeck.describe(error)
      }
    }
  }
}
