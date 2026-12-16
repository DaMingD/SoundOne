import SwiftUI

struct LyricPreview: View {
  @Environment(Player.self) private var player
  @Environment(\.scenePhase) private var scene
  @Environment(\.accessibilityReduceMotion) private var reduce
  @State private var browsing: Double?
  @State private var resume: Task<Void, Never>?
  @State private var dragStart: Double?
  var preview: Double?
  let lines: [String]
  /// Start time of each line, from a timed source. Untimed lines remain browseable.
  var times: [Double]? = nil
  /// Word timing, translation and romaji per line, aligned with `lines`.
  var rich: [LyricLine]? = nil
  @AppStorage(LyricSettings.translationKey, store: .musicPreferences) private var showTranslation = true
  @AppStorage(LyricSettings.romajiKey, store: .musicPreferences) private var showRomaji = false
  @AppStorage(LyricSettings.scaleKey, store: .musicPreferences) private var scale = 1.0
  @AppStorage(LyricSettings.offsetKey, store: .musicPreferences) private var offset = 0.0
  private var extras: [LyricLine]? { rich?.count == lines.count ? rich : nil }
  private var subtitled: Bool {
    guard let extras else { return false }
    return (showTranslation && extras.contains { $0.translation != nil })
      || (showRomaji && extras.contains { $0.romaji != nil })
  }

  private func follow(animated: Bool) {
    resume?.cancel()
    dragStart = nil
    withAnimation(animated && !reduce ? .smooth(duration: 0.36) : nil) { browsing = nil }
  }

  private func browse(from anchor: Double, pitch: Double) -> some Gesture {
    DragGesture(minimumDistance: 8)
      .onChanged { value in
        resume?.cancel()
        if dragStart == nil { dragStart = browsing ?? anchor }
        let raw = (dragStart ?? anchor) - value.translation.height / pitch
        let bounded = min(Double(lines.count - 1), max(0, raw))
        let overshoot = raw - bounded
        browsing = bounded + (reduce ? 0 : overshoot / (3 + abs(overshoot)))
      }
      .onEnded { _ in
        dragStart = nil
        if let browsing {
          withAnimation(reduce ? nil : .smooth(duration: 0.24)) {
            self.browsing = min(Double(lines.count - 1), max(0, browsing.rounded()))
          }
        }
        resume = Task { @MainActor in
          do { try await Task.sleep(for: .seconds(2.6)) } catch { return }
          follow(animated: true)
        }
      }
  }

  var body: some View {
    GeometryReader { geo in
      let size = min(1.25, max(0.8, scale))
      let pitch = min(55, max(44, geo.size.height / 7.25)) * size * (subtitled ? 1.5 : 1)
      let focus = geo.size.height * 0.46
      let fontSize = min(30, geo.size.width / 10.2) * size
      let interval = player.duration / Double(lines.count)
      TimelineView(
        .animation(
          minimumInterval: 1 / 60, paused: scene != .active || !player.playing || preview != nil)
      ) {
        _ in
        let elapsed = (preview ?? player.playbackTime) + offset
        let timing = LyricTiming(
          times: times, count: lines.count, interval: interval, duration: player.duration)
        let index = timing.focus(at: elapsed)
        let anchor = Double(max(0, index))
        LyricRows(
          lines: lines, index: index, pitch: pitch, fontSize: fontSize,
          interval: interval, preview: preview, timing: timing, offset: offset,
          extras: extras, translation: showTranslation, romaji: showRomaji
        ) { follow(animated: true) }.equatable()
          .frame(width: geo.size.width, height: pitch * Double(lines.count), alignment: .topLeading)
          .offset(y: focus - pitch * (0.5 + (browsing ?? anchor)))
          .animation(reduce || preview != nil || browsing != nil ? nil : .smooth(duration: 0.22), value: index)
          .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
          .contentShape(Rectangle())
          .simultaneousGesture(browse(from: anchor, pitch: pitch))
      }
      .mask(
        LinearGradient(
          stops: [
            .init(color: .clear, location: 0), .init(color: .white, location: 0.16),
            .init(color: .white, location: 0.78), .init(color: .clear, location: 1),
          ], startPoint: .top, endPoint: .bottom))
    }
    .overlay(alignment: .bottomTrailing) {
      if browsing != nil && dragStart == nil {
        Button {
          follow(animated: true)
        } label: {
          Label("回到当前", systemImage: "waveform").font(.caption.bold())
            .padding(.horizontal, 14).frame(height: 38).crystal()
        }.transition(.opacity)
      }
    }
    .onChange(of: player.current.id) { follow(animated: false) }
    .onChange(of: preview != nil) { follow(animated: false) }
    .onDisappear { follow(animated: false) }
  }
}

// The layout is unchanged between transitions. Only the active line follows the audio clock.
private struct LyricRows: View, Equatable {
  @Environment(Player.self) private var player
  @Environment(\.scenePhase) private var scene
  @Environment(\.accessibilityReduceMotion) private var reduce
  let lines: [String]
  let index: Int
  let pitch: CGFloat
  let fontSize: CGFloat
  let interval: Double
  let preview: Double?
  let timing: LyricTiming
  let offset: Double
  let extras: [LyricLine]?
  let translation: Bool
  let romaji: Bool
  let follow: () -> Void

  static func == (a: Self, b: Self) -> Bool {
    a.index == b.index && a.pitch == b.pitch && a.fontSize == b.fontSize
      && a.interval == b.interval && a.preview == b.preview && a.lines == b.lines
      && a.timing == b.timing && a.offset == b.offset && a.extras == b.extras
      && a.translation == b.translation && a.romaji == b.romaji
  }
  private func subtitle(_ i: Int) -> String? {
    guard let line = extras?[i] else { return nil }
    let parts = [romaji ? line.romaji : nil, translation ? line.translation : nil].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: "  ")
  }
  var body: some View {
    let anchor = Double(max(index, 0))
    VStack(alignment: .leading, spacing: 0) {
      ForEach(lines.indices, id: \.self) { i in
        let distance = abs(Double(i) - anchor)
        let emphasis = index < 0 ? 0.0 : max(0, 1 - distance)
        let active = i == index
        Button {
          guard let target = timing.target(i, offset: offset) else { return }
          player.seek(target)
          follow()
        } label: {
          VStack(alignment: .leading, spacing: 3) {
          ZStack(alignment: .leading) {
            Text(lines[i]).foregroundStyle(
              .white.opacity(max(0.24, 0.49 - 0.09 * distance) + emphasis * 0.18))
            if active {
              TimelineView(
                .animation(
                  minimumInterval: 1 / 60,
                  paused: scene != .active || !player.playing || preview != nil)
              ) { _ in
                let span = timing.span(index)
                let clock = (preview ?? player.playbackTime) + offset
                let elapsed = clock - timing.start(index)
                // Word timing when NetEase provides it; otherwise sweep the line evenly.
                let sung = extras?[i].sweep(at: clock)
                  ?? min(1, max(0, elapsed / max(span * 0.8, span - 0.56)))
                SungWords(text: lines[i], progress: sung, reduce: reduce)
              }
            }
          }
          .font(.system(size: fontSize, weight: .bold))
          .lineLimit(1).fixedSize()
          if let sub = subtitle(i) {
            Text(sub).font(.system(size: fontSize * 0.52, weight: .semibold))
              .foregroundStyle(.white.opacity(0.34 + emphasis * 0.36)).lineLimit(1).fixedSize()
          }
          }
          .scaleEffect(0.81 + 0.19 * emphasis, anchor: .leading)
          .frame(maxWidth: .infinity, minHeight: pitch, maxHeight: pitch, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(timing.target(i, offset: offset) != nil)
        .accessibilityLabel(lines[i] + (subtitle(i).map { "，" + $0 } ?? ""))
        .accessibilityAddTraits(active ? .isSelected : [])
      }
    }
  }
}

// Sweeps a line from left to right as it is sung.
private struct SungWords: View {
  let text: String
  let progress: Double
  let reduce: Bool
  var body: some View {
    // A single mask sweeps the full line of equal-width Chinese glyphs.
    Text(text).foregroundStyle(.white)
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
        paused: scene != .active || !active || !player.playing || preview != nil)
    ) { _ in
      // Follow the same timestamps as the full-screen lyrics.
      let timing = LyricTiming(
        times: player.lyricTimes, count: words.count,
        interval: player.duration / Double(max(1, words.count)), duration: player.duration)
      let clock = (preview ?? player.playbackTime) + LyricSettings.offset
      let focus = active ? timing.focus(at: clock) : -1
      let i = max(0, focus)
      let progress = player.richLyrics.flatMap { $0.lines.indices.contains(i) ? $0.lines[i].sweep(at: clock) : nil } ?? timing.locate(clock).1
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
    let index = max(0, (t.lastIndex { $0 <= elapsed + 0.0005 }) ?? 0)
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
