import SwiftUI

/// Sections of 资料库 the listener can show, hide and reorder.
enum LibraryRow: String, CaseIterable, Identifiable {
  case liked, allSongs, albums, artists, downloads, cloudDisk, mvs, podcasts, recent, queue
  var id: String { rawValue }
  var title: String {
    switch self {
    case .allSongs: "全部歌曲"
    case .liked: "我喜欢的音乐"
    case .albums: "收藏的专辑"
    case .artists: "关注的艺人"
    case .downloads: "已下载音乐"
    case .cloudDisk: "音乐云盘"
    case .mvs: "收藏的 MV"
    case .podcasts: "收藏的播客"
    case .recent: "最近播放"
    case .queue: "播放队列"
    }
  }
  var icon: String {
    switch self {
    case .allSongs: "music.note.list"
    case .liked: "heart"
    case .albums: "square.stack"
    case .artists: "music.microphone"
    case .downloads: "arrow.down.circle"
    case .cloudDisk: "icloud"
    case .mvs: "play.rectangle"
    case .podcasts: "mic"
    case .recent: "clock.arrow.circlepath"
    case .queue: "list.bullet"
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
  var needsAccount: Bool { ![.liked, .allSongs, .recent, .downloads, .queue].contains(self) }
  static let defaults: [LibraryRow] = [.liked, .allSongs, .albums, .artists, .downloads, .cloudDisk, .recent, .queue]
}

/// The listener's chosen library rows, in order, kept on this device.
@MainActor @Observable final class LibraryLayout {
  private let key = "libraryRows.v1"
  var rows: [LibraryRow] {
    didSet { UserDefaults.musicPreferences.set(rows.map(\.rawValue), forKey: key) }
  }
  init() {
    let saved = UserDefaults.musicPreferences.stringArray(forKey: key)?.compactMap(LibraryRow.init)
    var initial = saved ?? LibraryRow.defaults
    if !UserDefaults.musicPreferences.bool(forKey: "library.hasAllSongs") {
      if !initial.contains(.allSongs) { initial.insert(.allSongs, at: min(1, initial.count)) }
      UserDefaults.musicPreferences.set(initial.map(\.rawValue), forKey: key)
      UserDefaults.musicPreferences.set(true, forKey: "library.hasAllSongs")
    }
    rows = initial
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
  @Environment(MusicAccounts.self) private var accounts
  private var qq: Bool { accounts.verified[.qq] != nil }
  @State private var shelf = LibraryShelf(owner: DownloadCenter.shared.owner)
  @State private var downloads = [Song]()
  @State private var layout = LibraryLayout()
  @State private var editing = false
  @State private var creating = false
  @State private var creatingQQ = false
  @State private var query = ""
  @AppStorage("librarySort") private var sort = 0
  @FocusState private var searching: Bool

  var body: some View {
    let collections = cloud.collections
    let items = LibraryShelf.merged([
      player.cloudLikedSongs.map(ShelfItem.song), collections.albums.map(ShelfItem.album),
      cloud.savedLists.map(ShelfItem.list), collections.artists.map(ShelfItem.artist),
      cloud.ownLists.map(ShelfItem.list), downloads.map(ShelfItem.song)
    ])
    let ids = items.map(\.id)
    let complete = downloads.count == DownloadCenter.currentRecords.count &&
      (cloud.account == nil || (cloud.listsLoaded && cloud.likedLoaded &&
       collections.loaded.isSuperset(of: [.album, .artist]) && collections.failed.isDisjoint(with: [.album, .artist])))
    let syncing = !cloud.pending.isEmpty || !collections.loading.isEmpty
    GeometryReader { g in
      let w = g.size.width
      ScrollView {
        VStack(alignment: .leading, spacing: Layout.sectionGap) {
          VStack(spacing: 14) {
            PageHeader(title: "资料库") {
              Button("编辑") { editing = true }.font(.subheadline.weight(.semibold)).foregroundStyle(.pink)
                .frame(minWidth: 44, minHeight: 44).accessibilityIdentifier("editLibrary")
            }
            CatalogField(prompt: "在资料库中搜索", identifier: "librarySearch", query: $query, focus: $searching,
                         submit: { searching = false })
          }
          if !query.trimmingCharacters(in: .whitespaces).isEmpty {
            LibrarySearchResults(query: query, width: (w - 52) / 2, shelf: shelf, indexed: items.flatMap { shelf.indexed[$0.id] ?? [] }).id(DownloadCenter.shared.owner)
          } else {
            ShelfSection(shelf: shelf, items: items, pinned: true, width: w * 0.28)
            rows
            if qq && !player.qqLibrary.errors.isDisjoint(with:[.liked,.created,.saved,.albums,.singers]) {
              RetryBanner(message:"部分 QQ 音乐收藏同步失败") {
                await player.qqLibrary.refresh(player.qqCatalog)
              }.padding(.horizontal,20)
            }
            ShelfSection(shelf: shelf, items: items, pinned: false, width: w * 0.3)
            if qq || cloud.account != nil {
              listSection("创建的歌单", sorted(cloud.ownLists), width: (w - 52) / 2, empty: "还没有创建歌单", add: true)
              listSection("收藏的歌单", sorted(cloud.savedLists), width: (w - 52) / 2, empty: "还没有收藏歌单", add: false)
              if let account = cloud.account { syncStatus(account) }
            } else {
              MusicSignInPrompt(message: "同步喜欢的歌曲、专辑、艺人和歌单。")
            }
          }
        }.padding(.top, 14).padding(.bottom, 28)
      }.task(id:ObjectIdentifier(player.qqLibrary)) {
        if qq { await player.qqLibrary.refresh(player.qqCatalog) }
      }.refreshable {
        async let sync: Void = player.qqLibrary.refresh(player.qqCatalog,force:true)
        await cloud.refresh()
        await sync
        guard !Task.isCancelled, cloud.account != nil, shelf.owner == DownloadCenter.shared.owner else { return }
        async let albums: Void = collections.load(.album, from: cloud.service, force: true)
        async let artists: Void = collections.load(.artist, from: cloud.service, force: true)
        _ = await (albums, artists)
      }
        .scrollDismissesKeyboard(.immediately)
    }.buttonStyle(.plain).toolbar(.hidden, for: .navigationBar)
      .task(id: DownloadCenter.currentRecords.map(\.id)) {
        downloads = OnlineCatalog.shared.songs(for: DownloadCenter.currentRecords.sorted { $0.date > $1.date }.map(\.track))
      }
      .onChange(of: ids + [complete ? "ready" : "sync", syncing ? "busy" : "idle"], initial: true) {
        guard DownloadCenter.shared.owner == shelf.owner,
              DownloadCenter.folderName(for: cloud.account?.userID) == shelf.owner else { return }
        if complete || !syncing { shelf.observe(ids, complete: complete) }
        else { shelf.restoreIndex() }
      }
      .sheet(isPresented: $editing) { LibraryEditor(layout: layout).presentationDetents([.medium, .large]) }
      .onChange(of:ObjectIdentifier(player.qqLibrary)) { creatingQQ = false; query = "" }
      .onChange(of:cloud.account?.userID) { creating = false; query = "" }
      .sheet(isPresented:$creatingQQ) { NavigationStack { QQPlaylistEditor() } }
      .sheet(isPresented: $creating) { NavigationStack { CreatePlaylist() }.presentationDetents([.medium]) }
      .task(id: cloud.account?.userID) {
        guard cloud.account != nil else { return }
        async let a: Void = cloud.collections.load(.album, from: cloud.service)
        async let b: Void = cloud.collections.load(.artist, from: cloud.service)
        _ = await (a, b)
      }
  }

  private var rows: some View {
    VStack(spacing: 0) {
      ForEach(layout.rows.filter { !$0.needsAccount || cloud.account != nil || (qq && ($0 == .artists || $0 == .albums)) }) { row in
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
    case .albums: cloud.collections.albums.count + (player.qqLibrary.collections[.albums]?.count ?? 0)
    case .artists: cloud.collections.artists.count + (player.qqLibrary.collections[.singers]?.count ?? 0)
    case .downloads: DownloadCenter.currentRecords.count
    case .recent: player.activity.recentIDs.count
    case .queue: player.queue.count
    default: 0
    }
  }

  @ViewBuilder private func destination(_ row: LibraryRow) -> some View {
    switch row {
    case .liked: LikedSongsView()
    case .allSongs: AllLibrarySongs(shelf: shelf)
    case .albums: SavedAlbumsView(shelf: shelf)
    case .artists: FollowedArtistsView(shelf: shelf)
    case .recent: PlaybackHistory()
    case .queue: QueueList().padding(.horizontal, 20).navigationTitle("播放队列")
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

  private func listSection(_ title: String, _ lists: [CloudList], width: CGFloat, empty: String, add: Bool)
    -> some View
  {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text(title).font(Layout.section)
        Spacer()
        if !add && !lists.isEmpty { ManageShelf(shelf: shelf, kind: .playlist) }
        if add && qq {
          Menu("新建歌单",systemImage:"plus") {
            if cloud.account != nil { Button("网易云音乐") { creating = true } }
            Button("QQ 音乐") { creatingQQ = true }
          }.labelStyle(.iconOnly).foregroundStyle(.pink).accessibilityIdentifier("createPlaylist")
        } else if add && cloud.account != nil {
          Button { creating = true } label: { Image(systemName: "plus").font(.title3.weight(.semibold)) }
            .foregroundStyle(.pink).accessibilityLabel("新建歌单").accessibilityIdentifier("createPlaylist")
        }
        if add && cloud.account != nil {
          Menu {
            Picker("排序", selection: $sort) {
              Text("默认顺序").tag(0)
              Text("按名称").tag(1)
              Text("按歌曲数").tag(2)
            }
          } label: { Image(systemName: "arrow.up.arrow.down").font(.subheadline) }.foregroundStyle(.secondary)
        }
      }
      let extra = player.qqLibrary.collections[add ? .created : .saved] ?? []
      if lists.isEmpty && extra.isEmpty {
        Group {
          if player.qqLibrary.loading.contains(add ? .created : .saved) { ProgressView("正在同步 QQ 音乐歌单") }
          else if cloud.pending.contains(.lists) {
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
        ForEach(extra) { item in QQItemLink(item:item,width:width) }
        ForEach(lists) { list in
          CloudListTile(list: list, width: width, personal: true)
            .contextMenu { PinAction(shelf: shelf, item: .list(list)); ListMenu(list: list, own: add) }
        }
      }
    }.padding(.horizontal, 20)
  }

  private func syncStatus(_ account: MusicAccount) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      if let problem = cloud.problem {
        RetryBanner(message: problem) { await cloud.refresh() }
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

enum LibrarySongs {
  @MainActor static func favorites(_ cloud:[Song], _ qq:[Song], source:MusicPlatform?, query:String) -> [Song] {
    let songs = source == .qq ? qq : source == .cloud ? cloud : Player.interleave(cloud,qq)
    let filtered = match(songs,query:query)
    return source == nil ? mergedRecordings(filtered) : filtered
  }

  /// Keep the first occurrence and retain its other source for playback recovery.
  static func mergedRecordings(_ songs:[Song], preferPlayable:Bool = true) -> [Song] {
    let available = Set(songs.map(\.id))
    var seen = Set<Int>()
    var result = [Song]()
    for var song in songs where seen.insert(song.id).inserted {
      if var other = song.recordingPeer, available.contains(other.id) {
        seen.insert(other.id)
        if preferPlayable && song.remote?.unplayable != nil && other.remote?.unplayable == nil {
          swap(&song,&other)
        }
        song.alternateID = other.id
      }
      result.append(song)
    }
    return result
  }

  static func playlistTracks(_ songs:[Song], for platform:MusicPlatform) -> [Song] {
    var seen = Set<Int>()
    return songs.compactMap { song in
      guard let match = song.platform == platform ? song : song.recordingPeer,
            match.platform == platform, seen.insert(match.id).inserted else { return nil }
      return match
    }
  }

  static func match(_ songs: [Song], query: String) -> [Song] {
    let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
    var seen = Set<Int>()
    return songs.filter { song in
      seen.insert(song.id).inserted && (key.isEmpty || song.title.localizedStandardContains(key)
        || song.artist.localizedStandardContains(key) || song.remote?.album?.localizedStandardContains(key) == true)
    }
  }
}

private struct LibrarySearchResults: View {
  let query: String
  let width: CGFloat
  let shelf: LibraryShelf
  let indexed: [Song]
  @State private var downloaded = [Song]()
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  var body: some View {
    let key = query.trimmingCharacters(in: .whitespaces)
    let songs = LibrarySongs.mergedRecordings(LibrarySongs.match(player.likedSongs + player.activity.recent + downloaded + indexed + player.qqLibrary.indexSongs, query: key))
    let lists = cloud.lists.filter { $0.name.localizedCaseInsensitiveContains(key) }
    let albums = cloud.collections.albums.filter { $0.name.localizedCaseInsensitiveContains(key) || $0.by.localizedCaseInsensitiveContains(key) }
    let artists = cloud.collections.artists.filter { $0.name.localizedCaseInsensitiveContains(key) }
    VStack(alignment: .leading, spacing: 20) {
      let other = [QQSection.created,.saved,.albums,.singers].flatMap { player.qqLibrary.collections[$0] ?? [] }
        .filter { $0.name.localizedStandardContains(key) }
      ForEach(other) { item in QQItemLink(item:item).padding(.horizontal,20) }
      if songs.isEmpty && lists.isEmpty && albums.isEmpty && artists.isEmpty && other.isEmpty {
        ContentUnavailableView.search(text: key)
      }
      if !songs.isEmpty {
        VStack(alignment: .leading) {
          Text("歌曲 · \(songs.count)").font(Layout.section)
          SongList(songs: songs).environment(\.queueSource, "资料库搜索")
        }.padding(.horizontal, 20)
      }
      if !artists.isEmpty {
        VStack(alignment: .leading) {
          Text("艺人").font(Layout.section)
          ForEach(artists) { a in ArtistRow(artist: a).contextMenu { PinAction(shelf: shelf, item: .artist(a)) } }
        }.padding(.horizontal, 20)
      }
      if !albums.isEmpty || !lists.isEmpty {
        LazyVGrid(columns: [GridItem(.flexible(), alignment: .top), GridItem(.flexible(), alignment: .top)], spacing: 18) {
          ForEach(albums) { a in CloudAlbumTile(album: a, width: width).contextMenu { PinAction(shelf: shelf, item: .album(a)) } }
          ForEach(lists) { list in
            CloudListTile(list: list, width: width, personal: true).contextMenu {
              if !list.isLikedList { PinAction(shelf: shelf, item: .list(list)) }
            }
          }
        }.padding(.horizontal, 20)
      }
    }
    .task(id: DownloadCenter.currentRecords.map(\.id)) {
      downloaded = OnlineCatalog.shared.songs(for: DownloadCenter.currentRecords.map(\.track))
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
  @Environment(Player.self) private var player
  let shelf: LibraryShelf
  @Environment(CloudConnection.self) private var cloud
  var body: some View {
    let c = cloud.collections
    ScrollView {
      if c.albums.isEmpty && (player.qqLibrary.collections[.albums] ?? []).isEmpty {
        if player.qqLibrary.loading.contains(.albums) { ProgressView() }
        else if player.qqLibrary.errors.contains(.albums) {
          Button("重新加载 QQ 音乐收藏") { Task { await player.qqLibrary.sync(.albums,catalog:player.qqCatalog,force:true) } }
        } else if cloud.account != nil { state(c, .album, empty:"还没有收藏专辑",icon:"square.stack") }
        else { ContentUnavailableView("还没有收藏专辑",systemImage:"square.stack") }
      }
      LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .top)], spacing: 20) {
        ForEach(player.qqLibrary.collections[.albums] ?? []) { item in QQItemLink(item:item,width:150) }
        ForEach(c.albums) { a in CloudAlbumTile(album: a, width: 160).contextMenu { PinAction(shelf: shelf, item: .album(a)) } }
      }.padding()
    }.navigationTitle("收藏的专辑")
      .toolbar { if cloud.account != nil { ManageShelf(shelf: shelf, kind: .album) } }
      .task(id:ObjectIdentifier(player.qqLibrary)) {
        await player.qqLibrary.sync(.albums,catalog:player.qqCatalog)
        if cloud.account != nil { await c.load(.album, from: cloud.service) }
      }
      .refreshable {
        await player.qqLibrary.sync(.albums,catalog:player.qqCatalog,force:true)
        if cloud.account != nil { await c.load(.album, from: cloud.service, force: true) }
      }
  }
}

struct FollowedArtistsView: View {
  @Environment(Player.self) private var player
  let shelf: LibraryShelf
  @Environment(CloudConnection.self) private var cloud
  var body: some View {
    let c = cloud.collections
    List {
      if c.artists.isEmpty && (player.qqLibrary.collections[.singers] ?? []).isEmpty {
        if player.qqLibrary.loading.contains(.singers) { ProgressView() }
        else if player.qqLibrary.errors.contains(.singers) {
          Button("重新加载 QQ 音乐收藏") { Task { await player.qqLibrary.sync(.singers,catalog:player.qqCatalog,force:true) } }
        } else if cloud.account != nil { state(c, .artist, empty:"还没有关注艺人",icon:"music.microphone") }
        else { ContentUnavailableView("还没有关注艺人",systemImage:"music.microphone") }
      }
      ForEach(player.qqLibrary.collections[.singers] ?? []) { item in QQItemLink(item:item) }
      ForEach(c.artists) { a in ArtistRow(artist: a).contextMenu { PinAction(shelf: shelf, item: .artist(a)) } }
    }.listStyle(.plain).navigationTitle("关注的艺人")
      .toolbar { if cloud.account != nil { ManageShelf(shelf: shelf, kind: .artist) } }
      .task(id:ObjectIdentifier(player.qqLibrary)) {
        await player.qqLibrary.sync(.singers,catalog:player.qqCatalog)
        if cloud.account != nil { await c.load(.artist, from: cloud.service) }
      }
      .refreshable {
        await player.qqLibrary.sync(.singers,catalog:player.qqCatalog,force:true)
        if cloud.account != nil { await c.load(.artist, from: cloud.service, force: true) }
      }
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
