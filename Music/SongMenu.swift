import SwiftUI

/// Where a song row sits, for actions that only make sense there.
struct SongContext: Equatable {
  /// An own playlist the song can be removed from.
  var playlistID: Int64? = nil
}

/// Everything a song offers on long press, shared by every song list in the app.
private enum SongSheet: Identifiable {
  case qq(QQPage.Item)
  case addToList, info, comments, quality, artist(CloudArtist), album(CloudAlbum)
  var id: String {
    switch self {
    case .qq(let item): "qq-\(item.id)"
    case .addToList: "add"
    case .info: "info"
    case .comments: "comments"
    case .quality: "quality"
    case .artist(let a): "artist-\(a.id)"
    case .album(let a): "album-\(a.id)"
    }
  }
}

private struct SongActions: ViewModifier {
  let song: Song
  var context = SongContext()
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @State private var sheet: SongSheet?
  @State private var removed = false

  func body(content: Content) -> some View {
    content
      .contextMenu {
        menu
      } preview: {
        SongPreview(song: song)
      }
      .sheet(item: $sheet) { sheet in
        NavigationStack {
          switch sheet {
          case .qq(let item): QQDestination(item:item)
          case .addToList: AddToPlaylist(songs: [song])
          case .info: SongInfo(song: song)
          case .comments:
            SongComments(song: song).navigationTitle("评论")
              .navigationBarTitleDisplayMode(.inline)
          case .quality: SongQuality(song: song)
          case .artist(let artist): CloudArtistView(artist: artist)
          case .album(let album): CloudAlbumView(album: album)
          }
        }.presentationDragIndicator(.visible)
      }
  }

  @ViewBuilder private var menu: some View {
    let track = song.remote
    let liked = player.isLiked(song)
    Section {
      FavoriteControl(song:song, label:liked ? "取消喜欢" : "喜欢", icon:liked ? "heart.slash" : "heart")
      if cloud.account != nil || player.musicAccounts?.qqSession != nil {
        Button("添加到歌单", systemImage: "text.badge.plus") { sheet = .addToList }
      }
    }
    Section {
      Button("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward") { player.playNext(song) }
      Button("添加到队列末尾", systemImage: "text.line.last.and.arrowtriangle.forward") { player.enqueue([song]) }
      if song.platform == .cloud {
        Button("开启相似漫游", systemImage: "dot.radiowaves.left.and.right") { player.roamSimilar(to: song) }
      }
      DownloadMenuItem(songs: [song])
      if DownloadCenter.center(song.platform).isDownloaded(song), let id = track?.id.storageKey {
        Button("删除下载", systemImage: "trash", role: .destructive) {
          if DownloadCenter.center(song.platform).delete([id]) > 0 { player.show("未能删除下载，请重试") }
        }
      }
      if song.platform == .cloud, cloud.account != nil {
        Button("从这首开启心动模式", systemImage: "heart.circle") { player.heartMode(from: song) }
      }
    }
    Section {
      Button(qualityTitle(track), systemImage: "waveform") { sheet = .quality }
      if song.remote != nil { Button("查看评论", systemImage: "text.bubble") { sheet = .comments } }
      Button("歌曲信息", systemImage: "info.circle") { sheet = .info }
    }
    Section {
      QQTrackLinks(track:track) { sheet = .qq($0) }
      let people = (track?.artists ?? []).filter { $0.id != nil }
      if people.count == 1, let first = people.first, let id = first.id {
        Button("前往艺人", systemImage: "music.microphone") { sheet = .artist(CloudArtist(id: id, name: first.name)) }
      } else if people.count > 1 {
        Menu("前往艺人", systemImage: "music.microphone") {
          ForEach(people, id: \.self) { a in
            Button(a.name) { if let id = a.id { sheet = .artist(CloudArtist(id: id, name: a.name)) } }
          }
        }
      }
      if let albumID = track?.albumID {
        Button("前往专辑", systemImage: "square.stack") {
          sheet = .album(CloudAlbum(id: albumID, name: track?.album ?? "专辑", picUrl: nil))
        }
      }
      if let url = track?.id.shareURL {
        ShareLink(item: url, subject: Text(song.title), message: Text("\(song.title) - \(song.artist)")) {
          Label("分享歌曲", systemImage: "square.and.arrow.up")
        }
      }
    }
    if let list = context.playlistID, cloud.owns(list) {
      Button("从歌单中移除", systemImage: "minus.circle", role: .destructive) {
        Task {
          do { try await cloud.removeSongs([song], from: list) } catch {
            player.problem = "未能从歌单移除：" + StreamDeck.describe(error)
          }
          NotificationCenter.default.post(name: .playlistChanged, object: list)
        }
      }
    }
  }

  private func qualityTitle(_ track: MusicTrack?) -> String {
    if let level = track?.maxLevel { return "音源与音质 · " + QualityLevel.label(level) }
    return "音源与音质"
  }
}

extension Notification.Name {
  /// Posted with the playlist ID after its songs change on NetEase.
  static let playlistChanged = Notification.Name("playlistChanged")
}

extension View {
  /// Adds the shared long-press song menu.
  func songActions(_ song: Song, context: SongContext = SongContext()) -> some View {
    modifier(SongActions(song: song, context: context))
  }
}

/// The card the long-press menu lifts out of the list.
private struct SongPreview: View {
  let song: Song
  var body: some View {
    let track = song.remote
    HStack(spacing: 14) {
      Artwork(id: song.id, radius: 10).frame(width: 72, height: 72)
      VStack(alignment: .leading, spacing: 4) {
        Text(song.title).font(.headline).lineLimit(2)
        Text(song.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        let detail = [track?.album, track?.released.map { String(Calendar.current.component(.year, from: $0)) }]
          .compactMap { $0 }.joined(separator: " · ")
        if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
      }
      Spacer(minLength: 0)
    }.padding(14).frame(width: 320)
  }
}

/// Small marks after a title: VIP, quality, version, unplayable.
struct TrackBadges: View {
  let track: MusicTrack?
  var body: some View {
    if let track {
      HStack(spacing: 3) {
        if track.unplayable != nil { tag("不可播", .gray) }
        if track.isVIP { tag("VIP", .pink) }
        if let level = track.maxLevel, let short = QualityLevel.short(level) { tag(short, .orange) }
        ForEach(track.versionTags.prefix(2), id: \.self) { tag($0, .secondary) }
        if track.mvID != nil { tag("MV", .blue) }
      }
    }
  }
  private func tag(_ text: String, _ color: Color) -> some View {
    Text(text).font(.system(size: 9, weight: .bold)).foregroundStyle(color)
      .padding(.horizontal, 3).padding(.vertical, 1)
      .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(color.opacity(0.7), lineWidth: 0.7))
  }
}

/// Labels for NetEase quality levels.
enum QualityLevel {
  static let all = ["standard", "exhigh", "lossless", "hires", "jyeffect", "sky", "jymaster"]
  static func label(_ level: String) -> String {
    switch level {
    case "standard": "标准"
    case "higher": "较高"
    case "exhigh": "极高"
    case "lossless": "无损"
    case "hires": "Hi-Res"
    case "jyeffect": "高清环绕声"
    case "sky": "沉浸环绕声"
    case "jymaster": "超清母带"
    default: level
    }
  }
  /// Only the tiers worth a badge in a list.
  static func short(_ level: String) -> String? {
    switch level {
    case "lossless": "SQ"
    case "hires", "jymaster": "HR"
    default: nil
    }
  }
}

struct FavoriteControl: View {
  let song: Song
  let label: String
  let icon: String
  @Environment(Player.self) private var player

  var body: some View {
    let sources = player.likedSources(song)
    let saving = player.savingLike(song)
    Group {
      if sources.count > 1 {
        Menu {
          ForEach(sources) { source in
            Button("取消喜欢 · " + source.source, role:.destructive) {
              guard player.likedSources(song).contains(where:{ $0.id == source.id }) else { return }
              player.toggleSourceLike(source)
            }
          }
        } label: { Label(label,systemImage:icon) }
      } else {
        Button(label, systemImage:icon) { player.like(song) }
      }
    }.disabled(saving)
  }
}

/// An explicit preview before a cross-service add. Only public song metadata is queried.
struct PlaylistMatch {
  var tracks = [Song]()
  var unmatched = [Song]()
  var duplicates = 0
  var interrupted = false

  @MainActor static func build(_ songs:[Song], target:MusicPlatform,
    progress:(Int) -> Void, search:(MusicTrack) async throws -> [MusicTrack]) async throws -> Self {
    var output = Self()
    var seen = Set<Int>()
    var checked = Set<Int>()
    for (index,song) in songs.enumerated() {
      try Task.checkCancellation()
      progress(index+1)
      guard checked.insert(song.id).inserted else { output.duplicates += 1; continue }
      var choice = song.platform == target ? song : song.recordingPeer
      if choice == nil, let track = song.remote, !output.interrupted {
        do {
          let candidates = try await search(track)
          try Task.checkCancellation()
          let hits = candidates.filter { $0.id.platform == target && UnifiedSearch.sameRecording(track,$0) }
          if Set(hits.map(\.id)).count == 1, let hit = hits.first {
            choice = OnlineCatalog.shared.song(for:hit)
          }
        } catch {
          if error is CancellationError || Task.isCancelled { throw CancellationError() }
          // Do not send a long sequence of requests after a refusal or outage.
          output.interrupted = true
        }
      }
      guard let choice, choice.platform == target else { output.unmatched.append(song); continue }
      if seen.insert(choice.id).inserted { output.tracks.append(choice) }
      else { output.duplicates += 1 }
    }
    return output
  }
}

struct AddToPlaylist: View {
  let songs: [Song]
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  @State private var target: MusicPlatform?
  @State private var preview: PlaylistMatch?
  @State private var selected: [Song]?
  @State private var progress = 0

  var body: some View {
    let platforms = PlaylistTargets.available(songs,cloud:cloud.account != nil,qq:player.musicAccounts?.qqSession != nil)
    Group {
      if let selected, let target, platforms.contains(target) {
        picker(target,selected)
      } else if platforms.count == 1, let only = platforms.first, songs.allSatisfy({ $0.platform == only }) {
        picker(only,LibrarySongs.playlistTracks(songs,for:only))
      } else if platforms.isEmpty {
        ContentUnavailableView("没有可添加的歌曲",systemImage:"music.note.list",
          description:Text("请先登录对应账号。"))
          .toolbar { Button("关闭") { dismiss() } }
      } else {
        List {
          if let preview {
            Section {
              Button("选择歌单 · \(preview.tracks.count) 首") { selected = preview.tracks }
                .disabled(preview.tracks.isEmpty)
              if preview.duplicates > 0 { Text("已合并 \(preview.duplicates) 首重复歌曲") }
              if preview.interrupted { Text("查询中断，部分歌曲尚未匹配。").foregroundStyle(.secondary) }
              Button("重新选择") { target = nil; self.preview = nil }
            }
            if !preview.unmatched.isEmpty {
              Section("将跳过 · \(preview.unmatched.count) 首") {
                ForEach(preview.unmatched) { song in Text(song.title + " · " + song.artist).lineLimit(1) }
              }
            }
            Section("将添加的歌曲") {
              ForEach(preview.tracks) { song in Text(song.title + " · " + song.artist).lineLimit(1) }
            }
          } else if target != nil {
            ProgressView(value:Double(progress),total:Double(max(1,songs.count))) {
              Text("正在匹配歌曲 · \(progress) / \(songs.count)")
            }.tint(.pink)
          } else {
            Section {
              ForEach(MusicPlatform.allCases.filter { platforms.contains($0) }) { platform in
                Button {
                  if songs.allSatisfy({ $0.platform == platform }) {
                    selected = LibrarySongs.playlistTracks(songs,for:platform)
                  }
                  progress = 0
                  target = platform
                } label: {
                  LabeledContent(platform.displayName,value:"已匹配 \(LibrarySongs.playlistTracks(songs,for:platform).count) 首")
                }
              }
            } footer: {
              Text("选择目标账号后查找同一录音。跨平台添加前可预览结果，原歌单保留。")
            }
          }
        }
        .navigationTitle(target?.displayName ?? "选择歌单平台")
        .toolbar { Button("取消") { dismiss() } }
        .task(id:target) {
          guard let target, selected == nil, preview == nil else { return }
          let result = try? await PlaylistMatch.build(songs,target:target,progress:{ progress = $0 }) { track in
            let term = track.title + " " + track.artist
            if target == .qq { return try await QQCatalog().searchPage(term,offset:0).songs }
            return try await cloud.service.searchPage(term,.songs,offset:0).songs
          }
          if !Task.isCancelled { preview = result }
        }
      }
    }
    .onChange(of:cloud.account?.userID) { dismiss() }
    .onChange(of:ObjectIdentifier(player.qqLibrary)) { dismiss() }
  }

  @ViewBuilder private func picker(_ platform:MusicPlatform,_ items:[Song]) -> some View {
    if platform == .qq { QQPlaylistEditor(songs:items) }
    else { CloudPlaylistPicker(songs:items) }
  }
}

private struct CloudPlaylistPicker: View {
  let songs: [Song]
  @Environment(CloudConnection.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  @State private var creating = false
  @State private var working: Int64?
  @State private var message: String?
  var body: some View {
    List {
      Section {
        Button("新建歌单", systemImage: "plus.square.on.square") { creating = true }
          .accessibilityIdentifier("newPlaylist")
      }
      Section(songs.count == 1 ? "添加「\(songs[0].title)」到" : "添加 \(songs.count) 首歌曲到") {
        let liked = cloud.lists.first(where: \.isLikedList)
        ForEach((liked.map { [$0] } ?? []) + cloud.ownLists) { list in
          Button {
            add(to: list)
          } label: {
            HStack(spacing: 12) {
              CloudCover(url: list.cover, seed: String(list.id), side: 44)
              VStack(alignment: .leading, spacing: 2) {
                Text(list.isLikedList ? "我喜欢的音乐" : list.name).lineLimit(1)
                Text("\(list.trackCount ?? 0) 首" + (list.isPrivate ? " · 私密" : "")).font(.caption)
                  .foregroundStyle(.secondary)
              }
              Spacer()
              if working == list.id { ProgressView() }
            }.contentShape(Rectangle())
          }.buttonStyle(.plain).disabled(working != nil)
        }
        if cloud.ownLists.isEmpty && cloud.pending.contains(.lists) { ProgressView() }
      }
      if let message {
        Text(message).foregroundStyle(.secondary).font(.footnote)
      }
    }.navigationTitle("添加到歌单").navigationBarTitleDisplayMode(.inline)
      .toolbar { Button("取消") { dismiss() } }
      .sheet(isPresented: $creating) {
        NavigationStack { CreatePlaylist { list in add(to: list) } }.presentationDetents([.medium])
      }
  }
  private func add(to list: CloudList) {
    guard let owner = cloud.account?.userID else { return }
    working = list.id
    message = nil
    Task {
      guard owner == cloud.account?.userID else { return }
      do {
        try await cloud.addSongs(songs, to: list.id)
        NotificationCenter.default.post(name: .playlistChanged, object: list.id)
        dismiss()
      } catch {
        message = "未能添加：" + StreamDeck.describe(error)
      }
      working = nil
    }
  }
}

/// Name and visibility for a new playlist.
struct CreatePlaylist: View {
  var made: ((CloudList) -> Void)?
  @Environment(CloudConnection.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @State private var hidden = false
  @State private var working = false
  @State private var message: String?
  var body: some View {
    Form {
      TextField("歌单名称", text: $name).accessibilityIdentifier("playlistName")
      Toggle("设为私密歌单", isOn: $hidden)
      if let message { Text(message).foregroundStyle(.secondary) }
    }.navigationTitle("新建歌单").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("创建") {
            guard let owner = cloud.account?.userID else { return }
            working = true
            Task {
              guard owner == cloud.account?.userID else { working = false; return }
              do {
                let list = try await cloud.createList(
                  name: name.trimmingCharacters(in: .whitespacesAndNewlines), hidden: hidden)
                dismiss()
                made?(list)
              } catch { message = "创建失败：" + StreamDeck.describe(error) }
              working = false
            }
          }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || working)
        }
      }
  }
}

/// Every detail NetEase gave for a song.
struct SongInfo: View {
  let song: Song
  @Environment(Player.self) private var player
  @State private var detail: MusicTrack?
  @State private var other: MusicTrack?
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    let t = detail ?? song.remote
    let sameAlbum = ArtistCatalog.key(t?.album ?? "") == ArtistCatalog.key(other?.album ?? "") && t?.album != nil
    let release = sameAlbum ? other : nil
    List {
      Section {
        HStack(spacing: 14) {
          Artwork(id: song.id, radius: 10).frame(width: 80, height: 80)
          VStack(alignment: .leading, spacing: 4) {
            Text(song.title).font(.headline)
            if let tr = t?.translated { Text(tr).font(.subheadline).foregroundStyle(.secondary) }
            TrackBadges(track: t)
          }
        }
      }
      Section("歌曲") {
        if let people = t?.artists ?? other?.artists, !people.isEmpty {
          ForEach(people,id:\.self) { person in
            if let id = person.id, id > 0 {
              NavigationLink { CloudArtistView(artist:CloudArtist(id:id,name:person.name)) } label: {
                LabeledContent("艺人",value:person.name)
              }
            } else if let mid = person.qqMID {
              NavigationLink { QQDestination(item:.artist(mid,person.name)) } label: {
                LabeledContent("艺人",value:person.name)
              }
            } else { LabeledContent("艺人",value:person.name) }
          }
        } else { LabeledContent("艺人",value:song.artist) }
        if let album = t?.album ?? other?.album {
          if let id = t?.albumID ?? release?.albumID, id > 0 {
            NavigationLink { CloudAlbumView(album:CloudAlbum(id:id,name:album,picUrl:t?.artwork?.absoluteString)) } label: {
              LabeledContent("专辑",value:album)
            }
          } else if let mid = t?.qqAlbumMID ?? release?.qqAlbumMID {
            NavigationLink { QQDestination(item:.album(mid,album)) } label: { LabeledContent("专辑",value:album) }
          } else { LabeledContent("专辑", value:album) }
        }
        if let n = t?.trackNumber ?? release?.trackNumber {
          LabeledContent("曲目", value: ((t?.disc ?? release?.disc).map { "CD\($0) · " } ?? "") + "第 \(n) 首")
        }
        if let date = t?.released ?? release?.released { LabeledContent("发行", value: date.formatted(date: .long, time: .omitted)) }
        if let ms = t?.durationMS ?? other?.durationMS { LabeledContent("时长", value: String(format: "%d:%02d", ms / 60000, ms / 1000 % 60)) }
        if let alias = t?.aliases, !alias.isEmpty { LabeledContent("别名", value: alias.joined(separator: "、")) }
        if let genre = t?.genre ?? other?.genre { LabeledContent("类型", value: genre) }
      }
      SongCredits(song: song)
      if let other {
        Section("同一录音的其他音源") {
          LabeledContent(other.id.platform.displayName,value:other.maxLevel.map(QualityLevel.label) ?? "音质待确认")
          if let reason = other.unplayable { LabeledContent("播放",value:reason) }
          else if other.id.platform == .qq && player.musicAccounts?.qqSession == nil { Text("登录后播放").foregroundStyle(.secondary) }
          if !sameAlbum, let name = other.album { LabeledContent("收录专辑",value:name) }
        }
      }
      Section("音源") {
        LabeledContent("平台", value: song.source)
        if let level = t?.maxLevel { LabeledContent("最高音质", value: QualityLevel.label(level)) }
        LabeledContent("会员", value: t?.isVIP == true ? "VIP 歌曲" : (t?.fee == nil ? "未知" : "免费"))
        if let reason = t?.unplayable { LabeledContent("播放", value: reason) }
        if t?.mvID != nil { LabeledContent("MV", value: "有") }
        if let raw = t?.id.rawID { LabeledContent("歌曲 ID", value: raw).textSelection(.enabled) }
      }
    }.navigationTitle("歌曲信息").navigationBarTitleDisplayMode(.inline)
      .toolbar { Button("完成") { dismiss() } }
      .task(id:song.id) {
        detail = nil
        other = nil
        guard var track = song.remote else { return }
        if track.artists == nil || track.album == nil || track.durationMS == nil,
           let full = try? await player.trackServices.detail(track.id), !Task.isCancelled {
          track = full.merged(over:track)
          detail = track
        }
        if let id = song.alternateID ?? (player.current.id == song.id ? player.replacedSourceID : nil),
           let match = Song.find(id)?.remote, UnifiedSearch.sameRecording(track,match) {
          other = match
          return
        }
        let results: [MusicTrack]
        do {
          if track.id.platform == .qq {
            results = try await player.cloud.service.searchPage(track.title + " " + track.artist,.songs,offset:0,limit:8).songs
          } else {
            results = try await QQCatalog().searchPage(track.title + " " + track.artist,offset:0).songs
          }
        } catch { return }
        guard !Task.isCancelled else { return }
        let hits = results.filter { UnifiedSearch.sameRecording(track,$0) }
        other = hits.first { $0.album == track.album } ?? hits.first
      }
  }
}

/// Quality for any song: the tier NetEase lists, and the live source when it is playing.
struct SongQuality: View {
  let song: Song
  @Environment(Player.self) private var player
  var body: some View {
    if player.current == song {
      QualityView()
    } else {
      List {
        Section("音质") {
          LabeledContent("最高可用", value: song.remote?.maxLevel.map(QualityLevel.label) ?? "未知")
          Text("播放后可查看实际码率、格式与采样率，并手动切换音质。").font(.footnote).foregroundStyle(.secondary)
        }
      }.navigationTitle("音源与音质").navigationBarTitleDisplayMode(.inline)
    }
  }
}
