import SwiftUI

/// An album: cover-tinted backdrop, artists you can open, release details, real quality
/// tiers, an expandable description, numbered tracks grouped by disc, total length, save,
/// download, comments and more by the same artist.
struct CloudAlbumView: View {
  let album: CloudAlbum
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
    let labels = Dictionary(info.tracks.map { ($0.id, AlbumDisc.key($0.disc)) }, uniquingKeysWith: { a, _ in a })
    func discKey(_ song: Song) -> String { song.remote.flatMap { labels[$0.id] } ?? "1" }
    let discs = Dictionary(grouping: songs, by: discKey)
    var seen = Set<String>()
    let discKeys = songs.map(discKey).filter { seen.insert($0).inserted }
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
      PlayAllBar(songs: songs, playTitle: "顺序播放", orderedAlbum: true)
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
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(discKeys, id: \.self) { disc in
          let tracks = discs[disc] ?? []
          if discKeys.count > 1 {
            let title = Int(disc) == nil ? disc : "CD " + disc
            HStack {
              Text(title).font(.headline)
              Text("\(tracks.count) 首").font(.caption).foregroundStyle(.secondary)
              Spacer()
              Button("播放本碟", systemImage: "play.circle.fill") {
                guard let first = tracks.first else { return }
                player.setMode(.sequence)
                player.select(first, in: tracks, from: a.name + " · " + title)
              }.font(.subheadline).tint(.pink)
            }.padding(.top, 12).padding(.bottom, 4)
          }
          ForEach(tracks.enumerated(), id: \.element.id) { i, song in
            AlbumTrackRow(song: song, queue: songs, position: i + 1)
            Divider().padding(.leading, 36)
          }
        }
      }
      if let first = a.people.first?.id, first > 0 {
        MoreByArtist(artistID: first, artistName: a.people.first?.name ?? "", excluding: album.id)
      }
    }.padding(20)
  }
}

/// A track number instead of a cover: every track on an album shares the same art.
private struct AlbumTrackRow: View {
  let song: Song
  let queue: [Song]
  let position: Int
  @Environment(Player.self) private var player
  @Environment(\.queueSource) private var source
  var body: some View {
    let t = song.remote
    Button {
      player.select(song, in: queue, from: source)
    } label: {
      HStack(spacing: 12) {
        Group {
          if player.current == song {
            PlaybackWaveform().foregroundStyle(.pink)
          } else {
            Text(String(t?.trackNumber ?? position)).font(.body.monospacedDigit()).foregroundStyle(.secondary)
          }
        }.frame(width: 24)
        VStack(alignment: .leading, spacing: 2) {
          Text(song.title).font(.body).foregroundStyle(t?.unplayable != nil ? Color.secondary : .primary)
          HStack(spacing: 4) {
            TrackBadges(track: t)
            if let artists = t?.artists, artists.count > 1 {
              Text(song.artist).font(.caption).foregroundStyle(.secondary)
            }
          }
        }.lineLimit(1)
        Spacer()
        if player.favorites.contains(song.id) { Image(systemName: "heart.fill").foregroundStyle(.pink).font(.caption) }
        Text(song.sampleLength).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
      }.frame(minHeight: 48).contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityIdentifier("song-\(song.id)").songActions(song)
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
