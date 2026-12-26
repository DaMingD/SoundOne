import SwiftUI

struct CoverLight: View {
  let id: Int
  let playing: Bool
  @Environment(\.accessibilityReduceMotion) private var reduce
  @Environment(\.scenePhase) private var phase
  private var animate: Bool { playing && !reduce && phase == .active }
  @State private var drift = false
  private struct Request: Equatable {
    let id: Int
    let active: Bool
    let recovery: Int
  }
  // NSCache can be purged while the phone is locked. Retain only the visible
  // artwork and, briefly, the image fading out during a track transition.
  @State private var loaded: (id: Int, image: UIImage)?
  @State private var outgoing: UIImage?
  @State private var mix = 0.0

  private func light(_ image: UIImage, _ w: CGFloat, _ h: CGFloat) -> some View {
    Image(uiImage: image).resizable().scaledToFill()
      .frame(width: w, height: h).clipped()
      .saturation(1.32).blur(radius: 25, opaque: true)
      .drawingGroup(opaque: true)
      .id(phase == .active)
      .scaleEffect(drift ? 1.17 : 1.08)
      .offset(x: drift ? -w * 0.05 : w * 0.02, y: drift ? h * 0.02 : -h * 0.02)
      .overlay {
        RadialGradient(
          colors: [.white.opacity(0.17), .clear], center: drift ? .trailing : .topLeading,
          startRadius: 0, endRadius: w * 1.25
        ).blendMode(.softLight)
      }

  }
  var body: some View {
    GeometryReader { g in
      let w = g.size.width
      let h = g.size.height
      ZStack {
        LinearGradient(colors: [Color(red: 0.31, green: 0.29, blue: 0.42),
                                Color(red: 0.12, green: 0.14, blue: 0.2)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
        if let image = loaded?.id == id ? loaded?.image : OnlineCatalog.cachedImage(id) {
          light(image, w, h)
        }
        if let outgoing {
          light(outgoing, w, h).opacity(mix).transition(.identity)
        }
        LinearGradient(
          stops: [
            .init(color: .black.opacity(0.21), location: 0),
            .init(color: .black.opacity(0.05), location: 0.32),
            .init(color: .black.opacity(0.2), location: 0.52),
            .init(color: .black.opacity(0.49), location: 0.84),
            .init(color: .black.opacity(0.59), location: 1),
          ], startPoint: .top, endPoint: .bottom)
      }.frame(width: w, height: h).clipped()
        .onChange(of: id) { old, new in
          let previous = loaded?.id == old ? loaded?.image : OnlineCatalog.cachedImage(old)
          if loaded?.id != new { loaded = nil }
          guard !reduce, phase == .active, let previous else {
            outgoing = nil
            return
          }
          var immediate = Transaction()
          immediate.disablesAnimations = true
          withTransaction(immediate) {
            outgoing = previous
            mix = 1
          }
          withAnimation(.easeOut(duration: 0.48)) {
            mix = 0
          } completion: {
            if outgoing === previous && mix == 0 { outgoing = nil }
          }
        }
        .task(id: animate) {
          guard animate else { return }
          while !Task.isCancelled {
            withAnimation(.easeInOut(duration: 9)) { drift.toggle() }
            do { try await Task.sleep(for: .seconds(9)) } catch { return }
          }
        }
    }.ignoresSafeArea().allowsHitTesting(false)
    .task(id: Request(id:id,active:phase == .active,recovery:NetworkMonitor.shared.recovery)) {
      guard phase == .active, loaded?.id != id else { return }
      if let image = OnlineCatalog.cachedImage(id) {
        loaded = (id, image)
        return
      }
      guard id < 0 else { return }
      for attempt in 0..<4 {
        if attempt > 0 {
          do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
        if let image = await OnlineCatalog.shared.loadImage(id), !Task.isCancelled {
          loaded = (id, image)
          return
        }
      }
    }
  }
}

extension View {
  func crystal() -> some View {
    modifier(CrystalSurface())
  }
}

private struct CrystalSurface: ViewModifier {
  @Environment(\.accessibilityReduceTransparency) private var solid
  @Environment(\.colorSchemeContrast) private var contrast
  func body(content: Content) -> some View {
    if solid {
      content.background(Color(white: 0.21), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.38)).allowsHitTesting(false))
    } else {
      content.background(.black.opacity(contrast == .increased ? 0.53 : 0.16), in: Capsule())
        .background(
          LinearGradient(
            colors: [.white.opacity(0.16), .white.opacity(0.055), .white.opacity(0.14)],
            startPoint: .topLeading, endPoint: .bottomTrailing), in: Capsule()
        )
        .glassEffect(.clear.interactive(), in: Capsule())
        .overlay(
          Capsule().strokeBorder(
            LinearGradient(
              colors: [.white.opacity(0.68), .white.opacity(0.08), .white.opacity(0.34)],
              startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8
          ).allowsHitTesting(false)
        )
        .shadow(color: .black.opacity(0.1), radius: 8, y: 4)
    }
  }
}

struct PlaybackBar: View {
  let title: String
  let fraction: Double
  var knob = false
  var cancel: (() -> Void)? = nil
  let update: (Double, Bool) -> Void
  @GestureState private var dragging = false
  private var value: Double { min(max(fraction, 0), 1) }
  var body: some View {
    GeometryReader { g in
      let width = max(1, g.size.width)
      let height: CGFloat = dragging ? 12 : 7
      ZStack(alignment: .leading) {
        Capsule().fill(.white.opacity(0.24)).overlay(
          Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.7))
        Rectangle().fill(.white.opacity(knob ? 0.88 : 0.65)).frame(width: width * value)
      }.frame(width: width, height: height).clipShape(Capsule())
        .overlay(alignment: .leading) {
          if knob || dragging {
            Circle().fill(.white).frame(width: height, height: height).offset(
              x: (width - height) * value
            ).shadow(color: .white.opacity(0.55), radius: 4)
          }
        }
        .animation(.smooth(duration: 0.16), value: dragging)
        .frame(height: 38).contentShape(Rectangle())
        .gesture(
          DragGesture(minimumDistance: 0)
            .updating($dragging) { _, v, _ in v = true }
            .onChanged { update(min(max($0.location.x / width, 0), 1), false) }
            .onEnded { update(min(max($0.location.x / width, 0), 1), true) })
    }.frame(height: 38)
      .onChange(of: dragging) { if !dragging { cancel?() } }
      .sensoryFeedback(.impact(weight: .light), trigger: dragging) { _, pressed in pressed }
      .accessibilityElement().accessibilityLabel(title).accessibilityValue("\(Int(value*100))%")
      .accessibilityAdjustableAction { direction in
        update(min(1, max(0, value + (direction == .increment ? 0.05 : -0.05))), true)
      }
  }
}
