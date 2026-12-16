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
      credits = plainCredits
      base = plain.map { LyricLine(time: $0.0, text: $0.1) }
    } else {
      base = words
    }
    // Leading credit lines such as "作词 : 周杰伦" belong in the credits, not on screen.
    while let first = base.first, let credit = credit(from: first.text) {
      if !credits.contains(credit) { credits.append(credit) }
      base.removeFirst()
    }
    var ignored = [LyricCredit]()
    let trans = parseLRC(translation ?? "", credits: &ignored)
    let roma = parseLRC(romaji ?? "", credits: &ignored)
    for i in base.indices {
      base[i].translation = match(base[i].time, in: trans)
      base[i].romaji = match(base[i].time, in: roma)
    }
    result.lines = base
    result.credits = credits
    let text = base.map(\.text).joined()
    result.pureMusic = base.count <= 2 && (text.contains("纯音乐") || text.isEmpty)
    return result
  }

  /// A translation line belongs to the lyric line that starts at (nearly) the same moment.
  private static func match(_ time: Double, in rows: [(Double, String)]) -> String? {
    guard let best = rows.min(by: { abs($0.0 - time) < abs($1.0 - time) }), abs(best.0 - time) < 0.6 else { return nil }
    let text = best.1.trimmingCharacters(in: .whitespaces)
    return text.isEmpty || text == "//" ? nil : text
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
    let word = /\((\d+),(\d+),\d+\)([^(]*)/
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
      let body = timed.map(\.text).joined().trimmingCharacters(in: .whitespaces)
      if timed.isEmpty {
        let plain = rest.trimmingCharacters(in: .whitespaces)
        if !plain.isEmpty { lines.append(LyricLine(time: start, end: start + length, text: plain)) }
        continue
      }
      guard !body.isEmpty else { continue }
      lines.append(LyricLine(time: start, end: start + length, text: body, words: timed))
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
  static let translationKey = "lyrics.translation"
  static let romajiKey = "lyrics.romaji"
  static let scaleKey = "lyrics.scale"
  static var offset: Double { UserDefaults.musicPreferences.double(forKey: offsetKey) }
  static var showsTranslation: Bool { UserDefaults.musicPreferences.object(forKey: translationKey) as? Bool ?? true }
  static var showsRomaji: Bool { UserDefaults.musicPreferences.bool(forKey: romajiKey) }
  static var scale: Double {
    let v = UserDefaults.musicPreferences.double(forKey: scaleKey)
    return v == 0 ? 1 : min(1.25, max(0.8, v))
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
        Stepper(value: $offset, in: -5...5, step: 0.05) {
          LabeledContent("歌词偏移", value: offset == 0 ? "0 秒" : String(format: "%+.2f 秒", offset))
        }
        if offset != 0 { Button("恢复默认") { offset = 0 } }
      } footer: {
        Text("歌词比声音慢时调大，快时调小。点击歌词也会按这个偏移量跳转。")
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
  @Environment(Player.self) private var player
  @State private var credits: [LyricCredit] = []
  var body: some View {
    Group {
      if !credits.isEmpty {
        Section("制作信息") {
          ForEach(credits.indices, id: \.self) { i in LabeledContent(credits[i].role, value: credits[i].names) }
        }
      }
    }.task {
      guard let id = song.remote?.id else { return }
      if let lyric = try? await player.cloud.service.richLyrics(for: id) { credits = lyric.credits }
    }
  }
}
