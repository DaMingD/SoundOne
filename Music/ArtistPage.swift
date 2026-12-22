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
              Text([counterpart == nil ? a.musicSize.map { "\($0) 首歌曲" } : nil, a.albumSize.map { "\($0) 张专辑" }, a.mvSize.flatMap { $0 > 0 ? "\($0) 个 MV" : nil }]
                .compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
          }
          Spacer()
          followButton
        }.padding(20)
      }.frame(width: width, height: height, alignment: .bottom)
    }.frame(height: height)
  }

  @ViewBuilder private var followButton: some View {
    if cloud.account != nil {
      let following = cloud.collections.isFollowing(artist.id, fallback: info?.followed ?? false)
      Button {
        let target = info?.artist ?? artist
        Task {
          await cloud.collections.toggle(.artist, artist.id, to: !following, send: { [service = cloud.service] in
            try await service.followArtist(artist.id, !following)
          }, artist: target)
        }
      } label: {
        Label(following ? "已关注" : "关注", systemImage: following ? "checkmark" : "plus")
          .font(.subheadline.bold()).padding(.horizontal, 14).frame(height: 36)
      }.buttonStyle(.glass).accessibilityIdentifier("followArtist")
    }
  }

  @ViewBuilder private var content: some View {
    if let info {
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
          LatestRelease(artistID: artist.id, known: info.hot)
          ArtistSongs(cloud:info.hot, extra:extraHot?.tracks ?? [])
        case .songs: ArtistAllSongs(artistID: artist.id, counterpart:counterpart, initial:extraHot)
        case .albums: ArtistAlbums(artistID: artist.id, known: info.hot)
        case .mvs: ArtistMVs(artistID: artist.id)
        case .about: ArtistAbout(artistID: artist.id, brief: info.artist.briefDesc)
        case .similar: SimilarArtists(artistID: artist.id)
        }
        if catalogFailed && (tab == .hot || tab == .songs) {
          Button("部分歌曲加载失败，轻点重试") { catalogRetry += 1 }.font(.footnote)
        }
        if let url = URL(string: "https://music.163.com/artist?id=\(artist.id)") {
          ShareLink(item: url, subject: Text(artist.name)) { Label("分享艺人", systemImage: "square.and.arrow.up") }
            .font(.subheadline).padding(.top, 8)
        }
      }.padding(.bottom, 30)
    } else if let failure {
      if let extraHot { ArtistSongs(cloud:[],extra:extraHot.tracks) }
      ContentUnavailableView {
        Label("加载失败", systemImage: "wifi.exclamationmark")
      } description: { Text(failure) } actions: { Button("重试") { attempt += 1 } }
    } else {
      CatalogLoading(title: "正在读取艺人信息").frame(minHeight: 200)
    }
  }
}

/// The newest album, shown above the hot songs.
private struct LatestRelease: View {
  let artistID: Int64
  /// Songs this page already has, used only when the album list is unavailable.
  let known: [MusicTrack]
  @Environment(Player.self) private var player
  @State private var album: CloudAlbum?
  var body: some View {
    Group {
      if let album {
        NavigationLink {
          CloudAlbumView(album: album)
        } label: {
          HStack(spacing: 12) {
            CloudCover(url: album.cover, seed: String(album.id), side: 64)
            VStack(alignment: .leading, spacing: 3) {
              Text("最新发行").font(.caption.bold()).foregroundStyle(.pink)
              Text(album.name).font(.headline).lineLimit(1)
              if let date = album.released {
                Text(date.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary)
              }
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
          }.contentShape(Rectangle())
        }.buttonStyle(.plain)
      }
    }.task {
      let albums = (try? await player.cloud.service.artistAlbums(artistID, limit: 10).albums)
        ?? CloudService.albums(from: known)
      album = albums.max { ($0.publishTime ?? 0) < ($1.publishTime ?? 0) }
    }
  }
}

enum ArtistCatalog {
  static func match(_ artist:CloudArtist,_ items:[QQPage.Item]) -> QQSection? {
    func key(_ value:String) -> String {
      value.folding(options:[.widthInsensitive,.caseInsensitive],locale:Locale(identifier:"en_US_POSIX"))
        .filter { !$0.isWhitespace }
    }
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

private struct ArtistSongs: View {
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
      if let failure { Text(failure).font(.footnote).foregroundStyle(.secondary) }
      if more || (counterpart != nil && extra.more) {
        Button(loading || loadingExtra ? "正在加载…" : failure == nil && !extraFailed ? "加载更多" : "重试") {
          Task { await page() }
          Task { await extraPage() }
        }.disabled(loading || loadingExtra)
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
    let order = newest
    let offset = extra.cursor
    do {
      let next = try await QQCatalog().detailPage(counterpart,tab:order ? .latest : .hot,offset:offset)
      guard !Task.isCancelled, order == newest else { return }
      extra.absorb(next.tracks,serverHasMore:next.next != nil,rawCount:next.next.map { $0 - offset })
      extraFailed = false
    } catch {
      guard !Task.isCancelled, order == newest else { return }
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

private struct ArtistAlbums: View {
  let artistID: Int64
  /// Songs this page already loaded; their albums stand in when the album list is refused.
  let known: [MusicTrack]
  @Environment(Player.self) private var player
  @State private var pager = Pager<CloudAlbum>()
  @State private var fallback: [CloudAlbum] = []
  private var albums: [CloudAlbum] { fallback.isEmpty ? pager.items : fallback }
  private var more: Bool { pager.more }
  @State private var loading = false
  /// The list came from songs already on the page, not from NetEase's album list.
  @State private var partial: String?
  var body: some View {
    VStack {
      if let partial {
        Label(partial, systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("albumsPartial")
      }
      LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .top)], spacing: 18) {
        ForEach(albums) { album in
          VStack(alignment: .leading, spacing: 2) {
            CloudAlbumTile(album: album, width: 160)
            if let date = album.released {
              Text(date.formatted(.dateTime.year().month())).font(.caption2).foregroundStyle(.secondary)
            }
          }
        }
      }
      if more {
        Button(loading ? "正在加载…" : partial == nil ? "加载更多" : "重试") {
          Task { await page() }
        }.disabled(loading).task { if albums.isEmpty && partial == nil { await page() } }
      } else if albums.isEmpty {
        ContentUnavailableView("暂无专辑", systemImage: "square.stack")
      }
    }
  }
  private func page() async {
    guard !loading else { return }
    loading = true
    defer { loading = false }
    do {
      let next = try await player.cloud.service.artistAlbums(artistID, offset: pager.cursor)
      try Task.checkCancellation()
      pager.absorb(next.albums, serverHasMore: next.more)
      partial = nil
      fallback = []
    } catch {
      guard !Task.isCancelled else { return }
      if pager.items.isEmpty { fallback = CloudService.albums(from: known) }
      let context = !pager.items.isEmpty ? "后续专辑未加载" : fallback.isEmpty ? "专辑加载失败" : "暂时只显示热门歌曲所属专辑"
      partial = context + " · " + StreamDeck.describe(error)
    }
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
  @Environment(Player.self) private var player
  var body: some View {
    CloudLoader(load: { try await player.cloud.service.artistIntro(artistID) }) { intro in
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
