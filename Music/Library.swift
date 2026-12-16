import SwiftUI

/// Sections of 资料库 the listener can show, hide and reorder.
enum LibraryRow: String, CaseIterable, Identifiable {
  case liked, albums, artists, downloads, cloudDisk, mvs, podcasts, recent
  var id: String { rawValue }
  var title: String {
    switch self {
    case .liked: "我喜欢的音乐"
    case .albums: "收藏的专辑"
    case .artists: "关注的艺人"
    case .downloads: "已下载音乐"
    case .cloudDisk: "音乐云盘"
    case .mvs: "收藏的 MV"
    case .podcasts: "收藏的播客"
    case .recent: "最近播放"
    }
  }
  var icon: String {
    switch self {
    case .liked: "heart"
    case .albums: "square.stack"
    case .artists: "music.microphone"
    case .downloads: "arrow.down.circle"
    case .cloudDisk: "icloud"
    case .mvs: "play.rectangle"
    case .podcasts: "mic"
    case .recent: "clock.arrow.circlepath"
    }
  }
  /// Stable identifiers kept from the first library layout (UI tests use them).
  var testID: String {
    switch self {
    case .liked: "library-0"
    case .recent: "library-1"
    default: "library-" + rawValue
    }
  }
  var needsAccount: Bool { ![.liked, .recent, .downloads].contains(self) }
  static let defaults: [LibraryRow] = [.liked, .albums, .artists, .downloads, .cloudDisk, .recent]
}

/// The listener's chosen library rows, in order, kept on this device.
@MainActor @Observable final class LibraryLayout {
  private let key = "libraryRows.v1"
  var rows: [LibraryRow] {
    didSet { UserDefaults.musicPreferences.set(rows.map(\.rawValue), forKey: key) }
  }
  init() {
    let saved = UserDefaults.musicPreferences.stringArray(forKey: key)?.compactMap(LibraryRow.init)
    rows = saved ?? LibraryRow.defaults
  }
  func shows(_ row: LibraryRow) -> Bool { rows.contains(row) }
  func set(_ row: LibraryRow, _ on: Bool) {
    if on, !rows.contains(row) { rows.append(row) }
    if !on { rows.removeAll { $0 == row } }
  }
}

struct Library: View {
  @Environment(Player.self) var player
  @Environment(CloudConnection.self) private var cloud
  @State private var layout = LibraryLayout()
  @State private var editing = false
  @State private var creating = false
  @State private var query = ""
  @AppStorage("librarySort") private var sort = 0
  @FocusState private var searching: Bool

  var body: some View {
    GeometryReader { g in
      let w = g.size.width
      ScrollView {
        VStack(alignment: .leading, spacing: 24) {
          HStack {
            Text("资料库").font(.largeTitle.bold())
            Spacer()
            Button("编辑") { editing = true }.font(.body.weight(.medium)).foregroundStyle(.pink)
              .accessibilityIdentifier("editLibrary")
          }.padding(.horizontal, 20)
          searchField
          if !query.trimmingCharacters(in: .whitespaces).isEmpty {
            LibrarySearchResults(query: query, width: (w - 52) / 2)
          } else {
            rows
            if let account = cloud.account {
              recentlyAdded(width: w * 0.3)
              listSection("创建的歌单", sorted(cloud.ownLists), width: (w - 52) / 2, empty: "还没有创建歌单", add: true)
              listSection("收藏的歌单", sorted(cloud.savedLists), width: (w - 52) / 2, empty: "还没有收藏歌单", add: false)
              syncStatus(account)
            } else {
              CloudSignInPrompt(message: "登录后，这里会显示你在网易云音乐喜欢的歌曲、收藏的专辑和艺人、创建和收藏的歌单。")
            }
          }
        }.padding(.vertical, 14)
      }.refreshable { await cloud.refresh() }
        .scrollDismissesKeyboard(.immediately)
    }.buttonStyle(.plain).toolbar(.hidden, for: .navigationBar)
      .sheet(isPresented: $editing) { LibraryEditor(layout: layout).presentationDetents([.medium, .large]) }
      .sheet(isPresented: $creating) { NavigationStack { CreatePlaylist() }.presentationDetents([.medium]) }
      .task(id: cloud.account?.userID) {
        guard cloud.account != nil else { return }
        async let a: Void = cloud.collections.load(.album, from: cloud.service)
        async let b: Void = cloud.collections.load(.artist, from: cloud.service)
        _ = await (a, b)
      }
  }

  private var searchField: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
      TextField("在资料库中搜索", text: $query).focused($searching).autocorrectionDisabled()
        .accessibilityIdentifier("librarySearch")
      if !query.isEmpty {
        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
          .accessibilityLabel("清除")
      }
    }.padding(.horizontal, 12).frame(height: 38).background(Layout.panel, in: Capsule()).padding(.horizontal, 20)
  }

  private var rows: some View {
    VStack(spacing: 0) {
      ForEach(layout.rows.filter { !$0.needsAccount || cloud.account != nil }) { row in
        NavigationLink {
          destination(row)
        } label: {
          HStack(spacing: 13) {
            Image(systemName: row.icon).foregroundStyle(.pink).font(.title3).frame(width: 22)
            Text(row.title).font(.body.weight(.medium))
            Spacer()
            let n = badge(row)
            if n > 0 { Text("\(n)").foregroundStyle(.secondary) }
            Image(systemName: "chevron.right").foregroundStyle(.tertiary).font(.footnote.bold())
          }.frame(minHeight: 44).contentShape(Rectangle())
        }.accessibilityIdentifier(row.testID)
        Divider().padding(.leading, 35)
      }
    }.padding(.horizontal, 20)
  }

  private func badge(_ row: LibraryRow) -> Int {
    switch row {
    case .liked: player.likedSongs.count
    case .albums: cloud.collections.albums.count
    case .artists: cloud.collections.artists.count
    case .downloads: DownloadCenter.shared.completed.count
    default: 0
    }
  }

  @ViewBuilder private func destination(_ row: LibraryRow) -> some View {
    switch row {
    case .liked: LikedSongsView()
    case .albums: SavedAlbumsView()
    case .artists: FollowedArtistsView()
    case .recent: PlaybackHistory()
    case .downloads: DownloadsView()
    case .cloudDisk: CloudDiskView()
    case .mvs: SavedMVsView()
    case .podcasts: SavedPodcastsView()
    }
  }

  private func sorted(_ lists: [CloudList]) -> [CloudList] {
    switch sort {
    case 1: lists.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    case 2: lists.sorted { ($0.trackCount ?? 0) > ($1.trackCount ?? 0) }
    default: lists
    }
  }

  /// Newest likes, as covers.
  @ViewBuilder private func recentlyAdded(width: CGFloat) -> some View {
    let songs = Array(player.likedSongs.prefix(12))
    if !songs.isEmpty {
      VStack(alignment: .leading, spacing: 10) {
        NavigationLink { LikedSongsView() } label: { SectionTitle(title: "最近添加") }.padding(.horizontal, 20)
        ScrollView(.horizontal) {
          LazyHStack(alignment: .top, spacing: Layout.gap) {
            ForEach(songs) { song in
              Button { player.select(song, in: songs) } label: {
                VStack(alignment: .leading, spacing: 4) {
                  Artwork(id: song.id, radius: 9).frame(width: width, height: width)
                  Text(song.title).font(.caption.bold())
                  Text(song.artist).font(.caption2).foregroundStyle(.secondary)
                }.frame(width: width, alignment: .leading).lineLimit(1)
              }.songActions(song)
            }
          }.padding(.horizontal, 20)
        }.scrollIndicators(.hidden)
      }
    }
  }

  private func listSection(_ title: String, _ lists: [CloudList], width: CGFloat, empty: String, add: Bool)
    -> some View
  {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text(title).font(Layout.section)
        Spacer()
        if add {
          Button { creating = true } label: { Image(systemName: "plus").font(.title3.weight(.semibold)) }
            .foregroundStyle(.pink).accessibilityLabel("新建歌单").accessibilityIdentifier("createPlaylist")
          Menu {
            Picker("排序", selection: $sort) {
              Text("默认顺序").tag(0)
              Text("按名称").tag(1)
              Text("按歌曲数").tag(2)
            }
          } label: { Image(systemName: "arrow.up.arrow.down").font(.subheadline) }.foregroundStyle(.secondary)
        }
      }
      if lists.isEmpty {
        Group {
          if cloud.pending.contains(.lists) {
            ProgressView("正在同步网易云歌单")
          } else if cloud.failures.contains(.lists) {
            Button("歌单同步失败，轻点重试") { Task { await cloud.refresh() } }.foregroundStyle(.pink)
          } else {
            Text(empty).foregroundStyle(.secondary)
          }
        }.font(.subheadline).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      }
      LazyVGrid(
        columns: [GridItem(.flexible(), alignment: .top), GridItem(.flexible(), alignment: .top)],
        spacing: 18
      ) {
        ForEach(lists) { list in
          CloudListTile(list: list, width: width, personal: true)
            .contextMenu { ListMenu(list: list, own: add) }
        }
      }
    }.padding(.horizontal, 20)
  }

  private func syncStatus(_ account: MusicAccount) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      if let problem = cloud.problem {
        Label(problem, systemImage: "exclamationmark.triangle")
      } else if !cloud.pending.isEmpty {
        Label("正在同步网易云资料库…", systemImage: "arrow.triangle.2.circlepath")
      } else if let date = cloud.syncedAt {
        Label("已于 " + date.formatted(date: .omitted, time: .shortened) + " 同步", systemImage: "checkmark.icloud")
      }
    }.font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 20)
  }
}

/// Long-press actions on a library playlist tile.
private struct ListMenu: View {
  let list: CloudList
  let own: Bool
  @Environment(CloudConnection.self) private var cloud
  @Environment(Player.self) private var player
  var body: some View {
    if own {
      Button("删除歌单", systemImage: "trash", role: .destructive) {
        Task {
          do { try await cloud.deleteList(list.id) } catch {
            player.problem = "未能删除歌单：" + StreamDeck.describe(error)
          }
        }
      }
    } else {
      Button("取消收藏", systemImage: "star.slash", role: .destructive) {
        Task { await _ = cloud.setSaved(list, false) }
      }
    }
  }
}

/// Show, hide and reorder library rows, like Apple Music's library editor.
private struct LibraryEditor: View {
  @Bindable var layout: LibraryLayout
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    NavigationStack {
      List {
        Section {
          ForEach(layout.rows) { row in
            Label(row.title, systemImage: row.icon)
          }.onMove { layout.rows.move(fromOffsets: $0, toOffset: $1) }
            .onDelete { layout.rows.remove(atOffsets: $0) }
        } header: {
          Text("显示的分类")
        }
        let hidden = LibraryRow.allCases.filter { !layout.shows($0) }
        if !hidden.isEmpty {
          Section("可添加") {
            ForEach(hidden) { row in
              Button { layout.set(row, true) } label: {
                HStack {
                  Image(systemName: "plus.circle.fill").foregroundStyle(.green)
                  Label(row.title, systemImage: row.icon)
                }
              }.buttonStyle(.plain)
            }
          }
        }
        Button("恢复默认") { layout.rows = LibraryRow.defaults }
      }.environment(\.editMode, .constant(.active))
        .navigationTitle("编辑资料库").navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("完成") { dismiss() } }
    }
  }
}

/// Library search over liked songs, playlists, saved albums and followed artists.
private struct LibrarySearchResults: View {
  let query: String
  let width: CGFloat
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  var body: some View {
    let key = query.trimmingCharacters(in: .whitespaces)
    let songs = (player.likedSongs + player.activity.recent).reduce(into: [Song]()) { all, s in
      if !all.contains(s), s.title.localizedCaseInsensitiveContains(key) || s.artist.localizedCaseInsensitiveContains(key) {
        all.append(s)
      }
    }
    let lists = cloud.lists.filter { $0.name.localizedCaseInsensitiveContains(key) }
    let albums = cloud.collections.albums.filter { $0.name.localizedCaseInsensitiveContains(key) || $0.by.localizedCaseInsensitiveContains(key) }
    let artists = cloud.collections.artists.filter { $0.name.localizedCaseInsensitiveContains(key) }
    VStack(alignment: .leading, spacing: 20) {
      if songs.isEmpty && lists.isEmpty && albums.isEmpty && artists.isEmpty {
        ContentUnavailableView.search(text: key)
      }
      if !songs.isEmpty {
        VStack(alignment: .leading) {
          Text("歌曲").font(Layout.section)
          SongList(songs: Array(songs.prefix(50)))
        }.padding(.horizontal, 20)
      }
      if !artists.isEmpty {
        VStack(alignment: .leading) {
          Text("艺人").font(Layout.section)
          ForEach(artists) { ArtistRow(artist: $0) }
        }.padding(.horizontal, 20)
      }
      if !albums.isEmpty || !lists.isEmpty {
        LazyVGrid(columns: [GridItem(.flexible(), alignment: .top), GridItem(.flexible(), alignment: .top)], spacing: 18) {
          ForEach(albums) { CloudAlbumTile(album: $0, width: width) }
          ForEach(lists) { CloudListTile(list: $0, width: width, personal: true) }
        }.padding(.horizontal, 20)
      }
    }
  }
}

/// A round artist photo with name, opening the artist page.
struct ArtistRow: View {
  let artist: CloudArtist
  var body: some View {
    NavigationLink {
      CloudArtistView(artist: artist)
    } label: {
      HStack(spacing: 12) {
        CloudCover(url: artist.cover, seed: String(artist.id), side: 52).clipShape(Circle())
        VStack(alignment: .leading, spacing: 2) {
          Text(artist.name).font(.body.weight(.medium))
          let counts = [artist.albumSize.map { "\($0) 张专辑" }, artist.mvSize.flatMap { $0 > 0 ? "\($0) 个 MV" : nil }]
            .compactMap { $0 }
          if !counts.isEmpty { Text(counts.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary) }
        }
        Spacer()
        Image(systemName: "chevron.right").foregroundStyle(.tertiary).font(.footnote.bold())
      }.contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityIdentifier("artistRow-\(artist.id)")
  }
}

struct SavedAlbumsView: View {
  @Environment(CloudConnection.self) private var cloud
  var body: some View {
    let c = cloud.collections
    ScrollView {
      if c.albums.isEmpty {
        state(c, .album, empty: "还没有收藏专辑", icon: "square.stack")
      }
      LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .top)], spacing: 20) {
        ForEach(c.albums) { CloudAlbumTile(album: $0, width: 160) }
      }.padding()
    }.navigationTitle("收藏的专辑")
      .task { await c.load(.album, from: cloud.service) }
      .refreshable { await c.load(.album, from: cloud.service, force: true) }
  }
}

struct FollowedArtistsView: View {
  @Environment(CloudConnection.self) private var cloud
  var body: some View {
    let c = cloud.collections
    List {
      if c.artists.isEmpty { state(c, .artist, empty: "还没有关注艺人", icon: "music.microphone") }
      ForEach(c.artists) { ArtistRow(artist: $0) }
    }.listStyle(.plain).navigationTitle("关注的艺人")
      .task { await c.load(.artist, from: cloud.service) }
      .refreshable { await c.load(.artist, from: cloud.service, force: true) }
  }
}

/// Loading, failed or empty state for a collection page.
@MainActor @ViewBuilder func state(
  _ c: CloudCollections, _ kind: CloudCollections.Kind, empty: String, icon: String
) -> some View {
  if c.loading.contains(kind) || !c.loaded.contains(kind) && !c.failed.contains(kind) {
    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
  } else if c.failed.contains(kind) {
    ContentUnavailableView("同步失败", systemImage: "exclamationmark.triangle", description: Text(c.failures[kind] ?? "下拉重试。"))
  } else {
    ContentUnavailableView(empty, systemImage: icon)
  }
}
