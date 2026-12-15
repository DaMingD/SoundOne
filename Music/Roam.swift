import SwiftUI

/// 漫游: NetEase's personal radio as an endless, swipeable stream.
enum HeartMix {
  static func songs(seed: Song, recommendations: [Song]) -> [Song] {
    var seen = Set([seed.id])
    return [seed] + recommendations.filter { seen.insert($0.id).inserted }
  }
}

private enum RadioError: LocalizedError {
  case noLikes, noList, noTracks
  var errorDescription: String? {
    switch self {
    case .noLikes: return "先给喜欢的歌曲点一颗红心，再来听听相似推荐。"
    case .noList: return "暂时无法读取红心歌单，请重新同步。"
    case .noTracks: return "这个频道暂时没有新歌，试试其他频道。"
    }
  }
}
struct RoamView: View {
  @Environment(Player.self) var player
  @Environment(CloudConnection.self) private var cloud
  @Environment(\.accessibilityReduceMotion) var reduce
  @Binding var channel: Int
  @State private var revision = 0
  @State private var loadedChannel: Int?
  @State private var owner: String?
  @State private var loadedRevision = -1
  @State private var comments = false
  @State private var settings = false
  @State private var seeking: Double?
  @State private var hidden = Set<Int>()
  @State private var pool: [Song] = []
  @State private var loading = false
  @State private var failure: String?
  @GestureState(resetTransaction: Transaction(animation: .spring(duration: 0.35, bounce: 0.08)))
  private var swipe: CGFloat = 0
  @State private var burst = 0
  @State private var pendingDislike: TrackID?
  @State private var lastSkip: Song?
  @State private var undoTimer: Task<Void, Never>?
  @AppStorage("radioLyrics") private var lyrics = true
  let channels = ["私人漫游", "探索新歌", "熟悉的歌", "心动模式", "我喜欢的音乐"]
  private var songs: [Song] { pool.filter { !hidden.contains($0.id) } }
  private var deck: [Song] { player.roaming ? player.queue : songs }
  private var current: Song? {
    guard loadedChannel == channel, owner == cloud.account?.userID else { return nil }
    return player.roaming ? player.current : songs.first
  }
  private var dependsOnLikes: Bool { channel == 3 || channel == 4 }
  private var waitingForLibrary: Bool {
    dependsOnLikes && (cloud.pending.contains(.likes) || (channel == 3 && cloud.pending.contains(.lists)))
  }

  private var likedList: Int64? { cloud.lists.first(where: \.isLikedList)?.id }
  /// Heart mode always starts from a liked track.
  private func batch(_ channel: Int) async throws -> [Song] {
    let service = cloud.service
    switch channel {
    case 0, 1, 2:
      let mode: CloudRadioMode = [.standard, .explore, .familiar][channel]
      return OnlineCatalog.shared.songs(for: try await service.radio(mode))
    case 3:
      guard cloud.likedLoaded else { throw RadioError.noList }
      guard let seed = cloud.liked.randomElement(), let id = seed.remote?.id else {
        throw RadioError.noLikes
      }
      guard let list = likedList else { throw RadioError.noList }
      let related = try await service.heartMode(seed: id, list: list)
      let mix = HeartMix.songs(seed: seed, recommendations: OnlineCatalog.shared.songs(for: related))
      guard mix.count > 1 else { throw RadioError.noTracks }
      return mix
    default:
      guard cloud.likedLoaded else { throw RadioError.noList }
      guard !cloud.liked.isEmpty else { throw RadioError.noLikes }
      return cloud.liked.shuffled()
    }
  }
  private func feed(_ channel: Int) -> (@MainActor () async -> [Song])? {
    guard channel < 4 else { return nil }
    let accountID = cloud.account?.userID
    return {
      guard cloud.account?.userID == accountID else { return [] }
      return ((try? await batch(channel)) ?? []).filter { !hidden.contains($0.id) }
    }
  }
  private func reload() async {
    guard channels.indices.contains(channel) else { channel = 0; return }
    let selected = channel
    let token = revision
    let user = cloud.account?.userID
    if owner != user {
      dismissUndo(commit: false)
      hidden.removeAll()
      pool = []
      loadedChannel = nil
      if player.roaming { player.restoreQueue() }
      owner = user
    }
    guard user != nil, !waitingForLibrary else { loading = false; return }
    guard loadedChannel != selected || token != loadedRevision || current == nil else { return }
    loading = true
    failure = nil
    defer { if !Task.isCancelled { loading = false } }
    do {
      let next = try await batch(selected)
      try Task.checkCancellation()
      guard selected == channel, user == cloud.account?.userID, token == revision else { return }
      if loadedChannel != selected { hidden.removeAll() }
      let visible = next.filter { !hidden.contains($0.id) }
      guard let first = visible.first else { throw RadioError.noTracks }
      pool = next
      loadedChannel = selected
      loadedRevision = token
      if player.roaming {
        let resume = player.playing
        player.startRoaming(first, in: visible, feed: feed(selected))
        if !resume { player.pauseIfPlaying() }
      }
    } catch {
      guard !Task.isCancelled else { return }
      let message = (error as? RadioError)?.errorDescription ?? StreamDeck.describe(error)
      if let previous = loadedChannel, player.roaming || !songs.isEmpty {
        channel = previous
        loadedRevision = token
        player.problem = message
      } else { failure = message }
    }
  }

  private func neighbor(_ step: Int, of song: Song) -> Song {
    let items = deck
    guard let i = items.firstIndex(of: song), !items.isEmpty else { return song }
    return items[(i + step + items.count) % items.count]
  }
  private func dismissUndo(commit: Bool = true) {
    undoTimer?.cancel()
    if commit, let id = pendingDislike, let user = owner, user == cloud.account?.userID {
      Task {
        guard cloud.account?.userID == user else { return }
        do {
          try await cloud.service.dislike(id)
        } catch {
          player.show("「不喜欢」未能同步：\(error.localizedDescription)")
        }
      }
    }
    pendingDislike = nil
    lastSkip = nil
  }
  private func hide(_ song: Song) {
    dismissUndo()
    hidden.insert(song.id)
    pendingDislike = channel < 3 ? song.remote?.id : nil
    if player.roaming { player.skipRoaming(song) }
    lastSkip = song
    undoTimer = Task { @MainActor in
      do { try await Task.sleep(for: .seconds(4)) } catch { return }
      dismissUndo()
    }
  }
  private func undo(_ song: Song) {
    hidden.remove(song.id)
    if player.roaming {
      var queue = player.queue.filter { $0.id != song.id }
      queue.insert(song, at: queue.firstIndex(of: player.current) ?? 0)
      player.startRoaming(song, in: queue, feed: feed(channel))
    }
    dismissUndo(commit: false)
  }
  func skip(_ delta: Int) {
    dismissUndo()
    if player.roaming {
      player.move(delta)
    } else if !songs.isEmpty {
      player.startRoaming(
        songs[(songs.count + delta) % songs.count], in: songs, feed: feed(channel))
    }
  }

  private func art(_ song: Song, side: CGFloat) -> some View {
    let roaming = player.roaming && deck.count > 1
    // Swipe up to advance.
    let step = swipe < 0 ? 1 : -1
    let limit = roaming ? side : side * 0.22
    let offset = reduce ? 0 : min(limit, max(-limit, roaming ? swipe : min(0, swipe) * 0.35))
    let progress = abs(offset) / side
    let nearby = neighbor(step, of: song)
    let cards = roaming ? [neighbor(1, of: song), song, neighbor(-1, of: song)] : [song]
    var seen = Set<Int>()
    let unique = cards.filter { seen.insert($0.id).inserted }
    return ZStack {
      ForEach(unique) { item in
        let slot: CGFloat =
          item == song ? 0 : (item == nearby ? CGFloat(step) : -CGFloat(step))
        let shift = slot * (side + 14) + offset
        Artwork(id: item.id, radius: 20).frame(width: side, height: side)
          .overlay(
            RoundedRectangle(cornerRadius: 20).strokeBorder(.white.opacity(0.22), lineWidth: 1)
          )
          .scaleEffect(1 - min(1, abs(shift) / side) * 0.085)
          .opacity(item == song ? 1 - progress * 0.45 : (item == nearby ? progress : 0))
          .offset(y: shift)
          .transition(.opacity)
      }
    }
    .frame(width: side, height: side).clipped()
    .shadow(color: .black.opacity(0.32), radius: 18, y: 10)
    .overlay { LikeBurst(trigger: burst, reduce: reduce).id(song.id) }
    .animation(reduce ? nil : .spring(duration: 0.38, bounce: 0.04), value: song.id)
    .frame(maxWidth: .infinity).contentShape(Rectangle())
    .accessibilityElement(children: .ignore).accessibilityLabel("漫游封面")
    .accessibilityIdentifier("radioCover")
    .accessibilityAction(named: "下一首") { skip(1) }
    .accessibilityAction(named: "上一首") { if player.roaming { skip(-1) } }
    .gesture(
      DragGesture(minimumDistance: 10).updating($swipe) { v, state, _ in
        if abs(v.translation.height) > abs(v.translation.width) {
          state = v.translation.height * 0.92
        }
      }.onEnded { v in
        let dy = v.translation.height
        guard abs(dy) > abs(v.translation.width), abs(dy) > 18,
          abs(dy) > side * 0.2 || abs(v.predictedEndTranslation.height) > side * 0.45
        else { return }
        if !player.roaming {
          if dy < 0 { skip(deck.count > 1 ? 1 : 0) }
        } else if deck.count > 1 {
          skip(dy < 0 ? 1 : -1)
        }
      }
    )
    .onTapGesture(count: 2) {
      if !player.favorites.contains(song.id) { player.like(song) }
      burst += 1
    }
    .sensoryFeedback(.impact(weight: .light), trigger: burst)
  }

  var body: some View {
    GeometryReader { g in
      let w = g.size.width
      let h = g.size.height
      let side = min(w * 0.72, h * 0.413)
      let running = player.roaming && player.playing
      VStack(alignment: .leading, spacing: 0) {
        header.padding(.top, 10)
        if cloud.account == nil {
          Spacer()
          CloudSignInPrompt(message: "漫游会根据你在网易云音乐的口味，源源不断地播放歌曲。").environment(
            \.colorScheme, .dark)
          Spacer()
        } else if let song = current {
          Spacer(minLength: 6)
          art(song, side: max(1, side))
          Spacer(minLength: 8)
          details(song)
          Spacer(minLength: 5)
          if lyrics && player.roaming {
            Group {
              let lines = player.roaming ? player.lyrics : []
              if lines.isEmpty {
                Text(player.roaming ? "暂无歌词" : "").font(.subheadline).foregroundStyle(.secondary)
              } else {
                RadioLines(active: player.roaming, preview: seeking, words: lines)
              }
            }.frame(height: h < 630 ? 54 : 72)
          }
          Spacer(minLength: 4)
          if player.roaming && player.roamFeedFailed {
            Button("推荐加载失败，轻点重试", systemImage: "arrow.clockwise") {
              player.topUpRoaming(force: true)
            }.font(.footnote).buttonStyle(.glass).frame(maxWidth: .infinity)
              .accessibilityIdentifier("roamRetry")
          }
          if player.roaming {
            SongProgress(seeking: $seeking, radio: true)
          } else {
            Label("轻点播放开始漫游 · 上滑换歌", systemImage: "arrow.up").font(.footnote).opacity(0.8)
              .frame(maxWidth: .infinity, minHeight: 38)
          }
          Spacer(minLength: 6)
          controls(song, running: running)
        } else if loading || waitingForLibrary {
          Spacer()
          ProgressView("正在准备漫游").frame(maxWidth: .infinity)
          Spacer()
        } else {
          Spacer()
          ContentUnavailableView {
            Label(failure == nil ? "暂无歌曲" : "暂时无法漫游", systemImage: "music.note")
          } description: {
            Text(failure ?? "换个频道试试。")
          } actions: {
            Button("重试") {
              Task {
                if dependsOnLikes { await cloud.refresh() }
                revision += 1
              }
            }
          }
          Spacer()
        }
      }.padding(.horizontal, 26).frame(width: w, height: h)
        .background {
          Group {
            if let song = current {
              CoverLight(id: song.id, playing: running)
                .overlay {
                  if !reduce, swipe != 0, player.roaming {
                    CoverLight(id: neighbor(swipe < 0 ? 1 : -1, of: song).id, playing: false)
                      .opacity(min(1, abs(swipe) / max(1, side)))
                  }
                }
            } else {
              LinearGradient(
                colors: [.pink.opacity(0.8), .indigo], startPoint: .topLeading,
                endPoint: .bottomTrailing)
            }
          }.overlay(.black.opacity(0.17)).ignoresSafeArea()
        }
        .overlay(alignment: .top) {
          if loading && current != nil {
            ProgressView().padding(12).glassEffect().padding(.top, 76)
          } else if let skipped = lastSkip {
            HStack {
              Text("已跳过《" + skipped.title + "》").lineLimit(1)
              Button("撤销") { undo(skipped) }.fontWeight(.bold).frame(minHeight: 44)
            }.font(.subheadline).padding(.horizontal, 18).background(
              .black.opacity(0.55), in: Capsule()
            )
            .glassEffect().padding(.top, 76).transition(.opacity)
          }
        }.animation(reduce ? nil : .smooth(duration: 0.24), value: lastSkip)
        .sensoryFeedback(.selection, trigger: current?.id)
        .onDisappear { dismissUndo(); loading = false }
    }
    .task(id: "\(channel)-\(cloud.account?.userID ?? "")-\(waitingForLibrary)-\(revision)") { await reload() }
    .onChange(of: player.current.id) { seeking = nil }
    .environment(\.colorScheme, .dark).foregroundStyle(.white).buttonStyle(.plain)
    .sheet(isPresented: $settings) {
      NavigationStack {
        Form {
          Toggle("显示歌词", isOn: $lyrics)
          Button("恢复已跳过的歌曲（\(hidden.count)）") { hidden.removeAll() }.disabled(hidden.isEmpty)
          Text("上滑封面切到下一首，下滑回到上一首，双击封面喜欢。轻点回转箭头恢复原来的播放队列。").font(.footnote)
            .foregroundStyle(.secondary)
        }.navigationTitle("漫游偏好").toolbar { Button("完成") { settings = false } }
      }.presentationDetents([.medium])
    }
    .sheet(isPresented: $comments) {
      if let song = current {
        NavigationStack {
          SongComments(song: song).padding(.horizontal, 16)
            .navigationTitle(song.title + " · 评论").navigationBarTitleDisplayMode(.inline)
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
      }
    }
  }

  private var header: some View {
    HStack {
      Menu {
        ForEach(channels.indices, id: \.self) { i in
          Button {
            dismissUndo()
            guard i != channel else { return }
            channel = i
          } label: {
            if i == channel {
              Label(channels[i], systemImage: "checkmark")
            } else {
              Text(channels[i])
            }
          }
        }
      } label: {
        VStack(alignment: .leading, spacing: 3) {
          HStack {
            Text(channels.indices.contains(channel) ? channels[channel] : channels[0]).font(.title.bold())
            Image(systemName: "chevron.down").font(.caption.bold()).opacity(0.65)
          }
          Text(["根据听歌偏好推荐", "发现没听过的歌", "重温常听的歌", "红心歌曲和相似推荐", "随机播放红心歌曲"][channels.indices.contains(channel) ? channel : 0])
            .font(.subheadline).opacity(0.71)
        }
      }
      .accessibilityIdentifier("radioChannels")
      Spacer()
      if channel != 3 {
        Button {
          dismissUndo()
          channel = 3
        } label: {
          Image(systemName: "heart.circle").font(.title2).frame(width: 44, height: 44).crystal()
        }.accessibilityLabel("心动模式")
      }
      Button {
        settings = true
      } label: {
        Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44).crystal()
      }.accessibilityLabel("漫游偏好")
    }
  }

  private func details(_ song: Song) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 4) {
        Text(song.title).font(.title2.bold()).lineLimit(1)
        Text(song.artist).font(.title3).opacity(0.73).lineLimit(1)
        Text(channel == 3 ? (player.favorites.contains(song.id) ? "红心歌曲" : "相似推荐") : "网易云音乐").font(.subheadline)
          .opacity(0.67)
      }.contentTransition(.opacity).animation(
        reduce ? nil : .smooth(duration: 0.3), value: song.id)
      Spacer()
      if player.roaming {
        Button {
          dismissUndo()
          player.restoreQueue()
        } label: {
          Image(systemName: "arrow.uturn.backward").frame(width: 39, height: 39).crystal()
        }.accessibilityLabel("恢复原队列").accessibilityIdentifier("restore")
      }
      Menu {
        if player.roaming {
          Button("切换到上一首", systemImage: "backward.fill") { skip(-1) }
        }
        Button(lyrics ? "隐藏歌词" : "显示歌词", systemImage: "quote.bubble") { lyrics.toggle() }
        Button("换一批", systemImage: "arrow.clockwise") { revision += 1 }.disabled(loading)
        if player.roaming { Button("恢复原队列") { player.restoreQueue() } }
      } label: {
        Image(systemName: "ellipsis").frame(width: 39, height: 39).crystal()
      }.accessibilityLabel("更多")
    }
  }

  private func controls(_ song: Song, running: Bool) -> some View {
    let liked = player.favorites.contains(song.id)
    return HStack {
      Button(channel < 3 ? "不感兴趣" : "本次跳过", systemImage: "hand.thumbsdown") { hide(song) }
        .disabled(deck.count < 2)
      Spacer()
      Button("喜欢", systemImage: liked ? "heart.fill" : "heart") { player.like(song) }
        .accessibilityValue(liked ? "已喜欢" : "未喜欢").symbolEffect(.bounce, value: liked)
        .foregroundStyle(liked ? Color.pink : .white)
      Spacer()
      Button {
        if player.roaming { player.toggle() } else { skip(0) }
      } label: {
        Image(systemName: running ? "pause.fill" : "play.fill").font(.title).frame(
          width: 60, height: 60
        ).crystal()
      }.accessibilityIdentifier("radioPlay").accessibilityLabel(running ? "暂停" : "播放")
      Spacer()
      Button("下一首", systemImage: "forward.fill") {
        if deck.count > 1 { skip(1) } else { revision += 1 }
      }
        .accessibilityIdentifier("radioNext")
      Spacer()
      Button("评论", systemImage: "text.bubble") { comments = true }
    }.labelStyle(.iconOnly).font(.title2).padding(.bottom, 12)
  }
}

private struct LikeBurst: View {
  let trigger: Int
  let reduce: Bool
  var body: some View {
    Color.clear.keyframeAnimator(initialValue: CGFloat.zero, trigger: trigger) { view, t in
      view.overlay {
        if t > 0 && t < 1 {
          ZStack {
            if !reduce {
              ForEach(0..<12, id: \.self) { i in
                Circle().fill(i.isMultiple(of: 2) ? Color.pink : .white)
                  .frame(width: i.isMultiple(of: 3) ? 7 : 4)
                  .offset(y: -(32 + 80 * t)).rotationEffect(.degrees(Double(i) * 30))
                  .opacity(1 - t)
              }
            }
            Image(systemName: "heart.fill").font(.system(size: 68))
              .foregroundStyle(.pink.gradient).shadow(color: .pink.opacity(0.45), radius: 14)
              .scaleEffect(reduce ? 1 : min(1, t * 5) + 0.16 * sin(t * .pi * 3))
          }.opacity(min(1, (1 - t) * 3))
        }
      }
    } keyframes: { _ in
      MoveKeyframe(0)
      LinearKeyframe(1, duration: 0.72)
    }.allowsHitTesting(false).accessibilityHidden(true)
  }
}

