import SwiftUI

/// A NetEase playlist or chart: cover-tinted header, creator, stats, actions, in-list search,
/// sorting, batch actions and, for charts, positions with movement since the last update.
struct CloudPlaylist: View {
  let id: Int64
  let name: String
  let personal: Bool
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @State private var detail: CloudPlaylistDetail?
  @State private var message: String?
  @State private var retry = 0
  @State private var filter = ""
  @State private var sort = Sort.original
  @State private var selecting = false
  @State private var picked = Set<Int>()
  @State private var adding = false
  @State private var editing = false
  @State private var confirmDelete = false
  @State private var expanded = false
  @State private var comments = false
  @State private var tint: Color = .pink
  @Environment(\.dismiss) private var dismiss

  enum Sort: String, CaseIterable { case original = "默认顺序", title = "歌名", artist = "艺人", album = "专辑", duration = "时长" }

  private var allSongs: [Song] { OnlineCatalog.shared.songs(for: detail?.tracks ?? []) }
  private var songs: [Song] {
    var list = allSongs
    let key = filter.trimmingCharacters(in: .whitespaces)
    if !key.isEmpty {
      list = list.filter {
        $0.title.localizedCaseInsensitiveContains(key) || $0.artist.localizedCaseInsensitiveContains(key)
          || ($0.remote?.album?.localizedCaseInsensitiveContains(key) ?? false)
      }
    }
    switch sort {
    case .original: break
    case .title: list.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    case .artist: list.sort { $0.artist.localizedStandardCompare($1.artist) == .orderedAscending }
    case .album: list.sort { ($0.remote?.album ?? "").localizedStandardCompare($1.remote?.album ?? "") == .orderedAscending }
    case .duration: list.sort { ($0.remote?.durationMS ?? 0) < ($1.remote?.durationMS ?? 0) }
    }
    return list
  }
  private var own: Bool { cloud.owns(id) }
  private var isChart: Bool { detail?.list.isOfficialChart == true || detail?.lastRanks.isEmpty == false }

  var body: some View {
    List {
      if let detail {
        header(detail).listRowSeparator(.hidden).listRowBackground(Color.clear)
        if !detail.complete {
          Label("已显示 \(detail.tracks.count) / \(detail.trackIDs.count) 首，部分歌曲暂未返回详情", systemImage: "exclamationmark.circle")
            .font(.footnote).foregroundStyle(.secondary)
        }
        if songs.isEmpty {
          Text(filter.isEmpty ? "暂无可显示的歌曲" : "歌单内没有找到「\(filter)」").foregroundStyle(.secondary)
        }
        ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
          row(song, index: index, detail: detail)
        }
      } else if let message {
        ContentUnavailableView {
          Label("歌单加载失败", systemImage: "wifi.exclamationmark")
        } description: {
          Text(message)
        } actions: {
          Button("重试") { retry += 1 }
        }
      } else {
        ProgressView("正在读取歌单").frame(maxWidth: .infinity)
      }
    }
    .listStyle(.plain)
    .environment(\.queueSource, (detail?.list.isOfficialChart == true ? "排行榜 · " : "歌单 · ") + (detail?.list.name ?? name))
    .background { LinearGradient(colors: [tint.opacity(0.35), .clear], startPoint: .top, endPoint: .center).ignoresSafeArea() }
    .navigationTitle(detail?.list.name ?? name).navigationBarTitleDisplayMode(.inline)
    .searchable(text: $filter, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "在歌单内搜索")
    .toolbar { toolbar }
    .safeAreaInset(edge: .bottom) { if selecting { batchBar } }
    .sheet(isPresented: $adding) {
      NavigationStack { AddToPlaylist(songs: allSongs.filter { picked.contains($0.id) }) }
    }
    .sheet(isPresented: $editing) {
      if let list = detail?.list {
        NavigationStack { EditPlaylist(list: list) { retry += 1 } }.presentationDetents([.medium, .large])
      }
    }
    .sheet(isPresented: $comments) {
      NavigationStack {
        CommentsView(thread: .playlist(id)).navigationTitle("歌单评论").navigationBarTitleDisplayMode(.inline)
      }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }
    .confirmationDialog("删除歌单「\(detail?.list.name ?? name)」？", isPresented: $confirmDelete, titleVisibility: .visible) {
      Button("删除歌单", role: .destructive) {
        Task {
          do {
            try await cloud.deleteList(id)
            dismiss()
          } catch { player.problem = "未能删除歌单：" + StreamDeck.describe(error) }
        }
      }
    } message: {
      Text("将从你的网易云账号中删除这个歌单。")
    }
    .task(id: retry) { await load() }
    .refreshable { await load() }
    .onReceive(NotificationCenter.default.publisher(for: .playlistChanged)) { note in
      if (note.object as? Int64) == id { retry += 1 }
    }
  }

  private func load() async {
    message = nil
    let service = player.cloud.service
    do {
      let value = try await service.playlistDetail(id)
      try Task.checkCancellation()
      detail = value
      if let url = value.list.cover, let image = await OnlineCatalog.image(url, size: 160) {
        tint = Color(uiColor: image.dominantColor)
      }
    } catch {
      if !Task.isCancelled && detail == nil {
        // Fall back to the older public route before giving up.
        if let basic = try? await service.playlist(id, browser: personal ? service.browser : nil) {
          var list = CloudList(id: id, name: basic.title)
          list.trackCount = basic.tracks.count
          detail = CloudPlaylistDetail(
            list: list, tracks: basic.tracks, trackIDs: basic.tracks.compactMap { Int64($0.id.rawID) },
            lastRanks: [:], commentCount: nil, shareCount: nil)
        } else {
          message = StreamDeck.describe(error)
        }
      }
    }
  }

  @ViewBuilder private func row(_ song: Song, index: Int, detail: CloudPlaylistDetail) -> some View {
    let showRank = isChart && sort == .original && filter.isEmpty
    let raw = song.remote.flatMap { Int64($0.id.rawID) }
    let change: Int? = raw.flatMap { detail.lastRanks[$0] }.map { $0 - index }
    HStack(spacing: 10) {
      if selecting {
        Image(systemName: picked.contains(song.id) ? "checkmark.circle.fill" : "circle")
          .foregroundStyle(picked.contains(song.id) ? Color.pink : .secondary).font(.title3)
          .onTapGesture { toggle(song) }
      }
      SongRow(
        song: song, queue: songs, context: SongContext(playlistID: own ? id : nil),
        rank: showRank ? index + 1 : nil, rankChange: showRank ? change : nil
      ).allowsHitTesting(!selecting)
    }
    .contentShape(Rectangle())
    .onTapGesture { if selecting { toggle(song) } }
    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
    .listRowBackground(Color.clear)
    .swipeActions(edge: .trailing) {
      if own && !selecting {
        Button("移除", role: .destructive) {
          Task {
            do { try await cloud.removeSongs([song], from: id); retry += 1 } catch {
              player.problem = "未能从歌单移除：" + StreamDeck.describe(error)
            }
          }
        }
      }
    }
    .swipeActions(edge: .leading) {
      Button("下一首播放") { player.playNext(song) }.tint(.indigo)
    }
  }

  private func toggle(_ song: Song) {
    if picked.contains(song.id) { picked.remove(song.id) } else { picked.insert(song.id) }
  }

  private func header(_ detail: CloudPlaylistDetail) -> some View {
    let list = detail.list
    let total = detail.tracks.reduce(0) { $0 + ($1.durationMS ?? 0) }
    return VStack(spacing: 14) {
      CloudCover(url: list.cover, seed: String(list.id), side: 210)
        .shadow(color: tint.opacity(0.45), radius: 22, y: 12)
      Text(list.name).font(.title2.bold()).multilineTextAlignment(.center)
      if let creator = list.creator, let nickname = creator.nickname {
        HStack(spacing: 6) {
          ZStack {
            Circle().fill(.quaternary)
            if let url = creator.avatarUrl.flatMap(CloudService.cover) { RemoteImage(url: url, size: 80) }
          }.frame(width: 22, height: 22).clipShape(Circle())
          Text(nickname).font(.subheadline.weight(.medium))
        }
      }
      if let frequency = list.updateFrequency {
        Text(frequency + (list.updated.map { " · " + $0.formatted(date: .abbreviated, time: .omitted) + "更新" } ?? ""))
          .font(.caption).foregroundStyle(.secondary)
      }
      HStack(spacing: 14) {
        Label("\(detail.trackIDs.count) 首", systemImage: "music.note")
        if total > 0 { Label(Self.length(total), systemImage: "clock") }
        if let plays = list.playCount { Label(Self.count(plays), systemImage: "play") }
        if let subs = list.subscribedCount { Label(Self.count(Double(subs)), systemImage: "star") }
      }.font(.caption).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
      if let text = list.description, !text.isEmpty {
        Text(text).font(.footnote).foregroundStyle(.secondary).lineLimit(expanded ? nil : 2)
          .onTapGesture { withAnimation { expanded.toggle() } }
      }
      if let tags = list.tags, !tags.isEmpty {
        HStack { ForEach(tags, id: \.self) { Text($0).font(.caption2).padding(.horizontal, 8).padding(.vertical, 3).background(.quaternary, in: Capsule()) } }
      }
      PlayAllBar(songs: songs, playTitle: "播放全部")
      HStack(spacing: 22) {
        if !own && cloud.account != nil && !list.isOfficialChart {
          let saved = cloud.collections.isListSaved(id, fallback: cloud.lists.contains { $0.id == id })
          Button(saved ? "已收藏" : "收藏", systemImage: saved ? "star.fill" : "star") {
            Task { await _ = cloud.setSaved(list, !saved) }
          }.accessibilityIdentifier("savePlaylist")
        }
        DownloadMenuItem(songs: allSongs, compact: true)
        Button("评论" + (detail.commentCount.map { " \($0)" } ?? ""), systemImage: "text.bubble") { comments = true }
        if let url = URL(string: "https://music.163.com/playlist?id=\(id)") {
          ShareLink(item: url, subject: Text(list.name)) { Label("分享", systemImage: "square.and.arrow.up") }
        }
      }.font(.subheadline).labelStyle(.titleAndIcon).buttonStyle(.borderless).tint(.primary)
    }.frame(maxWidth: .infinity).padding(.vertical, 8)
  }

  @ToolbarContentBuilder private var toolbar: some ToolbarContent {
    ToolbarItem(placement: .primaryAction) {
      Menu {
        Picker("排序", selection: $sort) {
          ForEach(Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        Button(selecting ? "完成选择" : "批量选择", systemImage: "checklist") {
          selecting.toggle()
          picked = []
        }
        if own {
          Button("编辑歌单信息", systemImage: "pencil") { editing = true }
          Button("删除歌单", systemImage: "trash", role: .destructive) { confirmDelete = true }
        }
      } label: {
        Image(systemName: "ellipsis.circle")
      }.accessibilityIdentifier("playlistMenu")
    }
  }

  private var batchBar: some View {
    let chosen = songs.filter { picked.contains($0.id) }
    return HStack(spacing: 16) {
      Button(picked.count == songs.count ? "取消全选" : "全选") {
        picked = picked.count == songs.count ? [] : Set(songs.map(\.id))
      }
      Spacer()
      Button("播放", systemImage: "play.fill") {
        if let first = chosen.first { player.select(first, in: chosen) }
      }.disabled(chosen.isEmpty)
      Button("加入队列", systemImage: "text.line.last.and.arrowtriangle.forward") { player.enqueue(chosen) }
        .disabled(chosen.isEmpty)
      if cloud.account != nil {
        Button("加到歌单", systemImage: "text.badge.plus") { adding = true }.disabled(chosen.isEmpty)
      }
      DownloadMenuItem(songs: chosen, compact: true).disabled(chosen.isEmpty)
      if own {
        Button("移除", systemImage: "minus.circle", role: .destructive) {
          Task {
            do { try await cloud.removeSongs(chosen, from: id); picked = []; retry += 1 } catch {
              player.problem = "未能从歌单移除：" + StreamDeck.describe(error)
            }
          }
        }.disabled(chosen.isEmpty)
      }
    }.labelStyle(.iconOnly).font(.title3).padding(.horizontal, 20).padding(.vertical, 12)
      .glassEffect().padding(.horizontal, 12)
  }

  static func count(_ n: Double) -> String {
    n >= 100_000_000 ? String(format: "%.1f亿", n / 100_000_000)
      : n >= 10_000 ? String(format: "%.1f万", n / 10_000) : String(Int(n))
  }
  static func length(_ ms: Int) -> String {
    let minutes = ms / 60000
    return minutes >= 60 ? "\(minutes / 60) 小时 \(minutes % 60) 分" : "\(minutes) 分钟"
  }
}

/// Rename and describe an own playlist.
struct EditPlaylist: View {
  let list: CloudList
  let saved: () -> Void
  @Environment(CloudConnection.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @State private var text = ""
  @State private var working = false
  @State private var message: String?
  var body: some View {
    Form {
      Section("名称") { TextField("歌单名称", text: $name) }
      Section("介绍") { TextField("介绍这个歌单", text: $text, axis: .vertical).lineLimit(3...8) }
      Section {
        Text("修改歌单封面需要上传图片，当前版本暂不支持。").font(.footnote).foregroundStyle(.secondary)
      }
      if let message { Text(message).foregroundStyle(.secondary) }
    }.navigationTitle("编辑歌单").navigationBarTitleDisplayMode(.inline)
      .onAppear {
        name = list.name
        text = list.description ?? ""
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("保存") {
            working = true
            Task {
              do {
                try await cloud.renameList(
                  list.id, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                  description: text == (list.description ?? "") ? nil : text)
                saved()
                dismiss()
              } catch { message = "保存失败：" + StreamDeck.describe(error) }
              working = false
            }
          }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || working)
        }
      }
  }
}

extension UIImage {
  /// The average colour of the image, lightly saturated, for tinted backdrops.
  var dominantColor: UIColor {
    guard let input = CIImage(image: self) else { return .systemPink }
    let filter = CIFilter(name: "CIAreaAverage", parameters: [
      kCIInputImageKey: input, kCIInputExtentKey: CIVector(cgRect: input.extent),
    ])
    guard let output = filter?.outputImage else { return .systemPink }
    var pixel = [UInt8](repeating: 0, count: 4)
    CIContext(options: [.workingColorSpace: NSNull()]).render(
      output, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
      format: .RGBA8, colorSpace: nil)
    var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    UIColor(red: CGFloat(pixel[0]) / 255, green: CGFloat(pixel[1]) / 255, blue: CGFloat(pixel[2]) / 255, alpha: 1)
      .getHue(&h, saturation: &s, brightness: &b, alpha: &a)
    return UIColor(hue: h, saturation: min(1, s * 1.25 + 0.1), brightness: max(0.45, min(0.9, b)), alpha: 1)
  }
}
