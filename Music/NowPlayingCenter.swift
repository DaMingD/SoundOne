import MediaPlayer
import UIKit

/// Lock screen, Control Center, headphone, CarPlay-style and Bluetooth controls, plus the
/// "Now Playing" card with real artwork.
@MainActor final class RemoteControl {
  private weak var player: Player?
  private var artworkFor: Int?
  private var artwork: MPMediaItemArtwork?
  private var artworkTask: Task<Void, Never>?

  func attach(_ player: Player) {
    self.player = player
    let c = MPRemoteCommandCenter.shared()
    c.playCommand.addTarget { [weak self] _ in self?.run { $0.requestPlay() } ?? .commandFailed }
    c.pauseCommand.addTarget { [weak self] _ in self?.run { $0.pauseIfPlaying() } ?? .commandFailed }
    c.togglePlayPauseCommand.addTarget { [weak self] _ in self?.run { $0.toggle() } ?? .commandFailed }
    c.nextTrackCommand.addTarget { [weak self] _ in self?.run { $0.move(1) } ?? .commandFailed }
    c.previousTrackCommand.addTarget { [weak self] _ in self?.run { $0.previousTrack() } ?? .commandFailed }
    c.changePlaybackPositionCommand.addTarget { [weak self] event in
      guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
      return self?.run { $0.seek(event.positionTime) } ?? .commandFailed
    }
    c.likeCommand.localizedTitle = "喜欢"
    c.likeCommand.localizedShortTitle = "喜欢"
    c.likeCommand.addTarget { [weak self] _ in self?.run { $0.like() } ?? .commandFailed }
    c.changeRepeatModeCommand.addTarget { [weak self] event in
      guard let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
      return self?.run {
        switch event.repeatType {
        case .one: $0.setMode(.repeatOne)
        case .all: $0.setMode(.repeatAll)
        default: $0.setMode(.sequence)
        }
      } ?? .commandFailed
    }
    c.changeShuffleModeCommand.addTarget { [weak self] event in
      guard let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
      return self?.run { $0.setMode(event.shuffleType == .off ? .sequence : .shuffle) } ?? .commandFailed
    }
    c.skipForwardCommand.isEnabled = false
    c.skipBackwardCommand.isEnabled = false
  }

  private func run(_ action: (Player) -> Void) -> MPRemoteCommandHandlerStatus {
    guard let player, player.current.isOnline else { return .noActionableNowPlayingItem }
    action(player)
    return .success
  }

  /// Updates the Now Playing card. `artwork` reloads the cover for a new song.
  func refresh(_ player: Player, artwork reload: Bool = false) {
    let song = player.current
    guard song.isOnline else { return clear() }
    let c = MPRemoteCommandCenter.shared()
    c.likeCommand.isActive = player.favorite
    c.changeRepeatModeCommand.currentRepeatType =
      player.mode == .repeatOne ? .one : player.mode == .repeatAll ? .all : .off
    c.changeShuffleModeCommand.currentShuffleType = player.mode == .shuffle ? .items : .off
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: song.title,
      MPMediaItemPropertyArtist: song.artist,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: player.playbackTime,
      MPNowPlayingInfoPropertyPlaybackRate: player.advancing ? 1.0 : 0.0,
      MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
      MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
    ]
    if player.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = player.duration }
    if let album = song.remote?.album { info[MPMediaItemPropertyAlbumTitle] = album }
    if let i = player.queue.firstIndex(of: song) {
      info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = i
      info[MPNowPlayingInfoPropertyPlaybackQueueCount] = player.queue.count
    }
    if artworkFor == song.id, let artwork { info[MPMediaItemPropertyArtwork] = artwork }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    MPNowPlayingInfoCenter.default().playbackState = player.advancing ? .playing : .paused
    if reload || artworkFor != song.id { loadArtwork(song.id, player) }
  }

  private func loadArtwork(_ id: Int, _ player: Player) {
    artworkTask?.cancel()
    if artworkFor != id {
      artworkFor = nil
      artwork = nil
    }
    artworkTask = Task { [weak self] in
      guard let image = await OnlineCatalog.shared.loadImage(id), !Task.isCancelled else { return }
      guard let self, player.current.id == id else { return }
      self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
      self.artworkFor = id
      if var info = MPNowPlayingInfoCenter.default().nowPlayingInfo {
        info[MPMediaItemPropertyArtwork] = self.artwork
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
      }
    }
  }

  func clear() {
    artworkTask?.cancel()
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    MPNowPlayingInfoCenter.default().playbackState = .stopped
  }
}
