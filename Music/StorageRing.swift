import SwiftUI

enum StoragePart: Int, CaseIterable, Identifiable {
  case covers, info, downloads, audio, lyrics
  var id: Int { rawValue }
  var label: String {
    switch self {
    case .audio: "播放缓存"
    case .lyrics: "歌词缓存"
    case .covers: "封面缓存"
    case .info: "歌曲信息"
    case .downloads: "已下载歌曲"
    }
  }
  var colors: [Color] {
    switch self {
    case .audio: [.cyan, .blue]
    case .lyrics: [.yellow, .orange]
    case .covers:
      [Color(red: 0.68, green: 0.46, blue: 1), Color(red: 0.35, green: 0.29, blue: 0.97)]
    case .info:
      [Color(red: 1, green: 0.39, blue: 0.43), Color(red: 0.98, green: 0.09, blue: 0.35)]
    case .downloads:
      [Color(red: 0.3, green: 0.85, blue: 0.75), Color(red: 0.05, green: 0.62, blue: 0.55)]
    }
  }
}

struct StorageRing: View {
  let shares: [Double]
  @Binding var selected: StoragePart?
  @Environment(\.accessibilityReduceMotion) private var reduce
  @Environment(\.scenePhase) private var phase
  @State private var visible = false
  @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
  private let turn = 2 * Double.pi

  var body: some View {
    ZStack {
      ForEach(StoragePart.allCases) { part in
        let start = shares.prefix(part.id).reduce(0, +)
        let share = shares[part.id]
        RingSlice(start: start, share: share)
          .fill(
            LinearGradient(colors: part.colors, startPoint: .topLeading, endPoint: .bottomTrailing)
          )
          .opacity(selected == nil || selected == part ? 1 : 0.34)
          .scaleEffect(selected == part ? 1.045 : 1)
      }
      RingFlow(paused: reduce || !visible || phase != .active || lowPower)
        .mask {
          ZStack {
            ForEach(StoragePart.allCases) { part in
              RingSlice(start: shares.prefix(part.id).reduce(0, +), share: shares[part.id])
                .opacity(selected == nil || selected == part ? 1 : 0.22)
            }
          }
        }.allowsHitTesting(false)
    }
    .animation(reduce ? nil : .smooth(duration: 0.44), value: shares)
    .animation(reduce ? nil : .snappy(duration: 0.28), value: selected)
    .aspectRatio(1, contentMode: .fit)
    .contentShape(Circle())
    .onTapGesture(coordinateSpace: .local) { point in
      select(point)
    }
    .onGeometryChange(for: CGFloat.self) {
      $0.size.width
    } action: {
      width = $0
    }
    .sensoryFeedback(.selection, trigger: selected)
    .onScrollVisibilityChange(threshold: 0.1) { visible = $0 }
    .onDisappear { visible = false }
    .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
      lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    }
  }
  @State private var width: CGFloat = 0
  private func select(_ point: CGPoint) {
    let x = point.x - width / 2
    let y = point.y - width / 2
    if hypot(x, y) < width * 0.277 {
      selected = nil
      return
    }
    let fraction = ((atan2(y, x) + turn * 1.25) / turn).truncatingRemainder(dividingBy: 1)
    var boundary = 0.0
    for part in StoragePart.allCases {
      boundary += shares[part.id]
      if fraction < boundary {
        selected = selected == part ? nil : part
        return
      }
    }
  }
}

private struct RingSlice: Shape {
  var start: Double
  var share: Double
  var animatableData: AnimatablePair<Double, Double> {
    get { AnimatablePair(start, share) }
    set {
      start = newValue.first
      share = newValue.second
    }
  }
  func path(in rect: CGRect) -> Path {
    let radius = min(rect.width, rect.height) * 0.47
    let center = CGPoint(x: rect.midX, y: rect.midY)
    let inset = min(0.0025, share * 0.12, max(0, 1 - share) * 0.1)
    guard share > 0 else { return Path() }
    var arc = Path()
    arc.addArc(
      center: center, radius: radius * 0.795, startAngle: .turns(start + inset - 0.25),
      endAngle: .turns(start + share - inset - 0.25), clockwise: false)
    return arc.strokedPath(.init(lineWidth: radius * 0.41))
  }
}
extension Angle {
  fileprivate static func turns(_ n: Double) -> Angle { .radians(n * 2 * Double.pi) }
}

// Only this transparent layer redraws during steady playback. The arcs and text stay still.
private struct RingFlow: View {
  let paused: Bool
  private struct Particle {
    let origin, lane, speed, radius, phase: Double
    init(_ i: Int) {
      let n = Double(i)
      origin = n * 2.399963
      lane = (n * 0.381966 + n * n * 0.037).truncatingRemainder(dividingBy: 1)
      speed = 0.128 + 0.034 * Double(i % 4)
      radius = 0.6 + 0.86 * abs(sin(n * 7.1))
      phase = n * 0.829
    }
  }
  private static let particles = (0..<84).map(Particle.init)
  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: paused)) { tick in
      let t = paused ? 0 : tick.date.timeIntervalSinceReferenceDate
      Canvas { context, size in
        let r = size.width * 0.47
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let note = context.resolve(Image(systemName: "music.note").symbolRenderingMode(.monochrome))

        for j in 0..<3 {
          let a = t * 0.24 + Double(j) * 2.094
          let pt = CGPoint(x: center.x + r * 0.79 * cos(a), y: center.y + r * 0.79 * sin(a))
          context.fill(
            Path(ellipseIn: CGRect(x: pt.x - 55, y: pt.y - 55, width: 110, height: 110)),
            with: .radialGradient(
              Gradient(colors: [.white.opacity(0.21), .clear]), center: pt, startRadius: 1,
              endRadius: 55))
        }
        for (i, p) in Self.particles.enumerated() {
          let a = p.origin + t * p.speed + 0.085 * sin(t * 0.52 + p.phase)
          let d = r * (0.665 + 0.26 * p.lane + 0.04 * sin(3 * a - 0.55 * t + p.lane * 2))
          let pt = CGPoint(x: center.x + d * cos(a), y: center.y + d * sin(a))
          let light = (1 + sin(p.phase + t * 1.25)) * 0.5
          if i.isMultiple(of: 11) {
            var icon = note
            icon.shading = .color(.white.opacity(0.22 + light * 0.24))
            context.draw(icon, in: CGRect(x: pt.x - 4, y: pt.y - 6, width: 8, height: 12))
          } else if i.isMultiple(of: 6) {
            var trail = Path()
            trail.addArc(
              center: center, radius: d, startAngle: .radians(a - 0.09), endAngle: .radians(a),
              clockwise: false)
            context.stroke(
              trail, with: .color(.white.opacity(0.12 + 0.25 * light)),
              style: .init(lineWidth: 1.4, lineCap: .round))
          } else {
            let s = p.radius
            context.fill(
              Path(ellipseIn: CGRect(x: pt.x - s, y: pt.y - s, width: 2 * s, height: 2 * s)),
              with: .color(.white.opacity(0.24 + 0.49 * light)))
          }
        }
      }
    }
  }
}
