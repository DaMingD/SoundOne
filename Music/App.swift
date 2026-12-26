import AVFoundation
import SwiftUI

extension UserDefaults {
  static let musicPreferences: UserDefaults = {
    #if DEBUG
      if let suite = ProcessInfo.processInfo.environment["MUSIC_TEST_SUITE"],
        suite.hasPrefix("MusicUITest.")
      {
        return UserDefaults(suiteName: suite) ?? .standard
      }
    #endif
    return .standard
  }()
}

@main
struct PreviewApp: App {
  @State private var accounts = MusicAccounts()
  @State private var player = Player()
  var body: some Scene {
    WindowGroup {
      LaunchView().environment(player).environment(accounts).environment(player.cloud).tint(.pink)
        .defaultAppStorage(.musicPreferences)
        .task {
          player.musicAccounts = accounts
          accounts.onSessionChange = { [weak player] platform in
            player?.sessionChanged(for: platform)
          }
          player.cloud.attach(accounts)
          if accounts.qqSession == nil, let owner = accounts.savedQQOwner() {
            DownloadCenter.qq.use(account:owner, offlineOnly:true)
            player.activity.useQQ(account:owner)
          }
          async let restore: Void = accounts.restoreQQ()
          await player.cloud.refresh()
          await restore
        }

    }
  }
}

struct MainView: View {
  @Environment(Player.self) var player
  @Environment(\.scenePhase) var phase
  @Environment(\.colorScheme) private var scheme
  @Namespace private var playerZoom
  // Never feed per-frame accessory measurements back into TabView during layout.
  private final class AnchorSample { var rect = CGRect.zero }
  @State private var measured = AnchorSample()
  @State private var miniFrame = CGRect.zero
  @Environment(\.accessibilityReduceMotion) private var reduce
  #if DEBUG
    @State private var previewCloud = UserDefaults.standard.bool(forKey: "previewCloud")
  #endif
  @State private var full = UserDefaults.standard.bool(forKey: "showPlayer")
  @AppStorage("roamChannel") private var channel = RadioSelection.automatic
  @State private var tab = UserDefaults.standard.integer(forKey: "previewTab")
  @AppStorage("theme") var theme = 0
  var body: some View {
    TabView(selection: $tab) {
      Tab("主页", systemImage: "house.fill", value: 0) { NavigationStack { Home { channel = 3; tab = 2 } } }
      Tab("新发现", systemImage: "safari.fill", value: 1) { NavigationStack { Browse() } }
      Tab("漫游", systemImage: "dot.radiowaves.left.and.right", value: 2) {
        RoamView(preference: $channel).toolbarColorScheme(.dark, for: .tabBar)
      }
      Tab("资料库", systemImage: "music.note.square.stack.fill", value: 3) {
        NavigationStack { Library() }.id(DownloadCenter.shared.owner)
      }
      Tab(value: 4, role: .search) {
        NavigationStack { MusicSearch() }
          #if DEBUG
            .sheet(isPresented: $previewCloud) { CloudLibrary(query: "") }
          #endif
      }
    }
    .preferredColorScheme(theme == 0 ? nil : theme == 1 ? .light : .dark)
    .tabBarMinimizeBehavior(.onScrollDown)
    .miniPlayer(visible: tab != 2 && player.current.isOnline) {
        HStack {
          Button {
            miniFrame = measured.rect
            full = true
          } label: {
            HStack {
              Artwork(id: player.current.id, radius: 7, thumbnail: true).frame(width: 36, height: 36)
                .onGeometryChange(for: CGRect.self) {
                  $0.frame(in: .global)
                } action: { rect in
                  if !rect.isEmpty { measured.rect = rect }
                }
              VStack(alignment: .leading, spacing: 1) {
                Text(player.current.title).font(.subheadline.bold())
                Text(player.current.artist).font(.caption).foregroundStyle(.secondary)
              }.lineLimit(1)
              Spacer()
            }.contentShape(Rectangle()).accessibilityElement(children: .combine).accessibilityLabel(
              player.current.title)
          }.buttonStyle(.plain).accessibilityIdentifier("miniPlayer")
          Transport(compact: true)
        }.foregroundStyle(scheme == .dark ? Color.white : Color.black).padding(.horizontal, 16)
          .overlay(alignment: .bottom) {
            MiniProgress()
          }
    }
    // The tab accessory has its own hosting controller. Anchor zoom in the presenting hierarchy.
    .overlay {
      if !miniFrame.isEmpty && tab != 2 && player.current.isOnline {
        GeometryReader { geo in
          let origin = geo.frame(in: .global).origin
          Color.clear.frame(width: miniFrame.width, height: miniFrame.height)
            .matchedTransitionSource(id: "playing", in: playerZoom)
            .position(x: miniFrame.midX - origin.x, y: miniFrame.midY - origin.y)
        }.allowsHitTesting(false).accessibilityHidden(true)
      }
    }
    .fullScreenCover(isPresented: $full) {
      if reduce || miniFrame.isEmpty {
        NowPlaying()
      } else {
        NowPlaying().navigationTransition(.zoom(sourceID: "playing", in: playerZoom))
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) {
      note in
      guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
        let type = AVAudioSession.InterruptionType(rawValue: raw)
      else { return }
      let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
        .map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
      player.interruption(began: type == .began, shouldResume: options.contains(.shouldResume))
    }
    .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) {
      note in
      if let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
        let reason = AVAudioSession.RouteChangeReason(rawValue: raw)
      {
        player.routeChanged(reason)
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
      OnlineCatalog.releaseCoverMemory()
      player.releasePlaybackCaches()
    }
    .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereLostNotification)) { _ in
      player.mediaServicesLost()
    }
    .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification)) { _ in
      player.mediaServicesReset()
    }
    .onReceive(NotificationCenter.default.publisher(for: .openHeartMode)) { _ in
      channel = 3
      tab = 2
    }
    .onChange(of: phase) {
      player.background = phase == .background
      if phase == .active { player.foregrounded() }
      if phase != .active { player.activity.flushStats() }
      if phase != .active {
        player.save()
      } else if player.cloud.canRecover {
        player.cloud.recoverIfNeeded()
      } else if player.cloud.shouldRefreshDaily {
        Task { await player.cloud.refresh() }
      }
    }
    .overlay(alignment: .top) {
      if !full { PlaybackNotice() }
    }
    .alert(
      "播放", isPresented: Binding(get: { player.problem != nil }, set: { _ in player.problem = nil })
    ) {
      Button("好") { player.problem = nil }
    } message: {
      Text(player.problem ?? "")
    }
  }
}

extension View {
  @ViewBuilder fileprivate func miniPlayer<Bar: View>(visible: Bool, @ViewBuilder bar: () -> Bar)
    -> some View
  {
    if #available(iOS 26.1, *) {
      tabViewBottomAccessory(isEnabled: visible, content: bar)
    } else {
      tabViewBottomAccessory { if visible { bar() } }
    }
  }
}

private struct MiniProgress: View {
  @Environment(Player.self) private var player
  var body: some View {
    ProgressView(value: min(player.position, player.duration), total: max(0.001, player.duration)).tint(.secondary).scaleEffect(
      x: 1, y: 0.5
    ).padding(.horizontal, 25).offset(y: 8)
  }
}

struct PlaybackNotice: View {
  @Environment(Player.self) private var player
  @Environment(\.accessibilityReduceMotion) private var reduce
  @Environment(\.accessibilityReduceTransparency) private var opaque

  var body: some View {
    ZStack {
      if let notice = player.notice {
        Text(notice).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
          .padding(.horizontal, 16).padding(.vertical, 12)
          .background {
            if opaque {
              RoundedRectangle(cornerRadius: 19).fill(Color(uiColor: .secondarySystemBackground))
            } else {
              Color.clear.glassEffect(.regular, in: .rect(cornerRadius: 19))
            }
          }
          .padding(.horizontal, Layout.margin).padding(.top, 8)
          .allowsHitTesting(false)
          .transition(reduce ? .opacity : .move(edge: .top).combined(with: .opacity))
          .accessibilityIdentifier("playerNotice")
      }
    }.animation(reduce ? nil : .smooth(duration: 0.3), value: player.notice)
  }
}
