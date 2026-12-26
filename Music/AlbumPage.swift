import SwiftUI

/// An album: cover-tinted backdrop, artists you can open, release details, real quality
/// tiers, an expandable description, numbered tracks grouped by disc, total length, save,
/// download, comments and more by the same artist.
struct CloudAlbumView: View {
  let album: CloudAlbum
  var counterpart: QQPage.Item? = nil
  @State private var extra = [MusicTrack]()
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @State private var info: AlbumInfo?
  @State private var songs: [Song] = []
  @State private var credits = false
  @State private var failure: String?
  @State private var attempt = 0
  @State private var tint: Color = .pink
  @State private var expanded = false
  @State private var comments = false

  var body: some View {
    if failure != nil, let counterpart {
      QQDestination(item:counterpart)
    } else { content }
  }

  private var content: some View {
    ScrollView {
      if let info {
        page(info)
      } else if let failure {
        ContentUnavailableView {
          Label("加载失败", systemImage: "wifi.exclamationmark")
        } description: { Text(failure) } actions: { Button("重试") { attempt += 1 } }
      } else {
        CatalogLoading(title: "正在读取专辑").frame(minHeight: 300)
      }
    }
    .background(
      LinearGradient(colors: [tint.opacity(0.45), tint.opacity(0.08), Color(uiColor: .systemBackground)],
                     startPoint: .top, endPoint: .center).ignoresSafeArea())
    .navigationBarTitleDisplayMode(.inline)
    .environment(\.queueSource, "专辑 · " + (info?.album.name ?? album.name))
    .sheet(isPresented: $credits) {
      AlbumCredits(songs: songs, album: info?.album ?? album)
    }
    .sheet(isPresented: $comments) {
      NavigationStack {
        CommentsView(thread: .album(album.id)).navigationTitle("专辑评论").navigationBarTitleDisplayMode(.inline)
      }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }
    .task(id:info?.album.id) {
      guard let info else { return }
      if let tracks = try? await AlbumFusion.qqTracks(info,known:counterpart), !Task.isCancelled { extra = tracks }
    }
    .task(id: attempt) {
      guard info == nil else { return }
      failure = nil
      do {
        let value = try await player.cloud.service.albumInfo(album.id)
        try Task.checkCancellation()
        songs = OnlineCatalog.shared.songs(for: value.tracks)
        info = value
        if let url = album.cover ?? value.album.cover, let image = await OnlineCatalog.image(url, size: 160) {
          tint = Color(uiColor: image.dominantColor)
        }
      } catch { if !Task.isCancelled { failure = StreamDeck.describe(error) } }
    }
  }

  private func page(_ info: AlbumInfo) -> some View {
    let a = info.album
    let total = info.tracks.reduce(0) { $0 + ($1.durationMS ?? 0) }
    let best = info.tracks.compactMap(\.maxLevel).max { QualityPolicy.rank($0) < QualityPolicy.rank($1) }
    return VStack(spacing: 14) {
      CloudCover(url: album.cover ?? a.cover, seed: String(album.id), side: 240)
        .shadow(color: tint.opacity(0.5), radius: 24, y: 12)
      VStack(spacing: 6) {
        Text(a.name).font(.title2.bold()).multilineTextAlignment(.center)
        HStack(spacing: 4) {
          ForEach(Array(a.people.enumerated()), id: \.offset) { i, person in
            if let id = person.id, id > 0 {
              NavigationLink(person.name) { CloudArtistView(artist: CloudArtist(id: id, name: person.name)) }
                .foregroundStyle(tint).font(.title3)
            } else {
              Text(person.name).foregroundStyle(tint).font(.title3)
            }
            if i < a.people.count - 1 { Text("/").foregroundStyle(.secondary) }
          }
        }
        Text([a.subType ?? a.type, a.released.map { $0.formatted(date: .long, time: .omitted) }, a.company]
          .compactMap { $0 }.joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        HStack(spacing: 8) {
          Text("\(songs.count) 首 · \(CloudPlaylist.length(total))")
          if let best, let short = QualityLevel.short(best) ?? (best == "lossless" ? "SQ" : nil) {
            Text(short + " " + QualityLevel.label(best)).font(.caption2.bold()).foregroundStyle(.orange)
              .padding(.horizontal, 5).padding(.vertical, 2).overlay(Capsule().strokeBorder(.orange.opacity(0.7)))
          }
        }.font(.footnote).foregroundStyle(.secondary)
      }
      if !songs.isEmpty {
        Button { credits = true } label: {
          Label("制作人员", systemImage: "person.2").font(.subheadline.weight(.medium))
        }.buttonStyle(.bordered).buttonBorderShape(.capsule).accessibilityIdentifier("albumCredits")
      }
      if let text = a.description, !text.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          Text(text).font(.footnote).foregroundStyle(.secondary).lineLimit(expanded ? nil : 3)
          Button(expanded ? "收起" : "展开") { withAnimation { expanded.toggle() } }.font(.footnote.bold())
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
      HStack(spacing: 22) {
        if cloud.account != nil {
          let saved = cloud.collections.isAlbumSaved(album.id) || (info.saved == true && !cloud.collections.loaded.contains(.album))
          Button(saved ? "已收藏" : "收藏", systemImage: saved ? "star.fill" : "star") {
            Task {
              await cloud.collections.toggle(.album, album.id, to: !saved, send: { [service = cloud.service] in
                try await service.subscribeAlbum(album.id, !saved)
              }, album: a)
            }
          }.accessibilityIdentifier("saveAlbum")
        }
        DownloadMenuItem(songs: songs, compact: true)
        Button("评论" + (info.commentCount.map { " \($0)" } ?? ""), systemImage: "text.bubble") { comments = true }
        if let url = URL(string: "https://music.163.com/album?id=\(album.id)") {
          ShareLink(item: url, subject: Text(a.name)) { Label("分享", systemImage: "square.and.arrow.up") }
        }
      }.font(.subheadline).labelStyle(.titleAndIcon).buttonStyle(.borderless).tint(.primary)
      if info.tracks.isEmpty {
        ContentUnavailableView("暂无歌曲",systemImage:"music.note")
      } else {
        UnifiedSongs(tracks:info.tracks + extra,term:nil,hqOnly:false,commit:{},source:.constant(nil),albumOrder:info.tracks)
      }
      if let first = a.people.first?.id, first > 0 {
        MoreByArtist(artistID: first, artistName: a.people.first?.name ?? "", excluding: album.id)
      }
    }.padding(20)
  }
}

/// Match the two catalogs without changing the selected edition or track order.
enum AlbumFusion {
  // Only use recordings present on the opened edition. Other editions can have bonus tracks.
  static func matched(_ primary:[MusicTrack], _ other:[MusicTrack]) -> [MusicTrack] {
    let ids = Set(primary.map(\.id))
    return UnifiedSearch.grouped(primary + other).compactMap { ids.contains($0.primary.id) ? $0.alternate : nil }
  }

  @MainActor static func qqTracks(_ info:AlbumInfo, known:QQPage.Item?) async throws -> [MusicTrack] {
    let catalog = QQCatalog()
    let candidates: [QQPage.Item]
    if let known { candidates = [known] }
    else {
      candidates = try await catalog.searchPage(info.album.name,offset:0,category:"专辑").qqItems
    }
    for item in candidates.filter({ ArtistCatalog.key($0.name) == ArtistCatalog.key(info.album.name) }).prefix(2) {
      try Task.checkCancellation()
      guard case .album = item.id else { continue }
      let page = try await catalog.detailPage(item.id,tab:.hot,offset:0)
      let tracks = matched(info.tracks,page.tracks)
      if !tracks.isEmpty { return tracks }
    }
    return []
  }

  @MainActor static func cloudTracks(_ name:String, tracks:[MusicTrack], service:CloudService) async throws -> [MusicTrack] {
    let results = try await service.searchPage(name,.albums,offset:0).albums
    let artists = Set(tracks.flatMap { $0.artists?.map { ArtistCatalog.key($0.name) } ?? [ArtistCatalog.key($0.artist)] })
    let candidates = results.filter {
      ArtistCatalog.key($0.name) == ArtistCatalog.key(name) &&
        ($0.people.isEmpty || $0.people.contains { artists.contains(ArtistCatalog.key($0.name)) })
    }
    for album in candidates.prefix(2) {
      try Task.checkCancellation()
      let other = try await service.albumInfo(album.id)
      let hits = matched(tracks,other.tracks)
      if !hits.isEmpty { return hits }
    }
    return []
  }
}

private struct MoreByArtist: View {
  let artistID: Int64
  let artistName: String
  let excluding: Int64
  @Environment(Player.self) private var player
  @State private var albums: [CloudAlbum] = []
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if !albums.isEmpty {
        Text("更多 \(artistName) 的专辑").font(Layout.section)
        ScrollView(.horizontal) {
          LazyHStack(alignment: .top, spacing: 12) { ForEach(albums) { CloudAlbumTile(album: $0, width: 130) } }
        }.scrollIndicators(.hidden)
      }
    }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 12)
      .task {
        albums = ((try? await player.cloud.service.artistAlbums(artistID, limit: 20).albums) ?? [])
          .filter { $0.id != excluding }
      }
  }
}

private struct AlbumCredits: View {
  let songs: [Song]
  let album: CloudAlbum
  @Environment(\.dismiss) private var dismiss
  @State private var selected: Song?
  var body: some View {
    NavigationStack {
      List {
        Section {
          Text(album.name).font(.headline)
          if !album.by.isEmpty { LabeledContent("艺人", value: album.by) }
          if let company = album.company, !company.isEmpty { LabeledContent("唱片公司", value: company) }
        }
        if let song = selected ?? songs.first {
          Section {
            Picker("曲目", selection: Binding(get: { song }, set: { selected = $0 })) {
              ForEach(Array(songs.enumerated()), id: \.element.id) { i, track in
                Text("\(i + 1) · \(track.title)").tag(track)
              }
            }.accessibilityIdentifier("creditTrack")
            LabeledContent("演唱 / 演奏", value: song.artist)
          } footer: {
            Text("制作人员来自网易云歌词署名，按曲目展示。")
          }
          SongCredits(song: song, showStatus: true).id(song.id)
        }
      }.navigationTitle("制作人员").navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("完成") { dismiss() } }
    }.presentationDragIndicator(.visible)
  }
}
