import SwiftUI

/// Which quality to ask NetEase for, from the listener's settings and the current network.
/// Everything is still capped by what the account and the song allow.
struct QualityPolicy: Equatable {
  /// Levels to try, best first.
  var ladder: [String]
  var preloadsNext: Bool
  var preloadsLocal: Bool
  private var ceiling: String? = nil

  func levels(manual: String?) -> [String] {
    guard let manual else { return ladder }
    if let ceiling, Self.rank(manual) > Self.rank(ceiling) { return Self.ladder(from: ceiling) }
    return Self.ladder(from: manual)
  }

  func allowsPreload(local: Bool) -> Bool { local ? preloadsLocal : preloadsNext }

  static let defaultWiFi = "exhigh"
  static let defaultCellular = "standard"

  static let order = ["jymaster", "hires", "lossless", "exhigh", "standard"]
  /// Choices in settings; "auto" means the best the account can play.
  static let choices = ["auto", "standard", "exhigh", "lossless", "hires"]
  static func title(_ choice: String) -> String { choice == "auto" ? "自动（最高可用）" : QualityLevel.label(choice) }

  /// Higher is better; unknown levels rank lowest.
  static func rank(_ level: String) -> Int {
    ["standard": 1, "higher": 2, "exhigh": 3, "lossless": 4, "hires": 5, "jyeffect": 6, "sky": 7, "jymaster": 8][level] ?? 0
  }

  /// Levels below `level`, best first.
  static func below(_ level: String) -> [String] {
    guard let i = order.firstIndex(of: level) else { return ["exhigh", "standard"] }
    return Array(order[(i + 1)...])
  }
  static func ladder(from choice: String) -> [String] {
    let top = choice == "auto" ? "hires" : choice
    return [top] + below(top)
  }

  @MainActor static func make(
    prefs: UserDefaults = .musicPreferences, cellular: Bool, constrained: Bool
  ) -> QualityPolicy {
    let wifi = prefs.string(forKey: "quality.wifi") ?? defaultWiFi
    let cell = prefs.string(forKey: "quality.cellular") ?? defaultCellular
    var choice = cellular ? cell : wifi
    let wifiOnly = cellular && prefs.bool(forKey: "quality.wifiOnlyHigh")
    if wifiOnly {
      choice = QualityPolicy.ladder(from: choice).first { ["exhigh", "standard"].contains($0) } ?? "exhigh"
    }
    // Low Data Mode, or degrading after network trouble, keeps to standard quality.
    let lowData = constrained && (prefs.object(forKey: "quality.degrade") as? Bool ?? true)
    if lowData { choice = "standard" }
    let preload = prefs.object(forKey: "preload.next") as? Bool ?? true
    let preloadCell = prefs.bool(forKey: "preload.cellular")
    return QualityPolicy(ladder: ladder(from: choice), preloadsNext: preload && (!cellular || preloadCell),
                         preloadsLocal: preload, ceiling: lowData ? "standard" : wifiOnly ? "exhigh" : nil)
  }

  @MainActor static var current: QualityPolicy {
    make(cellular: NetworkMonitor.shared.expensive, constrained: NetworkMonitor.shared.constrained)
  }
}

/// How one song hands over to the next.
struct TransitionSettings: Equatable {
  enum Mode: Int, CaseIterable {
    /// Each song starts once the last has fully ended.
    case off
    /// The next song is buffered ahead and starts the instant the last ends.
    case gapless
    /// The songs overlap, one fading out as the next fades in.
    case crossfade
    case autoMix
    var mixes: Bool { self == .crossfade || self == .autoMix }
    var title: String {
      switch self {
      case .off: "关闭"
      case .gapless: "无缝播放"
      case .crossfade: "交叉渐变"
      case .autoMix: "AutoMix"
      }
    }
  }
  static let defaultMode: Mode = .autoMix
  var mode: Mode = Self.defaultMode
  /// Crossfade length in seconds (1–12).
  var seconds: Double = 6
  var adaptive = false
  /// Albums played in order keep their original segues, never crossfaded.
  var keepAlbumSegues = true
  /// Evens out loudness using the gain NetEase sends with each link.
  var normalize = false

  /// Seconds of overlap; zero unless crossfading.
  var fade: Double { mode.mixes ? seconds : 0 }

  @MainActor static func load(_ prefs: UserDefaults = .musicPreferences) -> TransitionSettings {
    var t = TransitionSettings()
    if let raw = prefs.object(forKey: "transition.mode") as? Int, let m = Mode(rawValue: raw) { t.mode = m }
    if let s = prefs.object(forKey: "transition.seconds") as? Double { t.seconds = min(12, max(1, s)) }
    if let keep = prefs.object(forKey: "transition.album") as? Bool { t.keepAlbumSegues = keep }
    t.adaptive = prefs.bool(forKey: "transition.adaptive")
    t.normalize = prefs.bool(forKey: "transition.normalize")
    return t
  }
  @MainActor static var current: TransitionSettings { load() }

  /// Whether `next` continues `previous` on the same album, in order.
  static func continuesAlbum(_ previous: MusicTrack?, _ next: MusicTrack?) -> Bool {
    guard let a = previous, let b = next, a.id.platform == b.id.platform,
      (a.id.platform == .qq ? (a.qqAlbumMID != nil && a.qqAlbumMID == b.qqAlbumMID) : (a.albumID != nil && a.albumID == b.albumID)),
      let n = a.trackNumber, let m = b.trackNumber
    else { return false }
    let first = AlbumDisc.key(a.disc), second = AlbumDisc.key(b.disc)
    if first == second { return m == n + 1 }
    guard let i = Int(first), let j = Int(second), j > 1, i == j - 1 else { return false }
    return m == 1 || m == n + 1
  }

  /// Never shorten a preview. A known vocal boundary limits how far the mix can extend.
  func overlap(outgoing: Double, incoming: Double?, lastWordEnd: Double?, firstWord: Double?,
               preview: Bool) -> Double {
    guard mode.mixes, !preview, outgoing.isFinite, outgoing > 0 else { return 0 }
    let shorter = min(outgoing, incoming ?? outgoing)
    if mode != .autoMix && !adaptive { return shorter > seconds * 2.5 ? seconds : 0 }
    guard shorter >= 12 else { return 0 }
    var result = min(seconds, shorter * 0.1)
    if let end = lastWordEnd, end > 0, end <= outgoing + 1 {
      result = min(result, max(0, outgoing - end))
    }
    if let start = firstWord, start >= 0 { result = min(result, start) }
    return result >= 0.8 ? result : 0
  }

  /// Equal-power curve: volumes for the outgoing and incoming song at progress `t` (0…1).
  static func equalPower(_ t: Double) -> (out: Double, in: Double) {
    let x = min(1, max(0, t))
    return (cos(x * .pi / 2), sin(x * .pi / 2))
  }

  /// Half a decibel per 40 ms tick, with no overshoot at either end.
  static func ramp(from current: Float, to target: Float) -> Float {
    let ratio: Float = 1.0592537
    return target < current ? max(target, current / ratio) : min(target, current * ratio)
  }

  /// Volume multiplier for NetEase's loudness gain (dB). Never boosts past full volume.
  static func loudness(gain: Double?) -> Float {
    guard let gain, gain.isFinite else { return 1 }
    return Float(min(1, max(0.25, pow(10, gain / 20))))
  }
}

extension AudioSample.Output {
  var title: String {
    switch self {
    case .none: "未连接"
    case .speaker: "内置扬声器"
    case .receiver: "听筒"
    case .headphones: "有线耳机"
    case .bluetooth: "蓝牙"
    case .airplay: "AirPlay"
    case .car: "车载音响"
    case .usb: "USB 音频"
    case .other: "其他设备"
    }
  }
}

/// What is playing now, at which quality, with the audio details the stream reports.
private struct CurrentSource: View {
  @AppStorage("transition.normalize", store: .musicPreferences) private var normalize = false
  @Environment(Player.self) private var player
  var body: some View {
    Section {
      if player.current.isOnline {
        LabeledContent(player.current.title, value: player.current.source)
        LabeledContent("音频输出", value: player.audioOutput.title)
        LabeledContent("实际音质", value: player.qualityLabel).accessibilityIdentifier("actualQuality")
        if normalize, player.streamMedia != nil {
          LabeledContent("响度调整", value: String(format: "%.1f dB", 20 * log10(player.appliedLoudness)))
        }
        if let media = player.streamMedia {
          if media.isPreview {
            Label("当前为试听片段，完整播放需要对应的会员权益", systemImage: "exclamationmark.circle")
              .foregroundStyle(.orange)
          }
          if let br = media.bitrate { LabeledContent("码率", value: "\(br / 1000) kbps") }
          if let format = media.format { LabeledContent("编码格式", value: format.uppercased()) }
          if let rate = media.sampleRate {
            LabeledContent("采样率", value: String(format: rate.truncatingRemainder(dividingBy: 1000) == 0 ? "%.0f kHz" : "%.1f kHz", rate / 1000))
          }
          if let depth = media.bitDepth { LabeledContent("位深", value: "\(depth) bit") }
          if let ch = media.channels { LabeledContent("声道", value: ch == 2 ? "立体声" : ch == 1 ? "单声道" : "\(ch) 声道") }
          if let size = media.size, size > 0 {
            LabeledContent("文件大小", value: ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
          }
          if media.isLocal { LabeledContent("来源", value: "本机下载") }
        } else {
          Text("开始播放后显示实际码率与格式").foregroundStyle(.secondary)
        }
      } else {
        Text("还没有播放歌曲").foregroundStyle(.secondary)
      }
    } header: {
      Text("当前音源")
    } footer: {
      Text("采样率、位深来自实际音频流；部分格式不提供位深。所有音质以平台账号权益、歌曲资源和设备能力为准。")
    }
  }
}

/// Re-requests the playing song at another quality.
private struct ManualQuality: View {
  @Environment(Player.self) private var player
  var body: some View {
    if player.current.isOnline {
      Section {
        ForEach(player.current.platform == .qq ? ["standard", "exhigh", "lossless"] : ["standard", "exhigh", "lossless", "hires", "jymaster"], id: \.self) { level in
          Button {
            player.switchQuality(to: level)
          } label: {
            HStack {
              Text(QualityLevel.label(level)).foregroundStyle(.primary)
              Spacer()
              if player.pendingLevel == level {
                ProgressView().controlSize(.small).accessibilityLabel("正在切换音质")
              } else if player.streamMedia?.level == level {
                Image(systemName: "checkmark").foregroundStyle(.pink)
              }
            }
          }
        }
      } header: {
        Text("切换当前歌曲音质")
      } footer: {
        Text("新音源准备好后从当前进度切换，勾选表示实际音质。实际音质以平台返回为准，切换失败时保留原音源。")
      }
    }
  }
}

struct QualityView: View {
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    List {
      CurrentSource()
      ManualQuality()
      NavigationLink("播放与音质设置") { PlaybackPreferences() }
    }.navigationTitle("音源与音质").navigationBarTitleDisplayMode(.inline)
      .overlay(alignment: .top) { PlaybackNotice() }
      .toolbar { Button("完成") { dismiss() } }
  }
}

struct PlaybackPreferences: View {
  @Environment(Player.self) private var player
  @AppStorage("quality.wifi", store: .musicPreferences) private var wifi = QualityPolicy.defaultWiFi
  @AppStorage("quality.cellular", store: .musicPreferences) private var cellular = QualityPolicy.defaultCellular
  @AppStorage("quality.download", store: .musicPreferences) private var download = "lossless"
  @AppStorage("quality.wifiOnlyHigh", store: .musicPreferences) private var wifiOnlyHigh = false
  @AppStorage("quality.degrade", store: .musicPreferences) private var degrade = true
  @AppStorage("preload.next", store: .musicPreferences) private var preload = true
  @AppStorage("preload.cellular", store: .musicPreferences) private var preloadCell = false
  @AppStorage("transition.mode", store: .musicPreferences) private var mode = TransitionSettings.defaultMode.rawValue
  @AppStorage("transition.seconds", store: .musicPreferences) private var seconds = 6.0
  @AppStorage("transition.adaptive", store: .musicPreferences) private var adaptive = false
  @AppStorage("transition.album", store: .musicPreferences) private var keepAlbum = true
  @AppStorage("transition.normalize", store: .musicPreferences) private var normalize = false
  @AppStorage("autoRecommend", store: .musicPreferences) private var autoRecommend = false
  var body: some View {
    List {
      CurrentSource()
      Section {
        NavigationLink("播放诊断") { PlaybackDiagnosticsView() }.accessibilityIdentifier("playbackDiagnostics")
      }
      Section {
        Picker("Wi-Fi 播放音质", selection: $wifi) {
          ForEach(QualityPolicy.choices, id: \.self) { Text(QualityPolicy.title($0)).tag($0) }
        }.accessibilityIdentifier("wifiQuality")
        Picker("蜂窝网络播放音质", selection: $cellular) {
          ForEach(QualityPolicy.choices, id: \.self) { Text(QualityPolicy.title($0)).tag($0) }
        }
        Toggle("仅 Wi-Fi 下播放高音质", isOn: $wifiOnlyHigh)
        Toggle("网络受限时自动降级", isOn: $degrade)
        Picker("下载音质", selection: $download) {
          ForEach(QualityPolicy.choices.filter { $0 != "auto" }, id: \.self) { Text(QualityLevel.label($0)).tag($0) }
        }
      } header: {
        Text("音质")
      } footer: {
        Text("默认在 Wi-Fi 下用极高音质，蜂窝网络用标准音质，减少流量和缓存占用。「自动」会请求最高可用音质。开启「仅 Wi-Fi 下播放高音质」后，蜂窝网络最高使用极高音质。")
      }
      Section {
        Toggle("预加载下一首", isOn: $preload)
        Toggle("蜂窝网络下也预加载", isOn: $preloadCell).disabled(!preload)
      } header: {
        Text("预加载")
      } footer: {
        Text("在当前歌曲结束前缓冲下一首的开头，让切歌更快、无缝播放、交叉渐变和 AutoMix 更可靠。蜂窝网络限制不影响已下载歌曲。关闭预加载后只提前获取链接；使用交叉渐变或 AutoMix 时，仍会在淡入前几秒缓冲下一首。")
      }
      Section {
        Picker("歌曲衔接", selection: $mode) {
          ForEach(TransitionSettings.Mode.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
        }.pickerStyle(.segmented).accessibilityIdentifier("transitionMode")
        if TransitionSettings.Mode(rawValue: mode)?.mixes == true {
          if mode == TransitionSettings.Mode.crossfade.rawValue {
            Toggle("自适应渐变", isOn: $adaptive)
          }
          VStack(alignment: .leading) {
            HStack {
              Text(adaptive || mode == TransitionSettings.Mode.autoMix.rawValue ? "最长渐变时间" : "渐变时长")
              Spacer()
              Text("\(Int(seconds)) 秒").monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: $seconds, in: 1...12, step: 1).accessibilityIdentifier("fadeSeconds")
          }
        }
        CrossfadePreview(mode: TransitionSettings.Mode(rawValue: mode) ?? TransitionSettings.defaultMode, seconds: seconds)
          .frame(height: 86).listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
        Toggle("专辑顺序播放时保留原始衔接", isOn: $keepAlbum)
      } header: {
        Text("歌曲衔接")
      } footer: {
        if mode == TransitionSettings.Mode.autoMix.rawValue {
          Text("AutoMix 分析已缓存或已下载的前奏和尾奏，结合歌词避开演唱。节拍接近时，下一首在衔接时最多变速 2%，保持音高。节拍差异大时不重叠，分析不足时使用短渐变。")
        } else if mode == TransitionSettings.Mode.crossfade.rawValue {
          Text(adaptive
            ? "根据曲长和已有的逐字歌词缩短渐变，尽量避开人声。间隔太短或歌曲仅供试听时不重叠。"
            : "前一首淡出时，下一首逐渐响起。试听片段不重叠。")
        } else if mode == TransitionSettings.Mode.gapless.rawValue {
          Text("开启预加载后，播放器会提前准备下一首，尽量减少切歌间隔。")
        }
      }
      Section {
        Toggle("响度均衡", isOn: $normalize)
          .onChange(of: normalize) { player.normalizationChanged() }
        LabeledContent("均衡器", value: "暂不支持")
      } header: {
        Text("声音")
      } footer: {
        Text("优先使用网易云返回的增益值，缺失时根据已缓存或下载的开头片段估算响度，只降低音量。均衡器需要实时音频处理，当前播放管线暂不支持。")
      }
      Section {
        Toggle("播放完毕后自动推荐", isOn: $autoRecommend)
      } footer: {
        Text("顺序播放到队列末尾时，自动续播与最后一首相似的歌曲。")
      }
    }.navigationTitle("播放与音质").navigationBarTitleDisplayMode(.inline)
  }
}

/// Two waveforms showing how songs meet: a gap, a clean cut, or an equal-power overlap.
struct CrossfadePreview: View {
  @Environment(\.scenePhase) private var scene
  let mode: TransitionSettings.Mode
  let seconds: Double
  @Environment(\.accessibilityReduceMotion) private var reduce
  var body: some View {
    TimelineView(.animation(minimumInterval: 1 / 30, paused: reduce || scene != .active)) { context in
      Canvas { ctx, size in
        let phase = reduce ? 0 : context.date.timeIntervalSinceReferenceDate
        let bars = 64
        let w = size.width / CGFloat(bars)
        let overlap = mode.mixes ? CGFloat(seconds / 12) * 0.45 + 0.08 : (mode == .gapless ? 0 : -0.06)
        let split = 0.5
        for i in 0..<bars {
          let x = CGFloat(i) / CGFloat(bars)
          let wave = { (seed: Double) -> CGFloat in
            CGFloat(0.35 + 0.65 * abs(sin(Double(i) * 0.55 + seed + phase * 2.2) * cos(Double(i) * 0.21 + phase)))
          }
          // Outgoing song.
          let outEnd = split + overlap / 2
          if x < outEnd {
            let t = overlap > 0 ? max(0, (x - (split - overlap / 2)) / overlap) : 0
            let level = overlap > 0 ? TransitionSettings.equalPower(Double(t)).out : 1
            let h = wave(0) * size.height * 0.42 * CGFloat(level)
            ctx.fill(Path(roundedRect: CGRect(x: CGFloat(i) * w + 1, y: size.height / 2 - h, width: w - 2, height: h * 2), cornerRadius: 1.5), with: .color(.pink.opacity(0.85)))
          }
          // Incoming song.
          let inStart = split - overlap / 2
          if x >= inStart + (overlap < 0 ? -overlap : 0) {
            let t = overlap > 0 ? min(1, (x - inStart) / overlap) : 1
            let level = overlap > 0 ? TransitionSettings.equalPower(Double(t)).in : 1
            let h = wave(2.4) * size.height * 0.42 * CGFloat(level)
            ctx.fill(Path(roundedRect: CGRect(x: CGFloat(i) * w + 1, y: size.height / 2 - h, width: w - 2, height: h * 2), cornerRadius: 1.5), with: .color(.indigo.opacity(x < outEnd ? 0.55 : 0.85)))
          }
        }
      }
    }.accessibilityLabel("衔接预览：" + mode.title).accessibilityIdentifier("crossfadePreview")
  }
}

/// Numeric CD labels share an identity. Named sides retain the publisher's order.
enum AlbumDisc {
  static func key(_ label: String?) -> String {
    let value = (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if value.isEmpty { return "1" }
    let upper = value.uppercased()
    for prefix in ["DISC", "CD", ""] where upper.hasPrefix(prefix) {
      let digits = upper.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
      if let n = Int(digits), n > 0 { return String(n) }
    }
    return value
  }

  static func ordered(_ tracks: [MusicTrack]) -> [MusicTrack] {
    var seen = Set<String>()
    var keys = tracks.map { key($0.disc) }.filter { seen.insert($0).inserted }
    if keys.allSatisfy({ Int($0) != nil }) { keys.sort { (Int($0) ?? 0) < (Int($1) ?? 0) } }
    let grouped = Dictionary(grouping: tracks) { key($0.disc) }
    return keys.flatMap { label -> [MusicTrack] in
      let disc = grouped[label] ?? []
      let numbers = disc.compactMap(\.trackNumber)
      guard Set(numbers).count == disc.count else { return disc }
      return disc.sorted { ($0.trackNumber ?? 0) < ($1.trackNumber ?? 0) }
    }
  }
}
