import SwiftUI

/// An artist: a full-bleed photo that stretches on pull and drifts on scroll, tinted from the
/// photo, then follow, hot songs, every song, albums, latest release, MVs, similar artists
/// and the full biography.
struct CloudArtistView: View {
  let artist: CloudArtist
  var candidates: [QQPage.Item] = []
  @State private var counterpart: QQSection?
  @State private var extraHot: QQPage?
  @State private var catalogFailed = false
  @State private var catalogRetry = 0
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @State private var info: ArtistInfo?
  @State private var failure: String?
  @State private var tab = Tab.hot
  @State private var showTitle = false
  @State private var tint: Color = .pink
  @State private var attempt = 0
  @Environment(\.accessibilityReduceMotion) private var reduce

  enum Tab: String, CaseIterable { case hot = "热门", songs = "全部歌曲", albums = "专辑", mvs = "MV", about = "简介", similar = "相似艺人" }

  var body: some View {
    GeometryReader { outer in
      let width = outer.size.width
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          header(width: width)
          content.padding(.horizontal, 20).padding(.top, 16)
        }
      }
      .onScrollGeometryChange(for: Bool.self) { scroll in
        scroll.visibleRect.minY > width * 0.92 - 120
      } action: { _, collapsed in
        showTitle = collapsed
      }
      .ignoresSafeArea(edges: .top)
      .background(Color(uiColor: .systemBackground).ignoresSafeArea())
    }
    .navigationTitle(showTitle ? (info?.artist.name ?? artist.name) : "").navigationBarTitleDisplayMode(.inline)
    .toolbarBackground(showTitle ? .automatic : .hidden, for: .navigationBar)
    .environment(\.queueSource, "艺人 · " + artist.name)
    .task(id: catalogRetry) {
      catalogFailed = false
      do {
        var match = ArtistCatalog.match(artist, candidates)
        if match == nil {
          let page = try await QQCatalog().searchPage(artist.name,offset:0,category:"艺人")
          match = ArtistCatalog.match(artist,page.qqItems)
        }
        guard let match, !Task.isCancelled else { return }
        counterpart = match
        let page = try await QQCatalog().detailPage(match,tab:.hot,offset:0)
        try Task.checkCancellation()
        extraHot = page
      } catch { if !Task.isCancelled { catalogFailed = true } }
    }
    .task(id: attempt) {
      failure = nil
      do {
        let value = try await player.cloud.service.artistInfo(artist.id)
        info = value
        if let url = value.artist.cover ?? artist.cover, let image = await OnlineCatalog.image(url, size: 160) {
          withAnimation(reduce ? nil : .smooth) { tint = Color(uiColor: image.dominantColor) }
        }
      } catch { if !Task.isCancelled { failure = StreamDeck.describe(error) } }
    }
  }

  /// Stretches when pulled down, drifts at half speed when scrolled, and fades into the page.
  private func header(width: CGFloat) -> some View {
    let height = width * 0.92
    return GeometryReader { g in
      let y = g.frame(in: .scrollView).minY
      let stretch = max(0, y)
      ZStack(alignment: .bottomLeading) {
        ZStack {
          tint
          if case .singer(let mid) = counterpart,
             let url = URL(string:"https://y.gtimg.cn/music/photo_new/T001R500x500M000\(mid).jpg") {
            RemoteImage(url:url,size:500)
          }
          if let url = info?.artist.cover ?? artist.cover { RemoteImage(url: url, size: 1000) }
        }
        // Clip after parallax so the translated photo cannot spill into the tabs.
        .frame(width: width, height: height + stretch)
        .offset(y: reduce ? 0 : max(0, -y * 0.45))
        .frame(width: width, height: height + stretch, alignment: .bottom)
        .clipped()
        .allowsHitTesting(false)
        LinearGradient(colors: [.clear, Color(uiColor: .systemBackground).opacity(0.75), Color(uiColor: .systemBackground)],
                       startPoint: .top, endPoint: .bottom)
          .frame(height: height * 0.52).allowsHitTesting(false)
        HStack(alignment: .bottom) {
          VStack(alignment: .leading, spacing: 4) {
            Text(info?.artist.name ?? artist.name).font(.system(size: 34, weight: .bold)).lineLimit(2)
              .minimumScaleFactor(0.6)
            if let alias = (info?.artist.alias ?? artist.alias)?.first {
              Text(alias).font(.subheadline).foregroundStyle(.secondary)
            }
            if let a = info?.artist {
              Text([counterpart == nil ? a.musicSize.map { "\($0) 首歌曲" } : nil, counterpart == nil ? a.albumSize.map { "\($0) 张专辑" } : nil, a.mvSize.flatMap { $0 > 0 ? "\($0) 个 MV" : nil }]
                .compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
          }
          Spacer()
          followButton
        }.padding(20)
      }.frame(width: width, height: height, alignment: .bottom)
    }.frame(height: height)
  }

  private var followButton: some View {
    let singer = counterpart.map { QQPage.Item(id:$0,name:artist.name,cover:artist.cover) }
    return ArtistFollowButton(artist:info?.artist ?? artist,singer:singer)
  }

  @ViewBuilder private var content: some View {
    if info != nil || extraHot != nil {
      let hot = info?.hot ?? []
      VStack(alignment: .leading, spacing: 16) {
        ScrollView(.horizontal) {
          HStack {
            ForEach(Tab.allCases.filter { $0 != .similar || cloud.account != nil }, id: \.self) { t in
              Button {
                tab = t
              } label: {
                Text(t.rawValue).font(.subheadline.bold()).padding(.horizontal, 14).frame(height: 32)
                  .foregroundStyle(tab == t ? Color.white : .primary)
                  .background(tab == t ? tint : Layout.panel, in: Capsule())
              }.buttonStyle(.plain).accessibilityIdentifier("artistTab-\(t.rawValue)")
            }
          }
        }.scrollIndicators(.hidden)
        switch tab {
        case .hot:
          ArtistAlbums(artistID:artist.id, known:hot, counterpart:counterpart, latest:true)
          ArtistSongs(cloud:hot, extra:extraHot?.tracks ?? [])
        case .songs: ArtistAllSongs(artistID: artist.id, counterpart:counterpart, initial:extraHot)
        case .albums: ArtistAlbums(artistID:artist.id, known:hot, counterpart:counterpart)
        case .mvs: ArtistMVs(artistID: artist.id)
        case .about: ArtistAbout(artistID:artist.id, brief:info?.artist.briefDesc, counterpart:counterpart)
        case .similar: SimilarArtists(artistID: artist.id)
        }
        if failure != nil || (catalogFailed && (tab == .hot || tab == .songs)) {
          RetryBanner(message:"部分艺人资料未加载") {
            if failure != nil { attempt += 1 }
            if catalogFailed { catalogRetry += 1 }
          }
        }
        if let url = URL(string: "https://music.163.com/artist?id=\(artist.id)") {
          ShareLink(item: url, subject: Text(artist.name)) { Label("分享艺人", systemImage: "square.and.arrow.up") }
            .font(.subheadline).padding(.top, 8)
        }
      }.padding(.bottom, 30)
    } else if let failure {
      ContentUnavailableView {
        Label("加载失败", systemImage: "wifi.exclamationmark")
      } description: { Text(failure) } actions: { Button("重试") { attempt += 1 } }
    } else {
      CatalogLoading(title: "正在读取艺人信息").frame(minHeight: 200)
    }
  }
}

enum ArtistCatalog {
  static func key(_ text:String) -> String {
    text.folding(options:[.widthInsensitive,.caseInsensitive],locale:Locale(identifier:"en_US_POSIX"))
      .filter { !$0.isWhitespace }
  }

  @MainActor static func cloudArtist(_ singer:QQPage.Item, service:CloudService) async throws -> CloudArtist? {
    let page = try await service.searchPage(singer.name,.artists,offset:0)
    let exact = page.artists.filter { key($0.name) == key(singer.name) }
    return exact.count == 1 ? exact.first : nil
  }

  struct Release: Identifiable {
    let cloud: CloudAlbum?
    let qq: QQPage.Item?
    let date: Date?
    var id: String { cloud.map { "cloud-\($0.id)" } ?? String(describing:qq?.id) }
    var name: String { cloud?.name ?? qq?.name ?? "" }
    var cover: URL? { cloud?.cover ?? qq?.cover }
  }

  static func releases(_ albums:[CloudAlbum], _ other:[QQPage.Item]) -> [Release] {
    let dated = other.map { item in
      Release(cloud:nil,qq:item,date:item.subtitle.flatMap { try? Date($0,strategy:.iso8601.year().month().day()) })
    }
    let byName = Dictionary(grouping:dated,by:{ key($0.name) })
    var used = Set<String>()
    var rows = albums.map { album in
      let hits = (byName[key(album.name)] ?? []).filter { row in
        guard !used.contains(row.id), let a = row.date, let b = album.released else { return false }
        return abs(a.timeIntervalSince(b)) <= 86400
      }
      let match = hits.count == 1 ? hits.first : nil
      if let match { used.insert(match.id) }
      return Release(cloud:album,qq:match?.qq,date:album.released)
    }
    rows += dated.filter { !used.contains($0.id) }
    return rows.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
  }

  static func match(_ artist:CloudArtist,_ items:[QQPage.Item]) -> QQSection? {
    for name in [artist.name] + (artist.alias ?? []) where !key(name).isEmpty {
      let hits = Set(items.compactMap { item -> QQSection? in
        guard case .singer(let mid) = item.id, QQCatalog.valid(mid), key(item.name) == key(name) else { return nil }
        return item.id
      })
      if !hits.isEmpty { return hits.count == 1 ? hits.first : nil }
    }
    return nil
  }

  static func merge(_ first:[MusicTrack],_ second:[MusicTrack]) -> [MusicTrack] {
    var tracks = [MusicTrack]()
    for i in 0..<max(first.count,second.count) {
      if i < first.count { tracks.append(first[i]) }
      if i < second.count { tracks.append(second[i]) }
    }
    return tracks
  }
}

struct ArtistSongs: View {
  let cloud:[MusicTrack]
  let extra:[MusicTrack]
  @State private var source:MusicPlatform?
  var body: some View {
    if !extra.isEmpty && !cloud.isEmpty {
      HStack {
        Spacer()
        SourceMenu(source:$source).accessibilityIdentifier("artistSources")
      }
    }
    UnifiedSongs(tracks:ArtistCatalog.merge(cloud,extra),term:nil,hqOnly:false,commit:{},source:$source)
  }
}

private struct ArtistAllSongs: View {
  let artistID: Int64
  let counterpart: QQSection?
  let initial: QQPage?
  @State private var extra = Pager<MusicTrack>()
  @State private var extraRevision = 0
  @State private var loadingExtra = false
  @State private var extraFailed = false
  @Environment(Player.self) private var player
  @State private var newest = false
  @State private var pager = Pager<MusicTrack>()
  @State private var loading = false
  @State private var failure: String?
  @State private var generation = 0
  private var more: Bool { pager.more }
  var body: some View {
    let additional = extra.items.isEmpty && !newest ? (initial?.tracks ?? []) : extra.items
    VStack(alignment: .leading, spacing: 12) {
      Picker("排序", selection: $newest) {
        Text("最热").tag(false)
        Text("最新").tag(true)
      }.pickerStyle(.segmented)
      if !pager.items.isEmpty || !additional.isEmpty {
        ArtistSongs(cloud:pager.items,extra:additional)
      } else if !more && (counterpart == nil || !extra.more) {
        ContentUnavailableView("暂无歌曲", systemImage: "music.note")
      }
      if loading || loadingExtra {
        if pager.items.isEmpty && additional.isEmpty { CatalogLoading(title:"正在读取歌曲") }
        else { ProgressView().frame(maxWidth:.infinity,minHeight:44) }
      } else if failure != nil || extraFailed {
        RetryBanner(message:failure ?? "部分歌曲未加载") {
          if failure != nil { await page() }
          if extraFailed { await extraPage() }
        }
      } else if more || (counterpart != nil && extra.more) {
        Button("加载更多") {
          Task { await page() }
          Task { await extraPage() }
        }.frame(maxWidth:.infinity,minHeight:44)
      }
    }
    .task(id:newest) {
      generation += 1
      failure = nil
      pager = Pager()
      loading = false
      await page()
    }
    .task(id:"\(newest)-\(String(describing:counterpart))-\(initial != nil)") {
      extraRevision += 1
      extra = Pager()
      extraFailed = false
      loadingExtra = false
      if !newest, let initial {
        extra.absorb(initial.tracks,serverHasMore:initial.next != nil,rawCount:initial.next)
      } else { await extraPage() }
    }
  }

  private func extraPage() async {
    guard let counterpart, extra.more, !loadingExtra else { return }
    loadingExtra = true
    let revision = extraRevision
    let order = newest
    let offset = extra.cursor
    do {
      let next = try await QQCatalog().detailPage(counterpart,tab:order ? .latest : .hot,offset:offset)
      guard !Task.isCancelled, revision == extraRevision, order == newest else { return }
      extra.absorb(next.tracks,serverHasMore:next.next != nil,rawCount:next.next.map { $0 - offset })
      extraFailed = false
    } catch {
      guard !Task.isCancelled, revision == extraRevision, order == newest else { return }
      extraFailed = true
    }
    loadingExtra = false
  }
  private func page() async {
    guard !loading, pager.more else { return }
    loading = true
    let ticket = generation
    let (order, offset) = (newest, pager.cursor)
    do {
      let next = try await player.cloud.service.artistSongs(artistID, newest: order, offset: offset)
      guard ticket == generation else { return }
      pager.absorb(next.songs, serverHasMore: next.more)
      failure = nil
    } catch {
      guard ticket == generation else { return }
      failure = StreamDeck.describe(error)
    }
    loading = false
  }
}

struct ArtistAlbums: View {
  let artistID: Int64?
  let known: [MusicTrack]
  let counterpart: QQSection?
  var latest = false
  var preferQQ = false
  @Environment(Player.self) private var player
  @State private var net = Pager<CloudAlbum>()
  @State private var qq = Pager<QQPage.Item>()
  @State private var netFailed = false
  @State private var qqFailed = false
  @State private var loading = false
  @State private var loadingQQ = false
  @State private var attempt = 0
  @State private var qqAttempt = 0
  @State private var completedNet: Int?
  @State private var completedQQ: Int?

  var body: some View {
    let albums = netFailed && net.items.isEmpty ? CloudService.albums(from:known) : net.items
    let rows = ArtistCatalog.releases(albums,qq.items)
    let moreNet = artistID != nil && net.more && !netFailed
    let moreQQ = counterpart != nil && qq.more && !qqFailed
    VStack(alignment:.leading,spacing:12) {
      if latest {
        if let row = rows.first {
          NavigationLink { destination(row) } label: {
            HStack(spacing:12) {
              CloudCover(url:row.cover,seed:row.id,side:64)
              VStack(alignment:.leading,spacing:3) {
                Text("最新发行").font(.caption.bold()).foregroundStyle(.pink)
                Text(row.name).font(.headline).lineLimit(1)
                if let date = row.date { Text(date.formatted(date:.abbreviated,time:.omitted)).font(.caption).foregroundStyle(.secondary) }
              }
              Spacer()
              Image(systemName:"chevron.right").foregroundStyle(.tertiary)
            }.contentShape(Rectangle())
          }.buttonStyle(.plain)
        }
      } else {
        LazyVGrid(columns:[GridItem(.adaptive(minimum:150),alignment:.top)],spacing:18) {
          ForEach(rows) { row in
            NavigationLink { destination(row) } label: {
              VStack(alignment:.leading,spacing:4) {
                CloudCover(url:row.cover,seed:row.id,side:150)
                Text(row.name).font(.caption.bold()).lineLimit(1)
                if let date = row.date { Text(date.formatted(.dateTime.year().month())).font(.caption2).foregroundStyle(.secondary) }
              }.frame(width:150,alignment:.leading)
            }.buttonStyle(.plain).accessibilityIdentifier(row.qq != nil ? "qqItem-" + row.name : "cloudAlbum-\(row.cloud?.id ?? 0)")
          }
        }
        if loading || loadingQQ { ProgressView().frame(maxWidth:.infinity) }
        if moreNet || moreQQ {
          Button("加载更多") {
            if moreNet && !loading { attempt += 1 }
            if moreQQ && !loadingQQ { qqAttempt += 1 }
          }.disabled((!moreNet || loading) && (!moreQQ || loadingQQ)).frame(maxWidth:.infinity)
        }
        if netFailed || qqFailed {
          RetryBanner(message:"部分专辑未加载") {
            if netFailed && !loading { attempt += 1 }
            if qqFailed && !loadingQQ { qqAttempt += 1 }
          }.accessibilityIdentifier("albumsPartial")
        } else if !moreNet && !moreQQ && rows.isEmpty {
          ContentUnavailableView("暂无专辑",systemImage:"square.stack")
        }
      }
    }
    .task(id:"\(artistID ?? 0)-\(attempt)") {
      guard let artistID, net.more, !loading, completedNet != attempt else { return }
      loading = true
      defer { loading = false }
      do {
        let page = try await player.cloud.service.artistAlbums(artistID,offset:net.cursor,limit:latest ? 10 : 50)
        try Task.checkCancellation()
        net.absorb(page.albums,serverHasMore:page.more)
        netFailed = false
      } catch { if !Task.isCancelled { netFailed = true } }
      if !Task.isCancelled { completedNet = attempt }
    }
    .task(id:"\(String(describing:counterpart))-\(qqAttempt)") {
      guard let counterpart, qq.more, !loadingQQ, completedQQ != qqAttempt else { return }
      loadingQQ = true
      defer { loadingQQ = false }
      do {
        let page = try await QQCatalog().detailPage(counterpart,tab:.albums,offset:qq.cursor)
        try Task.checkCancellation()
        qq.absorb(page.items,serverHasMore:page.next != nil,rawCount:page.next.map { $0 - qq.cursor })
        qqFailed = false
      } catch { if !Task.isCancelled { qqFailed = true } }
      if !Task.isCancelled { completedQQ = qqAttempt }
    }
  }

  @ViewBuilder private func destination(_ row:ArtistCatalog.Release) -> some View {
    if let album = row.cloud, !preferQQ || row.qq == nil { CloudAlbumView(album:album, counterpart:row.qq) }
    else if let item = row.qq { QQDestination(item:item) }
  }
}

private struct ArtistMVs: View {
  let artistID: Int64
  @Environment(Player.self) private var player
  var body: some View {
    LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), alignment: .top)], spacing: 16) {
      PagedCatalog(initial: [], fetch: { offset in
        try await player.cloud.service.artistMVs(artistID, offset: offset)
      }) { mv in MVTile(mv: mv) }
    }.frame(minHeight: 200)
  }
}

private struct ArtistAbout: View {
  let artistID: Int64
  let brief: String?
  let counterpart: QQSection?
  @Environment(Player.self) private var player
  var body: some View {
    CloudLoader(load: {
      do {
        let intro = try await player.cloud.service.artistIntro(artistID)
        if !intro.sections.isEmpty || !(intro.brief ?? brief ?? "").isEmpty || counterpart == nil { return intro }
      } catch {
        try Task.checkCancellation()
        if let brief, !brief.isEmpty { return ArtistIntro(brief:brief,sections:[]) }
        if counterpart == nil { throw error }
      }
      guard let counterpart else { return ArtistIntro(brief:brief,sections:[]) }
      let profile = try await QQCatalog().profileInfo(counterpart)
      return ArtistIntro(brief:profile.summary,sections:[])
    }) { intro in
      VStack(alignment: .leading, spacing: 16) {
        if let text = intro.brief ?? brief, !text.isEmpty {
          Text(text).font(.body)
        }
        ForEach(intro.sections.indices, id: \.self) { i in
          VStack(alignment: .leading, spacing: 6) {
            if !intro.sections[i].title.isEmpty { Text(intro.sections[i].title).font(.headline) }
            Text(intro.sections[i].text).font(.callout).foregroundStyle(.secondary)
          }
        }
        if (intro.brief ?? brief ?? "").isEmpty && intro.sections.isEmpty {
          ContentUnavailableView("暂无简介", systemImage: "text.alignleft")
        }
      }.textSelection(.enabled)
    }.frame(minHeight: 120)
  }
}

private struct SimilarArtists: View {
  let artistID: Int64
  @Environment(Player.self) private var player
  var body: some View {
    CloudLoader(load: { try await player.cloud.service.similarArtists(artistID) }) { artists in
      if artists.isEmpty {
        ContentUnavailableView("暂无相似艺人", systemImage: "person.2")
      } else {
        VStack { ForEach(artists) { ArtistRow(artist: $0) } }
      }
    }.frame(minHeight: 120)
  }
}

struct ArtistFollowButton: View {
  let artist: CloudArtist?
  let singer: QQPage.Item?
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @Environment(MusicAccounts.self) private var accounts
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.openURL) private var openURL
  @State private var refusedOwner: String?
  @State private var refreshOwner: String?
  @State private var choose = false
  @State private var login: MusicPlatform?
  @State private var errorText: String?

  private var hasCloud: Bool { artist != nil && cloud.account != nil }
  private var hasQQ: Bool { singer != nil && accounts.verified[.qq] != nil }
  private var netOn: Bool {
    guard hasCloud, let artist else { return false }
    return cloud.collections.isFollowing(artist.id)
  }
  private var qqOn: Bool? {
    guard hasQQ, let singer else { return nil }
    return player.qqLibrary.follows(singer.id)
  }
  private var busy: Bool {
    if let artist, cloud.collections.pendingArtists.contains(artist.id) { return true }
    if let singer, player.qqLibrary.pendingSingers.contains(singer.id) { return true }
    return false
  }

  var body: some View {
    let following = netOn || qqOn == true
    Button {
      if hasCloud && !hasQQ { changeCloud() }
      else if hasQQ && !hasCloud { changeQQ() }
      else { choose = true }
    } label: {
      Label(busy ? "同步中" : following ? "已关注" : "关注",systemImage:following ? "checkmark" : "plus")
        .font(.subheadline.bold()).padding(.horizontal,14).frame(height:36)
    }.buttonStyle(.glass).disabled(busy).accessibilityIdentifier("followArtist")
      .confirmationDialog(hasCloud || hasQQ ? "选择关注账号" : "登录后关注艺人",isPresented:$choose,titleVisibility:.visible) {
        if artist != nil {
          Button(hasCloud ? (netOn ? "取消关注 · 网易云音乐" : "关注 · 网易云音乐") : "登录网易云音乐") {
            if hasCloud { changeCloud() } else { login = .cloud }
          }
        }
        if singer != nil {
          Button(hasQQ ? (qqOn == true ? "取消关注 · QQ 音乐" : "关注 · QQ 音乐") : "登录 QQ 音乐") {
            if hasQQ { changeQQ() } else { login = .qq }
          }
        }
        Button("取消",role:.cancel) {}
      }
      .sheet(item:$login) { platform in
        if platform == .qq { QQAccountSheet() }
        else { NavigationStack { CloudLogin { login = nil } } }
      }
      .alert(refusedOwner == nil ? "关注状态未确认" : "网易云未接受操作",
             isPresented:Binding(get:{errorText != nil},set:{ if !$0 { errorText = nil } })) {
        if let owner = refusedOwner, owner == cloud.account?.userID, let artist,
           let url = URL(string:"https://music.163.com/artist?id=\(artist.id)") {
          Button("打开网易云歌手页") {
            refreshOwner = owner
            openURL(url) { opened in
              if !opened { refreshOwner = nil }
            }
          }
        }
        Button("好",role:.cancel) { errorText = nil }
      } message: { Text(errorText ?? "") }
      .onChange(of:scenePhase) { _, phase in
        guard phase == .active, let owner = refreshOwner else { return }
        refreshOwner = nil
        Task {
          guard cloud.account?.userID == owner else { return }
          await cloud.collections.load(.artist,from:cloud.service,force:true)
        }
      }
      .onChange(of:cloud.account?.userID) {
        refusedOwner = nil
        refreshOwner = nil
        errorText = nil
      }
      .task(id:hasCloud ? cloud.account?.userID : nil) {
        guard hasCloud else { return }
        await cloud.collections.load(.artist,from:cloud.service)
      }
      .task(id:singer?.id) { await readQQ() }
      .onChange(of:ObjectIdentifier(player.qqLibrary)) { Task { await readQQ() } }
  }

  private func readQQ() async {
    guard hasQQ, let singer else { return }
    try? await player.qqLibrary.readSinger(singer,catalog:player.qqCatalog)
  }

  private func changeCloud() {
    guard let artist, let owner = cloud.account?.userID else { return }
    let on = !netOn
    Task {
      guard cloud.account?.userID == owner, !busy else { return }
      if !cloud.collections.loaded.contains(.artist) {
        await cloud.collections.load(.artist,from:cloud.service)
        guard cloud.account?.userID == owner, !busy else { return }
        guard cloud.collections.loaded.contains(.artist) else {
          refusedOwner = nil
          errorText = cloud.collections.failures[.artist] ?? "正在同步关注列表，请稍后再试。"
          return
        }
      }
      guard netOn != on else { return }
      var refused = false
      let ok = await cloud.collections.toggle(.artist,artist.id,to:on,send:{
        do { try await cloud.service.followArtist(artist.id,on,userID:owner) }
        catch {
          refused = PlaybackErrors.classify(error).0 == .refused
          throw error
        }
      },artist:artist)
      if !ok && cloud.account?.userID == owner {
        refusedOwner = refused ? owner : nil
        errorText = cloud.collections.problem
      }
    }
  }

  private func changeQQ() {
    guard let singer else { return }
    refusedOwner = nil
    let state = player.qqLibrary
    let before = qqOn
    Task {
      guard state === player.qqLibrary, !busy else { return }
      do {
        if before == nil {
          try await state.readSinger(singer,catalog:player.qqCatalog)
          // Unknown state was displayed as "关注". Never undo an existing follow.
          guard state.follows(singer.id) == false else { return }
        }
        guard state === player.qqLibrary else { return }
        try await state.setSinger(singer,on:before != true,catalog:player.qqCatalog)
      } catch {
        guard state === player.qqLibrary, !(error is CancellationError) else { return }
        if case QQCatalog.Failure.rejected(let code) = error { errorText = "QQ 音乐未接受操作（\(code)）" }
        else if case QQCatalog.Failure.http(let code) = error { errorText = "QQ 音乐服务器返回 HTTP \(code)" }
        else if PlaybackErrors.classify(error).0 == .network { errorText = PlaybackErrors.message(error) }
        else { errorText = "未能核实 QQ 音乐的关注状态，请刷新关注列表后再试。" }
      }
    }
  }
}
