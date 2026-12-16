import SwiftUI

/// The round account button in each tab's large title row.
struct ProfileButton: View {
  @State private var open = false
  var body: some View {
    Button {
      open = true
    } label: {
      Image(systemName: "person.crop.circle.fill").resizable().scaledToFit()
        .foregroundStyle(.pink.gradient).frame(width: 36, height: 36)
    }.accessibilityLabel("个人中心")
      .sheet(isPresented: $open) { ProfileView().tint(.pink).presentationDragIndicator(.visible) }
  }
}

/// A music platform's app icon.
struct PlatformLogo: View {
  let platform: MusicPlatform
  var side: CGFloat = 36
  var body: some View {
    Image(uiImage: UIImage(named: platform.logo) ?? UIImage()).resizable().scaledToFit().frame(width: side, height: side)
      .clipShape(RoundedRectangle(cornerRadius: side * 0.24)).accessibilityHidden(true)
  }
}

/// Loads a NetEase page once, with a retry on failure.
struct CloudLoader<Value, Content: View>: View {
  let load: () async throws -> Value
  @ViewBuilder let content: (Value) -> Content
  @State private var value: Value?
  @State private var message: String?
  @State private var attempt = 0
  var body: some View {
    Group {
      if let value {
        content(value)
      } else if let message {
        ContentUnavailableView {
          Label("加载失败", systemImage: "wifi.exclamationmark")
        } description: {
          Text(message)
        } actions: {
          Button("重试") { attempt += 1 }
        }
      } else {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }.task(id: attempt) {
      guard value == nil else { return }
      message = nil
      do { value = try await load() } catch {
        if !Task.isCancelled { message = StreamDeck.describe(error) }
      }
    }
  }
}

struct PlayAllBar: View {
  let songs: [Song]
  var playTitle = "播放"
  @Environment(Player.self) private var player
  var orderedAlbum = false
  @Environment(\.queueSource) private var source
  var body: some View {
    HStack(spacing: 12) {
      Button {
        if let first = songs.first {
          if orderedAlbum { player.setMode(.sequence) }
          player.select(first, in: songs, from: source)
        }
      } label: {
        Label(playTitle, systemImage: "play.fill").frame(maxWidth: .infinity, minHeight: 44)
      }.accessibilityIdentifier("playAll")
      Button {
        if orderedAlbum { return player.shuffle(songs, from: source) }
        let mixed = songs.shuffled()
        if let first = mixed.first { player.select(first, in: mixed) }
      } label: {
        Label("随机", systemImage: "shuffle").frame(maxWidth: .infinity, minHeight: 44)
      }
    }.font(.headline).buttonStyle(.bordered).tint(.pink).disabled(songs.isEmpty)
  }
}

struct CloudAlbumTile: View {
  let album: CloudAlbum
  let width: CGFloat
  var body: some View {
    NavigationLink {
      CloudAlbumView(album: album)
    } label: {
      VStack(alignment: .leading, spacing: 4) {
        CloudCover(url: album.cover, seed: String(album.id), side: width)
        Text(album.name).font(.caption.bold()).lineLimit(1)
        Text(album.by).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
      }.frame(width: width, alignment: .leading)
    }.buttonStyle(.plain).accessibilityIdentifier("cloudAlbum-\(album.id)")
  }
}

