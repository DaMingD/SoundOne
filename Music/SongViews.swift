import SwiftUI

struct Artwork: View {
  var id: Int
  var radius: CGFloat = 12
  var thumbnail = false
  private struct Request: Equatable { let id:Int; let thumbnail:Bool; let recovery:Int }
  @State private var loaded: (id: Int, image: UIImage)?
  var body: some View {
    let image = loaded?.id == id ? loaded?.image : OnlineCatalog.cachedImage(id)
    Color(uiColor: .secondarySystemFill)
      .aspectRatio(1, contentMode: .fit)
      .overlay {
        if let image { Image(uiImage: image).resizable().scaledToFill() }
        else {
          GeometryReader { geometry in
            RecordPlaceholder(seed:String(id),side:min(geometry.size.width,geometry.size.height))
          }
        }
      }
      .clipShape(.rect(cornerRadius: radius))
      .task(id: Request(id:id,thumbnail:thumbnail,recovery:NetworkMonitor.shared.recovery)) {
        if let hit = OnlineCatalog.cachedImage(id) {
          loaded = (id, hit)
          return
        }
        // Keep the list thumbnail visible while the full cover loads.
        if !thumbnail, let preview = OnlineCatalog.shared.thumbnailPreview(id) {
          loaded = (id,preview)
        } else if !thumbnail, let url = OnlineCatalog.shared.track(id)?.artwork,
                  let preview = await OnlineCatalog.cachedPreview(url), !Task.isCancelled {
          loaded = (id,preview)
        } else if !Task.isCancelled && loaded?.id != id { loaded = nil }
        // Online details may still be on their way; look again a few times.
        for attempt in 0..<(id < 0 ? 4 : 1) {
          if attempt > 0 {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
          }
          guard !Task.isCancelled else { return }
          let known = OnlineCatalog.shared.track(id)?.artwork != nil
          if let image = await OnlineCatalog.shared.loadImage(id, thumbnail: thumbnail), !Task.isCancelled {
            loaded = (id, image)
            return
          }
          // Hosts already have fallback and timeout handling. Only poll for missing metadata.
          if known { return }
        }
      }
  }
}

struct SongList: View {
  var songs: [Song]
  var inQueue = false
  var context = SongContext()
  var body: some View {
    LazyVStack(spacing: 0) {
      ForEach(songs) { song in
        SongRow(song: song, queue: songs, inQueue: inQueue, context: context).padding(.vertical, 6)
        if song != songs.last { Divider().padding(.leading, 64) }
      }
    }
  }
}

struct PlaybackWaveform: View {
  @Environment(Player.self) private var player
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    Image(systemName: "waveform")
      .symbolEffect(.variableColor, isActive: !reduceMotion && player.advancing)
      .accessibilityLabel(player.waitingForNetwork ? "等待网络恢复" : player.buffering ? "缓冲中" : player.playing ? "正在播放" : "已暂停")
  }
}

/// One playable song: cover, title, artist, badges, like and now-playing marks.
/// Long press opens the shared song menu.
struct SongRow: View {
  @Environment(Player.self) var player
  @Environment(\.queueSource) private var source
  let song: Song
  let queue: [Song]
  var inQueue = false
  var context = SongContext()
  /// Chart position, shown instead of the cover's left edge.
  var rank: Int? = nil
  var rankChange: Int? = nil
  var trackIndex: Int? = nil
  var detail: String? = nil
  var loginAction: (() -> Void)? = nil
  var body: some View {
    let track = song.remote
    Button {
      if let loginAction { loginAction(); return }
      if inQueue { player.jump(to: song) } else { player.select(song, in: queue, from: source) }
    } label: {
      HStack(spacing: 13) {
        if let trackIndex {
          Text(String(trackIndex)).font(.subheadline.monospacedDigit())
            .foregroundStyle(.secondary).frame(minWidth:22)
        } else if let rank {
          VStack(spacing: 1) {
            Text("\(rank)").font(.headline.monospacedDigit()).foregroundStyle(rank <= 3 ? Color.pink : .secondary)
            RankChange(change: rankChange)
          }.frame(width: 28)
        }
        if trackIndex == nil {
          Artwork(id: song.id, radius: 7, thumbnail: true).frame(width: 51, height: 51)
        }
        VStack(alignment: .leading, spacing: 3) {
          Text(song.title).font(.body.weight(.medium))
            .foregroundStyle(track?.unplayable != nil ? Color.secondary : (player.current == song ? .pink : .primary))
          HStack(spacing: 4) {
            TrackBadges(track: track)
            Text(detail ?? song.artist).font(.caption).foregroundStyle(.secondary)
          }
        }.lineLimit(1)
        Spacer()
        if player.isLiked(song) {
          Image(systemName: "heart.fill").foregroundStyle(.pink)
        }
        if player.current == song {
          PlaybackWaveform()
        } else {
          Text(song.sampleLength).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
      }.frame(minHeight:44).contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityIdentifier("song-\(song.id)")
      .songActions(song, context: context)
  }
}

/// ▲ / ▼ / NEW beside a chart position.
struct RankChange: View {
  let change: Int?
  var body: some View {
    Group {
      if let change {
        if change > 0 {
          Label("\(change)", systemImage: "arrowtriangle.up.fill").foregroundStyle(.red)
        } else if change < 0 {
          Label("\(-change)", systemImage: "arrowtriangle.down.fill").foregroundStyle(.green)
        } else {
          Text("–").foregroundStyle(.secondary)
        }
      } else {
        Text("NEW").foregroundStyle(.orange)
      }
    }.font(.system(size: 8, weight: .bold)).labelStyle(.titleAndIcon).lineLimit(1)
  }
}

struct Transport: View {
  @Environment(Player.self) var player
  var compact = false
  var body: some View {
    HStack(spacing: compact ? 2 : 38) {
      if !compact {
        Button("上一首", systemImage: "backward.fill") { player.previousTrack() }
      }
      Button(player.playbackRequested ? "暂停" : "播放", systemImage: player.playbackRequested ? "pause.fill" : "play.fill")
      {
        player.toggle()
      }.font(.system(size: compact ? 21 : 42))
        .overlay {
          if player.buffering || player.waitingForNetwork {
            ProgressView().controlSize(compact ? .small : .regular).allowsHitTesting(false)
              .offset(y: compact ? 16 : 30)
          }
        }
      Button("下一首", systemImage: "forward.fill") { player.move(1) }
    }.font(.system(size: compact ? 19 : 28)).labelStyle(.iconOnly).buttonStyle(
      TransportHitArea(compact: compact))
  }
}

private struct TransportHitArea: ButtonStyle {
  let compact: Bool
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.frame(minWidth: compact ? 44 : 54, minHeight: 44).contentShape(Rectangle())
      .opacity(configuration.isPressed ? 0.5 : 1)
  }
}
