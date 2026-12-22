import SwiftUI

struct LaunchView: View {
  @AppStorage("passedWelcome") private var passed = false
  @AppStorage("theme") private var theme = 0
  @Environment(\.accessibilityReduceMotion) private var reduce
  var body: some View {
    ZStack {
      if passed || UserDefaults.standard.bool(forKey: "showPlayer") {
        MainView().transition(.opacity)
      } else {
        WelcomeView { passed = true }.transition(.opacity)
      }
    }.animation(reduce ? nil : .easeInOut(duration: 0.38), value: passed)
      .preferredColorScheme(theme == 0 ? nil : theme == 1 ? .light : .dark)
  }
}

/// A fan of this week's new NetEase album covers. Vinyl placeholders stand in until they arrive.
private struct Fan: View {
  @Environment(Player.self) private var player
  @State private var albums: [CloudAlbum] = []
  @State private var spread = false
  @State private var float = false
  @Environment(\.accessibilityReduceMotion) private var reduce
  let layers: [(Double, Double, Double)] = [
    (-0.213, -0.157, 0.228), (0.213, -0.157, 0.234),
    (-0.363, 0.023, 0.226), (0.363, 0.023, 0.226),
    (-0.222, 0.197, 0.235), (0.222, 0.197, 0.235), (0, 0.013, 0.36),
  ]
  var body: some View {
    GeometryReader { geo in
      let width = min(geo.size.width, geo.size.height * 1.52)
      ZStack {
        LinearGradient(
          colors: [.purple, .pink, .orange], startPoint: .leading, endPoint: .trailing
        )
        .frame(width: width * 0.76, height: width * 0.45).blur(radius: 50).opacity(0.24)
        ForEach(layers.indices, id: \.self) { n in
          let item = layers[n]
          let side = width * item.2
          let open = spread || reduce
          let album = n < albums.count ? albums[n] : nil
          CloudCover(url: album?.cover, seed: ["晴", "夜", "海", "风", "雨", "光", "歌"][n], side: side)
            .overlay(
              RoundedRectangle(cornerRadius: side * 0.13).strokeBorder(
                .white.opacity(0.22), lineWidth: 0.7)
            )
            .shadow(color: .black.opacity(0.18), radius: 10, y: 7)
            .offset(y: float && !reduce ? (n.isMultiple(of: 2) ? -3 : 3) : 0)
            .scaleEffect(open ? 1 : 0.72)
            .offset(x: open ? width * item.0 : 0, y: open ? width * item.1 : 0)
            .opacity(open || n == 6 ? 1 : 0)
            .animation(
              reduce ? nil : .spring(duration: 0.72, bounce: 0.12).delay(Double(n % 3) * 0.045),
              value: spread)
        }
      }.frame(width: geo.size.width, height: geo.size.height)
    }.accessibilityHidden(true)
      .onAppear { spread = true }
      .task { albums = (try? await player.cloud.service.newAlbums(limit: 7)) ?? [] }
      .task(id: reduce) {
        guard !reduce else { return }
        do { try await Task.sleep(for: .seconds(0.95)) } catch { return }
        withAnimation(.easeInOut(duration: 3.5).repeatForever(autoreverses: true)) { float = true }
      }
  }
}

struct WelcomeView: View {
  @Environment(MusicAccounts.self) private var accounts
  @Environment(\.accessibilityReduceMotion) private var reduce
  let finish: () -> Void
  var body: some View {
    GeometryReader { geo in
      ScrollView {
        VStack(spacing: 0) {
          Spacer(minLength: 8)
          Fan().frame(height: min(geo.size.height * 0.31, geo.size.width * 0.64))
          Spacer(minLength: 20)
          Text("你的音乐，汇聚于此").font(.system(.largeTitle, weight: .bold)).minimumScaleFactor(0.72)
            .lineLimit(1)
          Text("选择要连接的音乐账号，\n也可以先以游客身份听听今天的推荐。").font(.body).multilineTextAlignment(.center)
            .lineSpacing(4).padding(.top, 11)
          Spacer(minLength: 24)
          VStack(spacing: 12) {
            CloudEntry()
            Divider()
            QQAccountEntry()
          }.padding(14).background(
            Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 19)
          ).padding(.bottom, 14)
          Spacer(minLength: 20)
          Text(
            accounts.verified[.cloud] != nil
              ? "已连接网易云音乐，资料库正在同步。" : (accounts.verified[.qq] != nil ? "已连接 QQ 音乐" : "稍后也可在个人中心连接账号。")
          )
          .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
          .padding(.bottom, 16)
          if !accounts.verified.isEmpty {
            Button(action: finish) {
              Text("继续").font(.headline).foregroundStyle(.white).frame(
                maxWidth: .infinity, minHeight: 50
              ).background(.pink, in: Capsule())
            }.buttonStyle(.plain).accessibilityIdentifier("continue")
          } else {
            Button("暂不登录，先逛逛") {
              finish()
            }.font(.headline).foregroundStyle(.pink).frame(maxWidth: .infinity, minHeight: 50)
              .background(.quaternary, in: Capsule()).buttonStyle(.plain)
              .accessibilityIdentifier("skip")
          }
        }.padding(.horizontal, 20).frame(maxWidth: 520).frame(maxWidth: .infinity).frame(
          minHeight: geo.size.height)
      }.scrollBounceBehavior(.basedOnSize)
    }
  }
}
