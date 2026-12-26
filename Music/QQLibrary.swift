import SwiftUI

enum QQSection: Hashable {
  case liked, created, saved, singers, albums, daily, guess
  case playlist(Int), singer(String), album(String), songDetails(TrackID)
}

struct QQPage {
  struct Item: Identifiable {
    let id: QQSection
    let name: String
    var cover: URL? = nil
    var subtitle: String? = nil
    var directory: Int? = nil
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
    case .songDetails: throw ServiceError.wrongSource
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
    case .songDetails: throw ServiceError.wrongSource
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
        let directory = (row["dirId"] ?? row["dirid"]) as? Int ?? Int(text("dirId","dirid") ?? "")
        if section == .created && directory == 201 { continue }
        guard let tid = row["tid"] as? Int ?? Int(text("tid") ?? ""), tid > 0,
              let name = text("dirName","title","name","dissname") else { throw Failure.malformed }
        item = .init(id:.playlist(tid), name:name, cover:text("logo","picurl","cover","picUrl","coverUrl").flatMap { URL(string:$0) }, directory:section == .created ? directory : nil)
      case .albums:
        guard let mid = text("albumMid","albumMID","mid","albummid"), valid(mid),
              let name = text("albumName","name","title") else { throw Failure.malformed }
        item = .init(id:.album(mid), name:name, cover:URL(string:"https://y.gtimg.cn/music/photo_new/T002R300x300M000\(mid).jpg"))
      case .singers:
        guard let mid = text("MID"), valid(mid), let name = text("Name") else { throw Failure.malformed }
        item = .init(id:.singer(mid), name:name, cover:URL(string:"https://y.gtimg.cn/music/photo_new/T001R300x300M000\(mid).jpg"))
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

  static func songEntry(_ track: MusicTrack) throws -> [String:Int] {
    guard track.id.platform == .qq, let id = track.qqSongID, id > 0, let type = track.qqType else {
      throw Failure.malformed
    }
    let writeType = [0,1].contains(type) ? 0 : ([5,111,112,113].contains(type) ? type : 1)
    return ["songId":id, "songType":writeType]
  }

  static func favoriteParams(_ track: MusicTrack, metadata:[String:Any]) throws -> [String:Any] {
    guard let info = metadata["dirinfo"] as? [String:Any],
          let tid = info["id"] as? Int ?? Int(info["id"] as? String ?? ""), tid > 0,
          let name = info["title"] as? String, !name.isEmpty else { throw LibraryIssue.identity }
    if let dir = info["dirid"] ?? info["dirId"], String(describing:dir) != "201" { throw LibraryIssue.identity }
    return ["dirId":201, "tid":tid, "dirName":name, "bFmtUtf8":true, "v_songInfo":[try songEntry(track)]]
  }

  static func createdPlaylist(_ body:[String:Any]) throws -> QQPage.Item {
    guard body["retCode"] as? Int == 0, let result = body["result"] as? [String:Any],
          let item = try libraryPage(.created,["v_playlist":[result]],offset:0,size:1).items.first,
          let dir = item.directory, dir > 0, dir != 201 else { throw LibraryIssue.write }
    return item
  }

  static func playlistParams(_ tracks:[MusicTrack], item:QQPage.Item) throws -> [String:Any] {
    guard case .playlist(let id) = item.id, id > 0, let dir = item.directory, dir > 0, dir != 201,
          !tracks.isEmpty else { throw LibraryIssue.write }
    var seen = Set<Int>()
    var rows = [[String:Int]]()
    for track in tracks {
      let row = try songEntry(track)
      guard let key = row["songId"] else { throw Failure.malformed }
      if seen.insert(key).inserted { rows.append(row) }
    }
    return ["dirId":dir,"tid":id,"bFmtUtf8":true,"v_songInfo":rows]
  }

  @MainActor func createList(_ name:String) async throws -> QQPage.Item {
    let title = name.trimmingCharacters(in:.whitespacesAndNewlines)
    guard !title.isEmpty, let account = login?(), account.valid else { throw LibraryIssue.identity }
    let body = try await rpc("music.musicasset.PlaylistBaseWrite","AddPlaylist",["dirName":title],account:account)
    return try Self.createdPlaylist(body)
  }

  @MainActor func editList(_ item:QQPage.Item, songs:[Song], adding:Bool) async throws {
    guard let account = login?(), account.valid else { throw LibraryIssue.identity }
    var tracks = [MusicTrack]()
    for song in songs {
      guard let track = song.remote, track.id.platform == .qq else { throw ServiceError.wrongSource }
      tracks.append(track.qqSongID == nil || track.qqType == nil ? try await detail(track.id) : track)
    }
    guard login?()?.key == account.key, login?()?.user == account.user else { throw CancellationError() }
    let body = try await rpc("music.musicasset.PlaylistDetailWrite",adding ? "AddSonglist" : "DelSonglist",
                             Self.playlistParams(tracks,item:item),account:account)
    guard body["retCode"] as? Int == 0 else { throw LibraryIssue.write }
  }

  @MainActor func singerStatus(_ mid:String, account:QQSession) async throws -> Bool {
    guard Self.valid(mid), account.valid, login?()?.user == account.user,
          login?()?.key == account.key else { throw CancellationError() }
    let data = try await rpc("Concern.ConcernSystemServer","cgi_qry_concern_status",
      ["vec_userinfo":[["usertype":1,"userid":mid]],"opertype":5,"encrypt_singerid":1],account:account)
    guard let map = data["map_singer_status"] as? [String:Any],
          let status = map[mid] as? Int, [0,1].contains(status) else { throw Failure.malformed }
    return status == 1
  }

  @MainActor func followSinger(_ mid:String, on:Bool) async throws {
    guard Self.valid(mid), let account = login?(), account.valid else { throw PlaybackFailure.loginRequired }
    var writeError: Error?
    do {
      let data = try await rpc("Concern.ConcernSystemServer","cgi_concern_user_v2",
        ["opertype":on ? 0 : 1,"source":0,"encrypt_singerid":1,
         "userinfo":["usertype":1,"userid":mid]],account:account)
      guard let code = data["code"] as? Int else { throw LibraryIssue.write }
      guard code == 0 else { throw Failure.rejected(code) }
    } catch {
      guard !(error is CancellationError) else { throw error }
      writeError = error
    }
    try Task.checkCancellation()
    // Never resubmit a write when the server may already have accepted it.
    do {
      let actual = try await singerStatus(mid,account:account)
      guard actual == on else { throw LibraryIssue.write }
    } catch {
      if error is CancellationError { throw error }
      throw writeError ?? error
    }
  }

  @MainActor func setFavorite(_ track: MusicTrack, liked: Bool) async throws {
    guard track.id.platform == .qq else { throw ServiceError.wrongSource }
    guard let account = login?(), account.valid else { throw PlaybackFailure.loginRequired }
    let song = track.qqSongID == nil || track.qqType == nil ? try await detail(track.id) : track
    guard login?()?.key == account.key, login?()?.user == account.user else { throw CancellationError() }
    guard let owner = account.encryptedUser, !owner.isEmpty else { throw LibraryIssue.identity }
    let metadata = try await rpc("music.srfDissInfo.DissInfo","CgiGetDiss",
      ["song_begin":0,"song_num":1,"tag":true,"userinfo":true,"orderlist":true,
       "disstid":0,"dirid":201,"enc_host_uin":owner],account:account)
    let params = try Self.favoriteParams(song,metadata:metadata)
    do {
      let body = try await rpc("music.musicasset.PlaylistDetailWrite", liked ? "AddSonglist" : "DelSonglist",
                               params, account:account)
      guard let code = body["retCode"] as? Int ?? Int(body["retCode"] as? String ?? "") else {
        throw LibraryIssue.write
      }
      guard code == 0 else { throw Failure.rejected(code) }
    } catch {
      try Task.checkCancellation()
      guard !(error is CancellationError), login?()?.key == account.key, login?()?.user == account.user else {
        throw CancellationError()
      }
      // Never repeat an ambiguous write. Confirm the requested end state from the owner's list.
      let confirmed = try? await favoriteMatches(song, liked:liked, account:account)
      try Task.checkCancellation()
      guard login?()?.key == account.key, login?()?.user == account.user else { throw CancellationError() }
      guard confirmed == true else { throw error }
    }
  }

  @MainActor private func favoriteMatches(_ song: MusicTrack, liked: Bool, account: QQSession) async throws -> Bool {
    guard let owner = account.encryptedUser, !owner.isEmpty else { throw LibraryIssue.identity }
    var offset = 0
    for _ in 0..<5 {
      try Task.checkCancellation()
      guard login?()?.key == account.key, login?()?.user == account.user else { throw CancellationError() }
      let body = try await rpc("music.srfDissInfo.DissInfo","CgiGetDiss",
        ["song_begin":offset,"song_num":100,"tag":true,"userinfo":true,"orderlist":true,
         "disstid":0,"dirid":201,"enc_host_uin":owner], account:account)
      let page = try Self.libraryPage(.liked,body,offset:offset,size:100)
      if page.tracks.contains(where:{ $0.id == song.id || $0.qqSongID == song.qqSongID }) { return liked }
      // A truncated or partially decoded page cannot prove absence.
      guard let rows = body["songlist"] as? [[String:Any]], rows.count == page.tracks.count else { return false }
      guard let next = page.next else {
        guard let total = body["total_song_num"] as? Int ?? body["total"] as? Int else { return false }
        return !liked && offset + rows.count == total
      }
      guard next > offset else { return false }
      offset = next
    }
    return false
  }
}

@MainActor @Observable final class QQLibraryState {
  var liked = Set<TrackID>()
  var favorites = [Song]()
  private struct LocalLikes: Codable {
    var added = [MusicTrack]()
    var hidden = Set<TrackID>()
  }
  private var local = LocalLikes()
  private let storageKey: String?
  private let prefs: UserDefaults
  var localCount: Int { local.added.count + local.hidden.count }

  init(owner: String? = nil, prefs: UserDefaults = .musicPreferences) {
    self.prefs = prefs
    storageKey = owner.map { "qq.localLikes.v1." + $0 }
    if let storageKey, let data = prefs.data(forKey:storageKey),
       let saved = try? JSONDecoder().decode(LocalLikes.self,from:data) {
      local = saved
      replaceLikes([],complete:false)
    }
  }

  private func saveLocal() {
    guard let storageKey else { return }
    if localCount == 0 { prefs.removeObject(forKey:storageKey) }
    else if let data = try? JSONEncoder().encode(local) { prefs.set(data,forKey:storageKey) }
  }

  private func replaceLikes(_ tracks:[MusicTrack], complete:Bool) {
    let ids = Set(tracks.map(\.id))
    if complete && localCount > 0 {
      let count = localCount
      local.added.removeAll { ids.contains($0.id) }
      local.hidden.formIntersection(ids)
      if count != localCount { saveLocal() }
    }
    let added = local.added.filter { !ids.contains($0.id) }
    let visible = added + tracks.filter { !local.hidden.contains($0.id) }
    liked = Set(visible.map(\.id))
    favorites = OnlineCatalog.shared.songs(for:visible)
  }

  // A second tap on a local override undoes it without mutating remote favorites.
  func hasLocalChange(_ id:TrackID) -> Bool {
    local.hidden.contains(id) || local.added.contains { $0.id == id }
  }

  func applyFavorite(_ track:MusicTrack, song:Song, desired:Bool, localOnly:Bool) {
    if hasLocalChange(track.id) {
      local.added.removeAll { $0.id == track.id }
      local.hidden.remove(track.id)
      saveLocal()
    } else if localOnly {
      if desired { local.added.insert(track,at:0) } else { local.hidden.insert(track.id) }
      saveLocal()
    }
    revision += 1
    loaded.removeAll()
    favorites.removeAll { $0.id == song.id }
    if desired {
      favorites.insert(song,at:0)
      liked.insert(track.id)
    } else { liked.remove(track.id) }
  }

  var playlistWrites = Set<Int>()
  private(set) var playlistVersions = [QQSection:Int]()
  private var createdVersion = 0

  func didCreate(_ item:QQPage.Item) {
    createdVersion += 1
    var items = collections[.created] ?? []
    items.removeAll { $0.id == item.id }
    collections[.created] = [item] + items
  }

  func invalidatePlaylist(_ section:QQSection) {
    playlistVersions[section,default:0] += 1
    indexed[section] = nil
  }
  private var savedRevision = 0

  func applyPlaylist(_ item:QQPage.Item,saved:Bool) {
    guard case .playlist = item.id else { return }
    savedRevision += 1
    var items = collections[.saved] ?? []
    items.removeAll { $0.id == item.id }
    if saved { items.insert(item,at:0) }
    else {
      indexed.removeValue(forKey:item.id)
      errors.remove(item.id)
    }
    collections[.saved] = items
  }
  var indexed = [QQSection:[Song]]()
  var indexSources: [QQPage.Item] {
    var seen = Set<QQSection>()
    return [QQSection.created,.saved,.albums].flatMap { collections[$0] ?? [] }.filter { seen.insert($0.id).inserted }
  }
  var indexSongs: [Song] { indexSources.flatMap { indexed[$0.id] ?? [] } }

  private(set) var pendingSingers = Set<QQSection>()
  private var singerStates = [QQSection:Bool]()
  private var partialSingers = false
  func follows(_ id:QQSection) -> Bool? {
    if let value = singerStates[id] { return value }
    guard !partialSingers else { return nil }
    return collections[.singers]?.contains { $0.id == id }
  }

  func readSinger(_ item:QQPage.Item, catalog:QQCatalog) async throws {
    guard case .singer(let mid) = item.id, let account = catalog.login?() else { return }
    let version = playlistVersions[item.id]
    let on = try await catalog.singerStatus(mid,account:account)
    guard version == playlistVersions[item.id], !pendingSingers.contains(item.id) else { return }
    singerStates[item.id] = on
  }

  func setSinger(_ item:QQPage.Item, on:Bool, catalog:QQCatalog) async throws {
    guard case .singer(let mid) = item.id, pendingSingers.insert(item.id).inserted else { return }
    defer { pendingSingers.remove(item.id) }
    try await catalog.followSinger(mid,on:on)
    playlistVersions[item.id,default:0] += 1
    playlistVersions[.singers,default:0] += 1
    singerStates[item.id] = on
    // Publish the verified edit even if the full list is still loading or unavailable.
    if collections[.singers] == nil { partialSingers = true }
    var list = collections[.singers] ?? []
    list.removeAll { $0.id == item.id }
    if on { list.insert(item,at:0) }
    collections[.singers] = list
  }

  var collections = [QQSection:[QQPage.Item]]()
  var errors = Set<QQSection>()
  var loading = Set<QQSection>()

  func sync(_ section: QQSection, catalog: QQCatalog, force: Bool = false) async {
    guard let user = catalog.login?()?.user else { return }
    await sync(section,force:force) { offset in
      guard catalog.login?()?.user == user else { throw CancellationError() }
      let page = try await catalog.library(section,offset:offset)
      guard catalog.login?()?.user == user else { throw CancellationError() }
      return page
    }
  }

  func sync(_ section: QQSection, force: Bool, fetch: (Int) async throws -> QQPage) async {
    guard !loading.contains(section), force || errors.contains(section) || collections[section] == nil || (section == .singers && partialSingers) else { return }
    loading.insert(section)
    errors.remove(section)
    defer { loading.remove(section) }
    let version = revision
    let savedVersion = savedRevision
    let creation = createdVersion
    let playlistVersion = playlistVersions[section]
    var offset = 0
    var items = [QQPage.Item]()
    var songs = [MusicTrack]()
    var seen = Set<QQSection>()
    var ids = Set<TrackID>()
    do {
      while true {
        try Task.checkCancellation()
        let page = try await fetch(offset)
        try Task.checkCancellation()
        let count = items.count + songs.count
        items += page.items.filter { seen.insert($0.id).inserted }
        songs += page.tracks.filter { ids.insert($0.id).inserted }
        if section == .liked {
          guard version == revision else { return }
          if page.next == nil || favorites.isEmpty {
            replaceLikes(songs,complete:page.next == nil)
          }
        }
        guard let next = page.next else { break }
        guard next > offset, items.count + songs.count > count else { throw QQCatalog.Failure.malformed }
        offset = next
      }
      if section == .saved && savedVersion != savedRevision { return }
      if section == .created && creation != createdVersion {
        let current = collections[.created] ?? []
        let known = Set(current.map(\.id))
        items = current + items.filter { !known.contains($0.id) }
      }
      if playlistVersion != playlistVersions[section] { return }
      switch section {
      case .playlist, .album:
        if case .album = section { songs = AlbumDisc.ordered(songs) }
        indexed[section] = OnlineCatalog.shared.songs(for:songs)
      default:
        if section == .singers {
          partialSingers = false
          singerStates.removeAll()
        }
        collections[section] = items
        if [.created,.saved,.albums].contains(section) {
          let keep = Set(indexSources.map(\.id))
          indexed = indexed.filter { keep.contains($0.key) }
          errors = errors.filter { key in
            switch key {
            case .album,.playlist: return keep.contains(key)
            default: return true
            }
          }
        }
      }
    } catch {
      if !Task.isCancelled && !(error is CancellationError) { errors.insert(section) }
    }
  }

  func refresh(_ catalog: QQCatalog, force: Bool = false) async {
    async let likes: Void = sync(.liked,catalog:catalog,force:force)
    async let created: Void = sync(.created,catalog:catalog,force:force)
    async let saved: Void = sync(.saved,catalog:catalog,force:force)
    _ = await (likes,created,saved)
    async let albums: Void = sync(.albums,catalog:catalog,force:force)
    async let singers: Void = sync(.singers,catalog:catalog,force:force)
    _ = await (albums,singers)
  }

  private var loaded = [MusicTrack]()
  var pending = Set<TrackID>()
  var revision = 0
  var daily: (Date, QQPage)?
  var dailySongs = [Song]()
  private(set) var refreshingDaily = false
  private(set) var dailyFailed = false

  func refreshDaily(force:Bool, fetch:() async throws -> QQPage) async {
    guard !refreshingDaily, force || dailyFailed || daily.map({ !Calendar.current.isDateInToday($0.0) }) ?? true else { return }
    refreshingDaily = true
    defer { refreshingDaily = false }
    do {
      let result = try await fetch()
      try Task.checkCancellation()
      guard !result.tracks.isEmpty else { throw QQCatalog.Failure.malformed }
      daily = (Date(),result)
      dailySongs = OnlineCatalog.shared.songs(for:result.tracks)
      dailyFailed = false
    } catch {
      if !Task.isCancelled { dailyFailed = true }
    }
  }

  func load(_ section: QQSection, offset: Int, catalog: QQCatalog) async throws -> QQPage {
    if section == .daily, let daily {
      if Calendar.current.isDateInToday(daily.0) { return daily.1 }
      dailySongs = []
    }
    let version = revision
    let result = try await catalog.library(section, offset:offset)
    try Task.checkCancellation()
    if section == .daily {
      daily = (Date(), result)
      dailySongs = OnlineCatalog.shared.songs(for:result.tracks)
    }
    if section == .liked {
      guard version == revision else { throw CancellationError() }
      if offset == 0 { loaded.removeAll() }
      if loaded.count == offset {
        loaded += result.tracks
        if result.next == nil {
          replaceLikes(loaded,complete:true)
          loaded.removeAll()
        } else { liked.formUnion(result.tracks.map(\.id).filter { !local.hidden.contains($0) }) }
      }
    }
    return result
  }
}

struct QQContents: View {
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
          MusicSignInPrompt(message: "连接账号后查看收藏。")
        } else if owner == user {
          ForEach(items) { item in
            NavigationLink {
              QQDestination(item:item)
            } label: {
              HStack {
                CloudCover(url:item.cover,seed:item.name,side:48)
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
    .task(id:ObjectIdentifier(player.qqLibrary)) { await load(0) }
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
      let state = player.qqLibrary
      let version = state.playlistVersions[section]
      let page = try await state.load(section, offset:offset, catalog:player.qqCatalog)
      guard state === player.qqLibrary, version == state.playlistVersions[section],
            request == token, accounts.verified[.qq]?.userID == user else { return }
      if offset == 0 { songs = []; items = [] }
      let ids = Set(items.map(\.id))
      let known = Set(songs.map(\.id))
      items += page.items.filter { !ids.contains($0.id) }
      songs += OnlineCatalog.shared.songs(for:page.tracks).filter { !known.contains($0.id) }
      next = page.next
      if next == nil && player.qqLibrary.indexSources.contains(where:{ $0.id == section }) {
        player.qqLibrary.indexed[section] = songs
        player.qqLibrary.errors.remove(section)
      }
    } catch is CancellationError {
    } catch {
      guard request == token else { return }
      issue = (error as? QQCatalog.LibraryIssue)?.errorDescription ?? "QQ 音乐资料加载失败，请稍后重试。"
    }
  }
}

struct QQItemLink: View {
  let item: QQPage.Item
  var width: CGFloat? = nil
  var body: some View {
    NavigationLink {
      QQDestination(item:item)
    } label: {
      let layout = width == nil ? AnyLayout(HStackLayout(spacing:12)) : AnyLayout(VStackLayout(alignment:.leading,spacing:6))
      layout {
        CloudCover(url:item.cover,seed:item.name,side:width ?? 48)
        VStack(alignment:.leading,spacing:3) {
          Text(item.name).foregroundStyle(.primary).lineLimit(2)
          if let subtitle = item.subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
        }
      }.frame(width:width,alignment:.leading)
    }.buttonStyle(.plain).accessibilityIdentifier("qqItem-" + item.name)
  }
}

struct QQProfileLinks: View {
  @Environment(Player.self) private var player
  var body: some View {
    let state = player.qqLibrary
    VStack(spacing:12) {
      link("我喜欢的音乐","heart",.liked,state.favorites.count)
      link("创建的歌单","music.note.list",.created,state.collections[.created]?.count)
      link("收藏的歌单","bookmark",.saved,state.collections[.saved]?.count)
      link("关注的艺人","music.microphone",.singers,state.collections[.singers]?.count)
      link("收藏的专辑","square.stack",.albums,state.collections[.albums]?.count)
      if !state.errors.isDisjoint(with:[.liked,.created,.saved,.albums,.singers]) {
        Button("部分收藏同步失败，轻点重试") { Task { await state.refresh(player.qqCatalog) } }
          .font(.footnote)
      }
    }.padding().background(.quaternary,in:.rect(cornerRadius:20))
      .task(id:ObjectIdentifier(state)) { await state.refresh(player.qqCatalog) }
  }
  private func link(_ name:String,_ icon:String,_ section:QQSection,_ count:Int?) -> some View {
    NavigationLink { QQContents(section:section,title:name) } label: {
      HStack {
        Label(name,systemImage:icon)
        Spacer()
        if player.qqLibrary.loading.contains(section) { ProgressView().controlSize(.small) }
        else if player.qqLibrary.errors.contains(section) { Image(systemName:"exclamationmark.circle").foregroundStyle(.orange) }
        else if let count, player.qqLibrary.collections[section] != nil { Text(String(count)).foregroundStyle(.secondary) }
        Image(systemName:"chevron.right").font(.caption).foregroundStyle(.secondary)
      }.frame(minHeight:36).contentShape(Rectangle())
    }.buttonStyle(.plain)
  }
}

struct QQRecommendations: View {
  let section: QQSection
  @Environment(Player.self) private var player
  @Environment(MusicAccounts.self) private var accounts
  @State private var songs = [Song]()
  @State private var retry = 0
  @State private var failed = false
  @State private var owner: String?
  var body: some View {
    let title = section == .daily ? "今日推荐" : "猜你喜欢"
    let user = accounts.verified[.qq]?.userID
    if let user {
      VStack(alignment:.leading,spacing:12) {
        HStack {
          NavigationLink { QQContents(section:section,title:title) } label: {
            SectionTitle(title:title,arrow:true)
          }.buttonStyle(.plain)
          Spacer()
          if section == .guess { Button("换一批") { retry += 1 }.font(.caption).foregroundStyle(.pink) }
        }.padding(.horizontal,20)
        if owner == user && !songs.isEmpty {
          ScrollView(.horizontal,showsIndicators:false) {
            LazyHStack(alignment:.top,spacing:14) {
              ForEach(songs) { song in
                Button { player.select(song,in:songs,from:title) } label: {
                  VStack(alignment:.leading,spacing:4) {
                    CloudCover(url:song.remote?.artwork,seed:song.title,side:132)
                    Text(song.title).font(.subheadline.weight(.medium))
                    Text(song.artist).font(.caption).foregroundStyle(.secondary)
                  }.lineLimit(1).frame(width:132,alignment:.leading)
                }.buttonStyle(.plain)
              }
            }.padding(.horizontal,20)
          }
        } else if failed {
          Button("推荐暂不可用，轻点重试") { retry += 1 }.padding(.horizontal,20)
        } else { ProgressView().padding(.horizontal,20) }
      }.task(id:"\(user)-\(retry)") {
        let state = player.qqLibrary
        failed = false
        do {
          let page = try await state.load(section,offset:0,catalog:player.qqCatalog)
          guard state === player.qqLibrary, !Task.isCancelled else { return }
          owner = user
          songs = OnlineCatalog.shared.songs(for:page.tracks)
          failed = songs.isEmpty
        } catch { if !Task.isCancelled { failed = true } }
      }
    }
  }
}

extension Player {
  func editQQPlaylist(_ item:QQPage.Item, songs:[Song], adding:Bool, state:QQLibraryState) async throws {
    guard state === qqLibrary, case .playlist(let id) = item.id, let directory = item.directory,
          state.collections[.created]?.contains(where:{ $0.id == item.id && $0.directory == directory }) == true,
          state.playlistWrites.insert(id).inserted else { throw QQCatalog.LibraryIssue.write }
    defer { state.playlistWrites.remove(id) }
    try await qqCatalog.editList(item,songs:songs,adding:adding)
    guard state === qqLibrary else { throw CancellationError() }
    state.invalidatePlaylist(item.id)
  }
}

struct QQPlaylistEditor: View {
  var songs = [Song]()
  @Environment(Player.self) private var player
  @Environment(MusicAccounts.self) private var accounts
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @State private var search = ""
  @State private var busy = false
  @State private var issue: String?
  var body: some View {
    let state = player.qqLibrary
    let lists = state.collections[.created] ?? []
    List {
      Section {
        TextField("歌单名称",text:$name).accessibilityIdentifier("qqListName")
        Button("新建歌单",systemImage:"plus") {
          let title = name
          submit(state) {
            let item = try await player.qqCatalog.createList(title)
            guard state === player.qqLibrary else { throw CancellationError() }
            state.didCreate(item)
            name = ""
            search = ""
            player.show("已创建「" + item.name + "」")
            if songs.isEmpty { dismiss() }
          }
        }.disabled(name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
      } header: { Text("QQ 音乐 · " + (accounts.verified[.qq]?.nickname ?? "")) }
      if busy { ProgressView() }
      if let issue { Text(issue).foregroundStyle(.secondary) }
      if !songs.isEmpty {
        Section("选择歌单，添加 \(songs.count) 首 QQ 音乐歌曲") {
          if lists.count > 5 || !search.isEmpty { TextField("搜索自建歌单",text:$search) }
          if state.loading.contains(.created) { ProgressView() }
          if state.errors.contains(.created) {
            Button("同步失败，轻点重试") { Task { await state.sync(.created,catalog:player.qqCatalog,force:true) } }
          }
          ForEach(lists.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { item in
            Button {
              submit(state) {
                try await player.editQQPlaylist(item,songs:songs,adding:true,state:state)
                player.show("已添加到「" + item.name + "」")
                dismiss()
              }
            } label: {
              HStack {
                CloudCover(url:item.cover,seed:item.name,side:44)
                Text(item.name).foregroundStyle(.primary)
                if item.directory == nil { Text("暂不可编辑").font(.caption) }
              }
            }.disabled(item.directory == nil)
          }
        }
      }
    }.navigationTitle(songs.isEmpty ? "新建 QQ 音乐歌单" : "添加到歌单")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { Button("取消") { dismiss() } }
      .disabled(busy).interactiveDismissDisabled(busy)
      .task { await state.sync(.created,catalog:player.qqCatalog) }
      .onChange(of:ObjectIdentifier(state)) { dismiss() }
  }

  private func submit(_ state:QQLibraryState, action:@escaping @MainActor () async throws -> Void) {
    guard !busy else { return }
    busy = true
    issue = nil
    Task {
      defer { busy = false }
      guard state === player.qqLibrary else { return }
      do { try await action() }
      catch { issue = "QQ 音乐未确认操作，请刷新歌单后再试。" }
    }
  }
}
