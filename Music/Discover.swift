import SwiftUI

/// 新发现: NetEase new releases, charts and popular playlists. All public, no sign-in needed.
struct Browse: View {
  @Environment(Player.self) var player
  @State private var songs: [Song] = []
  @State private var albums: [CloudAlbum] = []
  @Environment(CloudConnection.self) private var cloud
  private var charts: [CloudList] { cloud.charts }
  @State private var hot: [CloudList] = []
  @State private var quality: [CloudList] = []
  @State private var artists: [CloudArtist] = []
  @State private var failed = false
  private func load() async {
    let service = player.cloud.service
    async let s = try? service.newSongs()
    async let a = try? service.newAlbums(limit: 18)
    let needCharts = cloud.charts.isEmpty
    async let c: Void = { if needCharts { await cloud.loadCharts(from: service) } }()
    async let h = try? service.hotLists(limit: 18)
    async let q = try? service.qualityLists(limit: 12)
    async let r = try? service.hotArtists(limit: 20)
    let (newSongs, newAlbums, _, lists) = await (s, a, c, h)
    if let more = await q { quality = more }
    if let top = await r { artists = top }
    if let newSongs { songs = OnlineCatalog.shared.songs(for: Array(newSongs.prefix(30))) }
    if let newAlbums { albums = newAlbums }
    if let lists { hot = lists }
    failed = songs.isEmpty && albums.isEmpty && charts.isEmpty && hot.isEmpty
  }
  var body: some View {
    GeometryReader { g in
      let w = g.size.width - 40
      ScrollView {
        VStack(alignment: .leading, spacing: 23) {
          HStack {
            Text("新发现").font(.largeTitle.bold())
            Spacer()
            ProfileButton()
          }.padding(.horizontal, 20)
          if failed {
            ContentUnavailableView {
              Label("暂时无法连接网易云音乐", systemImage: "wifi.exclamationmark")
            } actions: {
              Button("重试") { Task { await load() } }
            }
          } else if songs.isEmpty && albums.isEmpty {
            ProgressView().frame(maxWidth: .infinity, minHeight: 240)
          }
          if !albums.isEmpty {
            strip {
              ForEach(albums.prefix(5)) { album in
                NavigationLink {
                  CloudAlbumView(album: album)
                } label: {
                  VStack(alignment: .leading, spacing: 2) {
                    Text("新专辑").font(.caption.bold()).foregroundStyle(.pink)
                    Text(album.name).font(.title3.bold()).lineLimit(1)
                    Text(album.by).font(.body).foregroundStyle(.secondary).lineLimit(1)
                    CloudCover(url: album.cover, seed: String(album.id), side: w)
                      .frame(width: w, height: w * 0.56).clipShape(.rect(cornerRadius: 13))
                      .padding(.top, 8)
                  }.frame(width: w, alignment: .leading)
                }.buttonStyle(.plain).accessibilityIdentifier("feature-\(album.id)")
              }
            }
          }
          if !songs.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
              NavigationLink {
                ScrollView { SongList(songs: songs).padding(.horizontal, 20) }
                  .navigationTitle("新歌速递")
              } label: {
                heading("新歌速递")
              }.accessibilityIdentifier("allNewSongs")
              strip {
                ForEach(0..<min(4, (songs.count + 2) / 3), id: \.self) { page in
                  let tracks = Array(songs.dropFirst(page * 3).prefix(3))
                  VStack(spacing: 0) {
                    ForEach(tracks) { song in
                      Button {
                        player.select(song, in: songs)
                      } label: {
                        HStack(spacing: 12) {
                          Artwork(id: song.id, radius: 6).frame(width: 46, height: 46)
                          VStack(alignment: .leading, spacing: 3) {
                            Text(song.title).font(.body.weight(.medium)).foregroundStyle(
                              player.current == song ? Color.pink : .primary)
                            Text(song.artist).font(.subheadline).foregroundStyle(.secondary)
                          }.lineLimit(1)
                          Spacer()
                          if player.favorites.contains(song.id) {
                            Image(systemName: "heart.fill").font(.caption).foregroundStyle(.pink)
                          }
                        }.frame(minHeight: 56).contentShape(Rectangle())
                      }.buttonStyle(.plain).accessibilityIdentifier("newSong-\(song.id)")
                      if song != tracks.last { Divider().padding(.leading, 58) }
                    }
                  }.frame(width: w)
                }
              }
            }
          }
          if albums.count > 5 {
            VStack(alignment: .leading, spacing: 12) {
              NavigationLink {
                ScrollView {
                  LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 150), alignment: .top)], spacing: 20
                  ) {
                    ForEach(albums) { CloudAlbumTile(album: $0, width: 150) }
                  }.padding()
                }.navigationTitle("新专辑")
              } label: {
                heading("新专辑")
              }
              strip { ForEach(albums.dropFirst(5)) { CloudAlbumTile(album: $0, width: w * 0.31) } }
            }
          }
          if !charts.isEmpty {
            CloudListShelf(title: "排行榜", lists: charts, width: w * 0.31)
          }
          if !hot.isEmpty {
            CloudListShelf(title: "热门歌单", lists: hot, width: w * 0.31)
          }
          NavigationLink { PlaylistSquare() } label: { heading("歌单广场") }
            .accessibilityIdentifier("playlistSquare")
          if !quality.isEmpty {
            CloudListShelf(title: "精品歌单", lists: quality, width: w * 0.31)
          }
          if !artists.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
              heading("热门艺人", arrow: false)
              strip {
                ForEach(artists) { artist in
                  NavigationLink { CloudArtistView(artist: artist) } label: {
                    VStack(spacing: 6) {
                      CloudCover(url: artist.cover, seed: String(artist.id), side: 84).clipShape(Circle())
                      Text(artist.name).font(.caption).lineLimit(1).frame(width: 88)
                    }
                  }.buttonStyle(.plain)
                }
              }
            }
          }
        }.padding(.vertical, 14)
      }.refreshable { await load() }
    }.toolbar(.hidden, for: .navigationBar).tint(Color.primary)
      .task { if songs.isEmpty && albums.isEmpty { await load() } }
  }
  func heading(_ name: String, arrow: Bool = true) -> some View {
    HStack(spacing: 5) {
      Text(name).font(Layout.section)
      if arrow {
        Image(systemName: "chevron.right").font(.subheadline.bold()).foregroundStyle(.secondary)
      }
    }.foregroundStyle(.primary).padding(.leading, 20)
  }
  func strip<Content: View>(@ViewBuilder content: () -> Content) -> some View {
    ScrollView(.horizontal) {
      HStack(alignment: .top, spacing: 12, content: content).scrollTargetLayout()
    }.contentMargins(.horizontal, 20, for: .scrollContent).scrollTargetBehavior(.viewAligned)
      .scrollIndicators(.hidden)
  }
}

/// 歌单广场: NetEase's playlist categories, each a paged list of popular playlists.
struct PlaylistSquare: View {
  @Environment(Player.self) private var player
  @State private var categories: [PlaylistCategory] = []
  @State private var picked = "全部"
  @State private var pager = Pager<CloudList>()
  @State private var loading = false
  @State private var failure: String?
  /// Bumped on every category switch; a reply for an older category is dropped.
  @State private var generation = 0
  @State private var request: Task<Void, Never>?
  private var names: [String] {
    let hot: [String] = categories.filter { $0.hot }.map { $0.name }
    let rest: [String] = categories.filter { !$0.hot }.map { $0.name }
    return ["全部"] + hot + rest
  }
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        ScrollView(.horizontal) {
          HStack {
            ForEach(names, id: \.self) { name in
              Button(name) { picked = name }.buttonStyle(.bordered).tint(picked == name ? .pink : .secondary)
            }
          }
        }.scrollIndicators(.hidden)
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .top)], spacing: 18) {
          ForEach(pager.items) { CloudListTile(list: $0, width: 160) }
        }
        if let failure {
          Label(failure, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.secondary)
        }
        if pager.more {
          Button(loading ? "正在加载…" : "加载更多") { loadMore() }.disabled(loading)
            .frame(maxWidth: .infinity).onAppear { loadMore() }
        }
      }.padding(20)
    }
    .navigationTitle("歌单广场 · " + picked)
    .task { categories = (try? await player.cloud.service.playlistCategories()) ?? [] }
    .onChange(of: picked) {
      request?.cancel()
      generation += 1
      pager = Pager()
      loading = false
      failure = nil
      loadMore()
    }
    .onDisappear { request?.cancel() }
  }
  private func loadMore() {
    guard !loading, pager.more else { return }
    loading = true
    let category = picked
    let ticket = generation
    let offset = pager.cursor
    let service = player.cloud.service
    request = Task {
      let result: Result<(lists: [CloudList], more: Bool), Error>
      do { result = .success(try await service.categoryLists(category, offset: offset)) }
      catch { result = .failure(error) }
      // A reply for an earlier category (or a cancelled one) never touches the current list.
      guard !Task.isCancelled, ticket == generation else { return }
      loading = false
      switch result {
      case .success(let page):
        let fresh = pager.absorb(page.lists, serverHasMore: page.more)
        failure = nil
        // A page of pure repeats shows nothing new: fetch on, bounded by the pager's idle limit.
        if fresh == 0 && pager.more { loadMore() }
      case .failure(let error):
        failure = StreamDeck.describe(error)
        pager.stop()
      }
    }
  }
}
