import SwiftUI

struct LikedSongsView: View {
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @Environment(MusicAccounts.self) private var accounts
  @State private var source: MusicPlatform?
  @State private var query = ""

  var body: some View {
    let qq = player.qqLibrary
    let net = player.cloudLikedSongs
    let both = accounts.verified[.qq] != nil && (cloud.account != nil || !net.isEmpty)
    let selected = both ? source : nil
    let songs = LibrarySongs.favorites(net,qq.favorites,source:selected,query:query)
    ScrollView {
      VStack(alignment:.leading,spacing:14) {
        if selected != .cloud && qq.localCount > 0 {
          Label("\(qq.localCount) 项收藏变更仅在本机生效",systemImage:"iphone")
            .font(.footnote).foregroundStyle(.secondary)
        }
        if selected != .cloud && qq.errors.contains(.liked) {
          Button("QQ 音乐收藏同步失败，轻点重试") { Task { await qq.sync(.liked,catalog:player.qqCatalog,force:true) } }
        }
        if selected != .qq && cloud.failures.contains(.likes) {
          Button("网易云收藏同步失败，轻点重试") { Task { await cloud.refresh() } }
        }
        if songs.isEmpty {
          if (selected != .cloud && qq.loading.contains(.liked)) || (selected != .qq && cloud.pending.contains(.likes)) {
            ProgressView("正在同步收藏").frame(maxWidth:.infinity)
          } else if !query.isEmpty {
            ContentUnavailableView.search(text:query)
          } else if !(selected != .cloud && qq.errors.contains(.liked)) && !(selected != .qq && cloud.failures.contains(.likes)) {
            ContentUnavailableView("还没有喜欢的歌曲",systemImage:"heart",description:Text("在播放页轻点爱心，收藏到歌曲所属平台。"))
          }
        } else {
          PlayAllBar(songs:songs,playTitle:"播放全部")
          SongList(songs:songs)
        }
      }.padding(.horizontal,20)
    }.navigationTitle("我喜欢的音乐")
      .toolbar { if both { SourceMenu(source:$source).accessibilityIdentifier("likedSource") } }
      .environment(\.queueSource,"我喜欢的音乐")
      .searchable(text:$query,prompt:"搜索歌曲、艺人或专辑")
      .task(id:ObjectIdentifier(qq)) { await qq.sync(.liked,catalog:player.qqCatalog) }
      .onChange(of:ObjectIdentifier(qq)) { query = ""; source = nil }
      .onChange(of:cloud.account?.userID) { query = ""; source = nil }
      .refreshable {
        async let refresh: Void = qq.sync(.liked,catalog:player.qqCatalog,force:true)
        await cloud.refresh()
        await refresh
      }
  }
}

/// A NetEase playlist cover tile that opens the playlist.
/// Keep the four main charts recognizable while the service has no artwork.
private struct ChartArtwork: View {
  let id: Int64
  let side: CGFloat
  static let styles: [Int64: (String, Color, Color)] = [
    19_723_756: ("arrow.up.right", .pink, .purple),
    2_884_035: ("waveform", .indigo, .blue),
    3_779_629: ("sparkles", .cyan, .teal),
    3_778_678: ("flame.fill", .orange, .red)
  ]

  var body: some View {
    if let (symbol, top, bottom) = Self.styles[id] {
      ZStack {
        LinearGradient(colors: [top, bottom], startPoint: .topLeading, endPoint: .bottomTrailing)
        Circle().fill(.black.opacity(0.26)).frame(width: side * 1.14)
          .overlay {
            ForEach(0..<12, id: \.self) { i in
              Circle().strokeBorder(.white.opacity(0.15), lineWidth: 0.7).padding(CGFloat(i) * side * 0.029)
            }
          }.offset(x: side * 0.26, y: side * 0.24)
        Image(systemName: symbol).font(.system(size: side * 0.31, weight: .bold))
          .foregroundStyle(.white).shadow(color: .black.opacity(0.18), radius: 4, y: 2)
      }.frame(width: side, height: side).clipShape(.rect(cornerRadius: side * 0.13)).accessibilityHidden(true)
    }
  }
}

struct CloudListTile: View {
  let list: CloudList
  let width: CGFloat
  var personal = false
  var body: some View {
    NavigationLink {
      CloudPlaylist(id: list.id, name: list.name, personal: personal)
    } label: {
      VStack(alignment: .leading, spacing: 4) {
        Group {
          if list.cover == nil && ChartArtwork.styles[list.id] != nil {
            ChartArtwork(id: list.id, side: width)
          } else {
            CloudCover(url: list.cover, seed: String(list.id), side: width)
          }
        }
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
  var qqLists: [QQPage.Item] = []

  @ViewBuilder private func tiles(width:CGFloat, limit:Int) -> some View {
    if qqLists.isEmpty {
      ForEach(lists.prefix(limit)) { CloudListTile(list:$0,width:width,personal:personal) }
    } else {
      ForEach(0..<min(limit,max(lists.count,qqLists.count)),id:\.self) { index in
        if index < lists.count { CloudListTile(list:lists[index],width:width,personal:personal).id(lists[index].id) }
        if index < qqLists.count { QQItemLink(item:qqLists[index],width:width).id(qqLists[index].id) }
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(title).font(Layout.section)
        Spacer()
        NavigationLink("查看全部") {
          ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .top)], spacing: 20) {
              tiles(width:150,limit:Int.max)
            }.padding()
          }.navigationTitle(title)
        }.font(.subheadline).foregroundStyle(.secondary)
      }.padding(.horizontal, 20)
      ScrollView(.horizontal) {
        LazyHStack(alignment: .top, spacing: Layout.gap) {
          tiles(width:width,limit:shelfLimit)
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

struct MusicSignInPrompt: View {
  let message: String
  @State private var showAccounts = false

  var body: some View {
    VStack(spacing: 14) {
      Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
      Button("连接音乐账号") { showAccounts = true }
        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        .accessibilityIdentifier("connectMusic")
    }.frame(maxWidth: .infinity).padding(24)
      .sheet(isPresented: $showAccounts) {
        NavigationStack {
          List {
            CloudEntry()
            QQAccountEntry()
          }.navigationTitle("音乐账号").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { showAccounts = false } } }
        }.presentationDetents([.medium, .large])
      }
  }
}

struct SourceMenu: View {
  @Binding var source: MusicPlatform?

  var body: some View {
    Menu {
      Picker("音源", selection: $source) {
        Text("全部音源").tag(MusicPlatform?.none)
        Text("网易云").tag(Optional(MusicPlatform.cloud))
        Text("QQ 音乐").tag(Optional(MusicPlatform.qq))
      }
    } label: {
      Label(source?.displayName ?? "筛选音源", systemImage: source == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        .labelStyle(.iconOnly).frame(minWidth: 40, minHeight: 44)
    }.accessibilityValue(source?.displayName ?? "全部音源")
  }
}
