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
          if let label = cloud.cacheLabel {
            Text(label).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20)
          }
          DailyShelf(openHeart: openHeart)
          if !cloud.recommended.isEmpty {
            CloudListShelf(title: "推荐歌单", lists: cloud.recommended, width: min(174, g.size.width * 0.365))
          }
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
            Text(cloud.daily.isEmpty ? "为你挑选" : (cloud.dailyFailed || CloudConnection.dailyStale(cloud.dailyDate) ? "上次推荐" : "今日 · \(cloud.daily.count) 首"))
              .font(.subheadline).opacity(0.86)
          }.layoutPriority(1)
          Spacer(minLength: 0)
          ZStack {
            if cloud.daily.isEmpty {
              Image(systemName: "music.note.list").font(.system(size: 48, weight: .medium))
                .frame(width: 94, height: 94).glassEffect(in: .rect(cornerRadius: 19)).rotationEffect(.degrees(9))
            } else {
              ForEach(Array(cloud.daily.prefix(3).enumerated().reversed()), id: \.offset) { index, song in
                Artwork(id: song.id, radius: 13)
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
              if let first = cloud.daily.first {
                Artwork(id: first.id, radius: 0).scaledToFill().blur(radius: 28).opacity(0.78)
              }
            }
            .overlay(LinearGradient(colors: [.black.opacity(0.58), .clear], startPoint: .leading, endPoint: .trailing))
        }.clipShape(.rect(cornerRadius: 24))
      }.accessibilityIdentifier("dailyCollection")
      Button(action: openHeart) {
        HStack(spacing: 13) {
          Image(systemName: "heart.fill").foregroundStyle(.white).font(.title2)
            .frame(width: 48, height: 48).background(.pink.gradient, in: Circle())
          VStack(alignment: .leading, spacing: 3) {
            Text("心动模式").font(.headline)
            Text("红心歌曲和相似推荐").font(.caption).foregroundStyle(.secondary)
          }
          Spacer(minLength: 0)
          Image(systemName: "waveform").font(.title2).foregroundStyle(.pink)
        }.padding(.horizontal, 17).padding(.vertical, 13)
          .background(.pink.opacity(0.09), in: .rect(cornerRadius: 21))
      }.accessibilityIdentifier("heartMode")
    }.buttonStyle(ShelfPress()).padding(.horizontal, 20)
  }
}

private struct DailyCollection: View {
  @Environment(CloudConnection.self) private var cloud
  @Environment(Player.self) private var player
  @State private var adding = false
  var body: some View {
    ScrollView {
      if cloud.account == nil && cloud.daily.isEmpty {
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
