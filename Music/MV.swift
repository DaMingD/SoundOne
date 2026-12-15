import AVKit
import SwiftUI

struct MVDetail: Sendable {
  var name: String
  var artistName: String
  var artistID: Int64?
  var cover: URL?
  var playCount: Double?
  var published: String?
  var description: String?
  var commentCount: Int?
}

extension CloudService {
  /// The best stream NetEase offers for an MV, up to 1080p.
  func mvURL(_ id: Int64) async throws -> URL {
    struct Reply: Decodable {
      struct Payload: Decodable {
        let url: String?
        let code: Int?
      }
      let data: Payload?
    }
    for resolution in [1080, 720, 480, 240] {
      let reply = try await fetch(Reply.self, "/api/song/enhance/play/mv/url", ["id": id, "r": resolution])
      if let raw = reply.data?.url, let url = URL(string: raw), let safe = CloudRedirect.allowedVideo(url) {
        return safe
      }
    }
    throw CloudError.noAudio
  }

  func mvDetail(_ id: Int64) async throws -> MVDetail {
    struct Reply: Decodable {
      struct Payload: Decodable {
        let name: String?
        let artistName: String?
        let artistId: Int64?
        let cover: String?
        let playCount: Double?
        let publishTime: String?
        let desc: String?
        let commentCount: Int?
      }
      let data: Payload?
    }
    let d = try await fetch(Reply.self, "/api/v1/mv/detail", ["id": id]).data
    return MVDetail(
      name: d?.name ?? "MV", artistName: d?.artistName ?? "", artistID: d?.artistId,
      cover: d?.cover.flatMap(CloudService.cover), playCount: d?.playCount, published: d?.publishTime,
      description: d?.desc, commentCount: d?.commentCount)
  }
}

extension CloudRedirect {
  /// MV streams come from NetEase's video CDN, still under 126.net, over HTTPS only.
  static func allowedVideo(_ url: URL) -> URL? {
    guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let host = c.host?.lowercased(), host.hasSuffix(".126.net"), ["http", "https"].contains(c.scheme),
      c.user == nil, c.password == nil
    else { return nil }
    c.scheme = "https"
    return c.url
  }
}

struct MVTile: View {
  let mv: CloudMV
  var width: CGFloat? = nil
  var body: some View {
    NavigationLink {
      MVPlayerView(id: mv.id, title: mv.name)
    } label: {
      VStack(alignment: .leading, spacing: 4) {
        ZStack {
          Color(uiColor: .secondarySystemFill)
          if let url = mv.coverURL { RemoteImage(url: url, size: 600) }
          Image(systemName: "play.circle.fill").font(.title).foregroundStyle(.white.opacity(0.9))
        }.aspectRatio(16 / 9, contentMode: .fit).clipShape(.rect(cornerRadius: 10))
        Text(mv.name).font(.caption.bold()).lineLimit(2)
        if !mv.artistName.isEmpty { Text(mv.artistName).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
      }.frame(width: width)
    }.buttonStyle(.plain).accessibilityIdentifier("mv-\(mv.id)")
  }
}

/// Plays an MV in the app. Music pauses while it plays.
struct MVPlayerView: View {
  let id: Int64
  let title: String
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @State private var video: AVPlayer?
  @State private var detail: MVDetail?
  @State private var failure: String?
  @State private var comments = false
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        ZStack {
          Color.black
          if let video {
            VideoPlayer(player: video)
          } else if let failure {
            VStack(spacing: 8) {
              Image(systemName: "exclamationmark.triangle")
              Text(failure).font(.footnote).multilineTextAlignment(.center)
            }.foregroundStyle(.white).padding()
          } else {
            ProgressView().tint(.white)
          }
        }.aspectRatio(16 / 9, contentMode: .fit)
        VStack(alignment: .leading, spacing: 6) {
          Text(detail?.name ?? title).font(.title3.bold())
          if let d = detail {
            if let artist = d.artistID {
              NavigationLink(d.artistName) { CloudArtistView(artist: CloudArtist(id: artist, name: d.artistName)) }
                .foregroundStyle(.pink)
            }
            Text([d.playCount.map { CloudPlaylist.count($0) + " 次播放" }, d.published].compactMap { $0 }.joined(separator: " · "))
              .font(.caption).foregroundStyle(.secondary)
            if let text = d.description, !text.isEmpty { Text(text).font(.footnote).foregroundStyle(.secondary) }
          }
          HStack(spacing: 22) {
            if cloud.account != nil {
              let saved = cloud.collections.isMVSaved(id)
              Button(saved ? "已收藏" : "收藏", systemImage: saved ? "star.fill" : "star") {
                Task {
                  await cloud.collections.toggle(.mv, id, to: !saved) { [service = cloud.service] in
                    try await service.subscribeMV(id, !saved)
                  }
                }
              }
            }
            Button("评论" + (detail?.commentCount.map { " \($0)" } ?? ""), systemImage: "text.bubble") { comments = true }
          }.font(.subheadline).labelStyle(.titleAndIcon).buttonStyle(.borderless).tint(.primary).padding(.top, 4)
        }.padding(.horizontal, 16)
      }
    }
    .navigationTitle("MV").navigationBarTitleDisplayMode(.inline)
    .sheet(isPresented: $comments) {
      NavigationStack { CommentsView(thread: .mv(id)).navigationTitle("MV 评论").navigationBarTitleDisplayMode(.inline) }
        .presentationDetents([.medium, .large])
    }
    .task {
      player.pauseIfPlaying()
      async let d = try? player.cloud.service.mvDetail(id)
      do {
        let url = try await player.cloud.service.mvURL(id)
        let p = AVPlayer(url: url)
        video = p
        p.play()
      } catch { failure = "这个 MV 暂时无法播放。" }
      detail = await d
    }
    .onDisappear { video?.pause() }
  }
}
