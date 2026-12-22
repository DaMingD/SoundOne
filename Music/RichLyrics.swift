import SwiftUI

/// One sung word with its own timing, from NetEase's word-by-word (YRC) lyrics.
struct LyricWord: Codable, Equatable, Sendable {
  let start: Double
  let duration: Double
  let text: String
}

struct LyricLine: Codable, Equatable, Sendable {
  let time: Double
  /// When the line stops being sung, if the source says so (YRC does).
  var end: Double?
  let text: String
  var translation: String?
  var romaji: String?
  var words: [LyricWord]?

  /// How much of the line has been sung at `elapsed`, measured in characters so the existing
  /// left-to-right sweep follows each word's own timing.
  func sweep(at elapsed: Double) -> Double? {
    guard let words, !words.isEmpty else { return nil }
    let total = Double(words.reduce(0) { $0 + $1.text.count })
    guard total > 0 else { return nil }
    var sung = 0.0
    for word in words {
      let length = Double(word.text.count)
      if elapsed >= word.start + word.duration {
        sung += length
      } else {
        if elapsed > word.start { sung += length * (elapsed - word.start) / max(0.05, word.duration) }
        break
      }
    }
    return min(1, max(0, sung / total))
  }
}

struct LyricCredit: Codable, Equatable, Sendable {
  let role: String
  let names: String
}

/// Lyrics with everything NetEase offers: word timing, translation, romaji and credits.
struct RichLyrics: Codable, Equatable, Sendable {
  var lines: [LyricLine] = []
  var credits: [LyricCredit] = []
  var pureMusic = false
  /// Who contributed the lyric and its translation, as NetEase credits them.
  var lyricBy: String?
  var translationBy: String?
  var hasWords: Bool { lines.contains { $0.words?.isEmpty == false } }
  var hasTranslation: Bool { lines.contains { $0.translation != nil } }
  var hasRomaji: Bool { lines.contains { $0.romaji != nil } }

  static let creditRoles = ["作词", "作曲", "编曲", "制作人", "监制", "和声", "混音", "母带", "录音", "吉他", "贝斯",
                            "鼓", "键盘", "弦乐", "出品", "发行", "制作", "OP", "SP", "Lyrics", "Composer", "Arranger", "Producer"]

  /// Builds the lyric from NetEase's texts. YRC lines win when present; LRC fills in otherwise.
  static func build(lrc: String?, yrc: String?, translation: String?, romaji: String?) -> RichLyrics {
    var result = RichLyrics()
    var credits = [LyricCredit]()
    let words = parseYRC(yrc ?? "", credits: &credits)
    var base: [LyricLine]
    var plainCredits = [LyricCredit]()
    let plain = parseLRC(lrc ?? "", credits: &plainCredits)
    // Some word tracks only contain the opening fragment of the song.
    let lastWordEnd = words.last?.end ?? 0
    let truncated = lastWordEnd + 15 < (plain.last?.0 ?? 0)
      && (words.count * 2 < plain.count || plain.filter { $0.0 > lastWordEnd + 1 }.count >= 3)
    if words.isEmpty || truncated {
      base = plain.map { LyricLine(time: $0.0, text: $0.1) }
    } else {
      base = words
    }
    // Leading credit lines such as "作词 : 周杰伦" belong in the credits, not on screen.
    while let first = base.first, let credit = credit(from: first.text) {
      if !credits.contains(credit) { credits.append(credit) }
      base.removeFirst()
    }
    // The plain lyric can carry credits missing from the word-timed version.
    for (_, text) in plain {
      guard let entry = credit(from: text) else { break }
      plainCredits.append(entry)
    }
    for entry in plainCredits where !credits.contains(entry) { credits.append(entry) }
    var ignored = [LyricCredit]()
    let trans = parseLRC(translation ?? "", credits: &ignored)
    let roma = parseLRC(romaji ?? "", credits: &ignored)
    align(trans, with: &base, field: \.translation)
    align(roma, with: &base, field: \.romaji)
    result.lines = base
    result.credits = credits
    let text = base.map(\.text).joined()
    result.pureMusic = base.count <= 2 && (text.contains("纯音乐") || text.isEmpty)
    return result
  }

  /// Both sequences are ordered. Assign each subtitle once, to its nearest cue.
  private static func align(_ rows: [(Double, String)], with lines: inout [LyricLine],
                            field: WritableKeyPath<LyricLine, String?>) {
    guard !lines.isEmpty else { return }
    var index = 0
    var best = 0.6
    for (time, text) in rows where !text.isEmpty && text != "//" {
      while index + 1 < lines.count && abs(lines[index + 1].time - time) <= abs(lines[index].time - time) {
        index += 1
        best = 0.6
      }
      let distance = abs(lines[index].time - time)
      if distance < best {
        lines[index][keyPath: field] = text
        best = distance
      }
    }
  }

  static func credit(from text: String) -> LyricCredit? {
    let parts = text.split(maxSplits: 1, whereSeparator: { $0 == ":" || $0 == "：" })
    guard parts.count == 2 else { return nil }
    let role = parts[0].trimmingCharacters(in: .whitespaces)
    let names = parts[1].trimmingCharacters(in: .whitespaces)
    guard !names.isEmpty, role.count <= 8, creditRoles.contains(where: { role.localizedCaseInsensitiveContains($0) })
    else { return nil }
    return LyricCredit(role: role, names: names)
  }

  /// `{"t":0,"c":[{"tx":"作词: "},{"tx":"方文山"}]}` lines carry credits.
  private static func jsonCredit(_ line: String) -> LyricCredit? {
    guard line.hasPrefix("{"), let data = line.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let parts = object["c"] as? [[String: Any]]
    else { return nil }
    let text = parts.compactMap { $0["tx"] as? String }.joined()
    return credit(from: text)
  }

  static func parseLRC(_ text: String, credits: inout [LyricCredit]) -> [(Double, String)] {
    var rows = [(Double, String)]()
    // LRC positive offsets advance the lyrics, in milliseconds.
    let offset = text.firstMatch(of: /\[offset:\s*([+-]?\d+)\]/.ignoresCase())
      .flatMap { Double($0.output.1) }.map { $0 / 1000 } ?? 0
    let tag = /\[(\d{1,3}):(\d{1,2}(?:[.:]\d{1,3})?)\]/
    for raw in text.components(separatedBy: .newlines) {
      let line = raw.trimmingCharacters(in: .whitespaces)
      if let c = jsonCredit(line) {
        if !credits.contains(c) { credits.append(c) }
        continue
      }
      let stamps = line.matches(of: tag)
      guard let last = stamps.last else { continue }
      let body = String(line[last.range.upperBound...]).trimmingCharacters(in: .whitespaces)
      guard !body.isEmpty else { continue }
      for stamp in stamps {
        let seconds = Double(stamp.output.2.replacingOccurrences(of: ":", with: ".")) ?? 0
        rows.append((max(0, (Double(stamp.output.1) ?? 0) * 60 + seconds - offset), body))
      }
    }
    return rows.sorted { $0.0 < $1.0 }
  }

  /// `[16210,3460](16210,670,0)还(16880,410,0)没` → one line with timed words (milliseconds).
  static func parseYRC(_ text: String, credits: inout [LyricCredit]) -> [LyricLine] {
    var lines = [LyricLine]()
    let head = /^\[(\d+),(\d+)\]/
    let word = /\((\d+),(\d+),\d+\)(.*?)(?=\(\d+,\d+,\d+\)|$)/
    for raw in text.components(separatedBy: .newlines) {
      let line = raw.trimmingCharacters(in: .whitespaces)
      if let c = jsonCredit(line) {
        if !credits.contains(c) { credits.append(c) }
        continue
      }
      guard let h = line.firstMatch(of: head) else { continue }
      let start = (Double(h.output.1) ?? 0) / 1000
      let length = (Double(h.output.2) ?? 0) / 1000
      let rest = line[h.range.upperBound...]
      let timed = rest.matches(of: word).map {
        LyricWord(start: (Double($0.output.1) ?? 0) / 1000, duration: (Double($0.output.2) ?? 0) / 1000,
                  text: String($0.output.3))
      }.filter { !$0.text.isEmpty }
      let joined = timed.map(\.text).joined()
      let body = joined.trimmingCharacters(in: .whitespaces)
      if timed.isEmpty {
        let plain = rest.trimmingCharacters(in: .whitespaces)
        if !plain.isEmpty { lines.append(LyricLine(time: start, end: start + length, text: plain)) }
        continue
      }
      guard !body.isEmpty else { continue }
      // Trim display padding without losing interior English word separators.
      var skip = joined.prefix(while: { $0.isWhitespace }).count
      var remaining = body.count
      let aligned = timed.compactMap { word -> LyricWord? in
        let visible = String(word.text.dropFirst(skip).prefix(remaining))
        skip = max(0, skip - word.text.count)
        remaining -= visible.count
        guard !visible.isEmpty else { return nil }
        return LyricWord(start: word.start, duration: word.duration, text: visible)
      }
      lines.append(LyricLine(time: start, end: start + length, text: body, words: aligned))
    }
    return lines.sorted { $0.time < $1.time }
  }

  /// Timestamps written in a comment, such as "1:23 这里绝了".
  static func timestamps(in text: String) -> [Double] {
    let chars = Array(text)
    var found = [Double]()
    for m in text.matches(of: /(\d{1,2}):([0-5]\d)/) {
      // Skip pieces of longer numbers or clock-like runs such as 12:30:45.
      let lo = text.distance(from: text.startIndex, to: m.range.lowerBound)
      let hi = text.distance(from: text.startIndex, to: m.range.upperBound)
      if lo > 0, chars[lo - 1].isNumber || chars[lo - 1] == ":" { continue }
      if hi < chars.count, chars[hi].isNumber || chars[hi] == ":" { continue }
      if let mm = Double(m.output.1), let ss = Double(m.output.2) { found.append(mm * 60 + ss) }
    }
    return found
  }
}

/// Personal lyric display settings.
enum LyricSettings {
  static let offsetKey = "lyrics.offset"
  static let airPlayKey = "lyrics.airPlayCorrection"
  static let bluetoothKey = "lyrics.bluetoothCorrection"
  static let translationKey = "lyrics.translation"
  static let romajiKey = "lyrics.romaji"
  static let scaleKey = "lyrics.scale"
  static func offset(bluetooth: Bool, airPlay: Bool = false, prefs: UserDefaults = .musicPreferences) -> Double {
    prefs.double(forKey: offsetKey) + (bluetooth ? prefs.double(forKey: bluetoothKey) : airPlay ? prefs.double(forKey: airPlayKey) : 0)
  }
  static var showsTranslation: Bool { UserDefaults.musicPreferences.object(forKey: translationKey) as? Bool ?? true }
  static var showsRomaji: Bool { UserDefaults.musicPreferences.bool(forKey: romajiKey) }
  static var scale: Double {
    let v = UserDefaults.musicPreferences.double(forKey: scaleKey)
    return v == 0 ? 1 : min(1.25, max(0.8, v))
  }
}

extension TrackServices {
  func cachedLyrics(for id: TrackID, owner: String) async throws -> RichLyrics {
    let cache = ListeningCache.shared
    let version = await cache.version(owner, .lyrics)
    if ListeningCache.enabled(ListeningCache.lyricsKey),
       let data = await cache.read(owner, .lyrics, key: id.storageKey),
       let saved = try? JSONDecoder().decode(RichLyrics.self, from: data) {
      return saved
    }
    try Task.checkCancellation()
    let lyric = try await richLyrics(for: id)
    if !lyric.lines.isEmpty, let data = try? JSONEncoder().encode(lyric) {
      await cache.store(data, owner, .lyrics, key: id.storageKey, version: version)
    }
    return lyric
  }

}

extension CloudService {
  /// Lyrics with word timing, translation, romaji and credits.
  func richLyrics(for id: TrackID) async throws -> RichLyrics {
    struct Reply: Decodable {
      struct Text: Decodable { let lyric: String? }
      struct Person: Decodable { let nickname: String? }
      let lrc: Text?
      let tlyric: Text?
      let romalrc: Text?
      let yrc: Text?
      let pureMusic: Bool?
      let nolyric: Bool?
      let lyricUser: Person?
      let transUser: Person?
    }
    let reply = try await fetch(
      Reply.self, "/api/song/lyric/v1",
      ["id": try number(id), "cp": false, "lv": 0, "tv": 0, "rv": 0, "kv": 0, "yv": 0, "ytv": 0, "yrv": 0])
    var rich = RichLyrics.build(
      lrc: reply.lrc?.lyric, yrc: reply.yrc?.lyric, translation: reply.tlyric?.lyric, romaji: reply.romalrc?.lyric)
    if reply.pureMusic == true || reply.nolyric == true { rich.pureMusic = true }
    rich.lyricBy = reply.lyricUser?.nickname
    rich.translationBy = reply.transUser?.nickname
    return rich
  }
}

struct LyricSettingsView: View {
  @Environment(Player.self) private var player
  @AppStorage(LyricSettings.airPlayKey, store: .musicPreferences) private var airPlay = 0.0
  @AppStorage(LyricSettings.bluetoothKey, store: .musicPreferences) private var bluetooth = 0.0
  let rich: RichLyrics?
  @AppStorage(LyricSettings.translationKey, store: .musicPreferences) private var translation = true
  @AppStorage(LyricSettings.romajiKey, store: .musicPreferences) private var romaji = false
  @AppStorage(LyricSettings.scaleKey, store: .musicPreferences) private var scale = 1.0
  @AppStorage(LyricSettings.offsetKey, store: .musicPreferences) private var offset = 0.0
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    Form {
      Section {
        Toggle("显示翻译", isOn: $translation).disabled(rich?.hasTranslation == false)
        Toggle("显示罗马音", isOn: $romaji).disabled(rich?.hasRomaji == false)
      } footer: {
        Text(availability)
      }
      Section("字号") {
        Slider(value: $scale, in: 0.8...1.25, step: 0.05) { Text("字号") } minimumValueLabel: {
          Image(systemName: "textformat.size.smaller")
        } maximumValueLabel: { Image(systemName: "textformat.size.larger") }
      }
      Section {
        Stepper(value: Binding(get: { player.songOffset }, set: { player.calibrateSong($0) }),
                in: -5...5, step: 0.05) {
          LabeledContent("仅此曲", value: String(format: "%+.2f 秒", player.songOffset))
        }
        if player.songOffset != 0 {
          Button("清除此曲校准") { player.calibrateSong(0) }
        }
      } header: {
        Text(player.current.title).lineLimit(1)
      } footer: {
        Text("当前合计偏移 " + String(format: "%+.2f 秒", player.lyricOffset))
      }
      Section {
        Stepper(value: $offset, in: -5...5, step: 0.05) {
          LabeledContent("全局偏移", value: offset == 0 ? "0 秒" : String(format: "%+.2f 秒", offset))
        }
        if player.bluetoothOutput || bluetooth != 0 {
          Stepper(value: $bluetooth, in: -1...1, step: 0.05) {
            LabeledContent("蓝牙额外偏移", value: String(format: "%+.2f 秒", bluetooth))
          }
        }
        if player.audioOutput == .airplay || airPlay != 0 {
          Stepper(value: $airPlay, in: -5...5, step: 0.05) {
            LabeledContent("AirPlay 额外偏移", value: String(format: "%+.2f 秒", airPlay))
          }
        }
        if offset != 0 || bluetooth != 0 || airPlay != 0 {
          Button("重置全局与设备偏移") { offset = 0; bluetooth = 0; airPlay = 0 }
        }
      } footer: {
        Text("歌词比声音慢时调大，快时调小。点击歌词也会按这个偏移量跳转。蓝牙和 AirPlay 的额外偏移仅在使用对应输出时生效。")
      }
      if let rich, !rich.credits.isEmpty || rich.lyricBy != nil {
        Section("制作信息") {
          ForEach(rich.credits.indices, id: \.self) { i in
            LabeledContent(rich.credits[i].role, value: rich.credits[i].names)
          }
          if let by = rich.lyricBy { LabeledContent("歌词贡献者", value: by) }
          if let by = rich.translationBy { LabeledContent("翻译贡献者", value: by) }
        }
      }
    }
    .navigationTitle("歌词设置").navigationBarTitleDisplayMode(.inline)
    .toolbar { Button("完成") { dismiss() } }
  }
  private var availability: String {
    guard let rich else { return "当前歌曲的歌词信息尚未加载。" }
    var parts = [rich.hasWords ? "支持逐字歌词" : "逐行歌词"]
    if !rich.hasTranslation { parts.append("无翻译") }
    if !rich.hasRomaji { parts.append("无罗马音") }
    return "当前歌曲：" + parts.joined(separator: "，") + "。"
  }
}

/// Lyricist, composer and arranger, as NetEase lists them in the lyric.
struct SongCredits: View {
  let song: Song
  var showStatus = false
  @Environment(Player.self) private var player
  @State private var credits: [LyricCredit]?
  @State private var failure: String?
  @State private var retry = 0
  var body: some View {
    Group {
      if let credits, !credits.isEmpty {
        Section("制作信息") {
          ForEach(credits.indices, id: \.self) { i in
            LabeledContent(credits[i].role, value: credits[i].names).textSelection(.enabled)
          }
        }
      } else if showStatus {
        if let failure {
          Button("读取失败，轻点重试") { retry += 1 }
          Text(failure).font(.footnote).foregroundStyle(.secondary)
        } else if credits != nil {
          Text("这首歌暂无制作署名").foregroundStyle(.secondary)
        } else {
          ProgressView("正在读取署名")
        }
      }
    }.task(id: retry) {
      failure = nil
      guard let id = song.remote?.id else { credits = []; return }
      if let local = DownloadCenter.center(id.platform).record(for: id)?.lyrics {
        credits = local.credits
        return
      }
      if player.current == song, let current = player.richLyrics {
        credits = current.credits
        return
      }
      do {
        let lyric = try await player.trackServices.cachedLyrics(for: id, owner: DownloadCenter.center(id.platform).cacheOwner)
        try Task.checkCancellation()
        credits = lyric.credits
      } catch {
        if !Task.isCancelled { failure = StreamDeck.describe(error) }
      }
    }
  }
}
