import SwiftUI
import CoreText

/// Break once per width/font change. Character boundaries are UTF-16 indices in Core Text.
struct LyricFragment {
  let text: String
  let start: Int
  let edges: [CGFloat]

  func progress(at characters: Double) -> Double {
    let local = characters - Double(start)
    guard local > 0 else { return 0 }
    guard local < Double(edges.count - 1), let width = edges.last, width > 0 else { return 1 }
    let i = Int(local)
    let x = edges[i] + (edges[i + 1] - edges[i]) * (local - Double(i))
    return min(1, max(0, x / width))
  }

  static func wrap(_ text: String, font: UIFont, width: CGFloat) -> [Self] {
    let source = NSAttributedString(string: text, attributes: [.font: font])
    let setter = CTTypesetterCreateWithAttributedString(source)
    var pieces: [Self] = []
    var start = text.startIndex
    var count = 0
    while start < text.endIndex {
      let at = start.utf16Offset(in: text)
      let length = CTTypesetterSuggestLineBreak(setter, at, max(1, width - 1))
      var end = text.index(after: start)
      while end < text.endIndex {
        let next = text.index(after: end)
        if next.utf16Offset(in: text) > at + length { break }
        end = next
      }
      let line = CTTypesetterCreateLine(setter, CFRange(location: at, length: end.utf16Offset(in: text) - at))
      let range = text[start..<end]
      var edges = range.indices.map { CTLineGetOffsetForStringIndex(line, $0.utf16Offset(in: text), nil) }
      edges.append(CTLineGetOffsetForStringIndex(line, end.utf16Offset(in: text), nil))
      pieces.append(Self(text: String(range), start: count, edges: edges))
      count += range.count
      start = end
    }
    return pieces
  }
}

final class LyricLayout {
  struct Spec: Equatable {
    let lines: [String]
    let extras: [LyricLine]?
    let width: CGFloat
    let size: CGFloat
    let translation: Bool
    let romaji: Bool
  }

  struct Row {
    let main: [LyricFragment]
    let reading: [LyricFragment]
    let translated: [LyricFragment]
    let top: CGFloat
    let height: CGFloat
    let anchor: CGFloat
  }

  let spec: Spec
  let rows: [Row]
  let mainFont: UIFont
  let subFont: UIFont
  let lineHeight: CGFloat
  let subHeight: CGFloat

  init(_ spec: Spec) {
    self.spec = spec
    let size = max(14, min(30, spec.width / 10.2) * spec.size)
    mainFont = .systemFont(ofSize: size, weight: .bold)
    subFont = .systemFont(ofSize: max(13, size * 0.55), weight: .semibold)
    lineHeight = ceil(mainFont.lineHeight) + 2
    subHeight = ceil(subFont.lineHeight) + 2
    var top: CGFloat = 0
    var result = [Row]()
    for (i, text) in spec.lines.enumerated() {
      let extra = spec.extras?.count == spec.lines.count ? spec.extras?[i] : nil
      let main = LyricFragment.wrap(text, font: mainFont, width: spec.width)
      let reading = LyricFragment.wrap(spec.romaji ? extra?.romaji ?? "" : "", font: subFont, width: spec.width)
      let translated = LyricFragment.wrap(spec.translation ? extra?.translation ?? "" : "", font: subFont, width: spec.width)
      let primary = CGFloat(main.count) * lineHeight
      let secondary = CGFloat(reading.count + translated.count) * subHeight
      let height = max(44, primary + secondary + (secondary > 0 ? 22 : 16))
      result.append(Row(main: main, reading: reading, translated: translated, top: top,
                        height: height, anchor: top + (height - secondary) / 2))
      top += height
    }
    rows = result
  }

  // Very long blocks may exceed the viewport. Keep their first and last lines reachable.
  func readingRange(_ row: Row, height: CGFloat) -> ClosedRange<CGFloat> {
    let first = min(row.anchor, row.top + height * 0.30)
    let last = max(first, row.top + row.height - height * 0.40)
    return first...last
  }

  func focusPoint(_ index: Int, height: CGFloat, progress: @autoclosure () -> Double) -> CGFloat {
    guard !rows.isEmpty else { return 0 }
    let row = rows[max(0, index)]
    let range = readingRange(row, height: height)
    guard index >= 0, range.lowerBound < range.upperBound, row.main.count > 1 else { return range.lowerBound }
    let character = progress() * Double(spec.lines[index].count)
    let fragment = row.main.lastIndex { Double($0.start) <= character } ?? 0
    let center = row.anchor + (CGFloat(fragment) - CGFloat(row.main.count - 1) / 2) * lineHeight
    return min(range.upperBound, max(range.lowerBound, center))
  }

  func restingPoint(_ point: CGFloat, height: CGFloat) -> CGFloat {
    guard !rows.isEmpty else { return 0 }
    var index = nearest(point)
    if index > 0 && rows[index].top > point { index -= 1 }
    if index + 1 < rows.count && rows[index + 1].top <= point { index += 1 }
    let range = readingRange(rows[index], height: height)
    if range.lowerBound == range.upperBound {
      return readingRange(rows[nearest(point)], height: height).lowerBound
    }
    return min(range.upperBound, max(range.lowerBound, point))
  }

  func nearest(_ point: CGFloat) -> Int {
    var low = 0, high = rows.count
    while low < high {
      let mid = (low + high) / 2
      if rows[mid].anchor < point { low = mid + 1 } else { high = mid }
    }
    guard low > 0 else { return 0 }
    if low == rows.count || point - rows[low - 1].anchor < rows[low].anchor - point { return low - 1 }
    return low
  }
}

struct LyricPreview: View {
  @Environment(Player.self) private var player
  @Environment(\.scenePhase) private var scene
  @Environment(\.accessibilityReduceMotion) private var reduce
  @State private var browsing: Double?
  @State private var resume: Task<Void, Never>?
  @State private var dragStart: Double?
  @GestureState private var dragging = false
  var preview: Double?
  let lines: [String]
  /// Start time of each line, from a timed source. Untimed lines remain browseable.
  var times: [Double]? = nil
  /// Word timing, translation and romaji per line, aligned with `lines`.
  var rich: [LyricLine]? = nil
  @AppStorage(LyricSettings.translationKey, store: .musicPreferences) private var showTranslation = true
  @AppStorage(LyricSettings.romajiKey, store: .musicPreferences) private var showRomaji = false
  @AppStorage(LyricSettings.scaleKey, store: .musicPreferences) private var scale = 1.0
  @AppStorage(LyricSettings.offsetKey, store: .musicPreferences) private var baseOffset = 0.0
  @AppStorage(LyricSettings.bluetoothKey, store: .musicPreferences) private var bluetoothOffset = 0.0
  @AppStorage(LyricSettings.airPlayKey, store: .musicPreferences) private var airPlayOffset = 0.0
  private var offset: Double {
    baseOffset + player.songOffset + (player.bluetoothOutput ? bluetoothOffset : player.audioOutput == .airplay ? airPlayOffset : 0)
  }
  private var extras: [LyricLine]? { rich?.count == lines.count ? rich : nil }
  @State private var layout: LyricLayout?

  private func follow(animated: Bool) {
    resume?.cancel()
    dragStart = nil
    withAnimation(animated && !reduce ? .smooth(duration: 0.36) : nil) { browsing = nil }
  }

  private func scheduleReturn() {
    resume?.cancel()
    guard player.advancing, browsing != nil, dragStart == nil, times?.count == lines.count else { return }
    resume = Task { @MainActor in
      do { try await Task.sleep(for: .seconds(3.5)) } catch { return }
      follow(animated: true)
    }
  }

  private func browse(from anchor: CGFloat, layout: LyricLayout, height: CGFloat) -> some Gesture {
    let lower = layout.rows.first.map { layout.readingRange($0, height: height).lowerBound } ?? 0
    let upper = layout.rows.last.map { layout.readingRange($0, height: height).upperBound } ?? 0
    return DragGesture(minimumDistance: 8)
      .updating($dragging) { _, active, _ in active = true }
      .onChanged { value in
        resume?.cancel()
        if dragStart == nil { dragStart = browsing ?? anchor }
        let raw = (dragStart ?? anchor) - value.translation.height
        let bounded = min(upper, max(lower, raw))
        let overshoot = raw - bounded
        browsing = bounded + (reduce ? 0 : overshoot / (3 + abs(overshoot) / 55))
      }
      .onEnded { value in
        dragStart = nil
        if let browsing {
          let velocity = value.predictedEndTranslation.height - value.translation.height
          let target = browsing - (reduce ? 0 : max(-180, min(180, velocity * 0.32)))
          withAnimation(reduce ? nil : .smooth(duration: 0.26)) {
            self.browsing = layout.restingPoint(target, height: height)
          }
        }
        scheduleReturn()
      }
  }

  var body: some View {
    GeometryReader { geo in
      let spec = LyricLayout.Spec(lines: lines, extras: extras, width: geo.size.width,
                                  size: min(1.25, max(0.8, scale)), translation: showTranslation, romaji: showRomaji)
      Group {
        if let layout, layout.spec == spec, !layout.rows.isEmpty {
          content(layout, size: geo.size)
        } else { Color.clear }
      }
      .onChange(of: spec, initial: true) {
        follow(animated: false)
        layout = geo.size.width > 0 ? LyricLayout(spec) : nil
      }
    }
    .onChange(of: dragging) {
      if !dragging && dragStart != nil { follow(animated: true) }
    }
    .onChange(of: player.advancing) { scheduleReturn() }
    .onChange(of: scene) { if scene != .active { follow(animated: false) } }
    .onChange(of: player.current.id) { follow(animated: false) }
    .onChange(of: preview != nil) { follow(animated: false) }
    .onDisappear { follow(animated: false) }
  }

  private func content(_ layout: LyricLayout, size: CGSize) -> some View {
    let timing = LyricTiming(times: times, count: lines.count,
                             interval: player.duration / Double(max(1, lines.count)), duration: player.duration)
    let correction = offset
    return TimelineView(.animation(minimumInterval: 1 / 30,
      paused: scene != .active || !player.advancing || preview != nil)) { _ in
      let clock = (preview ?? player.playbackTime) + correction
      let index = timing.focus(at: clock)
      let anchor = layout.focusPoint(index, height: size.height,
        progress: timing.progress(at: clock, index: index, extra: layout.spec.extras?[max(0, index)]))
      let point = browsing ?? anchor
      let first = max(0, layout.nearest(point - size.height) - 1)
      let last = min(layout.rows.count, layout.nearest(point + size.height) + 2)
      LyricRows(songID: player.current.id, layout: layout, visible: first..<last,
                index: index, preview: preview, timing: timing, offset: correction,
                browsing: browsing != nil) { follow(animated: true) }
        .equatable()
        .frame(width: size.width, alignment: .topLeading)
        .offset(y: size.height * 0.43 - point + layout.rows[first].top)
        .animation(reduce || preview != nil || browsing != nil ? nil : .smooth(duration: 0.28), value: anchor)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        .contentShape(Rectangle())
        .simultaneousGesture(browse(from: anchor, layout: layout, height: size.height))
    }
    .mask(LinearGradient(stops: [
      .init(color: .clear, location: 0), .init(color: .white, location: 0.13),
      .init(color: .white, location: 0.83), .init(color: .clear, location: 1)
    ], startPoint: .top, endPoint: .bottom))
    .overlay(alignment: .bottomTrailing) {
      if browsing != nil && dragStart == nil && times?.count == lines.count {
        Button { follow(animated: true) } label: {
          Label("回到当前", systemImage: "waveform").font(.caption.bold())
            .padding(.horizontal, 14).frame(height: 38).crystal()
        }.transition(.opacity)
      }
    }
  }
}

private struct LyricRows: View, Equatable {
  @Environment(Player.self) private var player
  @Environment(\.scenePhase) private var scene
  @Environment(\.accessibilityReduceMotion) private var reduce
  let songID: Int
  let layout: LyricLayout
  let visible: Range<Int>
  let index: Int
  let preview: Double?
  let timing: LyricTiming
  let offset: Double
  let browsing: Bool
  let follow: () -> Void

  static func == (a: Self, b: Self) -> Bool {
    a.songID == b.songID && a.layout === b.layout && a.index == b.index && a.visible == b.visible
      && a.preview == b.preview && a.timing == b.timing && a.offset == b.offset && a.browsing == b.browsing
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(visible, id: \.self) { i in
        row(i)
      }
    }.fixedSize(horizontal: false, vertical: true)
  }

  private func row(_ i: Int) -> some View {
    let block = layout.rows[i]
    let text = layout.spec.lines[i]
    let extra = layout.spec.extras?[i]
    let active = i == index
    let distance = Double(abs(i - max(index, 0)))
    let opacity = active ? 0.64 : browsing || index < 0 ? 0.65 : max(0.32, 0.56 - 0.07 * distance)
    return Button {
      guard let target = timing.target(i, offset: offset) else { return }
      player.seek(target, for: songID)
      follow()
    } label: {
      VStack(alignment: .leading, spacing: 0) {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(block.main.indices, id: \.self) { j in
            Text(verbatim: block.main[j].text).foregroundStyle(.white.opacity(opacity))
              .frame(height: layout.lineHeight)
          }
        }
        .overlay(alignment: .topLeading) {
          if active {
            TimelineView(.animation(minimumInterval: 1 / 60,
              paused: scene != .active || !player.advancing || preview != nil)) { _ in
              let clock = (preview ?? player.playbackTime) + offset
              let progress = timing.progress(at: clock, index: i, extra: extra)
              let characters = progress * Double(text.count)
              VStack(alignment: .leading, spacing: 0) {
                ForEach(block.main.indices, id: \.self) { j in
                  let piece = block.main[j]
                  SungWords(text: piece.text, progress: piece.progress(at: characters), reduce: reduce)
                    .frame(height: layout.lineHeight)
                }
              }
            }
          }
        }
        .font(Font(layout.mainFont)).fixedSize()
        secondary(block.reading, opacity: active ? 0.72 : opacity * 0.82)
        secondary(block.translated, opacity: active ? 0.88 : opacity)
      }
      .lineLimit(1)
      .scaleEffect(active || browsing ? 1 : 0.9, anchor: .leading)
      .frame(maxWidth: .infinity, minHeight: block.height, maxHeight: block.height, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .allowsHitTesting(timing.target(i, offset: offset) != nil)
    .accessibilityLabel(([text] + (block.reading + block.translated).map(\.text)).joined(separator: "，"))
    .accessibilityAddTraits(active ? .isSelected : [])
  }

  private func secondary(_ fragments: [LyricFragment], opacity: Double) -> some View {
    ForEach(fragments.indices, id: \.self) { j in
      Text(verbatim: fragments[j].text).font(Font(layout.subFont)).foregroundStyle(.white.opacity(opacity))
        .fixedSize().frame(height: layout.subHeight)
    }
  }
}

// Sweeps a line from left to right as it is sung.
private struct SungWords: View {
  let text: String
  let progress: Double
  let reduce: Bool
  var body: some View {
    // The active fragment supplies progress in typographic width.
    Text(verbatim: text).foregroundStyle(.white)
      .mask {
        GeometryReader { g in
          let feather = g.size.width / CGFloat(max(1, text.count)) * 0.44
          HStack(spacing: 0) {
            Color.white
            LinearGradient(colors: [.white, .clear], startPoint: .leading, endPoint: .trailing)
              .frame(width: feather)
          }
          .frame(width: g.size.width + feather)
          .offset(x: (progress - 1) * (g.size.width + feather))
        }
      }
      .shadow(color: .white.opacity(reduce ? 0 : 0.46), radius: 4)
      .fixedSize().accessibilityHidden(true)
  }
}

struct RadioLines: View {
  @Environment(Player.self) private var player
  @Environment(\.scenePhase) private var scene
  @Environment(\.accessibilityReduceMotion) private var reduce
  var active: Bool
  var preview: Double?
  let words: [String]
  var body: some View {
    TimelineView(
      .animation(
        minimumInterval: 1 / 30,
        paused: scene != .active || !active || !player.advancing || preview != nil)
    ) { _ in
      // Follow the same timestamps as the full-screen lyrics.
      let timing = LyricTiming(
        times: player.lyricTimes, count: words.count,
        interval: player.duration / Double(max(1, words.count)), duration: player.duration)
      let clock = (preview ?? player.playbackTime) + player.lyricOffset
      let focus = active ? timing.focus(at: clock) : -1
      let i = max(0, focus)
      let extra = player.richLyrics.flatMap { $0.lines.indices.contains(i) ? $0.lines[i] : nil }
      let progress = timing.progress(at: clock, index: focus, extra: extra)
      VStack(alignment: .leading, spacing: 6) {
        Text(words[i]).foregroundStyle(.white.opacity(active ? 0.5 : 1)).overlay(
          alignment: .leading
        ) { if focus >= 0 { SungWords(text: words[i], progress: progress, reduce: reduce) } }
        Text(i + 1 < words.count ? words[i + 1] : " ").foregroundStyle(.white.opacity(0.55))
      }.font(.title3.bold()).lineLimit(1).minimumScaleFactor(0.8).id(i).transition(.opacity)
        .animation(reduce ? nil : .easeInOut(duration: 0.22), value: i)
    }
  }
}

struct LyricTiming: Equatable {
  let times: [Double]?
  let count: Int
  let interval: Double
  let duration: Double
  private var timed: [Double]? { times?.count == count && count > 0 ? times : nil }
  func start(_ i: Int) -> Double { timed?[i] ?? Double(i) * interval }
  // Invert the display clock so the tapped line stays focused after a calibrated seek.
  func target(_ i: Int, offset: Double = 0) -> Double? {
    guard let timed, timed.indices.contains(i) else { return nil }
    return max(0, timed[i] - offset)
  }
  func focus(at elapsed: Double) -> Int {
    guard let timed, elapsed + 0.0005 >= timed[0] else { return -1 }
    return locate(elapsed).0
  }
  func progress(at clock: Double, index: Int, extra: LyricLine?) -> Double {
    guard index >= 0, index < count else { return 0 }
    if let sung = extra?.sweep(at: clock) { return sung }
    let length = span(index)
    return min(1, max(0, (clock - start(index)) / max(0.01, length * 0.8, length - 0.56)))
  }
  func span(_ i: Int) -> Double {
    guard let t = timed else { return interval }
    let end = i + 1 < t.count ? t[i + 1] : max(t[i] + 1, duration)
    return max(0.3, end - t[i])
  }
  /// Current line, progress through it, and its length.
  func locate(_ elapsed: Double) -> (Int, Double, Double) {
    guard let t = timed else {
      guard interval > 0, count > 0 else { return (0, 0, 1) }
      let phase = min(Double(count) - 0.0001, max(0, elapsed / interval))
      let index = Int(phase)
      return (index, phase - Double(index), interval)
    }
    // The last cue at or before the clock wins, including duplicate timestamps.
    var lower = 0
    var upper = t.count
    while lower < upper {
      let middle = lower + (upper - lower) / 2
      if t[middle] <= elapsed + 0.0005 { lower = middle + 1 } else { upper = middle }
    }
    let index = max(0, lower - 1)
    let length = span(index)
    return (index, min(1, max(0, (elapsed - t[index]) / length)), length)
  }
}

/// Parses LRC text such as `[01:02.30]歌词`, keeping lines with words, sorted by time.
enum LRC {
  static func parse(_ raw: [String]) -> (lines: [String], times: [Double])? {
    var credits = [LyricCredit]()
    let rows = RichLyrics.parseLRC(raw.joined(separator: "\n"), credits: &credits)
    guard !rows.isEmpty else { return nil }
    return (rows.map(\.1), rows.map(\.0))
  }
}
