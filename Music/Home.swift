import SwiftUI

extension Player {
  var dailyMix: [Song] {
    let qq = musicAccounts?.verified[.qq]
    guard !qqLibrary.dailySongs.isEmpty else { return cloud.daily }
    guard !cloud.daily.isEmpty else { return qqLibrary.dailySongs }
    let cloudVIP = cloud.profile?.vip != nil
    let ordered = Self.interleave(cloud.daily,qqLibrary.dailySongs)
    return UnifiedSearch.grouped(ordered.compactMap(\.remote)).compactMap { group in
      let best = [group.primary,group.alternate].compactMap { $0 }.max {
        func score(_ track:MusicTrack) -> Int {
          UnifiedSearch.preference(track,qqSignedIn:qq != nil,qqVIP:qq?.membership != nil,cloudVIP:cloudVIP)
        }
        return score($0) < score($1)
      }
      guard let best, let slot = OnlineCatalog.shared.slot(of:best.id) else { return nil }
      return Song.find(slot)
    }
  }

  func refreshQQDaily(force:Bool = false) async {
    guard musicAccounts?.qqSession != nil else { return }
    let state = qqLibrary
    await state.refreshDaily(force:force) { try await self.qqCatalog.library(.daily) }
  }

  func refreshRecommendations() async {
    async let qq: Void = refreshQQDaily(force:true)
    await cloud.refresh()
    await qq
  }
}

struct Home: View {
  @State private var picks = [QQPage.Item]()
  @State private var picksFailed = false
  @State private var picksRequest = UUID()

  private func loadPicks() async {
    let token = UUID()
    picksRequest = token
    do {
      let items = try await QQCatalog().recommendedLists()
      guard token == picksRequest, !Task.isCancelled else { return }
      picks = items
      picksFailed = false
    } catch {
      if token == picksRequest && !Task.isCancelled { picksFailed = true }
    }
  }

  let openHeart: () -> Void
  @Environment(Player.self) var player
  @Environment(CloudConnection.self) private var cloud
  #if DEBUG
    @State private var profile = UserDefaults.standard.bool(forKey: "previewStorage")
  #else
    @State private var profile = false
  #endif
  @Environment(MusicAccounts.self) private var accounts
  /// Stand-ins for NetEase's four main charts while the real chart list (with covers) loads.
  private static let fallbackCharts = [
    CloudList(id: 19_723_756, name: "飙升榜"), CloudList(id: 3_779_629, name: "新歌榜"),
    CloudList(id: 2_884_035, name: "原创榜"), CloudList(id: 3_778_678, name: "热歌榜"),
  ]
  /// The four main charts first, then every other chart for "查看全部".
  private var charts: [CloudList] {
    let all = cloud.charts
    guard !all.isEmpty else { return Self.fallbackCharts }
    let main = Self.fallbackCharts.compactMap { pick in all.first { $0.id == pick.id } }
    return main + all.filter { list in !main.contains { $0.id == list.id } }
  }
  private var greeting: String {
    switch Calendar.current.component(.hour, from: Date()) {
    case 5..<11: return "早上好"
    case 11..<14: return "中午好"
    case 14..<18: return "下午好"
    case 18..<24: return "晚上好"
    default: return "夜深了"
    }
  }
  var body: some View {
    GeometryReader { g in
      ScrollView {
        VStack(alignment: .leading, spacing: Layout.sectionGap) {
          PageHeader(title: "主页", subtitle: Date.now.formatted(.dateTime.month().day()) + " · " + greeting) {
            Button { profile = true } label: {
              AccountAvatar(side: 36).frame(width: 44, height: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("个人中心")
          }
          if let problem = cloud.problem {
            RetryBanner(message: problem) { await cloud.refresh() }.padding(.horizontal, Layout.margin)
          }
          if let label = cloud.cacheLabel {
            Label(label, systemImage: "clock").font(.caption).foregroundStyle(.secondary).padding(.horizontal, Layout.margin)
          }
          DailyShelf(openHeart: openHeart)
          if player.qqLibrary.dailyFailed {
            RetryBanner(message:player.qqLibrary.dailySongs.isEmpty ? "QQ 音乐推荐加载失败" : "QQ 音乐更新失败，已保留上次推荐") {
              await player.refreshQQDaily(force:true)
            }.padding(.horizontal,Layout.margin)
          }
          ThemeShelf()
          if !cloud.recommended.isEmpty || !picks.isEmpty {
            CloudListShelf(title: "推荐歌单", lists: cloud.recommended, width: min(174, g.size.width * 0.365),qqLists:picks)
          }
          if picksFailed {
            Button("精选歌单加载失败，轻点重试") { Task { await loadPicks() } }.font(.footnote)
          }
          CloudListShelf(title: "排行榜", lists: charts, width: g.size.width * 0.3, shelfLimit: 4)
            .accessibilityIdentifier("homeCharts")
        }.padding(.top, 14).padding(.bottom, 28)
      }.refreshable {
        async let playlists: Void = loadPicks()
        await player.refreshRecommendations()
        await playlists
      }
        .task { if picks.isEmpty { await loadPicks() } }
        .task(id:ObjectIdentifier(player.qqLibrary)) { await player.refreshQQDaily() }
    }
    .toolbar(.hidden, for: .navigationBar)
    .sheet(isPresented: $profile) { ProfileView().presentationDragIndicator(.visible) }
  }
}

private struct DailyShelf: View {
  @Environment(CloudConnection.self) private var cloud
  let openHeart: () -> Void
  @Environment(\.colorSchemeContrast) private var contrast

  @Environment(Player.self) private var player
  private var songs: [Song] { player.dailyMix }
  private var backdropID: Int? {
    #if DEBUG
      if ProcessInfo.processInfo.environment["TEST_DAILY_ARTWORK"] == "1" { return 1 }
    #endif
    return songs.first?.id
  }

  var body: some View {
    let songs = self.songs
    VStack(spacing: 12) {
      NavigationLink {
        DailyCollection()
      } label: {
        HStack(spacing: 8) {
          VStack(alignment: .leading, spacing: 7) {
            Label(Date.now.formatted(.dateTime.weekday(.wide)), systemImage: "calendar")
              .font(.caption.bold()).opacity(0.86)
            Spacer(minLength: 16)
            HStack(spacing: 5) {
              Text("每日推荐").font(.title2.bold())
              Image(systemName: "chevron.right").font(.footnote.bold())
            }
            Text(songs.isEmpty ? (cloud.dailyLoading ? "正在加载…" : "为你挑选") : (!cloud.daily.isEmpty && (cloud.dailyFailed || CloudConnection.dailyStale(cloud.dailyDate)) ? "上次推荐" : "今日 · \(songs.count) 首"))
              .font(.subheadline).opacity(0.86)
          }.layoutPriority(1)
          Spacer(minLength: 0)
          ZStack {
            if songs.isEmpty {
              ForEach([2, 1, 0], id: \.self) { layer in
                RoundedRectangle(cornerRadius: 18)
                  .fill(.white.opacity(layer == 0 ? 0.22 : 0.1))
                  .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.34)))
                  .frame(width: 84, height: 84)
                  .overlay {
                    if layer == 0 {
                      Image(systemName: "music.note.list").font(.system(size: 36, weight: .semibold))
                    }
                  }
                  .rotationEffect(.degrees(Double(layer) * 10 - 8))
                  .offset(x: CGFloat(layer) * 9 - 9)
              }
            } else {
              ForEach(Array(songs.prefix(3).enumerated().reversed()), id: \.offset) { index, song in
                Artwork(id: song.id, radius: 13).frame(width: 92, height: 92)
                  .overlay(RoundedRectangle(cornerRadius: 13).stroke(.white.opacity(0.25), lineWidth: 0.5))
                  .shadow(color: .black.opacity(0.23), radius: 6, y: 3)
                  .rotationEffect(.degrees(Double(index) * 9 - 6)).offset(x: CGFloat(index) * 10 - 8)
              }
            }
          }.frame(maxWidth: 108, maxHeight: 108).padding(.trailing, 9).accessibilityHidden(true)
        }
        .padding(20).frame(maxWidth: .infinity, minHeight: 156)
        .foregroundStyle(.white)
        .background {
          LinearGradient(colors: [.indigo, .pink], startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
              if let backdropID {
                Artwork(id: backdropID, radius: 0).scaledToFill().blur(radius: 28).opacity(0.78)
              }
            }
            .overlay(LinearGradient(colors: [.black.opacity(contrast == .increased ? 0.86 : 0.72), .black.opacity(0.38), .clear], startPoint: .leading, endPoint: .trailing))
            // The square cover fills a wide card and extends above it, behind the avatar.
            .allowsHitTesting(false)
        }
        .clipShape(.rect(cornerRadius: 24))
        .contentShape(.rect(cornerRadius: 24))
      }.accessibilityIdentifier("dailyCollection")
      let qqOnly = cloud.account == nil && player.musicAccounts?.verified[.qq] != nil
      Button(action: openHeart) {
        HStack(spacing: 13) {
          Image(systemName: "heart.fill").foregroundStyle(.white).font(.title2)
            .frame(width: 48, height: 48).background(.pink.gradient, in: Circle())
          VStack(alignment: .leading, spacing: 3) {
            Text(qqOnly ? "私人漫游" : "心动模式").font(.headline)
            Text(qqOnly ? "根据听歌偏好推荐" : "红心歌曲和相似推荐").font(.caption).foregroundStyle(.secondary)
          }
          Spacer(minLength: 0)
          Image(systemName: "waveform").font(.title2).foregroundStyle(.pink)
        }.padding(.horizontal, 17).padding(.vertical, 13)
          .background(.pink.opacity(0.11), in: .rect(cornerRadius: 21))
          .overlay(RoundedRectangle(cornerRadius: 21).strokeBorder(.pink.opacity(0.16)).allowsHitTesting(false))
      }.accessibilityIdentifier("heartMode")
    }.buttonStyle(ShelfPress()).padding(.horizontal, 20)
  }
}

private struct DailyCollection: View {
  @Environment(CloudConnection.self) private var cloud
  @Environment(Player.self) private var player
  @State private var adding = false
  @State private var styles = false
  @State private var selecting = false
  var body: some View {
    VStack(spacing: 0) {
      Picker("推荐方式", selection: $styles) {
        Text("默认推荐").tag(false)
        Text("风格推荐").tag(true)
      }.pickerStyle(.segmented).padding(.horizontal, 20).padding(.vertical, 8)
      if styles { StylePicks() } else { dailyList }
    }.navigationTitle("每日推荐").navigationBarTitleDisplayMode(.inline)
  }

  @State private var source: MusicPlatform?
  private var both: Bool { !cloud.daily.isEmpty && !player.qqLibrary.dailySongs.isEmpty }
  private var songs: [Song] {
    if both, let source { return source == .qq ? player.qqLibrary.dailySongs : cloud.daily }
    return player.dailyMix
  }
  private var dailyList: some View {
    let songs = self.songs
    return ScrollView {
      if songs.isEmpty && player.qqLibrary.refreshingDaily {
        CatalogLoading(title:"正在加载每日推荐")
      } else if cloud.account == nil && player.musicAccounts?.qqSession == nil && songs.isEmpty {
        MusicSignInPrompt(message: "连接账号，每天收听为你挑选的歌曲。")
      } else if songs.isEmpty {
        if cloud.dailyLoading {
          CatalogLoading(title: "正在加载每日推荐")
        } else {
          ContentUnavailableView {
            Label(cloud.dailyFailed || player.qqLibrary.dailyFailed ? "每日推荐加载失败" : "今天暂无推荐", systemImage: "calendar")
          } actions: {
            Button("重新加载") { Task { await player.refreshRecommendations() } }
          }
        }
      } else {
        VStack(alignment: .leading, spacing: 16) {
          HStack(alignment: .bottom, spacing: 16) {
            if let first = songs.first {
              Artwork(id: first.id, radius: 16).frame(width: 104, height: 104)
                .shadow(color: .black.opacity(0.16), radius: 9, y: 5)
            }
            VStack(alignment: .leading, spacing: 6) {
              let qqCount = songs.filter { $0.platform == .qq }.count
              Text((qqCount == songs.count ? player.qqLibrary.daily?.0 : cloud.dailyDate) ?? .now, format: .dateTime.month(.wide).day()).font(.largeTitle.bold())
              Text("为你推荐 · \(songs.count) 首").font(.subheadline)
                .foregroundStyle(.secondary)
            }
          }
          if player.qqLibrary.dailyFailed {
            Button("QQ 音乐推荐更新失败，轻点重试") { Task { await player.refreshQQDaily(force:true) } }
          }
          if cloud.dailyFailed && !cloud.daily.isEmpty && (!both || source != .qq) {
            Label("更新失败，正在显示上次的推荐", systemImage: "exclamationmark.circle").font(.footnote)
          }
          PlayAllBar(songs: songs, playTitle: "播放全部")
          LazyVStack(spacing: 0) {
            ForEach(songs) { song in
              SongRow(song: song, queue: songs, detail: song.platform == .qq ? song.artist : cloud.dailyReasons[song.id])
                .padding(.vertical, 6)
                .swipeActions {
                  if song.platform == .cloud { Button("不感兴趣", systemImage: "hand.thumbsdown") { dislike(song) }.tint(.gray) }
                }
                .contextMenu {
                  if song.platform == .cloud { Button("不感兴趣", systemImage: "hand.thumbsdown") { dislike(song) } }
                }
              if song != songs.last { Divider().padding(.leading, 64) }
            }
          }
        }.padding(20)
      }
    }.environment(\.queueSource, "每日推荐")
      .refreshable { await player.refreshRecommendations() }
      .toolbar {
        if both { SourceMenu(source:$source).accessibilityIdentifier("dailySource") }
        if !songs.isEmpty {
          Menu("更多", systemImage: "ellipsis.circle") {
            Button("批量选择", systemImage: "checklist") { selecting = true }
            Button("全部加入队列", systemImage: "text.line.last.and.arrowtriangle.forward") {
              player.enqueue(songs)
            }
            Button("添加到歌单",systemImage:"text.badge.plus") { adding = true }
            DownloadMenuItem(songs: songs)
            if cloud.account != nil && (!both || source != .qq) {
              NavigationLink { DailyHistory() } label: { Label("历史日推", systemImage: "calendar.badge.clock") }
            }
          }.accessibilityIdentifier("dailyMore")
        }
      }
      .sheet(isPresented: $selecting) { PickSongs(songs: songs) }
      .sheet(isPresented: $adding) { NavigationStack { AddToPlaylist(songs:songs) } }
  }

  private func dislike(_ song: Song) {
    Task {
      do {
        try await cloud.dislikeDaily(song)
        player.show("已减少此类推荐")
      } catch {
        player.show("操作失败：\(error.localizedDescription)")
      }
    }
  }
}

/// Past daily picks. NetEase only serves these to members; others see an honest message.
private struct DailyHistory: View {
  @Environment(CloudConnection.self) private var cloud
  @State private var dates = [String]()
  @State private var picked: String?
  @State private var songs = [Song]()
  @State private var failure: String?
  @State private var loading = true
  var body: some View {
    List {
      if loading {
        ProgressView().frame(maxWidth: .infinity)
      } else if let failure {
        ContentUnavailableView("历史日推暂不可用", systemImage: "calendar.badge.exclamationmark",
                               description: Text(failure))
      } else if dates.isEmpty {
        ContentUnavailableView("没有历史日推", systemImage: "calendar",
                               description: Text("网易云仅向会员提供近期历史日推。"))
      } else {
        Picker("日期", selection: $picked) {
          ForEach(dates, id: \.self) { Text($0).tag(Optional($0)) }
        }
        ForEach(songs) { song in SongRow(song: song, queue: songs) }
      }
    }
    .environment(\.queueSource, "历史日推 · " + (picked ?? ""))
    .navigationTitle("历史日推")
    .task { await loadDates() }
    .task(id: picked) { await loadSongs() }
  }

  private func loadDates() async {
    defer { loading = false }
    do {
      dates = try await cloud.service.dailyHistoryDates()
      picked = dates.first
    } catch {
      failure = error.localizedDescription
    }
  }

  private func loadSongs() async {
    guard let picked else { return }
    do {
      songs = OnlineCatalog.shared.songs(for: try await cloud.service.dailyHistory(picked))
    } catch {
      failure = error.localizedDescription
    }
  }
}

private struct ShelfPress: ButtonStyle {
  @Environment(\.accessibilityReduceMotion) private var reduce
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.opacity(configuration.isPressed ? 0.82 : 1)
      .scaleEffect(!reduce && configuration.isPressed ? 0.96 : 1)
      .animation(.smooth(duration: 0.18), value: configuration.isPressed)
  }
}

struct PlaybackHistory: View {
  @Environment(Player.self) private var player
  @State private var confirm = false
  var body: some View {
    let songs = player.activity.recent
    List(songs) { song in
      SongRow(song: song, queue: songs)
        .swipeActions {
          Button("移除", role: .destructive) { player.activity.forget(song) }
        }
    }.listStyle(.plain).environment(\.queueSource, "最近播放").navigationTitle("播放历史")
      .overlay {
        if songs.isEmpty { ContentUnavailableView("暂无播放记录", systemImage: "clock") }
      }
      .toolbar {
        Button("清空") { confirm = true }.disabled(songs.isEmpty).accessibilityIdentifier(
          "clearPlays")
      }.confirmationDialog("清空播放历史？", isPresented: $confirm, titleVisibility: .visible) {
        Button("清空历史", role: .destructive) { player.activity.clearPlays() }
      } message: {
        Text("不会影响当前队列、歌单和收藏。")
      }
  }
}

struct MusicTheme: Identifiable {
  let id: String
  let title: String
  let icon: String
  let color: Color

  static let scenes = [
    MusicTheme(id: "清晨", title: "晨光初醒", icon: "sunrise.fill", color: .orange),
    MusicTheme(id: "学习", title: "专注片刻", icon: "headphones", color: .indigo),
    MusicTheme(id: "旅行", title: "沿途风景", icon: "mountain.2.fill", color: .teal),
    MusicTheme(id: "运动", title: "跟着节拍", icon: "figure.run", color: .red),
    MusicTheme(id: "放松", title: "放慢一点", icon: "leaf.fill", color: .green),
    MusicTheme(id: "夜晚", title: "夜色渐深", icon: "moon.stars.fill", color: .purple)
  ]
  static let styles = ["流行", "民谣", "摇滚", "电子", "爵士", "轻音乐", "说唱"]
  static func ordered(hour: Int) -> [MusicTheme] {
    let start = switch hour {
    case 5..<9: 0
    case 9..<12: 1
    case 12..<15: 2
    case 15..<18: 3
    case 18..<21: 4
    default: 5
    }
    return Array(scenes[start...] + scenes[..<start])
  }

  @MainActor static func picks(_ category: String, service: CloudService, excluding: Int64? = nil)
    async throws -> (name: String, id: Int64, songs: [Song]) {
    let lists = try await service.categoryLists(category, offset: 0, limit: 12).lists
    try Task.checkCancellation()
    guard let list = lists.filter({ $0.id != excluding }).randomElement() ?? lists.first else {
      return ("", 0, [])
    }
    let detail = try await service.playlistDetail(list.id, previewLimit: 60)
    try Task.checkCancellation()
    let songs = OnlineCatalog.shared.songs(for: detail.tracks).shuffled()
    let available = songs.filter { $0.remote?.unplayable == nil }
    return (list.name, list.id, available.isEmpty ? songs : available)
  }
}

private struct ThemeShelf: View {
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("此刻听点").font(.title2.bold()).padding(.horizontal, Layout.margin)
      ScrollView(.horizontal) {
        HStack(spacing: 12) {
          ForEach(MusicTheme.ordered(hour: Calendar.current.component(.hour, from: .now))) { theme in
            NavigationLink { PlaylistSquare(picked: theme.id) } label: {
              VStack(alignment: .leading, spacing: 18) {
                Image(systemName: theme.icon).font(.title2)
                Text(theme.title).font(.headline)
              }.padding(16).frame(width: 148, alignment: .leading).foregroundStyle(.white)
                .background(alignment: .trailing) {
                  Image(systemName: theme.icon).font(.system(size: 90)).rotationEffect(.degrees(-14))
                    .offset(x: 22, y: -8).opacity(0.16).accessibilityHidden(true)
                }
                .background(LinearGradient(colors: [theme.color, theme.color.mix(with: .black, by: 0.52)],
                                           startPoint: .topTrailing, endPoint: .bottomLeading))
                .clipShape(.rect(cornerRadius: 21))
            }.buttonStyle(ShelfPress()).accessibilityIdentifier("theme-" + theme.id)
          }
        }.padding(.horizontal, Layout.margin)
      }.scrollIndicators(.hidden)
    }
  }
}

private struct StylePicks: View {
  @Environment(CloudConnection.self) private var cloud
  @State private var category = MusicTheme.styles[0]
  @State private var revision = 0
  @State private var source = ""
  @State private var listID: Int64?
  @State private var remaining: [Song] = []
  @State private var previous = Set<Int>()
  @State private var songs: [Song] = []
  @State private var failure: String?
  @State private var selecting = false

  var body: some View {
    VStack(spacing: 8) {
      ScrollView(.horizontal) {
        HStack {
          ForEach(MusicTheme.styles, id: \.self) { style in
            Button(style) { category = style }.buttonStyle(.bordered).tint(style == category ? .pink : .secondary)
          }
        }.padding(.horizontal, 20)
      }.scrollIndicators(.hidden)
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          if let failure {
            RetryBanner(message: failure) { revision += 1 }
          } else if songs.isEmpty {
            CatalogLoading(title: "正在挑选歌曲")
          } else {
            Text("选自歌单 · " + source).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            HStack {
              Button("换一批", systemImage: "arrow.triangle.2.circlepath") {
                previous = Set(songs.map(\.id))
                if remaining.isEmpty {
                  revision += 1
                } else {
                  songs = Array(remaining.prefix(15))
                  remaining.removeFirst(songs.count)
                }
              }
              Spacer()
              Button("批量选择", systemImage: "checklist") { selecting = true }
            }.font(.subheadline).tint(.pink)
            if songs.allSatisfy({ $0.remote?.unplayable != nil }) {
              Label("当前暂时无法播放这批歌曲，可换一批试试", systemImage: "info.circle")
                .foregroundStyle(.secondary).font(.footnote)
            } else {
              PlayAllBar(songs: songs, playTitle: "播放全部")
            }
            SongList(songs: songs)
          }
        }.padding(20)
      }.id(category + String(revision)).environment(\.queueSource, category + " · 风格推荐")
    }
    .sheet(isPresented: $selecting) { PickSongs(songs: songs) }
    .onChange(of: cloud.account?.userID) { previous = []; listID = nil; selecting = false }
    .task(id: "\(category)-\(revision)-\(cloud.account?.userID ?? "")") {
      songs = []
      remaining = []
      failure = nil
      do {
        let batch = try await MusicTheme.picks(category, service: cloud.service, excluding: listID)
        try Task.checkCancellation()
        source = batch.name
        listID = batch.id
        let fresh = batch.songs.filter { !previous.contains($0.id) }
        let candidates = fresh.isEmpty ? batch.songs : fresh
        songs = Array(candidates.prefix(15))
        remaining = Array(candidates.dropFirst(15))
        if songs.isEmpty { failure = "这张歌单暂无歌曲，轻点换一批" }
      } catch {
        if !Task.isCancelled { failure = StreamDeck.describe(error) }
      }
    }
  }
}

private struct PickSongs: View {
  let songs: [Song]
  @Environment(Player.self) private var player
  @Environment(\.dismiss) private var dismiss
  @State private var ids = Set<Int>()
  @State private var adding = false
  private var picked: [Song] { songs.filter { ids.contains($0.id) } }

  var body: some View {
    NavigationStack {
      List(songs, selection: $ids) { song in
        VStack(alignment: .leading) {
          Text(song.title)
          Text(song.artist).font(.caption).foregroundStyle(.secondary)
        }.lineLimit(1)
      }.environment(\.editMode, .constant(.active))
        .navigationTitle("已选 \(ids.count) 首").navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
          ToolbarItem(placement: .primaryAction) {
            Button(ids.count == songs.count ? "取消全选" : "全选") {
              ids = ids.count == songs.count ? [] : Set(songs.map(\.id))
            }
          }
          ToolbarItemGroup(placement: .bottomBar) {
            Button("加入队列") { player.enqueue(picked); dismiss() }.disabled(ids.isEmpty)
            Spacer()
            Button("添加到歌单") { adding = true }
              .disabled(ids.isEmpty)
            Spacer()
            Menu("下载") { DownloadMenuItem(songs: picked) }.disabled(ids.isEmpty)
          }
        }.sheet(isPresented: $adding) { NavigationStack { AddToPlaylist(songs:picked) } }
    }
  }
}
