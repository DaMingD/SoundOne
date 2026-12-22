import SwiftUI

enum QQSection: Hashable {
  case liked, created, saved, singers, albums, daily, guess
  case playlist(Int), singer(String), album(String)
}

struct QQPage {
  struct Item: Identifiable {
    let id: QQSection
    let name: String
  }
  var items = [Item]()
  var tracks = [MusicTrack]()
  var next: Int?
}

extension QQCatalog {
  enum LibraryIssue: LocalizedError {
    case identity, hidden, write
    var errorDescription: String? {
      switch self {
      case .identity: "缺少资料库账号信息，请重新登录 QQ 音乐。"
      case .hidden: "QQ 音乐未开放这项资料。"
      case .write: "QQ 音乐未确认收藏操作，请刷新后重试。"
      }
    }
  }

  @MainActor func library(_ section: QQSection, offset: Int = 0) async throws -> QQPage {
    guard let account = login?(), account.valid else { throw PlaybackFailure.loginRequired }
    func owner() throws -> String {
      guard let value = account.encryptedUser, !value.isEmpty else { throw LibraryIssue.identity }
      return value
    }
    let body: [String: Any]
    let size = 30
    switch section {
    case .created:
      body = try await rpc("music.musicasset.PlaylistBaseRead", "GetPlaylistByUin", ["uin":account.user], account:account)
    case .saved:
      body = try await rpc("music.musicasset.PlaylistFavRead", "CgiGetPlaylistFavInfo",
        ["uin":try owner(), "offset":offset, "size":size], account:account)
    case .albums:
      body = try await rpc("music.musicasset.AlbumFavRead", "CgiGetAlbumFavInfo",
        ["euin":try owner(), "offset":offset, "size":size], account:account)
    case .singers:
      body = try await rpc("music.concern.RelationList", "GetFollowSingerList",
        ["HostUin":try owner(), "From":offset, "Size":size], account:account)
    case .liked, .playlist:
      var params: [String:Any] = ["song_begin":offset, "song_num":size, "tag":true, "userinfo":true, "orderlist":true]
      if case .playlist(let tid) = section {
        params["disstid"] = tid
        params["dirid"] = 0
      } else {
        params["disstid"] = 0
        params["dirid"] = 201
        params["enc_host_uin"] = try owner()
      }
      body = try await rpc("music.srfDissInfo.DissInfo", "CgiGetDiss", params, account:account)
    case .singer(let mid):
      body = try await rpc("musichall.song_list_server", "GetSingerSongList",
        ["singerMid":mid, "order":1, "number":size, "begin":offset], account:account)
    case .album(let mid):
      body = try await rpc("music.musichallAlbum.AlbumSongList", "GetAlbumSongList",
        ["albumMid":mid, "num":size, "begin":offset], account:account)
    case .guess, .daily:
      body = try await rpc("music.radioProxy.MbTrackRadioSvr", "get_radio_track",
        ["id":99, "num":section == .daily ? 20 : 5, "from":0, "scene":0, "song_ids":[]], account:account)
    }
    return try Self.libraryPage(section, body, offset:offset, size:size)
  }

  static func libraryPage(_ section: QQSection, _ body: [String:Any], offset: Int, size: Int) throws -> QQPage {
    if let code = body["retCode"] as? Int, code != 0 { throw Failure.rejected(code) }
    if body["hide"] as? Bool == true || (body["LockFlag"] as? Int ?? 0) != 0 { throw LibraryIssue.hidden }
    let key: String
    switch section {
    case .created: key = "v_playlist"
    case .saved, .albums: key = "v_list"
    case .singers: key = "List"
    case .liked, .playlist: key = "songlist"
    case .album, .singer: key = "songList"
    case .guess, .daily: key = "tracks"
    }
    let total = (body["total_song_num"] ?? body["Total"] ?? body["total"] ?? body["totalNum"]) as? Int
    guard let rows = body[key] as? [[String:Any]] else {
      if total == 0 || (section == .created && body["bFinish"] as? Bool == true) { return QQPage() }
      throw Failure.malformed
    }
    var page = QQPage()
    var seen = Set<QQSection>()
    var seenSongs = Set<TrackID>()
    for row in rows {
      func text(_ keys: String...) -> String? {
        keys.compactMap { row[$0] as? String }.first { !$0.isEmpty }
      }
      let item: QQPage.Item
      switch section {
      case .created, .saved:
        if section == .created && (row["dirId"] ?? row["dirid"]) as? Int == 201 { continue }
        guard let tid = row["tid"] as? Int ?? Int(text("tid") ?? ""), tid > 0,
              let name = text("dirName","title","name","dissname") else { throw Failure.malformed }
        item = .init(id:.playlist(tid), name:name)
      case .albums:
        guard let mid = text("albumMid","albumMID","mid","albummid"), valid(mid),
              let name = text("albumName","name","title") else { throw Failure.malformed }
        item = .init(id:.album(mid), name:name)
      case .singers:
        guard let mid = text("MID"), valid(mid), let name = text("Name") else { throw Failure.malformed }
        item = .init(id:.singer(mid), name:name)
      default:
        if let song = track(row["songInfo"] as? [String:Any] ?? row), seenSongs.insert(song.id).inserted {
          page.tracks.append(song)
        }
        continue
      }
      if seen.insert(item.id).inserted { page.items.append(item) }
    }
    if !rows.isEmpty && page.items.isEmpty && page.tracks.isEmpty && section != .created { throw Failure.malformed }
    let end = offset + rows.count
    let flag = (body["HasMore"] ?? body["hasmore"] ?? body["hasMore"]) as? NSNumber
    let more = flag?.boolValue ?? total.map { end < $0 } ?? (rows.count == size)
    if more && section != .created && section != .daily && section != .guess {
      guard !rows.isEmpty else { throw Failure.malformed }
      page.next = end
    }
    return page
  }

  static func favoriteParams(_ track: MusicTrack) throws -> [String:Any] {
    guard track.id.platform == .qq, let id = track.qqSongID, id > 0, let type = track.qqType else {
      throw Failure.malformed
    }
    let writeType = [0,1].contains(type) ? 0 : ([5,111,112,113].contains(type) ? type : 1)
    return ["dirId":201, "tid":0, "bFmtUtf8":true, "v_songInfo":[["songId":id, "songType":writeType]]]
  }

  @MainActor func setFavorite(_ track: MusicTrack, liked: Bool) async throws {
    guard track.id.platform == .qq else { throw ServiceError.wrongSource }
    guard let account = login?(), account.valid else { throw PlaybackFailure.loginRequired }
    let song = track.qqSongID == nil || track.qqType == nil ? try await detail(track.id) : track
    guard login?()?.key == account.key, login?()?.user == account.user else { throw CancellationError() }
    let body = try await rpc("music.musicasset.PlaylistDetailWrite", liked ? "AddSonglist" : "DelSonglist",
                             Self.favoriteParams(song), account:account)
    guard body["retCode"] as? Int == 0 else { throw LibraryIssue.write }
  }
}

@MainActor @Observable final class QQLibraryState {
  var liked = Set<TrackID>()
  private var loaded = Set<TrackID>()
  var pending = Set<TrackID>()
  var revision = 0
  var daily: (Date, QQPage)?

  func load(_ section: QQSection, offset: Int, catalog: QQCatalog) async throws -> QQPage {
    if section == .daily, let daily, Calendar.current.isDateInToday(daily.0) { return daily.1 }
    let version = revision
    let result = try await catalog.library(section, offset:offset)
    try Task.checkCancellation()
    if section == .daily { daily = (Date(), result) }
    if section == .liked {
      guard version == revision else { throw CancellationError() }
      if offset == 0 { loaded.removeAll() }
      loaded.formUnion(result.tracks.map(\.id))
      if result.next == nil { liked = loaded } else { liked.formUnion(loaded) }
    }
    return result
  }
}

struct QQLibrary: View {
  @Environment(MusicAccounts.self) private var accounts
  var body: some View {
    List {
      if let account = accounts.verified[.qq] {
        Section(account.nickname) {
          link("我喜欢的音乐", "heart.fill", .liked)
          link("自建歌单", "music.note.list", .created)
          link("收藏的歌单", "bookmark", .saved)
          link("关注的歌手", "music.microphone", .singers)
          link("收藏的专辑", "square.stack", .albums)
        }
        Section {
          link("今日推荐", "calendar", .daily)
          link("猜你喜欢", "sparkles", .guess)
        } footer: {
          Text("今日推荐由 SoundOne 根据 QQ 音乐「猜你喜欢」生成，在本次运行期间每天更新。")
        }
      } else {
        QQAccountEntry()
      }
    }.navigationTitle("QQ 音乐资料库")
  }

  private func link(_ title: String, _ icon: String, _ section: QQSection) -> some View {
    NavigationLink { QQContents(section:section, title:title) } label: {
      Label(title, systemImage:icon)
    }
  }
}

private struct QQContents: View {
  let section: QQSection
  let title: String
  @Environment(Player.self) private var player
  @Environment(MusicAccounts.self) private var accounts
  @State private var items = [QQPage.Item]()
  @State private var songs = [Song]()
  @State private var next: Int?
  @State private var loading = true
  @State private var issue: String?
  @State private var request = UUID()
  @State private var owner: String?

  var body: some View {
    let user = accounts.verified[.qq]?.userID
    ScrollView {
      LazyVStack(alignment:.leading, spacing:16) {
        if user == nil {
          QQAccountEntry()
        } else if owner == user {
          ForEach(items) { item in
            NavigationLink {
              QQContents(section:item.id, title:item.name)
            } label: {
              HStack {
                Text(item.name).foregroundStyle(.primary)
                Spacer()
                Image(systemName:"chevron.right").foregroundStyle(.secondary)
              }.frame(minHeight:44).contentShape(Rectangle())
            }.buttonStyle(.plain)
          }
          if !songs.isEmpty {
            PlayAllBar(songs:songs, playTitle:"播放全部")
            SongList(songs:songs)
          }
          if loading {
            ProgressView().frame(maxWidth:.infinity)
          } else if let issue {
            Text(issue).foregroundStyle(.secondary)
            Button("重试") { Task { await load(next ?? 0) } }
          } else if let next {
            Button("加载更多") { Task { await load(next) } }
          } else if items.isEmpty && songs.isEmpty {
            ContentUnavailableView("暂无内容", systemImage:"music.note.list")
          }
        }
      }.padding(20)
    }
    .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
    .task(id:user) { await load(0) }
    .refreshable { await load(0) }
    .onChange(of: player.qqLibrary.revision) {
      if section == .liked { Task { await load(0) } }
    }
  }

  private func load(_ offset: Int) async {
    guard let user = accounts.verified[.qq]?.userID else { return }
    let token = UUID()
    request = token
    if owner != user { songs = []; items = []; owner = user }
    if offset == 0 { next = nil }
    loading = true
    issue = nil
    defer { if request == token { loading = false } }
    do {
      let page = try await player.qqLibrary.load(section, offset:offset, catalog:player.qqCatalog)
      guard request == token, accounts.verified[.qq]?.userID == user else { return }
      if offset == 0 { songs = []; items = [] }
      let ids = Set(items.map(\.id))
      let known = Set(songs.map(\.id))
      items += page.items.filter { !ids.contains($0.id) }
      songs += OnlineCatalog.shared.songs(for:page.tracks).filter { !known.contains($0.id) }
      next = page.next
    } catch is CancellationError {
    } catch {
      guard request == token else { return }
      issue = (error as? QQCatalog.LibraryIssue)?.errorDescription ?? "QQ 音乐资料加载失败，请稍后重试。"
    }
  }
}
