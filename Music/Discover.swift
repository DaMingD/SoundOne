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
  @State private var loading = false
  @State private var loaded = false
  @State private var failures = Set<String>()
  private var empty: Bool {
    songs.isEmpty && albums.isEmpty && charts.isEmpty && hot.isEmpty && quality.isEmpty && artists.isEmpty
  }

  private func sectionIfNeeded<T: Sendable>(_ title: String, _ retry: Set<String>?, fetch: () async throws -> T, apply: (T) -> Void) async {
    guard retry?.contains(title) != false else { return }
    do {
      let value = try await fetch()
      guard !Task.isCancelled else { return }
      apply(value)
      failures.remove(title)
    } catch {
      if !Task.isCancelled { failures.insert(title) }
    }
  }

  private func load(retryOnly: Bool = false) async {
    guard !loading else { return }
    loading = true
    defer { loading = false }
    let service = player.cloud.service
    let retry = retryOnly ? failures : nil
    async let s: Void = sectionIfNeeded("新歌速递", retry, fetch: { try await service.newSongs() }) {
      songs = OnlineCatalog.shared.songs(for: $0)
    }
    async let a: Void = sectionIfNeeded("新专辑", retry, fetch: { try await service.newAlbums(limit: 18) }) { albums = $0 }
    async let h: Void = sectionIfNeeded("热门歌单", retry, fetch: { try await service.hotLists(limit: 18) }) { hot = $0 }
    async let q: Void = sectionIfNeeded("精品歌单", retry, fetch: { try await service.qualityLists(limit: 12) }) { quality = $0 }
    async let r: Void = sectionIfNeeded("热门艺人", retry, fetch: { try await service.hotArtists(limit: 20) }) { artists = $0 }
    if charts.isEmpty && !cloud.pending.contains(.charts) {
      await cloud.loadCharts(from: service)
    }
    _ = await (s, a, h, q, r)
    if !Task.isCancelled { loaded = true }
  }

  var body: some View {
    GeometryReader { g in
      let w = g.size.width - 40
      ScrollView {
        VStack(alignment: .leading, spacing: Layout.sectionGap) {
          PageHeader(title: "新发现") { ProfileButton() }
          QQRecommendations(section:.guess)
          QQPlaylistPicks()
          if empty && (loading || !loaded) {
            CatalogLoading(title: "正在加载新发现")
          } else if empty {
            ContentUnavailableView {
              Label(failures.isEmpty ? "暂时没有新内容" : "新发现加载失败", systemImage: "music.note.list")
            } actions: {
              Button("重试") { Task { await load() } }.buttonStyle(.bordered)
            }
          } else if !loading && !failures.isEmpty {
            RetryBanner(message: failures.sorted().joined(separator: "、") + "未更新") {
              await load(retryOnly: true)
            }.padding(.horizontal, Layout.margin)
          }
          if !albums.isEmpty {
            strip {
              ForEach(albums.prefix(5)) { album in
                NavigationLink {
                  CloudAlbumView(album: album)
                } label: {
                  CloudCover(url: album.cover, seed: String(album.id), side: w)
                    .frame(width: w, height: w * 0.66).clipped()
                    .overlay(LinearGradient(colors: [.clear, .black.opacity(0.12), .black.opacity(0.86)],
                                            startPoint: .top, endPoint: .bottom))
                    .overlay(alignment: .bottomLeading) {
                      VStack(alignment: .leading, spacing: 4) {
                        Text("新专辑").font(.caption.bold()).padding(.horizontal, 10).padding(.vertical, 5)
                          .background(.black.opacity(0.38), in: Capsule())
                        Text(album.name).font(.title2.bold()).lineLimit(2)
                        Text(album.by).font(.subheadline).opacity(0.86).lineLimit(1)
                      }.foregroundStyle(.white).padding(18)
                    }.clipShape(.rect(cornerRadius: 22))
                }.buttonStyle(.plain).accessibilityIdentifier("feature-\(album.id)")
              }
            }
          }
          if !songs.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
              NavigationLink {
                Releases(initial: songs)
              } label: {
                heading("新歌速递")
              }.accessibilityIdentifier("allNewSongs")
              strip {
                ForEach(0..<min(4, (songs.count + 2) / 3), id: \.self) { page in
                  let tracks = Array(songs.dropFirst(page * 3).prefix(3))
                  VStack(spacing: 0) {
                    ForEach(tracks) { song in
                      Button {
                        player.select(song, in: songs, from: "新歌速递")
                      } label: {
                        HStack(spacing: 12) {
                          Artwork(id: song.id, radius: 6, thumbnail: true).frame(width: 46, height: 46)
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
                Releases(initial: [], albums: true)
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
              NavigationLink {
                ScrollView {
                  LazyVStack {
                    PagedCatalog(initial: artists, fetch: { offset in
                      try await cloud.service.hotArtists(offset: offset)
                    }) { artist in ArtistRow(artist: artist) }
                  }.padding()
                }.navigationTitle("热门艺人")
              } label: { heading("热门艺人") }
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
        }.padding(.top, 14).padding(.bottom, 28)
      }.refreshable { await load() }
    }.toolbar(.hidden, for: .navigationBar).tint(Color.primary)
      .task { if !loaded { await load() } }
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
      LazyHStack(alignment: .top, spacing: 12, content: content).scrollTargetLayout()
    }.contentMargins(.horizontal, 20, for: .scrollContent).scrollTargetBehavior(.viewAligned)
      .scrollIndicators(.hidden)
  }
}

/// 歌单广场: NetEase's playlist categories, each a paged list of popular playlists.
struct PlaylistSquare: View {
  @Environment(Player.self) private var player
  @State private var categories: [PlaylistCategory] = []
  @State private var picked: String
  private let initial: String
  init(picked: String = "全部") {
    initial = picked
    _picked = State(initialValue: picked)
  }
  @State private var pager = Pager<CloudList>()
  @State private var failure: String?
  /// Bumped on every category switch; a reply for an older category is dropped.
  @State private var generation = 0
  @State private var retry = 0
  private var names: [String] {
    let hot: [String] = categories.filter { $0.hot }.map { $0.name }
    let rest: [String] = categories.filter { !$0.hot }.map { $0.name }
    return initial == "全部" ? ["全部"] + hot + rest : [initial, "全部"] + (hot + rest).filter { $0 != initial }
  }
  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 14) {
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
          RetryBanner(message: failure) { retry += 1 }
        } else if pager.more {
          Group {
            if pager.items.isEmpty { CatalogLoading(title: "正在加载歌单") }
            else { ProgressView().frame(maxWidth: .infinity, minHeight: 44) }
          }.task(id: PageRequest(category: picked, offset: pager.cursor, retry: retry)) {
            await loadMore()
          }
        } else if pager.items.isEmpty {
          ContentUnavailableView("这个分类暂无歌单", systemImage: "music.note.list")
        }
      }.padding(20)
    }
    .navigationTitle("歌单广场 · " + picked)
    .task { if categories.isEmpty { categories = (try? await player.cloud.service.playlistCategories()) ?? [] } }
    .onChange(of: picked) {
      generation += 1
      pager = Pager()
      failure = nil
    }
    .onChange(of: retry) { failure = nil }
  }

  private struct PageRequest: Equatable {
    let category: String
    let offset: Int
    let retry: Int
  }

  private func loadMore() async {
    guard pager.more, !Task.isCancelled else { return }
    generation += 1
    let ticket = generation
    let category = picked
    let offset = pager.cursor
    do {
      let page = try await player.cloud.service.categoryLists(category, offset: offset)
      guard !Task.isCancelled, ticket == generation, category == picked else { return }
      pager.absorb(page.lists, serverHasMore: page.more)
    } catch {
      guard !Task.isCancelled, ticket == generation, category == picked else { return }
      failure = StreamDeck.describe(error)
    }
  }
}

private enum Region: String, CaseIterable {
  case all = "全部", chinese = "华语", western = "欧美", japanese = "日本", korean = "韩国"
  var codes: (song: Int, album: String) {
    switch self {
    case .all: (0, "ALL")
    case .chinese: (7, "ZH")
    case .western: (96, "EA")
    case .japanese: (8, "JP")
    case .korean: (16, "KR")
    }
  }
}

private struct Releases: View {
  let initial: [Song]
  var albums = false
  @Environment(CloudConnection.self) private var cloud
  @State private var region = Region.all
  @State private var songs: [Song] = []
  @State private var errorText: String?
  @State private var retry = 0
  var body: some View {
    VStack(spacing: 0) {
      Picker("地区", selection: $region) {
        ForEach(Region.allCases, id: \.self) { Text($0.rawValue) }
      }.pickerStyle(.segmented).padding(.horizontal)
      ScrollView {
        if albums {
          LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .top)], spacing: 18) {
            PagedCatalog(initial: [], fetch: { [region] offset in
              try await cloud.service.newAlbumPage(offset: offset, area: region.codes.album)
            }) { album in CloudAlbumTile(album: album, width: 150) }
          }.padding()
        } else if let errorText {
          RetryBanner(message: errorText) { retry += 1 }.padding()
        } else if songs.isEmpty {
          CatalogLoading(title: "正在加载新歌")
        } else {
          VStack {
            PlayAllBar(songs: songs, playTitle: "播放全部")
            SongList(songs: songs)
          }.padding().environment(\.queueSource, "新歌速递 · " + region.rawValue)
        }
      }.id(region)
    }.navigationTitle(albums ? "新专辑" : "新歌速递")
      .task(id: region.rawValue + String(retry)) {
        guard !albums else { return }
        songs = []
        errorText = nil
        if region == .all { songs = initial; return }
        do {
          let result = try await cloud.service.newSongs(area: region.codes.song)
          try Task.checkCancellation()
          songs = OnlineCatalog.shared.songs(for: result)
          if songs.isEmpty { errorText = "该地区暂无新歌" }
        } catch {
          if !Task.isCancelled { errorText = StreamDeck.describe(error) }
        }
      }
  }
}

struct PagedCatalog<Item: Identifiable & Sendable, Row: View>: View where Item.ID: Sendable {
  let fetch: (Int) async throws -> [Item]
  let row: (Item) -> Row
  @State private var pager: Pager<Item>
  @State private var failure: String?
  init(initial: [Item], fetch: @escaping (Int) async throws -> [Item], @ViewBuilder row: @escaping (Item) -> Row) {
    self.fetch = fetch
    self.row = row
    var page = Pager<Item>()
    if !initial.isEmpty { page.absorb(initial, serverHasMore: true) }
    _pager = State(initialValue: page)
  }
  var body: some View {
    ForEach(pager.items, content: row)
    if let failure {
      RetryBanner(message: failure) { self.failure = nil }
    } else if pager.more {
      ProgressView().frame(maxWidth: .infinity, minHeight: 52).task(id: pager.cursor) {
        do {
          let page = try await fetch(pager.cursor)
          try Task.checkCancellation()
          pager.absorb(page, serverHasMore: page.count >= 30)
        } catch {
          if !Task.isCancelled { failure = StreamDeck.describe(error) }
        }
      }
    } else if pager.items.isEmpty {
      Text("暂无内容").foregroundStyle(.secondary)
    }
  }
}

struct QQCollectionStrip: View {
  let title: String
  let items: [QQPage.Item]
  var body: some View {
    VStack(alignment:.leading,spacing:12) {
      Text(title).font(Layout.section).padding(.horizontal,20)
      ScrollView(.horizontal,showsIndicators:false) {
        LazyHStack(alignment:.top,spacing:14) {
          ForEach(items) { item in QQItemLink(item:item,width:142) }
        }.padding(.horizontal,20)
      }
    }
  }
}

private struct QQPlaylistPicks: View {
  @State private var items = [QQPage.Item]()
  @State private var retry = 0
  @State private var failed = false
  var body: some View {
    VStack(alignment:.leading) {
      if !items.isEmpty { QQCollectionStrip(title:"精选歌单",items:items) }
      else if failed {
        Button("重新加载 精选歌单") { retry += 1 }.padding(.horizontal,20)
      }
    }.task(id:retry) {
      failed = false
      do { items = try await QQCatalog().recommendedLists() }
      catch { if !Task.isCancelled { failed = true } }
    }
  }
}
