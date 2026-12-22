import AVKit
import SwiftUI

private struct OutputPicker: UIViewRepresentable {
  func makeUIView(context: Context) -> AVRoutePickerView {
    let v = AVRoutePickerView()
    v.tintColor = .white
    v.activeTintColor = .systemPink
    return v
  }
  func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct NowPlaying: View {
  @Environment(Player.self) var player
  @Environment(\.dismiss) var dismiss
  @State private var panel = UserDefaults.standard.integer(forKey: "panel")
  @State private var lyricSettings = false
  @Namespace private var artworkSpace
  @Environment(\.accessibilityReduceMotion) private var reduce
  @GestureState(resetTransaction: Transaction(animation: .spring(duration: 0.32, bounce: 0.07)))
  private var pull: CGFloat = 0
  @State private var closingOffset: CGFloat?
  private var distance: CGFloat { reduce ? 0 : min(420, closingOffset ?? pull) }
  private var collapse: some Gesture {
    DragGesture(minimumDistance: 10, coordinateSpace: .global).updating($pull) { value, state, _ in
      if value.translation.height > abs(value.translation.width) {
        state = value.translation.height
      }
    }.onEnded { value in
      if value.translation.height > abs(value.translation.width)
        && value.translation.height > 16
        && (value.translation.height > 104 || value.predictedEndTranslation.height > 230)
      {
        closingOffset = value.translation.height
        dismiss()
      }
    }
  }
  @State private var detailItem: QQPage.Item?
  @State private var addingSong: Song?
  @State private var seeking: Double?
  var body: some View {

    GeometryReader { geo in
      VStack(spacing: 0) {
        Button {
          dismiss()
        } label: {
          Capsule().fill(.white.opacity(0.5)).frame(width: 40, height: 5).frame(
            width: 120, height: 44
          ).contentShape(Rectangle())
        }.accessibilityLabel("收起").simultaneousGesture(collapse)
        if panel == 0 {
          Spacer()
          let side = min(geo.size.width * 0.77, geo.size.height * 0.4)
          Artwork(id: player.current.id, radius: 21).frame(width: side, height: side)
            .overlay(
              RoundedRectangle(cornerRadius: 21).strokeBorder(.white.opacity(0.17), lineWidth: 1)
            )
            .id(player.current.id).transition(.opacity).matchedGeometryEffect(
              id: "cover", in: artworkSpace
            )
            .shadow(
              color: .black.opacity(0.33), radius: 22, y: 14
            )
            .accessibilityIdentifier("playerCover")
            .gesture(collapse)
            .animation(reduce ? nil : .smooth(duration: 0.34), value: player.current.id)
          Spacer()
        }
        HStack(spacing: 12) {
          if panel != 0 {
            Artwork(id: player.current.id, radius: 9, thumbnail: true).frame(width: 62, height: 62)
              .matchedGeometryEffect(id: "cover", in: artworkSpace)
          }
          VStack(alignment: .leading, spacing: 3) {
            Text(player.current.title).font(panel == 0 ? .title2.bold() : .headline)
              .accessibilityIdentifier("playerTitle")
            Text(player.current.artist).foregroundStyle(.secondary)
          }.lineLimit(1).contentTransition(.opacity)
            .animation(reduce ? nil : .smooth(duration: 0.28), value: player.current.id)
          Spacer()
          let saving = player.current.remote.map { player.qqLibrary.pending.contains($0.id) } ?? false
          Button("喜欢", systemImage: player.favorite ? "heart.fill" : "heart") { player.like() }
            .disabled(saving).opacity(saving ? 0.35 : 1)
            .overlay { if saving { ProgressView().controlSize(.small) } }
            .accessibilityValue(saving ? "正在同步" : player.favorite ? "已喜欢" : "未喜欢")
            .foregroundStyle(player.favorite ? Color.pink : .white).frame(width: 40, height: 40)
            .crystal()
            .symbolEffect(.bounce, value: player.favorite)
          Menu {
            Section {
              Picker("播放模式", selection: Binding(get: { player.mode }, set: { player.setMode($0) })) {
                ForEach(PlayMode.allCases, id: \.self) { Label($0.title, systemImage: $0.icon).tag($0) }
              }
              Button(player.cloud.account == nil && player.musicAccounts?.verified[.qq] != nil ? "私人漫游" : "心动模式", systemImage: "heart.circle") {
                NotificationCenter.default.post(name: .openHeartMode, object: nil)
                dismiss()
              }
            }
            Button("下一首", systemImage: "forward.fill") { player.move(1) }
            Button("播放队列", systemImage: "list.bullet") { panel = 3 }
            if (player.current.platform == .qq && player.musicAccounts?.qqSession != nil) ||
                (player.current.platform == .cloud && player.cloud.account != nil) {
              Button("添加到歌单",systemImage:"text.badge.plus") { addingSong = player.current }
            }
            QQTrackLinks(track:player.current.remote) { detailItem = $0 }
            Button("评论", systemImage: "bubble.left") { panel = 2 }
            Section("歌词") {
              if let line = player.currentLyricLine {
                ShareLink(item: "「\(line)」—— \(player.current.title) · \(player.current.artist)") {
                  Label("分享当前歌词", systemImage: "quote.bubble")
                }
              }
              Button("歌词设置", systemImage: "textformat.size") { lyricSettings = true }
            }
          } label: {
            Image(systemName: "ellipsis").frame(width: 40, height: 40).crystal()
          }
        }.labelStyle(.iconOnly).font(.title3)
        if panel != 0 {
          Group {
            switch panel {
            case 1:
              let lines = player.lyrics
              if player.richLyrics?.pureMusic == true {
                ContentUnavailableView("纯音乐，请欣赏", systemImage: "music.note")
              } else if lines.isEmpty && player.loadingLyrics {
                ProgressView("正在加载歌词")
              } else if lines.isEmpty && player.lyricsFailed {
                ContentUnavailableView {
                  Label("歌词加载失败", systemImage: "quote.bubble")
                } actions: {
                  Button("重新加载歌词") { player.retryLyrics() }.buttonStyle(.bordered)
                }
              } else if lines.isEmpty {
                ContentUnavailableView("暂无歌词", systemImage: "quote.bubble")
              } else {
                LyricPreview(preview: seeking, lines: lines, times: player.lyricTimes,
                             rich: player.richLyrics?.lines).id(player.current.id)
              }
            case 2:
              SongComments(song: player.current)
            default:
              QueueList(dark: true)
            }
          }.padding(.vertical, 14).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        SongProgress(seeking: $seeking)
        HStack {
          Button(player.mode.title, systemImage: player.mode.icon) { player.setMode(player.mode.next) }
            .font(.system(size: 19)).opacity(player.mode == .sequence ? 0.6 : 1)
            .accessibilityIdentifier("playMode")
          Spacer()
          Button("上一首", systemImage: "backward.fill") { player.previousTrack() }
          Spacer()
          Button {
            player.toggle()
          } label: {
            Image(systemName: player.playbackRequested ? "pause.fill" : "play.fill").contentTransition(
              .symbolEffect(.replace)
            ).font(.system(size: 34))
              .frame(width: 72, height: 72).crystal()
          }.accessibilityLabel(player.playbackRequested ? "暂停" : "播放")
            .overlay(alignment: .bottom) {
              if player.buffering || player.waitingForNetwork {
                ProgressView().controlSize(.small).allowsHitTesting(false)
              }
            }
          Spacer()
          Button("下一首", systemImage: "forward.fill") { player.move(1) }
          Spacer()
          Button("心动模式", systemImage: "heart.circle") {
            NotificationCenter.default.post(name: .openHeartMode, object: nil)
            dismiss()
          }.font(.system(size: 19)).opacity(0.6)
        }.font(.system(size: 32)).labelStyle(.iconOnly).padding(.horizontal, 6).padding(
          .vertical, geo.size.height * 0.025)
        HStack {
          Image(systemName: "speaker.fill")
          PlaybackBar(title: "试听音量", fraction: Double(player.volume)) { fraction, ended in
            player.volume = Float(fraction)
            if ended { player.save() }
          }
          Image(systemName: "speaker.wave.3.fill")
        }.font(.caption).opacity(0.75)
        HStack {
          tab(1, "歌词", "quote.bubble")
          tab(2, "评论", "text.bubble")
          VStack(spacing: 3) {
            OutputPicker().frame(width: 44, height: 34)
              .accessibilityLabel("选择音频输出，当前为" + player.audioOutput.title)
            Text(player.bluetoothOutput ? "蓝牙" : "AirPlay").font(.caption)
          }.frame(maxWidth: .infinity).opacity(0.75)
          tab(3, "队列", "list.bullet")
        }.padding(.vertical, 16)
      }.padding(.horizontal, 30).frame(width: geo.size.width, height: geo.size.height)
    }
    .background {
      CoverLight(id: player.current.id, playing: player.advancing).overlay(
        Color.black.opacity(panel == 0 ? 0 : 0.24)
      )
      .clipShape(.rect(cornerRadius: min(42, distance * 0.62)))
      .ignoresSafeArea()
    }
    .scaleEffect(1 - distance / 2000, anchor: .top)
    .offset(y: distance * 0.88)
    .presentationBackground { Color.black.opacity(min(0.4, distance / 320)) }
    .sensoryFeedback(.impact(weight: .light), trigger: player.favorites)
    .animation(reduce ? nil : .smooth(duration: 0.36), value: panel)
    .onChange(of: player.current.id) { seeking = nil }
    .interactiveDismissDisabled()
    .sheet(item:$addingSong) { song in NavigationStack { AddToPlaylist(songs:[song]) } }
    .sheet(item:$detailItem) { item in
      NavigationStack { QQDestination(item:item) }.presentationDragIndicator(.visible)
    }
    .sheet(isPresented: $lyricSettings) {
      NavigationStack { LyricSettingsView(rich: player.richLyrics) }.presentationDetents([.medium, .large])
    }
    .overlay(alignment: .top) { PlaybackNotice() }
    .preferredColorScheme(.dark).foregroundStyle(.white).tint(.white).buttonStyle(.plain)
  }
  func tab(_ n: Int, _ name: String, _ icon: String) -> some View {
    Button {
      panel = panel == n ? 0 : n
    } label: {
      VStack(spacing: 3) {
        Image(systemName: icon).symbolVariant(panel == n ? .fill : .none).font(.title2).frame(
          width: 46, height: 35
        ).background { if panel == n { Capsule().fill(.clear).crystal() } }
        Text(name).font(.caption)
      }.frame(maxWidth: .infinity).opacity(panel == n ? 1 : 0.72)
    }
  }
}

struct SongProgress: View {
  @Environment(\.scenePhase) private var phase
  @Environment(Player.self) private var player
  @Binding var seeking: Double?
  var radio = false
  @State private var quality = false
  private func time(_ sec: Double) -> String {
    let n = max(0, Int(sec))
    return String(format: "%d:%02d", n / 60, n % 60)
  }
  var body: some View {
    let songID = player.current.id
    TimelineView(.animation(minimumInterval: 1 / 20,
                            paused: phase != .active || !player.advancing || seeking != nil)) { _ in
      progress(songID: songID, pos: seeking ?? player.playbackTime)
    }
  }

  private func progress(songID: Int, pos: Double) -> some View {
    VStack(spacing: 0) {
      PlaybackBar(
        title: "播放进度", fraction: player.duration > 0 ? min(1, pos / player.duration) : 0, knob: true,
        cancel: { if songID == player.current.id { seeking = nil } }
      ) { fraction, ended in
        guard songID == player.current.id else { return }
        if ended {
          player.seek(fraction * player.duration, for: songID)
          seeking = nil
        } else {
          seeking = fraction * player.duration
        }
      }.id(songID).disabled(player.duration <= 0)
        .onDisappear { seeking = nil }
      HStack {
        Text(time(pos)).accessibilityIdentifier("elapsedTime")
        Spacer()
        if !radio {
          Button {
            quality = true
          } label: {
            Label(player.mixLabel ?? player.qualityLabel, systemImage: "waveform").font(.caption2).padding(
              .horizontal, 9
            ).padding(.vertical, 5).background(.white.opacity(0.12), in: Capsule())
          }.sheet(isPresented: $quality) {
            NavigationStack { QualityView() }.presentationDragIndicator(.visible)
          }
        }
        Spacer()
        Text(player.remainingSeconds(at: pos).map { "−" + time(Double($0)) } ?? "–:––")
      }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }.padding(.top, radio ? 0 : 8)
  }
}
