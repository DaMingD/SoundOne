import SwiftUI

enum ShelfItem: Identifiable {
  case song(Song), album(CloudAlbum), artist(CloudArtist), list(CloudList)
  var id: String {
    switch self {
    case .song(let s): "song/\(s.platform.rawValue)/\(s.id)"
    case .album(let a): "album/\(a.id)"
    case .artist(let a): "artist/\(a.id)"
    case .list(let l): "list/\(l.id)"
    }
  }
  var name: String {
    switch self {
    case .song(let s): s.title
    case .album(let a): a.name
    case .artist(let a): a.name
    case .list(let l): l.name
    }
  }
  var detail: String {
    switch self {
    case .song(let s): s.artist
    case .album(let a): a.by.isEmpty ? "专辑" : "专辑 · " + a.by
    case .artist: "艺人"
    case .list(let l): l.trackCount.map { "歌单 · \($0) 首" } ?? "歌单"
    }
  }
  @ViewBuilder func art(_ side: CGFloat) -> some View {
    switch self {
    case .song(let s): Artwork(id: s.id, radius: 10, thumbnail: side < 80).frame(width: side, height: side)
    case .album(let a): CloudCover(url: a.cover, seed: id, side: side).clipShape(.rect(cornerRadius: 10))
    case .artist(let a): CloudCover(url: a.cover, seed: id, side: side).clipShape(Circle())
    case .list(let l): CloudCover(url: l.cover, seed: id, side: side).clipShape(.rect(cornerRadius: 10))
    }
  }
}

@MainActor @Observable final class LibraryShelf {
  let owner: String
  private let defaults: UserDefaults
  private var prefix: String { "library.shelf.v1." + owner + "." }
  private(set) var pins: [String]
  private(set) var order: [String]
  private(set) var indexed = [String: [Song]]()
  private(set) var retry = Set<String>()
  private var restored = false

  // Only persist stable catalog references, never duplicate tracks, covers or media URLs.
  func restoreIndex() {
    guard !restored else { return }
    restored = true
    guard let data = defaults.data(forKey: prefix + "index"),
          let saved = try? JSONDecoder().decode([String: [Int]].self, from: data) else { return }
    retry = Set(defaults.stringArray(forKey: prefix + "retry") ?? []).intersection(order)
    for (id, slots) in saved {
      let songs = slots.compactMap { OnlineCatalog.shared.song($0) }
      if songs.count == slots.count { indexed[id] = songs } else { retry.insert(id) }
    }
  }
  func saveIndex() {
    var remaining = OnlineCatalog.limit
    var saved = [String: [Int]]()
    for key in order {
      guard let songs = indexed[key], songs.count <= remaining else { continue }
      saved[key] = songs.map(\.id)
      remaining -= songs.count
    }
    if let data = try? JSONEncoder().encode(saved) {
      defaults.set(data, forKey: prefix + "index")
      defaults.set(Array(retry), forKey: prefix + "retry")
    }
  }
  func update(_ id: String, songs: [Song], complete: Bool) {
    if complete {
      indexed[id] = songs
      retry.remove(id)
    } else {
      indexed[id] = LibrarySongs.match(songs + (indexed[id] ?? []), query: "")
      retry.insert(id)
    }
  }
  func failed(_ id: String) { retry.insert(id) }

  init(owner: String, defaults: UserDefaults = .musicPreferences) {
    self.owner = owner
    self.defaults = defaults
    let base = "library.shelf.v1." + owner + "."
    pins = defaults.stringArray(forKey: base + "pins") ?? []
    order = defaults.stringArray(forKey: base + "order") ?? []
  }
  func setPins(_ ids: [String], on: Bool) {
    var seen = Set(pins)
    if on { pins += ids.filter { seen.insert($0).inserted } }
    else {
      let removed = Set(ids)
      pins.removeAll { removed.contains($0) }
    }
    defaults.set(pins, forKey: prefix + "pins")
  }
  func move(_ offsets: IndexSet, to destination: Int, visible: [String]) {
    var sorted = visible
    sorted.move(fromOffsets: offsets, toOffset: destination)
    let shown = Set(visible)
    var iterator = sorted.makeIterator()
    pins = pins.map { shown.contains($0) ? iterator.next() ?? $0 : $0 }
    defaults.set(pins, forKey: prefix + "pins")
  }

  // No comparable timestamps across service endpoints. Retain each source's order on first sync.
  static func merged(_ groups: [[ShelfItem]]) -> [ShelfItem] {
    var result = [ShelfItem]()
    var seen = Set<String>()
    for i in 0..<(groups.map(\.count).max() ?? 0) {
      for group in groups where i < group.count {
        let item = group[i]
        if seen.insert(item.id).inserted { result.append(item) }
      }
    }
    return result
  }
  func observe(_ ids: [String], complete: Bool) {
    restoreIndex()
    let old = Set(order)
    let live = Set(ids)
    let added = ids.filter { !old.contains($0) }
    let updated = added + order.filter { live.contains($0) || !complete }
    if updated != order {
      order = updated
      defaults.set(order, forKey: prefix + "order")
    }
    if complete {
      if !retry.isSubset(of: live) || !Set(indexed.keys).isSubset(of: live) {
        retry.formIntersection(live)
        indexed = indexed.filter { live.contains($0.key) }
        saveIndex()
      }
    }
  }
  func arranged(_ items: [ShelfItem], pinned: Bool) -> [ShelfItem] {
    if pinned && pins.isEmpty { return [] }
    let lookup = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    if !pinned && order.isEmpty { return items }
    return (pinned ? pins : order).compactMap { lookup[$0] }
  }
}

struct ShelfButton<Label: View>: View {
  let item: ShelfItem
  let songs: [Song]
  @ViewBuilder let label: () -> Label
  @Environment(Player.self) private var player
  var body: some View {
    switch item {
    case .song(let s):
      Button { player.select(s, in: songs, from: "最近添加") } label: { label() }.songActions(s)
    case .list(let l):
      NavigationLink { CloudPlaylist(id: l.id, name: l.name, personal: true) } label: { label() }
    case .album(let a):
      NavigationLink { CloudAlbumView(album: a) } label: { label() }
    case .artist(let a):
      NavigationLink { CloudArtistView(artist: a) } label: { label() }
    }
  }
}

struct PinAction: View {
  let shelf: LibraryShelf
  let item: ShelfItem
  var body: some View {
    let pinned = shelf.pins.contains(item.id)
    Button(pinned ? "取消置顶" : "置顶到资料库", systemImage: pinned ? "pin.slash" : "pin") {
      shelf.setPins([item.id], on: !pinned)
    }
  }
}

struct ShelfSection: View {
  let shelf: LibraryShelf
  let items: [ShelfItem]
  let pinned: Bool
  let width: CGFloat
  var body: some View {
    let arranged = shelf.arranged(items, pinned: pinned)
    let songs = arranged.compactMap { if case .song(let song) = $0 { return song }; return nil }
    if !arranged.isEmpty {
      VStack(alignment: .leading, spacing: 12) {
        NavigationLink {
          ShelfList(shelf: shelf, items: items, pinned: pinned)
        } label: { SectionTitle(title: pinned ? "已置顶" : "最近添加") }.padding(.horizontal, 20)
        ScrollView(.horizontal) {
          LazyHStack(alignment: .top, spacing: Layout.gap) {
            ForEach(Array(arranged.prefix(pinned ? arranged.count : 12))) { item in
              ShelfButton(item: item, songs: songs) {
                VStack(alignment: .leading, spacing: 4) {
                  item.art(width)
                  Text(item.name).font(.caption.bold())
                  Text(item.detail).font(.caption2).foregroundStyle(.secondary)
                }.frame(width: width, alignment: .leading).lineLimit(1)
              }.contextMenu { if case .song = item {} else { PinAction(shelf: shelf, item: item) } }
            }
          }.padding(.horizontal, 20)
        }.scrollIndicators(.hidden)
      }
    }
  }
}

private struct ShelfList: View {
  let shelf: LibraryShelf
  let items: [ShelfItem]
  let pinned: Bool
  var body: some View {
    let rows = shelf.arranged(items, pinned: pinned)
    let songs = rows.compactMap { if case .song(let s) = $0 { return s }; return nil }
    List {
      if !pinned {
        Text("按本机发现新增内容的顺序显示，首次同步保留各分类原有顺序。").font(.footnote).foregroundStyle(.secondary)
      }
      ForEach(rows) { item in
        HStack {
          ShelfButton(item: item, songs: songs) {
            HStack {
              item.art(48)
              VStack(alignment: .leading) {
                Text(item.name)
                Text(item.detail).font(.caption).foregroundStyle(.secondary)
              }.lineLimit(1)
              Spacer()
            }.contentShape(Rectangle())
          }.buttonStyle(.plain)
        }.swipeActions {
          if case .song = item {} else { PinAction(shelf: shelf, item: item) }
        }
      }.onMove(perform: pinned ? { offsets, target in
        shelf.move(offsets, to: target, visible: rows.map(\.id))
      } : nil)
    }.listStyle(.plain).navigationTitle(pinned ? "已置顶" : "最近添加")
      .toolbar { if pinned { EditButton() } }
      .overlay { if rows.isEmpty { ContentUnavailableView("暂无置顶", systemImage: "pin") } }
  }
}

struct ManageShelf: View {
  let shelf: LibraryShelf
  let kind: CloudCollections.Kind
  @State private var showing = false
  var body: some View {
    Button("管理") { showing = true }.foregroundStyle(.pink)
      .sheet(isPresented: $showing) { ShelfManager(shelf: shelf, kind: kind) }
  }
}

private struct ShelfManager: View {
  let shelf: LibraryShelf
  let kind: CloudCollections.Kind
  @Environment(CloudConnection.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  @State private var selected = Set<String>()
  @State private var query = ""
  @State private var confirm = false
  @State private var saving = false
  @State private var message = ""
  private var items: [ShelfItem] {
    switch kind {
    case .artist: cloud.collections.artists.map(ShelfItem.artist)
    case .album: cloud.collections.albums.map(ShelfItem.album)
    case .playlist: cloud.savedLists.map(ShelfItem.list)
    case .mv: []
    }
  }
  private var action: String { kind == .artist ? "取消关注" : "取消收藏" }
  var body: some View {
    let visible = items.filter { query.isEmpty || $0.name.localizedStandardContains(query) || $0.detail.localizedStandardContains(query) }
    let chosen = items.filter { selected.contains($0.id) }
    let allPinned = chosen.allSatisfy { shelf.pins.contains($0.id) }
    let ids = Set(visible.map(\.id))
    NavigationStack {
      List {
        if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
        ForEach(visible) { item in
          Button {
            if !selected.insert(item.id).inserted { selected.remove(item.id) }
          } label: {
            HStack {
              Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle").foregroundStyle(.pink)
              item.art(44)
              Text(item.name).foregroundStyle(.primary).lineLimit(2)
              Spacer()
              if shelf.pins.contains(item.id) { Image(systemName: "pin.fill").foregroundStyle(.secondary) }
            }.contentShape(Rectangle())
          }.buttonStyle(.plain)
        }
      }.listStyle(.plain)
        .searchable(text: $query, prompt: "搜索")
        .navigationTitle("已选 \(chosen.count) 项").navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button(ids.isSubset(of: selected) ? "取消全选" : "全选") {
              if ids.isSubset(of: selected) { selected.subtract(ids) } else { selected.formUnion(ids) }
            }.disabled(ids.isEmpty)
          }
          ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
        }
        .safeAreaInset(edge: .bottom) {
          HStack {
            Button(allPinned && !chosen.isEmpty ? "取消置顶" : "置顶") {
              shelf.setPins(chosen.map(\.id), on: !allPinned)
              selected.removeAll()
            }
            Spacer()
            if saving { ProgressView() }
            Button(action, role: .destructive) { confirm = true }
          }.padding().background(.bar).disabled(chosen.isEmpty)
        }
        .disabled(saving).interactiveDismissDisabled(saving)
        .confirmationDialog("在网易云音乐中\(action)这 \(chosen.count) 项？", isPresented: $confirm, titleVisibility: .visible) {
          Button(action, role: .destructive) {
            saving = true
            Task { await remove(chosen) }
          }
        }
    }
  }
  private func remove(_ items: [ShelfItem]) async {
    defer { saving = false }
    let service = cloud.service
    let account = cloud.account?.userID
    for item in items {
      guard !Task.isCancelled, let account, cloud.account?.userID == account,
            shelf.owner == DownloadCenter.shared.owner else { return }
      let ok: Bool
      switch item {
      case .album(let a):
        ok = await cloud.collections.toggle(.album, a.id, to: false, send: { try await service.subscribeAlbum(a.id, false) }, album: a)
      case .artist(let a):
        ok = await cloud.collections.toggle(.artist, a.id, to: false, send: { try await service.followArtist(a.id, false, userID: account) }, artist: a)
      case .list(let l): ok = await cloud.setSaved(l, false)
      case .song: continue
      }
      guard cloud.account?.userID == account, shelf.owner == DownloadCenter.shared.owner else { return }
      if ok {
        selected.remove(item.id)
        shelf.setPins([item.id], on: false)
      } else {
        let reason = kind == .artist ? cloud.collections.problem : nil
        message = (reason.map { $0 + "。" } ?? "") + "同步已暂停，剩余 \(selected.count) 项已保留选择。"
        return
      }
    }
    message = "已同步到网易云音乐"
  }
}

struct AllLibrarySongs: View {
  let shelf: LibraryShelf
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @State private var downloads = [Song]()
  @State private var query = ""
  @State private var sort = 0
  @State private var running = false
  private var retry: Set<String> { shelf.retry }
  @State private var work: Task<Void, Never>?
  @State private var progress = ""
  private var sources: [ShelfItem] {
    (cloud.ownLists + cloud.savedLists).map(ShelfItem.list) + cloud.collections.albums.map(ShelfItem.album)
  }
  private var songs: [Song] {
    let more = sources.flatMap { shelf.indexed[$0.id] ?? [] }
    let songs = LibrarySongs.mergedRecordings(LibrarySongs.match(player.likedSongs + downloads + more + player.qqLibrary.indexSongs, query: query))
    switch sort {
    case 1: return songs.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    case 2: return songs.sorted { $0.artist.localizedStandardCompare($1.artist) == .orderedAscending }
    default: return songs
    }
  }
  var body: some View {
    let result = songs
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        HStack {
          Text("\(result.count) 首").font(.headline)
          Spacer()
          Menu {
            Picker("排序", selection: $sort) {
              Text("资料库顺序").tag(0)
              Text("歌名").tag(1)
              Text("艺人").tag(2)
            }
            Button("接下来播放", systemImage: "text.insert") { player.playNext(result) }.disabled(result.isEmpty)
            Button("加入队列", systemImage: "text.badge.plus") { player.enqueue(result) }.disabled(result.isEmpty)
          } label: { Label("排序与播放", systemImage: "arrow.up.arrow.down") }
        }
        let state = player.qqLibrary
        let qqSources = state.indexSources
        if !qqSources.isEmpty {
          let missing = qqSources.filter { state.indexed[$0.id] == nil || state.errors.contains($0.id) }
          HStack {
            Text("已汇总 \(qqSources.count - missing.count)/\(qqSources.count) 个歌单和专辑")
              .font(.footnote).foregroundStyle(.secondary)
            Spacer()
            if running && sources.isEmpty { Button("停止") { work?.cancel() } }
            else {
              Button(missing.isEmpty ? "更新" : "汇总") {
                running = true
                work = Task {
                  defer { running = false; work = nil }
                  for item in missing.isEmpty ? qqSources : missing {
                    guard !Task.isCancelled, state === player.qqLibrary else { return }
                    progress = item.name
                    await state.sync(item.id,catalog:player.qqCatalog,force:true)
                    if state.errors.contains(item.id) { break }
                  }
                }
              }.disabled(running)
            }
          }.buttonStyle(.bordered)
          if qqSources.contains(where:{ state.errors.contains($0.id) }) {
            Text("部分 QQ 音乐曲目未能更新，可重新汇总。").font(.footnote).foregroundStyle(.secondary)
          }
        }
        if !sources.isEmpty {
          let count = sources.filter { shelf.indexed[$0.id] != nil && !retry.contains($0.id) }.count
          Text("已汇总喜欢、下载及 \(count)/\(sources.count) 个歌单和专辑，重复歌曲只显示一次。")
            .font(.footnote).foregroundStyle(.secondary)
          HStack {
            if running {
              ProgressView()
              Text(progress).font(.caption)
              Spacer()
              Button("停止") { work?.cancel() }
            } else {
              let missing = sources.filter { shelf.indexed[$0.id] == nil && !retry.contains($0.id) }
              if !missing.isEmpty {
                Button(count == 0 ? "汇总歌单和专辑" : "继续汇总") { start(missing) }
              } else if retry.isEmpty {
                Button("更新全部") { start(sources) }
              }
              if !retry.isEmpty {
                Button("重试 \(retry.count) 项") { start(sources.filter { retry.contains($0.id) }) }
              }
            }
          }.buttonStyle(.bordered)
          if !retry.isEmpty { Text("部分曲目未能更新，已保留可用歌曲。").font(.footnote).foregroundStyle(.secondary) }
        }
        if result.isEmpty {
          if !query.isEmpty { ContentUnavailableView.search(text: query) }
          else if !running { ContentUnavailableView("暂无歌曲", systemImage: "music.note", description: Text("喜欢或下载歌曲后会显示在这里。")) }
        } else {
          PlayAllBar(songs: result, playTitle: "播放全部")
          SongList(songs: result)
        }
      }.padding(.horizontal, 20)
    }.navigationTitle("全部歌曲")
      .environment(\.queueSource, "全部歌曲")
      .searchable(text: $query, prompt: "搜索歌名、艺人或专辑")
      .task(id: DownloadCenter.currentRecords.map(\.id)) {
        downloads = OnlineCatalog.shared.songs(for: DownloadCenter.currentRecords.map(\.track))
      }.onDisappear { work?.cancel() }
  }
  private func start(_ selected: [ShelfItem]) {
    guard !running else { return }
    running = true
    work = Task {
      defer { running = false; work = nil; shelf.saveIndex() }
      for (i, item) in selected.enumerated() {
        guard !Task.isCancelled, shelf.owner == DownloadCenter.shared.owner, cloud.account != nil else { return }
        progress = "正在汇总 \(i+1)/\(selected.count)"
        do {
          let tracks: [MusicTrack]
          var complete = true
          switch item {
          case .list(let l):
            let result = try await cloud.service.playlistDetail(l.id)
            tracks = result.tracks
            complete = result.complete && tracks.count >= (result.list.trackCount ?? 0)
          case .album(let a):
            let result = try await cloud.service.albumInfo(a.id)
            tracks = result.tracks
            complete = tracks.count >= (result.album.size ?? a.size ?? 0)
          default: continue
          }
          guard !Task.isCancelled, shelf.owner == DownloadCenter.shared.owner else { return }
          let next = OnlineCatalog.shared.songs(for: tracks)
          shelf.update(item.id, songs: next, complete: complete)
        } catch {
          guard !Task.isCancelled else { return }
          shelf.failed(item.id)
          let category = PlaybackErrors.classify(error).0
          if [.refused, .network, .login].contains(category) { break }
        }
      }
    }
  }
}
