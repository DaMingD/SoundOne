import SwiftUI

extension QQPage.Item {
  static func artist(_ mid: String, _ name: String) -> Self {
    .init(id:.singer(mid), name:name, cover:URL(string:"https://y.gtimg.cn/music/photo_new/T001R300x300M000\(mid).jpg"))
  }

  static func album(_ mid: String, _ name: String, date: String? = nil) -> Self {
    .init(id:.album(mid), name:name, cover:URL(string:"https://y.gtimg.cn/music/photo_new/T002R500x500M000\(mid).jpg"), subtitle:date)
  }
}

struct QQTrackLinks: View {
  let track: MusicTrack?
  let open: (QQPage.Item) -> Void
  @ViewBuilder var body: some View {
    if let track, track.id.platform == .qq {
      let artists = (track.artists ?? []).compactMap { artist in
        artist.qqMID.map { QQPage.Item.artist($0,artist.name) }
      }
      if let first = artists.first, artists.count == 1 {
        Button("前往艺人 · " + first.name, systemImage:"music.microphone") { open(first) }
      } else if !artists.isEmpty {
        Menu("前往艺人",systemImage:"music.microphone") {
          ForEach(artists) { item in Button(item.name) { open(item) } }
        }
      }
      if artists.isEmpty || track.qqAlbumMID == nil {
        Button("查找艺人和专辑",systemImage:"magnifyingglass") {
          open(.init(id:.songDetails(track.id),name:track.title))
        }
      }
      if let mid = track.qqAlbumMID {
        Button("前往专辑",systemImage:"square.stack") { open(.album(mid,track.album ?? "专辑")) }
      }
    }
  }
}

struct QQDestination: View {
  let item: QQPage.Item
  var body: some View {
    switch item.id {
    case .playlist(let id): QQPlaylistView(item:item,tid:id)
    case .songDetails(let id): QQRelatedRecordings(id:id)
    case .album, .singer: QQDetailView(item:item).id(item.id)
    default: QQContents(section:item.id,title:item.name)
    }
  }
}

struct QQProfileInfo {
  var facts = [String]()
  var summary = ""
  var artists = [QQPage.Item]()

  static func parse(_ section: QQSection, _ body: [String:Any]) throws -> Self {
    func value(_ row: [String:Any], _ key: String) -> String? {
      guard let text = row[key] as? String else { return nil }
      let result = text.trimmingCharacters(in:.whitespacesAndNewlines)
      return result.isEmpty ? nil : result
    }
    switch section {
    case .singer(let mid):
      guard let rows = body["singer_list"] as? [[String:Any]],
            let row = rows.first(where:{ ($0["basic_info"] as? [String:Any])?["singer_mid"] as? String == mid })
      else { throw QQCatalog.Failure.malformed }
      let extra = row["ex_info"] as? [String:Any] ?? [:]
      return Self(facts:["foreign_name","area"].compactMap { value(extra,$0) },summary:value(extra,"desc") ?? "")
    case .album(let mid):
      guard let info = body["basicInfo"] as? [String:Any], info["albumMid"] as? String == mid else {
        throw QQCatalog.Failure.malformed
      }
      let company = body["company"] as? [String:Any] ?? [:]
      let rows = (body["singer"] as? [String:Any])?["singerList"] as? [[String:Any]] ?? []
      var seen = Set<String>()
      let people = rows.compactMap { row -> QQPage.Item? in
        guard let mid = value(row,"mid"), QQCatalog.valid(mid), seen.insert(mid).inserted,
              let name = value(row,"name") else { return nil }
        return .artist(mid,name)
      }
      let facts = ["publishDate","albumType","language","genreNew"].compactMap { value(info,$0) }
      return Self(facts:facts + [value(company,"name")].compactMap { $0 },
                  summary:value(info,"desc") ?? value(info,"recText") ?? "",artists:people)
    default: throw ServiceError.wrongSource
    }
  }
}

enum QQDetailTab: String, CaseIterable {
  case hot = "热门", latest = "最新", albums = "专辑"
}

extension QQCatalog {
  func profileInfo(_ section: QQSection) async throws -> QQProfileInfo {
    let data: [String:Any]
    switch section {
    case .singer(let mid) where Self.valid(mid):
      data = try await publicDetail("music.musichallSinger.SingerInfoInter","GetSingerDetail",
                                    ["singer_mids":[mid],"ex_singer":1,"pic":1])
    case .album(let mid) where Self.valid(mid):
      data = try await publicDetail("music.musichallAlbum.AlbumInfoServer","GetAlbumDetail",["albumMId":mid])
    default: throw ServiceError.wrongSource
    }
    return try QQProfileInfo.parse(section,data)
  }

  func detailPage(_ section: QQSection, tab: QQDetailTab, offset: Int) async throws -> QQPage {
    if case .album(let mid) = section {
      guard Self.valid(mid), offset == 0 else { throw Failure.malformed }
      return try await Self.completeAlbum { begin in
        let data = try await publicDetail("music.musichallAlbum.AlbumSongList","GetAlbumSongList",
                                          ["albumMid":mid,"begin":begin,"num":30])
        guard data["albumMid"] as? String == mid else { throw Failure.malformed }
        return try Self.libraryPage(section,data,offset:begin,size:30)
      }
    }
    let size = 30
    let body: [String:Any]
    switch section {
    case .singer(let mid) where Self.valid(mid):
      let albums = tab == .albums
      body = try await publicDetail(albums ? "music.musichallAlbum.AlbumListServer" : "musichall.song_list_server",
                                    albums ? "GetAlbumList" : "GetSingerSongList",
                                    ["singerMid":mid,"order":tab == .hot ? 1 : 0,"number":size,"begin":offset])
      guard body["singerMid"] as? String == mid else { throw Failure.malformed }
      if albums {
        let rows = body["albumList"] as? [[String:Any]] ?? []
        let total = body["total"] as? Int
        var seen = Set<String>()
        let items = rows.compactMap { row -> QQPage.Item? in
          guard let id = row["albumMid"] as? String, Self.valid(id), seen.insert(id).inserted,
                let name = row["albumName"] as? String, !name.isEmpty else { return nil }
          return .album(id,name,date:row["publishDate"] as? String)
        }
        guard !items.isEmpty || (rows.isEmpty && total.map { $0 <= offset } == true) else { throw Failure.malformed }
        let end = offset + rows.count
        return QQPage(items:items,next:(total.map { end < $0 } ?? (rows.count == size)) ? end : nil)
      }
    default: throw ServiceError.wrongSource
    }
    return try Self.libraryPage(section,body,offset:offset,size:size)
  }

  // The catalog can return tracks out of sequence even within a single disc.
  static func completeAlbum(fetch: (Int) async throws -> QQPage) async throws -> QQPage {
    var offset = 0
    var tracks = [MusicTrack]()
    var seen = Set<TrackID>()
    while true {
      try Task.checkCancellation()
      let page = try await fetch(offset)
      let fresh = page.tracks.filter { seen.insert($0.id).inserted }
      tracks += fresh
      guard let next = page.next else { break }
      guard next > offset, !fresh.isEmpty else { throw Failure.malformed }
      offset = next
    }
    return QQPage(tracks:AlbumDisc.ordered(tracks))
  }
}

private struct QQDetailView: View {
  let item: QQPage.Item
  @Environment(Player.self) private var player
  @State private var artist: CloudArtist?
  @State private var extra = [MusicTrack]()
  @State private var netSongs = Pager<MusicTrack>()
  @State private var netFailed = false
  @State private var netLoading = false
  @State private var info: QQProfileInfo?
  @State private var infoFailed = false
  @State private var infoRetry = 0
  @State private var expanded = false
  @State private var tab = QQDetailTab.hot
  @State private var songs = [Song]()
  @State private var next: Int?
  @State private var loading = true
  @State private var failed = false
  @State private var retry = 0
  @State private var finishedRequest: String?
  private var request: String { "\(tab.rawValue)-\(retry)" }
  private var isAlbum: Bool { if case .album = item.id { return true }; return false }

  var body: some View {
    ScrollView {
      LazyVStack(alignment:.leading,spacing:18) {
        header
        if !isAlbum {
          Picker("作品分类",selection:$tab) {
            ForEach(QQDetailTab.allCases,id:\.self) { Text($0.rawValue).tag($0) }
          }.pickerStyle(.segmented).accessibilityIdentifier("qqArtistTabs")
        }
        if tab == .albums {
          ArtistAlbums(artistID:artist?.id,known:[],counterpart:item.id,preferQQ:true)
        } else {
          let primary = songs.compactMap(\.remote)
          if isAlbum && !primary.isEmpty {
            UnifiedSongs(tracks:primary + extra,term:nil,hqOnly:false,commit:{},source:.constant(nil),albumOrder:primary)
          } else if !isAlbum && (!primary.isEmpty || !netSongs.items.isEmpty) {
            ArtistSongs(cloud:netSongs.items,extra:primary)
          }
          if loading || netLoading {
            if songs.isEmpty && netSongs.items.isEmpty { CatalogLoading(title:"正在读取歌曲") }
            else { ProgressView().frame(maxWidth:.infinity,minHeight:44) }
          } else if failed || netFailed {
            RetryBanner(message:"部分歌曲未加载") { retry += 1 }
          } else if next != nil || (!isAlbum && artist != nil && netSongs.more) {
            Button("加载更多") { retry += 1 }.frame(maxWidth:.infinity,minHeight:44)
          } else if songs.isEmpty && netSongs.items.isEmpty {
            ContentUnavailableView("暂无歌曲",systemImage:"music.note")
          }
        }
      }.padding(20)
    }
    .navigationTitle(isAlbum ? "专辑" : "艺人").navigationBarTitleDisplayMode(.inline)
    .environment(\.queueSource,item.name)
    .task(id:item.id) {
      guard !isAlbum else { return }
      let match = try? await ArtistCatalog.cloudArtist(item,service:player.cloud.service)
      if !Task.isCancelled { artist = match }
    }
    .task(id:isAlbum ? songs.first?.id : nil) {
      guard isAlbum, !songs.isEmpty else { return }
      let matches = try? await AlbumFusion.cloudTracks(item.name,tracks:songs.compactMap(\.remote),service:player.cloud.service)
      if !Task.isCancelled { extra = matches ?? [] }
    }
    .task(id:infoRetry) {
      infoFailed = false
      do { info = try await QQCatalog().profileInfo(item.id) }
      catch { if !Task.isCancelled { infoFailed = true } }
    }
    .onChange(of:tab) {
      finishedRequest = nil
      songs = []
      next = nil
      failed = false
      loading = true
      netSongs = Pager()
      netLoading = false
      netFailed = false
    }
    .task(id:request) {
      guard tab != .albums, finishedRequest != request, next != nil || songs.isEmpty || failed else { return }
      await load()
    }
    .task(id:request + "-\(artist?.id ?? 0)") {
      guard let artist, tab != .albums, netSongs.more else { return }
      let selected = tab
      netLoading = true
      do {
        let page = try await player.cloud.service.artistSongs(artist.id,newest:selected == .latest,offset:netSongs.cursor)
        guard !Task.isCancelled, selected == tab else { return }
        netSongs.absorb(page.songs,serverHasMore:page.more)
        netFailed = false
      } catch {
        guard !Task.isCancelled, selected == tab else { return }
        netFailed = true
      }
      netLoading = false
    }
  }

  private var header: some View {
    VStack(spacing:10) {
      CloudCover(url:item.cover,seed:item.name,side:isAlbum ? 202 : 136)
        .clipShape(.rect(cornerRadius:isAlbum ? 26 : 68))
        .shadow(color:.black.opacity(0.14),radius:12,y:6)
      Text(item.name).font(.title2.bold()).multilineTextAlignment(.center).textSelection(.enabled)
      if !isAlbum { ArtistFollowButton(artist:artist,singer:item) }
      if let info {
        ForEach(info.artists) { artist in
          NavigationLink { QQDestination(item:artist) } label: {
            HStack { Text(artist.name); Image(systemName:"chevron.right").font(.caption) }
          }.foregroundStyle(.pink).accessibilityIdentifier("qqAlbumArtist")
        }
        if !info.facts.isEmpty {
          Text(info.facts.joined(separator:" · ")).font(.subheadline).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        if !info.summary.isEmpty {
          Button {
            withAnimation { expanded.toggle() }
          } label: {
            VStack(alignment:.leading,spacing:6) {
              Text(expanded ? info.summary : info.summary.split(whereSeparator:\.isNewline).joined(separator:" ")).font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.leading).lineLimit(expanded ? nil : 3)
              Text(expanded ? "收起" : "展开简介").font(.caption.bold()).foregroundStyle(.pink)
            }.frame(maxWidth:.infinity,alignment:.leading)
          }.buttonStyle(.plain)
        }
      } else if infoFailed { Button("重新加载简介") { infoRetry += 1 } }
      if isAlbum, !songs.isEmpty {
        let duration = songs.reduce(0) { $0 + ($1.remote?.durationMS ?? 0) } / 60000
        Text((next == nil ? "共 " : "已加载 ") + "\(songs.count) 首" + (duration > 0 ? " · \(duration) 分钟" : ""))
          .font(.caption).foregroundStyle(.secondary)
      }
    }.frame(maxWidth:.infinity)
  }

  private func load() async {
    let selected = tab
    let offset = next ?? 0
    loading = true
    failed = false
    do {
      let page = try await QQCatalog().detailPage(item.id,tab:selected,offset:offset)
      guard selected == tab, !Task.isCancelled else { return }
      let known = Set(songs.map(\.id))
      let more = OnlineCatalog.shared.songs(for:page.tracks).filter { !known.contains($0.id) }
      if page.next != nil && more.isEmpty { throw QQCatalog.Failure.malformed }
      finishedRequest = request
      songs += more
      next = page.next
      if isAlbum, next == nil, player.qqLibrary.indexSources.contains(where:{ $0.id == item.id }) {
        player.qqLibrary.indexed[item.id] = songs
      }
    } catch {
      guard !Task.isCancelled, selected == tab else { return }
      failed = true
    }
    loading = false
  }
}

private struct QQRelatedRecordings: View {
  let id: TrackID
  @State private var items = [QQPage.Item]()
  @State private var retry = 0
  @State private var failed = false
  @State private var loading = true

  var body: some View {
    List {
      if loading { ProgressView("正在查询歌曲资料") }
      else if failed { Button("重新加载") { retry += 1 } }
      else if items.isEmpty { Text("暂无关联资料") }
      else { ForEach(items) { item in QQItemLink(item:item) } }
    }.navigationTitle("艺人和专辑")
      .task(id:retry) {
        loading = true
        failed = false
        do {
          let full = try await QQCatalog().detail(id)
          try Task.checkCancellation()
          _ = OnlineCatalog.shared.song(for:full)
          items = (full.artists ?? []).compactMap { artist in
            artist.qqMID.map { QQPage.Item.artist($0,artist.name) }
          }
          if let mid = full.qqAlbumMID { items.append(.album(mid,full.album ?? "专辑")) }
        } catch { if !Task.isCancelled { failed = true } }
        loading = false
      }
  }
}

struct QQPlaylistInfo {
  let title: String
  let cover: URL?
  let author: String?
  let description: String
  let total: Int?
  let listens: Int?
  let tags: [String]

  init(tid:Int, body:[String:Any]) throws {
    guard let row = body["dirinfo"] as? [String:Any],
          (row["id"] as? Int ?? Int(row["id"] as? String ?? "")) == tid,
          let title = row["title"] as? String, !title.isEmpty else { throw QQCatalog.Failure.malformed }
    self.title = title
    cover = (row["picurl"] as? String).flatMap { URL(string:$0) }
    let nick = (row["creator"] as? [String:Any])?["nick"] as? String
    author = [nick,row["host_nick"] as? String].compactMap { $0?.trimmingCharacters(in:.whitespacesAndNewlines) }
      .first { !$0.isEmpty }
    description = (row["desc"] as? String ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
    total = body["total_song_num"] as? Int ?? row["songnum"] as? Int
    listens = row["listennum"] as? Int
    tags = (row["vec_tagname"] as? [String] ?? []).filter { !$0.isEmpty }
  }

  static func confirmed(_ body:[String:Any],tid:Int) -> Bool {
    guard body["result"] as? Int == 0 else { return false }
    guard let failed = body["v_failedPlaylistId"] else { return true }
    guard let ids = failed as? [Any] else { return false }
    return !ids.contains { String(describing:$0) == String(tid) }
  }
}

extension QQCatalog {
  @MainActor func playlist(_ tid:Int, offset:Int) async throws -> (QQPlaylistInfo?,QQPage) {
    guard tid > 0, offset >= 0 else { throw Failure.malformed }
    let fields: [String:Any] = ["disstid":tid,"dirid":0,"tag":true,"userinfo":true,
                              "song_begin":offset,"song_num":30,"orderlist":true]
    let body: [String:Any]
    if let account = login?() {
      body = try await rpc("music.srfDissInfo.DissInfo","CgiGetDiss",fields,account:account)
    } else {
      body = try await publicDetail("music.srfDissInfo.DissInfo","CgiGetDiss",fields)
    }
    let page = try Self.libraryPage(.playlist(tid),body,offset:offset,size:30)
    let info = offset == 0 || body["dirinfo"] != nil ? try QQPlaylistInfo(tid:tid,body:body) : nil
    return (info,page)
  }

  @MainActor func savePlaylist(_ tid:Int, saved:Bool) async throws {
    guard let account = login?(), let owner = account.encryptedUser, !owner.isEmpty,tid > 0 else {
      throw LibraryIssue.identity
    }
    let body = try await rpc("music.musicasset.PlaylistFavWrite",saved ? "FavPlaylist" : "CancelFavPlaylist",
                             ["uin":owner,"v_playlistId":[tid]],account:account)
    guard QQPlaylistInfo.confirmed(body,tid:tid) else { throw LibraryIssue.write }
  }
}

private struct QQPlaylistView: View {
  let item: QQPage.Item
  let tid: Int
  @Environment(Player.self) private var player
  @Environment(MusicAccounts.self) private var accounts
  @State private var info: QQPlaylistInfo?
  @State private var songs = [Song]()
  @State private var next: Int?
  @State private var expanded = false
  @State private var login = false
  @State private var loading = true
  @State private var error: String?
  @State private var notice: String?
  @State private var confirm = false
  @State private var adding = false
  @State private var removal: Song?
  @State private var request = UUID()
  @State private var owner: String?
  private var user: String? { accounts.verified[.qq]?.userID }
  private var saved: Bool { player.qqLibrary.collections[.saved]?.contains { $0.id == item.id } == true }
  private var name: String { info?.title ?? item.name }

  var body: some View {
    ScrollView {
      LazyVStack(alignment:.leading,spacing:16) {
        if owner == user {
          header
          HStack {
            NavigationLink {
              QQSongComments(playlist:tid).navigationTitle("歌单评论").navigationBarTitleDisplayMode(.inline)
            } label: { Label("评论",systemImage:"text.bubble") }.accessibilityIdentifier("qqPlaylistComments")
            Spacer()
            if user != nil { favoriteButton }
          }.buttonStyle(.bordered).tint(.pink)
          if let notice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
          if !songs.isEmpty {
            if user != nil {
              PlayAllBar(songs:songs,playTitle:next == nil ? "播放全部" : "播放已加载")
              Menu("歌曲操作",systemImage:"ellipsis.circle") {
                Button(next == nil ? "添加到歌单" : "添加已加载的歌曲到歌单") { adding = true }
                Button("加入队列") { player.enqueue(songs) }
                DownloadMenuItem(songs:songs)
              }
            }
            let own = player.qqLibrary.collections[.created]?.first { $0.id == item.id && $0.directory != nil }
            ForEach(songs) { song in
              HStack {
                SongRow(song:song,queue:songs,loginAction:user == nil ? { login = true } : nil)
                if own != nil {
                  Button("从歌单移除",systemImage:"minus.circle") { removal = song }
                    .labelStyle(.iconOnly).foregroundStyle(.secondary).frame(width:44,height:44)
                    .disabled(loading || player.qqLibrary.playlistWrites.contains(tid))
                }
              }
            }
          }
          if loading {
            if songs.isEmpty { CatalogLoading(title:"正在读取歌单") }
            else { ProgressView().frame(maxWidth:.infinity,minHeight:44) }
          } else if let error {
            RetryBanner(message:error) { await load(offset:next ?? 0) }
          } else if let next {
            HStack {
              Button("加载更多") { Task { await load(offset:next) } }
              Spacer()
              Button("加载全部曲目") { Task { await load(offset:next,all:true) } }
            }.frame(minHeight:44)
          } else if songs.isEmpty { ContentUnavailableView("暂无歌曲",systemImage:"music.note.list") }
        }
      }.padding(20)
    }.navigationTitle("歌单").navigationBarTitleDisplayMode(.inline)
      .environment(\.queueSource,name)
      .sheet(isPresented:$login) { QQAccountSheet() }
      .sheet(isPresented:$adding) { NavigationStack { AddToPlaylist(songs:songs) } }
    .confirmationDialog("从歌单移除《" + (removal?.title ?? "") + "》？",isPresented:Binding(
        get:{ removal != nil },set:{ if !$0 { removal = nil } }),titleVisibility:.visible,presenting:removal) { song in
          Button("从歌单移除",role:.destructive) {
            let state = player.qqLibrary
            guard owner == user, let own = state.collections[.created]?.first(where:{ $0.id == item.id }) else { return }
            Task {
              do { try await player.editQQPlaylist(own,songs:[song],adding:false,state:state) }
              catch { if state === player.qqLibrary { notice = "未确认移除，请刷新后重试。" } }
            }
          }
        }
      .task(id:player.qqLibrary.playlistVersions[item.id]) {
        if player.qqLibrary.playlistVersions[item.id] != nil && owner == user && info != nil { await load(offset:0) }
      }
      .confirmationDialog("取消收藏这张歌单？",isPresented:$confirm,titleVisibility:.visible) {
        Button("取消收藏",role:.destructive) { update(false) }
      }
      .task(id:user) {
        if owner != user { info = nil; songs = []; next = nil; owner = user; notice = nil; confirm = false; removal = nil }
        if info == nil { await load(offset:0) }
      }
      .task(id:ObjectIdentifier(player.qqLibrary)) {
        let state = player.qqLibrary
        await state.sync(.created,catalog:player.qqCatalog)
        await state.sync(.saved,catalog:player.qqCatalog)
      }
      .refreshable { await load(offset:0) }
      .onDisappear { request = UUID(); loading = false }
  }

  private var header: some View {
    VStack(alignment:.leading,spacing:12) {
      HStack(alignment:.center,spacing:16) {
        CloudCover(url:info?.cover ?? item.cover,seed:name,side:126)
        VStack(alignment:.leading,spacing:8) {
          Text(name).font(.headline).lineLimit(4)
          if let author = info?.author { Text(author).font(.subheadline).lineLimit(1) }
          if let total = info?.total { Text("\(total) 首").font(.caption).foregroundStyle(.secondary) }
          if let count = info?.listens,count > 0 {
            Label(count.formatted(.number.notation(.compactName)) + " 次播放",systemImage:"play.fill").font(.caption)
          }
        }
      }
      if let info {
        if !info.tags.isEmpty { Text(info.tags.prefix(4).joined(separator:" · ")).font(.caption).foregroundStyle(.pink) }
        if !info.description.isEmpty {
          Button { expanded.toggle() } label: {
            Text(info.description).font(.subheadline).foregroundStyle(.secondary)
              .multilineTextAlignment(.leading).lineLimit(expanded ? nil : 3)
          }.buttonStyle(.plain).accessibilityHint("展开或收起简介")
        }
      }
    }
  }

  @ViewBuilder private var favoriteButton: some View {
    let state = player.qqLibrary
    if state.collections[.created]?.contains(where:{ $0.id == item.id }) == true {
      Text("我的歌单").font(.caption)
    } else if state.loading.contains(.saved) || state.loading.contains(.created) || state.playlistWrites.contains(tid) {
      ProgressView()
    } else if state.collections[.saved] == nil || state.collections[.created] == nil {
      Button("同步收藏") { Task { await state.refresh(player.qqCatalog) } }
    } else {
      Button(saved ? "已收藏" : "收藏",systemImage:saved ? "bookmark.fill" : "bookmark") {
        if saved { confirm = true } else { update(true) }
      }
    }
  }

  private func update(_ desired:Bool) {
    let state = player.qqLibrary
    guard owner == user,user != nil,desired != saved,state.playlistWrites.insert(tid).inserted else { return }
    notice = nil
    Task {
      defer { state.playlistWrites.remove(tid) }
      guard state === player.qqLibrary else { return }
      do {
        try await player.qqCatalog.savePlaylist(tid,saved:desired)
        guard state === player.qqLibrary else { return }
        state.applyPlaylist(item,saved:desired)
      } catch {
        if state === player.qqLibrary { notice = "QQ 音乐未确认收藏操作，请稍后重试。" }
      }
    }
  }

  private func load(offset:Int,all:Bool = false) async {
    let token = UUID()
    request = token
    loading = true
    error = nil
    defer { if request == token { loading = false } }
    let library = player.qqLibrary
    let version = library.playlistVersions[item.id]
    var start = offset
    var known = start == 0 ? Set<Int>() : Set(songs.map(\.id))
    do {
      repeat {
        guard request == token,owner == user else { return }
        let (detail,page) = try await player.qqCatalog.playlist(tid,offset:start)
        guard library === player.qqLibrary, version == library.playlistVersions[item.id],
              request == token,!Task.isCancelled,owner == user else { return }
        let fresh = OnlineCatalog.shared.songs(for:page.tracks).filter { known.insert($0.id).inserted }
        if let more = page.next, more <= start || fresh.isEmpty { throw QQCatalog.Failure.malformed }
        if start == 0 { info = detail; songs = [] }
        songs += fresh
        next = page.next
        guard let more = next else {
          if player.qqLibrary.indexSources.contains(where:{ $0.id == item.id }) {
            player.qqLibrary.indexed[item.id] = songs
            player.qqLibrary.errors.remove(item.id)
          }
          break
        }
        start = more
      } while all
    } catch is CancellationError {
    } catch {
      if request == token { self.error = (error as? QQCatalog.LibraryIssue)?.errorDescription ?? "无法加载歌单，请稍后重试。" }
    }
  }
}
