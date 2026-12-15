import SwiftUI

struct Home: View {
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
          HStack {
            VStack(alignment: .leading, spacing: 5) {
              Text("主页").font(.largeTitle.bold())
              Text(
                "\(Calendar.current.component(.month, from: Date()))月\(Calendar.current.component(.day, from: Date()))日 · \(greeting)"
              ).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
              profile = true
            } label: {
              AccountAvatar(side: 36)
            }.accessibilityLabel("个人中心")
          }.padding(.horizontal, 20)
          if let problem = cloud.problem {
            Label(problem, systemImage: "exclamationmark.triangle").font(.footnote)
              .foregroundStyle(.secondary).padding(.horizontal, 20)
          }
          DailyShelf(openHeart: openHeart)
          if !cloud.recommended.isEmpty {
            CloudListShelf(title: "推荐歌单", lists: cloud.recommended, width: g.size.width * 0.3)
          }
          RecentShelf(width: g.size.width * 0.205)
          CloudListShelf(title: "排行榜", lists: charts, width: g.size.width * 0.3, shelfLimit: 4)
            .accessibilityIdentifier("homeCharts")
        }.padding(.top, 14).padding(.bottom, 28)
      }.refreshable { await cloud.refresh() }
    }
    .toolbar(.hidden, for: .navigationBar)
    .sheet(isPresented: $profile) { ProfileView().presentationDragIndicator(.visible) }
  }
}

private struct DailyShelf: View {
  @Environment(CloudConnection.self) private var cloud
  let openHeart: () -> Void

  var body: some View {
    HStack(spacing: 12) {
      NavigationLink {
        DailyCollection()
      } label: {
        PickTile(title: "每日推荐", caption: cloud.daily.isEmpty ? "为你挑选" : (cloud.dailyFailed ? "上次推荐" : "今日 · \(cloud.daily.count) 首"),
                 song: cloud.daily.first, heart: false)
      }.accessibilityIdentifier("dailyCollection")
      Button(action: openHeart) {
        PickTile(title: "心动模式", caption: "红心歌曲和相似推荐", song: cloud.liked.first, heart: true)
      }.accessibilityIdentifier("heartMode")
    }.buttonStyle(ShelfPress()).padding(.horizontal, 20)
  }
}

private struct PickTile: View {
  let title: String
  let caption: String
  let song: Song?
  let heart: Bool

  var body: some View {
    LinearGradient(colors: heart ? [.pink, .indigo] : [.cyan, .blue], startPoint: .topLeading,
                   endPoint: .bottomTrailing)
      .aspectRatio(1, contentMode: .fit)
      .overlay {
        if let song { Artwork(id: song.id, radius: 0) }
      }
      .overlay(LinearGradient(colors: [.black.opacity(0.1), .clear, .black.opacity(0.83)],
                              startPoint: .top, endPoint: .bottom))
      .overlay(alignment: .topLeading) {
        Group {
          if heart { Image(systemName: "heart.fill") }
          else { Text(Date.now, format: .dateTime.day(.twoDigits)) }
        }.font(.headline.bold()).frame(width: 37, height: 37)
          .background(.ultraThinMaterial, in: Circle()).environment(\.colorScheme, .dark).padding(12)
      }
      .overlay(alignment: .bottomLeading) {
        VStack(alignment: .leading, spacing: 4) {
          Text(title).font(.headline)
          Text(caption).font(.caption).opacity(0.88)
        }.lineLimit(1).minimumScaleFactor(0.78).padding(13)
      }
      .foregroundStyle(.white).clipShape(.rect(cornerRadius: 18))
      .accessibilityElement(children: .combine)
  }
}

private struct DailyCollection: View {
  @Environment(CloudConnection.self) private var cloud
  @Environment(Player.self) private var player
  @State private var adding = false
  var body: some View {
    ScrollView {
      if cloud.account == nil {
        CloudSignInPrompt(message: "登录后，查看网易云音乐为你准备的每日推荐。")
      } else if cloud.daily.isEmpty {
        if cloud.dailyLoading {
          ProgressView("正在加载每日推荐").padding(.top, 80)
        } else {
          ContentUnavailableView {
            Label(cloud.dailyFailed ? "每日推荐加载失败" : "今天暂无推荐", systemImage: "calendar")
          } actions: {
            Button("重新加载") { Task { await cloud.refresh() } }
          }
        }
      } else {
        VStack(alignment: .leading, spacing: 16) {
          HStack(alignment: .bottom, spacing: 16) {
            if let first = cloud.daily.first {
              Artwork(id: first.id, radius: 16).frame(width: 104, height: 104)
                .shadow(color: .black.opacity(0.16), radius: 9, y: 5)
            }
            VStack(alignment: .leading, spacing: 6) {
              Text(cloud.dailyDate ?? .now, format: .dateTime.month(.wide).day()).font(.largeTitle.bold())
              Text("网易云音乐 · \(cloud.daily.count) 首 · 每天 6:00 更新").font(.subheadline)
                .foregroundStyle(.secondary)
            }
          }
          if cloud.dailyFailed {
            Label("更新失败，正在显示上次的推荐", systemImage: "exclamationmark.circle").font(.footnote)
          }
          PlayAllBar(songs: cloud.daily, playTitle: "播放全部")
          LazyVStack(spacing: 0) {
            ForEach(cloud.daily) { song in
              SongRow(song: song, queue: cloud.daily, detail: cloud.dailyReasons[song.id])
                .padding(.vertical, 6)
                .swipeActions {
                  Button("不感兴趣", systemImage: "hand.thumbsdown") { dislike(song) }.tint(.gray)
                }
                .contextMenu {
                  Button("不感兴趣", systemImage: "hand.thumbsdown") { dislike(song) }
                }
              if song != cloud.daily.last { Divider().padding(.leading, 64) }
            }
          }
        }.padding(20)
      }
    }.environment(\.queueSource, "每日推荐").navigationTitle("每日推荐").navigationBarTitleDisplayMode(.inline)
      .refreshable { await cloud.refresh() }
      .toolbar {
        if !cloud.daily.isEmpty {
          Menu("更多", systemImage: "ellipsis.circle") {
            Button("全部加入队列", systemImage: "text.line.last.and.arrowtriangle.forward") {
              player.enqueue(cloud.daily)
            }
            Button("全部添加到歌单", systemImage: "text.badge.plus") { adding = true }
            DownloadMenuItem(songs: cloud.daily)
            NavigationLink { DailyHistory() } label: { Label("历史日推", systemImage: "calendar.badge.clock") }
          }.accessibilityIdentifier("dailyMore")
        }
      }
      .sheet(isPresented: $adding) { AddToPlaylist(songs: cloud.daily) }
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

private struct RecentShelf: View {
  @Environment(Player.self) private var player
  let width: CGFloat
  var body: some View {
    let songs = player.activity.recent
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("最近播放").font(Layout.section)
        Spacer()
        NavigationLink("查看全部") { PlaybackHistory() }
          .accessibilityIdentifier("allRecent").font(.subheadline).foregroundStyle(.secondary)
      }.padding(.horizontal, 20)
      if songs.isEmpty {
        Label("听过的歌曲会出现在这里", systemImage: "clock.arrow.circlepath")
          .font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 20).frame(
            minHeight: 48)
      } else {
        ScrollView(.horizontal) {
          LazyHStack(alignment: .top, spacing: Layout.gap) {
            ForEach(songs.prefix(12)) { song in
              Button {
                player.select(song, in: songs)
              } label: {
                VStack(alignment: .leading, spacing: 4) {
                  Artwork(id: song.id, radius: 9).frame(width: width, height: width)
                    .overlay(alignment: .bottomTrailing) {
                      if player.playing && player.current == song {
                        Image(systemName: "waveform").font(.caption).foregroundStyle(.white)
                          .padding(6).background(.black.opacity(0.5), in: Circle()).padding(4)
                      }
                    }
                  Text(song.title).font(.caption.bold())
                  Text(song.artist).font(.caption2).foregroundStyle(.secondary)
                }.frame(width: width, alignment: .leading).lineLimit(1)
              }.buttonStyle(ShelfPress()).accessibilityIdentifier("recent-\(song.id)")
                .contextMenu {
                  Button("从历史中移除", systemImage: "clock.badge.xmark", role: .destructive) {
                    player.activity.forget(song)
                  }
                }
            }
          }.padding(.horizontal, 20)
        }.scrollIndicators(.hidden)
      }
    }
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
