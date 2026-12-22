import Foundation
import AVFoundation
import SwiftUI

// WebKit callbacks can arrive after timeout or cancellation. Only one completion wins.
@MainActor final class CloudDeadline<Value> {
  private var continuation: CheckedContinuation<Value, Error>?
  private var work: Task<Void, Never>?
  private var timer: Task<Void, Never>?

  private func finish(_ result: Result<Value, Error>) {
    guard let continuation else { return }
    self.continuation = nil
    timer?.cancel()
    work?.cancel()
    continuation.resume(with: result)
  }

  static func run(_ duration: Duration, operation: @escaping @MainActor () async throws -> Value) async throws -> Value {
    let gate = CloudDeadline()
    let value = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        gate.continuation = continuation
        gate.work = Task {
          do {
            try Task.checkCancellation()
            gate.finish(.success(try await operation()))
          } catch { gate.finish(.failure(error)) }
        }
        gate.timer = Task {
          do { try await Task.sleep(for: duration) } catch { return }
          gate.finish(.failure(URLError(.timedOut)))
        }
      }
    } onCancel: {
      Task { @MainActor in gate.finish(.failure(CancellationError())) }
    }
    try Task.checkCancellation()
    return value
  }
}

// MARK: Classification

/// What kind of problem a playback step ran into. Shown in diagnostics and decides what the
/// player does next.
enum PlaybackCategory: String, Codable, Sendable, CaseIterable {
  case observation, noOutput, muted, storage, audio, interrupted, route, reset, stalled
  case ok, cached, merged, local, network, login, quality, server, refused, unavailable, cancelled
  var label: String {
    switch self {
    case .observation: "播放采样"
    case .noOutput: "无输出路由"
    case .muted: "音量为零或静音"
    case .storage: "缓存失败"
    case .audio: "音频会话失败"
    case .interrupted: "音频中断"
    case .route: "输出切换"
    case .reset: "媒体服务重置"
    case .stalled: "播放停滞"
    case .ok: "成功"
    case .cached: "复用链接"
    case .merged: "合并请求"
    case .local: "本地文件"
    case .network: "网络"
    case .login: "登录"
    case .quality: "音质/权益"
    case .server: "服务端"
    case .refused: "平台拒绝"
    case .unavailable: "不可播放"
    case .cancelled: "已取消"
    }
  }
}

enum PlaybackStage: String, Codable, Sendable {
  case cache = "首页缓存"
  case restore = "恢复登录", daily = "每日推荐", picks = "推荐歌单", charts = "排行榜"
  case likes = "我喜欢", lists = "个人歌单", profile = "账号资料", library = "资料库"
  case session = "音频会话"
  case resolve = "取链接"
  case load = "加载音频"
  case play = "播放"
}

/// Errors the resolver raises itself, without a network request.
enum PlaybackIssue: Error, LocalizedError, Equatable {
  /// NetEase refused recently (-460…-462); requests pause until `until`.
  case cooldown(code: Int, until: Date)
  /// The song's own metadata says it cannot be played (no copyright etc.).
  case unplayable(String)
  var errorDescription: String? {
    switch self {
    case .cooldown(let code, let until):
      let seconds = max(1, Int(until.timeIntervalSinceNow.rounded(.up)))
      return "网易云暂时拒绝了取音源请求（\(code)），已暂停自动请求，约 \(seconds) 秒后可再试。"
    case .unplayable(let why): return "这首歌暂时无法播放：\(why)"
    }
  }
}

enum PlaybackErrors {
  static let networkCodes: Set<Int> = [
    NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut,
    NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed,
    NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff,
  ]
  static let refusalCodes = -462 ... -460

  /// Category and platform code (if any) of an error. Never looks at URLs or session values.
  static func classify(_ error: Error) -> (PlaybackCategory, Int?) {
    if error is CancellationError { return (.cancelled, nil) }
    switch error {
    case PlaybackIssue.cooldown(let code, _): return (.refused, code)
    case PlaybackIssue.unplayable: return (.unavailable, nil)
    case LoginIssue.server(let code) where refusalCodes.contains(code) || code == 429: return (.refused, code)
    case LoginIssue.server(let code) where code == 301 || code == 401: return (.login, code)
    case LoginIssue.server(let code) where code == -10 || code == 404: return (.unavailable, code)
    case LoginIssue.server(let code): return (.server, code)
    // An HTTP status is an answer from the server, never a sign of being offline.
    case LoginIssue.http(let status) where status == 401: return (.login, status)
    case LoginIssue.http(let status) where status == 429: return (.refused, status)
    case LoginIssue.http(let status): return (.server, status)
    case LoginIssue.malformed, LoginIssue.notReady: return (.server, nil)
    case QQCatalog.PlaybackFailure.loginRequired: return (.login, nil)
    case QQCatalog.PlaybackFailure.restricted: return (.unavailable, nil)
    case QQCatalog.Failure.rejected(let code): return (.server, code)
    case ServiceError.invalidSession: return (.login, 301)
    case ServiceError.unavailable: return (.unavailable, nil)
    case CloudError.noAudio: return (.unavailable, nil)
    case DownloadIssue.previewOnly: return (.quality, nil)
    default: break
    }
    let ns = error as NSError
    if ns.domain == NSURLErrorDomain {
      if ns.code == NSURLErrorCancelled { return (.cancelled, ns.code) }
      if networkCodes.contains(ns.code) { return (.network, ns.code) }
      if ns.code == NSURLErrorUserAuthenticationRequired { return (.login, ns.code) }
      // Bad responses, TLS and similar are not connectivity problems.
      return (.server, ns.code)
    }
    if let inner = ns.userInfo[NSUnderlyingErrorKey] as? NSError, inner.domain == NSURLErrorDomain {
      return classify(inner)
    }
    if ns.domain == "AVFoundationErrorDomain" { return (.server, ns.code) }
    return (.server, ns.code)
  }

  static func message(_ error: Error) -> String {
    let (kind, code) = classify(error)
    let reason: String
    switch kind {
    case .login: reason = "网易云登录已失效，请重新登录"
    case .refused: reason = "网易云暂时拒绝请求，请稍后再试"
    case .network: reason = code == NSURLErrorTimedOut ? "连接超时" : "网络连接异常"
    case .cancelled: reason = "请求已取消"
    default:
      if code == 403 { reason = "网易云拒绝访问" }
      else { reason = error is DecodingError ? "数据格式异常" : "网易云服务响应异常" }
    }
    return reason + (code.map { "（\($0)）" } ?? "")
  }

  /// Only short network trouble is worth trying again automatically.
  static func isTransient(_ error: Error) -> Bool {
    let ns = error as NSError
    guard ns.domain == NSURLErrorDomain else {
      if case LoginIssue.http(let s) = error { return s == 502 || s == 503 || s == 504 }
      return false
    }
    return [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost,
            NSURLErrorDNSLookupFailed, NSURLErrorCannotFindHost].contains(ns.code)
  }
}

// MARK: Diagnostics

/// A moving media clock says nothing about audibility. Keep route, volume and transport independent.
struct AudioSample: Codable, Equatable, Sendable {
  enum Motion: String, Codable { case paused, resolving, seeking, buffering, advancing, stationary, ended }
  enum Output: String, Codable {
    case none, speaker, receiver, headphones, bluetooth, airplay, car, usb, other
    init(_ port: AVAudioSession.Port?) {
      switch port {
      case nil: self = .none
      case .builtInSpeaker: self = .speaker
      case .builtInReceiver: self = .receiver
      case .headphones: self = .headphones
      case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE: self = .bluetooth
      case .airPlay: self = .airplay
      case .carAudio: self = .car
      case .usbAudio: self = .usb
      default: self = .other
      }
    }
  }
  enum Format: String, Codable { case mp3, flac, wav, aac, m4a, alac, other, unknown }
  enum Phase: String, Codable { case foreground, background }
  enum Session: String, Codable { case unknown, activated, failed, interrupted, lost, reset }
  enum Volume: String, Codable { case systemZero, playerZero, nonzero }
  enum Quality: String, Codable { case unknown, standard, higher, exhigh, lossless, hires, jyeffect, sky, jymaster }
  let motion: Motion
  let output: Output
  let volume: Volume
  let session: Session
  let network: NetworkMonitor.Link
  let phase: Phase
  let quality: Quality
  let format: Format

  var category: PlaybackCategory {
    if output == .none { return .noOutput }
    if volume != .nonzero { return .muted }
    return .observation
  }

  var line: String {
    [motion.rawValue, session.rawValue, network.rawValue, output.rawValue, volume.rawValue,
     phase.rawValue, quality.rawValue, format.rawValue].joined(separator: " · ")
  }
}

/// One playback step, with nothing sensitive: no links, cookies or account values.
struct PlaybackEvent: Identifiable, Equatable, Sendable {
  let id: Int
  let date: Date
  let stage: PlaybackStage
  let category: PlaybackCategory
  let code: Int?
  /// Network requests made for this step (0 when served from cache, merged or refused locally).
  let requests: Int
  let level: String?
  let sample: AudioSample?
  var line: String {
    let time = date.formatted(date: .abbreviated, time: .standard)
    let parts = [time, stage.rawValue, category.label, code.map { "码 \($0)" },
                 "请求 \(requests) 次", level.map { "音质 \($0)" }, sample?.line]
    return parts.compactMap { $0 }.joined(separator: " · ")
  }
}

@MainActor @Observable final class PlaybackDiagnostics {
  static let shared = PlaybackDiagnostics(store: .musicPreferences)
  private let store: UserDefaults?
  private let key = "diagnostics.v1"
  // Whitelist fields at the persistence boundary. Never serialize raw errors or free text.
  private struct Entry: Codable {
    let date: Date
    let stage: PlaybackStage
    let category: PlaybackCategory
    let code: Int?
    let requests: Int
    var sample: AudioSample?
    var quality: AudioSample.Quality?
  }

  init(store: UserDefaults? = nil) {
    self.store = store
    guard let data = store?.data(forKey: key),
          let saved = try? JSONDecoder().decode([Entry].self, from: data) else { return }
    for item in saved.prefix(Self.keep).reversed() {
      append(item)
    }
  }
  private(set) var events: [PlaybackEvent] = []
  private(set) var counts: [PlaybackCategory: Int] = [:]
  /// Real network requests for audio links.
  private(set) var requests = 0
  static let keep = 200
  private var next = 0

  func record(song: String, stage: PlaybackStage, _ category: PlaybackCategory, code: Int? = nil,
              requests: Int = 0, level: String? = nil, note: String = "", sample: AudioSample? = nil) {
    append(Entry(date: .now, stage: stage, category: category, code: code, requests: requests,
                 sample: sample, quality: level.flatMap(AudioSample.Quality.init(rawValue:))))
    if let store {
      let saved = events.map { Entry(date: $0.date, stage: $0.stage, category: $0.category, code: $0.code,
                                    requests: $0.requests, sample: $0.sample,
                                    quality: $0.level.flatMap(AudioSample.Quality.init(rawValue:))) }
      if let data = try? JSONEncoder().encode(saved) { store.set(data, forKey: key) }
    }
  }

  private func append(_ item: Entry) {
    next += 1
    requests += item.requests
    counts[item.category, default: 0] += 1
    events.insert(PlaybackEvent(id: next, date: item.date, stage: item.stage, category: item.category,
                                code: item.code, requests: item.requests, level: item.quality?.rawValue, sample: item.sample), at: 0)
    if events.count > Self.keep {
      let old = events.removeLast()
      requests -= old.requests
      counts[old.category, default: 0] -= 1
      if counts[old.category] == 0 { counts[old.category] = nil }
    }
  }

  func clear() {
    store?.removeObject(forKey: key)
    events = []
    counts = [:]
    requests = 0
  }

  var report: String {
    var lines = ["SoundOne 播放诊断", "取链接请求 \(requests) 次"]
    lines += PlaybackCategory.allCases.compactMap { c in counts[c].map { "\(c.label)：\($0)" } }
    lines += events.prefix(60).map(\.line)
    return lines.joined(separator: "\n")
  }
}

struct PlaybackDiagnosticsView: View {
  @State private var diagnostics = PlaybackDiagnostics.shared
  var body: some View {
    List {
      Section {
        LabeledContent("取链接请求", value: "\(diagnostics.requests) 次")
        ForEach(PlaybackCategory.allCases, id: \.self) { c in
          if let n = diagnostics.counts[c] { LabeledContent(c.label, value: "\(n)") }
        }
      } footer: {
        Text("本机保留最近 200 条记录，重启后仍可查看阶段、错误码和播放环境。进度前进不代表实际出声。")
      }
      Section("最近记录") {
        if diagnostics.events.isEmpty { Text("暂无记录").foregroundStyle(.secondary) }
        ForEach(diagnostics.events) { e in
          Text(e.line).font(.caption.monospacedDigit())
            .foregroundStyle(e.category == .refused || e.category == .login ? Color.red : .primary)
        }
      }
    }
    .navigationTitle("播放诊断")
    .toolbar {
      ShareLink(item: diagnostics.report) { Label("分享", systemImage: "square.and.arrow.up") }
      Button("清空", systemImage: "trash") { diagnostics.clear() }
    }
  }
}

// MARK: Resolver

/// The one way the player gets an audio link.
/// - identical requests share one fetch; requests in flight are capped, the song being
///   played goes ahead of prefetches;
/// - links are cached per account until shortly before they expire;
/// - a platform refusal (-460…-462) starts a cooldown: no automatic retries and no further
///   requests until it ends;
/// - short network trouble is retried a limited number of times with backoff;
/// - a request nobody waits for any more is cancelled.
@MainActor final class PlaybackResolver {
  enum Priority: Int, Comparable, Sendable {
    case prefetch = 0, current = 1
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
  }
  typealias Fetch = @MainActor (TrackID, [String]) async throws -> PlaybackResource

  struct Key: Hashable {
    let account: String
    let track: TrackID
    let generation: Int
    var song: String { track.storageKey }
    let level: String
  }

  let limit: Int
  let cooldown: TimeInterval
  let retryDelays: [Duration]
  /// Links are reused until this long before they expire.
  let margin: TimeInterval = 120
  private let fetch: Fetch
  private let now: () -> Date
  private let diagnostics: PlaybackDiagnostics

  private(set) var account = "guest"
  private var generations: [MusicPlatform: Int] = [:]
  private var refusals: [MusicPlatform: (code: Int, until: Date)] = [:]
  private var cache = [Key: PlaybackResource]()
  private final class Entry {
    let id: Int
    var task: Task<PlaybackResource, Error>!
    var waiters = 1
    var priority: Priority
    init(id: Int, priority: Priority) {
      self.id = id
      self.priority = priority
    }
  }
  private var inflight = [Key: Entry]()
  private var running = 0
  private struct Waiter {
    let id: Int
    var priority: Priority
    let key: Key
    let resume: CheckedContinuation<Bool, Never>
  }
  private var queue = [Waiter]()
  private var ticket = 0
  /// Real fetch calls, for tests and diagnostics.
  private(set) var fetches = 0
  private(set) var peak = 0

  init(limit: Int = 2, cooldown: TimeInterval = 60,
       retryDelays: [Duration] = [.milliseconds(600), .milliseconds(1800)],
       diagnostics: PlaybackDiagnostics? = nil, now: @escaping () -> Date = Date.init,
       fetch: @escaping Fetch) {
    self.limit = limit
    self.cooldown = cooldown
    self.retryDelays = retryDelays
    self.diagnostics = diagnostics ?? .shared
    self.now = now
    self.fetch = fetch
  }

  static func folderSafe(_ account: String?) -> String { DownloadCenter.folderName(for: account) }

  /// New account: links and requests of the previous account are dropped.
  /// The refusal cooldown stays: changing account is not a way around it.
  func use(account next: String?) { use(folder: Self.folderSafe(next)) }
  func use(folder name: String, renew: Bool = false) {
    guard renew || name != account else { return }
    account = name
    for platform in MusicPlatform.allCases { sessionChanged(for: platform) }
  }

  /// Invalidate both completed and pending links, including re-login to the same account.
  func sessionChanged(for platform: MusicPlatform) {
    generations[platform, default: 0] += 1
    cache = cache.filter { $0.key.track.platform != platform }
    for (key, entry) in inflight where key.track.platform == platform {
      entry.task.cancel()
      inflight[key] = nil
    }
  }

  private func isCurrent(_ key: Key) -> Bool {
    key.account == account && key.generation == generations[key.track.platform, default: 0]
  }

  var coolingDown: Bool { refusals.values.contains { $0.until > now() } }
  func coolingDown(for platform: MusicPlatform) -> Bool {
    activeRefusal(for: platform) != nil
  }
  private func activeRefusal(for platform: MusicPlatform) -> (code: Int, until: Date)? {
    guard let refusal = refusals[platform], refusal.until > now() else { return nil }
    return refusal
  }

  /// Highest level to ask for, capped by what the song itself offers.
  /// Highest level to ask for, capped by what the song itself offers. NetEase answers with the
  /// best level up to the one asked for, so the cap rounds up to the next level it knows.
  static func ladder(_ levels: [String], maxLevel: String?) -> [String] {
    guard let top = levels.first else { return levels }
    let topRank = QualityPolicy.rank(top)
    guard let max = maxLevel, QualityPolicy.rank(max) > 0, QualityPolicy.rank(max) < topRank else { return levels }
    let capped = QualityPolicy.order.filter { QualityPolicy.rank($0) >= QualityPolicy.rank(max) && QualityPolicy.rank($0) <= topRank }
      .min { QualityPolicy.rank($0) < QualityPolicy.rank($1) } ?? top
    return [capped] + QualityPolicy.below(capped)
  }

  /// Links kept at once. The soonest to expire go first when full.
  let capacity = 64
  private func store(_ media: PlaybackResource, for key: Key) {
    // Only links with a known expiry are kept, and only while they have time left.
    guard let expires = media.expiresAt, expires.timeIntervalSince(now()) > margin, !media.isLocal else { return }
    let moment = now()
    cache = cache.filter { ($0.value.expiresAt ?? .distantPast).timeIntervalSince(moment) > margin }
    cache[key] = media
    while cache.count > capacity, let soonest = cache.min(by: { ($0.value.expiresAt ?? .distantPast) < ($1.value.expiresAt ?? .distantPast) }) {
      cache[soonest.key] = nil
    }
  }
  var cachedCount: Int { cache.count }

  func invalidate(_ id: TrackID) {
    cache = cache.filter { $0.key.track != id }
  }

  /// Raises the priority of a queued prefetch that has become the song to play.
  func promote(_ id: TrackID) {
    for (key, entry) in inflight where key.track == id { entry.priority = .current }
    for i in queue.indices where queue[i].key.track == id { queue[i].priority = .current }
  }

  func resolve(_ track: MusicTrack, levels: [String], priority: Priority) async throws -> PlaybackResource {
    let song = track.id.storageKey
    if let why = track.unplayable {
      diagnostics.record(song: song, stage: .resolve, .unavailable, note: "歌曲信息标记不可播放")
      throw PlaybackIssue.unplayable(why)
    }
    let ladder = Self.ladder(levels, maxLevel: track.maxLevel)
    let key = Key(account: account, track: track.id,
                  generation: generations[track.id.platform, default: 0], level: ladder.first ?? "")
    if let hit = cache[key] {
      if let expires = hit.expiresAt, expires.timeIntervalSince(now()) > margin {
        diagnostics.record(song: song, stage: .resolve, .cached, level: hit.level)
        return hit
      }
      cache[key] = nil
    }
    if let (cooldownCode, until) = activeRefusal(for: key.track.platform) {
      diagnostics.record(song: song, stage: .resolve, .refused, code: cooldownCode, note: "冷却中，未发请求")
      throw PlaybackIssue.cooldown(code: cooldownCode, until: until)
    }
    let entry: Entry
    if let shared = inflight[key] {
      shared.waiters += 1
      if priority > shared.priority { shared.priority = priority; promote(track.id) }
      diagnostics.record(song: song, stage: .resolve, .merged)
      entry = shared
    } else {
      ticket += 1
      let made = Entry(id: ticket, priority: priority)
      let entryID = ticket
      inflight[key] = made
      made.task = Task { try await self.run(key, entryID, track.id, ladder) }
      entry = made
    }
    return try await withTaskCancellationHandler {
      let media = try await entry.task.value
      // A link fetched for an account that has since changed is never handed out.
      try Task.checkCancellation()
      guard isCurrent(key) else { throw CancellationError() }
      return media
    } onCancel: {
      Task { @MainActor in self.leave(key, entry) }
    }
  }

  /// A waiter went away; the fetch stops when nobody waits for it.
  private func leave(_ key: Key, _ entry: Entry) {
    entry.waiters -= 1
    guard entry.waiters <= 0 else { return }
    entry.task.cancel()
    if inflight[key] === entry { inflight[key] = nil }
  }

  private func run(_ key: Key, _ entryID: Int, _ id: TrackID, _ ladder: [String]) async throws -> PlaybackResource {
    // Only this request's own entry is removed; a newer one for the same key stays.
    defer { if inflight[key]?.id == entryID { inflight[key] = nil } }
    var attempt = 0
    while true {
      try Task.checkCancellation()
      // The cooldown may have started while this request waited.
      if let (cooldownCode, until) = activeRefusal(for: key.track.platform) { throw PlaybackIssue.cooldown(code: cooldownCode, until: until) }
      guard await acquire(key) else { throw CancellationError() }
      // While waiting for a slot the account may have changed or a refusal arrived: send nothing.
      if !isCurrent(key) || Task.isCancelled {
        release()
        throw CancellationError()
      }
      if let (cooldownCode, until) = activeRefusal(for: key.track.platform) {
        release()
        diagnostics.record(song: key.song, stage: .resolve, .refused, code: cooldownCode, note: "冷却中，未发请求")
        throw PlaybackIssue.cooldown(code: cooldownCode, until: until)
      }
      if Task.isCancelled {
        release()
        throw CancellationError()
      }
      attempt += 1
      fetches += 1
      do {
        let media = try await CloudDeadline.run(.seconds(25)) { [fetch] in
          try await fetch(id, ladder)
        }
        release()
        // A result for an account that has since signed out is not kept.
        if isCurrent(key) && !Task.isCancelled { store(media, for: key) }
        diagnostics.record(song: key.song, stage: .resolve, media.isPreview ? .quality : .ok, requests: 1,
                           level: media.level, note: media.isPreview ? "仅试听片段" : (attempt > 1 ? "第 \(attempt) 次成功" : ""))
        return media
      } catch {
        release()
        let (category, code) = PlaybackErrors.classify(error)
        if category == .refused {
          refusals[id.platform] = (code ?? -460, now().addingTimeInterval(cooldown))
          diagnostics.record(song: key.song, stage: .resolve, .refused, code: code, requests: 1, level: ladder.first,
                             note: (inflight[key]?.priority == .prefetch ? "预取" : "播放") + "被拒，开始冷却")
          throw error
        }
        diagnostics.record(song: key.song, stage: .resolve, category, code: code, requests: 1,
                           note: attempt > 1 ? "第 \(attempt) 次" : "")
        guard PlaybackErrors.isTransient(error), attempt <= retryDelays.count, !Task.isCancelled else { throw error }
        try await Task.sleep(for: retryDelays[attempt - 1])
      }
    }
  }

  // Slots: the current song first, then prefetches, oldest first.
  private func acquire(_ key: Key) async -> Bool {
    if running < limit && queue.isEmpty {
      running += 1
      peak = max(peak, running)
      return true
    }
    ticket += 1
    let id = ticket
    let priority = inflight[key]?.priority ?? .prefetch
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
        if Task.isCancelled { return c.resume(returning: false) }
        queue.append(Waiter(id: id, priority: priority, key: key, resume: c))
      }
    } onCancel: {
      Task { @MainActor in self.drop(waiter: id) }
    }
  }

  private func drop(waiter id: Int) {
    guard let i = queue.firstIndex(where: { $0.id == id }) else { return }
    queue.remove(at: i).resume.resume(returning: false)
  }

  private func release() {
    if let i = queue.indices.max(by: { (queue[$0].priority, -queue[$0].id) < (queue[$1].priority, -queue[$1].id) }) {
      // Hand the slot over directly.
      queue.remove(at: i).resume.resume(returning: true)
    } else {
      running -= 1
    }
  }
}
