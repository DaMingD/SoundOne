import SwiftUI

/// Songs liked on the NetEase account (or on this device before signing in).
struct LikedSongsView: View {
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  var body: some View {
    let songs = player.likedSongs
    ScrollView { SongList(songs: songs).padding(.horizontal, 20) }
      .environment(\.queueSource, "我喜欢的音乐")
      .navigationTitle("我喜欢的音乐")
      .overlay {
        if songs.isEmpty {
          if cloud.account != nil && !cloud.likedLoaded {
            if !cloud.pending.contains(.likes), let problem = cloud.problem {
              VStack(spacing: 12) {
                Text(problem).multilineTextAlignment(.center).foregroundStyle(.secondary)
                Button("重新加载") { Task { await cloud.refresh() } }.buttonStyle(.bordered)
              }.padding()
            } else {
              ProgressView("正在同步网易云「我喜欢」")
            }
          } else {
            ContentUnavailableView(
              "还没有喜欢的歌曲", systemImage: "heart",
              description: Text(
                cloud.account == nil ? "登录网易云音乐后，这里会显示你喜欢的歌曲。" : "在播放页轻点爱心，即可同步到网易云「我喜欢」。"))
          }
        }
      }
      .refreshable { await cloud.refresh() }
      .toolbar {
        if let first = songs.first {
          Button("随机播放", systemImage: "shuffle") {
            _ = first
            player.shuffle(songs, from: "我喜欢的音乐")
          }
        }
      }
  }
}

/// A NetEase playlist cover tile that opens the playlist.
struct CloudListTile: View {
  let list: CloudList
  let width: CGFloat
  var personal = false
  var body: some View {
    NavigationLink {
      CloudPlaylist(id: list.id, name: list.name, personal: personal)
    } label: {
      VStack(alignment: .leading, spacing: 4) {
        CloudCover(url: list.cover, seed: String(list.id), side: width)
          .overlay(alignment: .bottomLeading) {
            if let frequency = list.updateFrequency, !frequency.isEmpty {
              Text(frequency).font(.caption2.bold()).foregroundStyle(.white).padding(.horizontal, 6)
                .padding(.vertical, 3).background(.black.opacity(0.45), in: Capsule()).padding(6)
            }
          }
        Text(list.name).font(.caption.bold()).lineLimit(2).multilineTextAlignment(.leading)
        if let updated = list.updated, list.isOfficialChart || list.updateFrequency != nil {
          Text(updated.formatted(.relative(presentation: .named)) + "更新").font(.caption2)
            .foregroundStyle(.secondary)
        } else if let count = list.trackCount {
          Text("\(count) 首").font(.caption2).foregroundStyle(.secondary)
        }
      }.frame(width: width, alignment: .leading)
    }.buttonStyle(.plain).accessibilityIdentifier("cloudList-\(list.id)")
  }
}

/// A horizontal shelf of NetEase playlists with a "see all" grid.
struct CloudListShelf: View {
  let title: String
  let lists: [CloudList]
  let width: CGFloat
  var personal = false
  /// How many lists the shelf shows; "查看全部" always shows every list.
  var shelfLimit = Int.max
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(title).font(Layout.section)
        Spacer()
        NavigationLink("查看全部") {
          ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .top)], spacing: 20) {
              ForEach(lists) { CloudListTile(list: $0, width: 150, personal: personal) }
            }.padding()
          }.navigationTitle(title)
        }.font(.subheadline).foregroundStyle(.secondary)
      }.padding(.horizontal, 20)
      ScrollView(.horizontal) {
        LazyHStack(alignment: .top, spacing: Layout.gap) {
          ForEach(lists.prefix(shelfLimit)) { CloudListTile(list: $0, width: width, personal: personal) }
        }.padding(.horizontal, Layout.margin)
      }.scrollIndicators(.hidden)
    }
  }
}

/// Shown where a page needs the NetEase account.
struct CloudSignInPrompt: View {
  let message: String
  var body: some View {
    VStack(spacing: 14) {
      Image(systemName: "person.crop.circle.badge.plus").font(.system(size: 44)).foregroundStyle(
        .pink)
      Text("登录网易云音乐").font(.title3.bold())
      Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
      CloudEntry().padding(14).background(
        Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }.padding(.horizontal, 24).padding(.vertical, 20)
  }
}
