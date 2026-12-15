import SwiftUI

/// A NetEase listener found in search, opening their public page.
struct UserRow: View {
  let user: CloudUser
  var body: some View {
    NavigationLink {
      UserPage(userID: user.userId, name: user.nickname)
    } label: {
      HStack(spacing: 12) {
        ZStack {
          Circle().fill(.quaternary)
          if let url = user.avatar { RemoteImage(url: url, size: 120) }
        }.frame(width: 48, height: 48).clipShape(Circle())
        VStack(alignment: .leading, spacing: 2) {
          Text(user.nickname).font(.body.weight(.medium))
          if let s = user.signature, !s.isEmpty { Text(s).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
        }
        Spacer()
        Image(systemName: "chevron.right").foregroundStyle(.tertiary).font(.footnote.bold())
      }.contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityIdentifier("user-\(user.userId)")
  }
}

/// A listener's public page: avatar, level, signature and public playlists.
struct UserPage: View {
  let userID: Int64
  let name: String
  @Environment(Player.self) private var player
  var body: some View {
    CloudLoader(load: {
      async let profile = player.cloud.service.userDetail(userID)
      async let lists = player.cloud.service.publicLists(of: userID)
      return try await (profile, lists)
    }) { value in
      let (profile, lists) = value
      ScrollView {
        VStack(spacing: 12) {
          ZStack {
            Circle().fill(.quaternary)
            if let url = profile.avatar { RemoteImage(url: url, size: 300) }
          }.frame(width: 96, height: 96).clipShape(Circle())
          Text(profile.nickname ?? name).font(.title2.bold())
          HStack(spacing: 14) {
            if let level = profile.level { Text("Lv.\(level)") }
            if let n = profile.followers { Text("\(n) 粉丝") }
            if let n = profile.follows { Text("\(n) 关注") }
            if let n = profile.listenSongs { Text("听歌 \(n) 首") }
          }.font(.caption).foregroundStyle(.secondary)
          if let s = profile.signature { Text(s).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center) }
          LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .top)], spacing: 18) {
            ForEach(lists) { CloudListTile(list: $0, width: 160) }
          }.padding(.top, 8)
          if lists.isEmpty { Text("没有公开歌单").foregroundStyle(.secondary) }
        }.padding(20)
      }
    }.navigationTitle(name).navigationBarTitleDisplayMode(.inline)
  }
}

struct RadioRow: View {
  let radio: CloudRadio
  var body: some View {
    NavigationLink {
      RadioPage(radio: radio)
    } label: {
      HStack(spacing: 12) {
        CloudCover(url: radio.cover, seed: String(radio.id), side: 56)
        VStack(alignment: .leading, spacing: 2) {
          Text(radio.name).font(.body.weight(.medium)).lineLimit(1)
          Text([radio.dj?.nickname, radio.programCount.map { "\($0) 期" }].compactMap { $0 }.joined(separator: " · "))
            .font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        Image(systemName: "chevron.right").foregroundStyle(.tertiary).font(.footnote.bold())
      }.contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityIdentifier("radio-\(radio.id)")
  }
}

extension CloudService {
  func publicLists(of uid: Int64) async throws -> [CloudList] {
    struct Reply: Decodable { let playlist: [CloudList]? }
    return try await fetch(Reply.self, "/api/user/playlist", ["uid": uid, "limit": 60, "offset": 0, "includeVideo": true])
      .playlist ?? []
  }

  /// A podcast's episodes. Each episode's audio is a NetEase song and plays like one.
  func radioPrograms(_ id: Int64, offset: Int = 0, limit: Int = 50) async throws -> (tracks: [MusicTrack], more: Bool) {
    struct Reply: Decodable {
      struct Program: Decodable {
        let mainSong: CloudSong?
        let name: String?
        let coverUrl: String?
      }
      let programs: [Program]?
      let more: Bool?
    }
    let reply = try await fetch(
      Reply.self, "/api/dj/program/byradio", ["radioId": id, "limit": limit, "offset": offset, "asc": false])
    let tracks: [MusicTrack] = (reply.programs ?? []).compactMap { p in
      guard let song = p.mainSong else { return nil }
      var t = song.track
      if let name = p.name, !name.isEmpty {
        t = MusicTrack(
          id: t.id, title: name, artist: t.artist, album: t.album,
          artwork: p.coverUrl.flatMap(CloudService.cover) ?? t.artwork, durationMS: t.durationMS, isrc: nil
        ).merged(over: t)
      }
      return t
    }
    return (tracks, reply.more ?? false)
  }

  func subscribeRadio(_ id: Int64, _ on: Bool) async throws {
    _ = try await fetch(Status.self, on ? "/api/djradio/sub" : "/api/djradio/unsub", ["id": id], needsLogin: true)
  }

  func savedRadios() async throws -> [CloudRadio] {
    struct Reply: Decodable { let djRadios: [CloudRadio]? }
    return try await fetch(Reply.self, "/api/djradio/get/subed", ["limit": 100, "offset": 0, "total": true], needsLogin: true)
      .djRadios ?? []
  }

  func hotRadios(limit: Int = 30) async throws -> [CloudRadio] {
    struct Reply: Decodable { let djRadios: [CloudRadio]? }
    return try await fetch(Reply.self, "/api/djradio/hot/v1", ["limit": limit, "offset": 0]).djRadios ?? []
  }
}

/// A podcast and its episodes, playable in the app.
struct RadioPage: View {
  let radio: CloudRadio
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @State private var pager = Pager<MusicTrack>()
  private var tracks: [MusicTrack] { pager.items }
  private var more: Bool { pager.more }
  @State private var loading = false
  @State private var saved: Bool?
  var body: some View {
    let songs = OnlineCatalog.shared.songs(for: tracks)
    ScrollView {
      VStack(spacing: 12) {
        CloudCover(url: radio.cover, seed: String(radio.id), side: 180)
        Text(radio.name).font(.title2.bold()).multilineTextAlignment(.center)
        if let dj = radio.dj?.nickname { Text(dj).foregroundStyle(.secondary) }
        if let desc = radio.desc { Text(desc).font(.footnote).foregroundStyle(.secondary).lineLimit(4) }
        if cloud.account != nil {
          let on = saved ?? false
          Button(on ? "已订阅" : "订阅", systemImage: on ? "checkmark" : "plus") {
            saved = !on
            Task {
              do { try await cloud.service.subscribeRadio(radio.id, !on) } catch {
                saved = on
                player.problem = "订阅未能同步：" + StreamDeck.describe(error)
              }
            }
          }.buttonStyle(.bordered)
        }
        PlayAllBar(songs: songs)
        SongList(songs: songs)
        if more {
          Button(loading ? "正在加载…" : "加载更多") { Task { await page() } }.disabled(loading)
            .onAppear { if tracks.isEmpty { Task { await page() } } }
        }
      }.padding(20)
    }.navigationTitle("播客").navigationBarTitleDisplayMode(.inline)
      .environment(\.queueSource, "播客 · " + radio.name)
  }
  private func page() async {
    guard !loading else { return }
    loading = true
    defer { loading = false }
    do {
      let next = try await player.cloud.service.radioPrograms(radio.id, offset: pager.cursor)
      pager.absorb(next.tracks, serverHasMore: next.more)
    } catch {
      pager.stop()
      player.show("节目加载失败：" + StreamDeck.describe(error))
    }
  }
}
