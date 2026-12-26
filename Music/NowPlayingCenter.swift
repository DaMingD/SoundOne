import MediaPlayer
import UIKit
import os

/// One owner for the system Now Playing card, including Control Center and headset commands.
@MainActor final class RemoteControl {
  enum Action: Sendable {
    case play, pause, toggle, next, previous, seek(Double), like(Bool)
    case repeatMode(MPRepeatType), shuffle(Bool), scan(forward: Bool, began: Bool)
  }

  private static weak var active: RemoteControl?
  private static var targets: [(MPRemoteCommand, Any)] = []
  private weak var player: Player?
  // A restored account can be on the very same track as the outgoing account.
  private let displayed = OSAllocatedUnfairLock(initialState: (id: Int?.none, session: UUID()))
  private var artwork: MPMediaItemArtwork?
  private var artworkTask: Task<Void, Never>?
  private var coverURL: URL?
  private var lastUpdate = ContinuousClock.now
  private var elapsed = 0.0
  private var rate = 0.0
  private var scanTask: Task<Void, Never>?
  private var scanningForward: Bool?

  func attach(_ player: Player) {
    Self.active?.clear()
    Self.active = self
    self.player = player
    let c = MPRemoteCommandCenter.shared()
    for (command, token) in Self.targets { command.removeTarget(token) }
    Self.targets.removeAll()
    func bind(_ command: MPRemoteCommand, _ decode: @escaping @Sendable (MPRemoteCommandEvent) -> Action?) {
      let displayed = self.displayed
      let token = command.addTarget { @Sendable [weak self] event in
        guard let action = decode(event) else { return .commandFailed }
        let item = displayed.withLock { $0 }
        guard let id = item.id else { return .noActionableNowPlayingItem }
        if Thread.isMainThread {
          return MainActor.assumeIsolated { self?.perform(action, for: id) ?? .commandFailed }
        }
        DispatchQueue.main.async { [weak self] in
          guard displayed.withLock({ $0.session == item.session }) else { return }
          _ = self?.perform(action, for: id)
        }
        return .success
      }
      Self.targets.append((command, token))
    }
    bind(c.playCommand) { _ in .play }
    bind(c.pauseCommand) { _ in .pause }
    bind(c.togglePlayPauseCommand) { _ in .toggle }
    bind(c.nextTrackCommand) { _ in .next }
    bind(c.previousTrackCommand) { _ in .previous }
    bind(c.changePlaybackPositionCommand) { event in
      (event as? MPChangePlaybackPositionCommandEvent).map { .seek($0.positionTime) }
    }
    bind(c.seekForwardCommand) { event in
      (event as? MPSeekCommandEvent).map { .scan(forward: true, began: $0.type == .beginSeeking) }
    }
    bind(c.seekBackwardCommand) { event in
      (event as? MPSeekCommandEvent).map { .scan(forward: false, began: $0.type == .beginSeeking) }
    }
    c.likeCommand.localizedTitle = "喜欢"
    c.likeCommand.localizedShortTitle = "喜欢"
    bind(c.likeCommand) { event in
      (event as? MPFeedbackCommandEvent).map { .like(!$0.isNegative) }
    }
    bind(c.changeRepeatModeCommand) { event in
      (event as? MPChangeRepeatModeCommandEvent).map { .repeatMode($0.repeatType) }
    }
    bind(c.changeShuffleModeCommand) { event in
      (event as? MPChangeShuffleModeCommandEvent).map { .shuffle($0.shuffleType != .off) }
    }
    c.skipForwardCommand.isEnabled = false
    c.skipBackwardCommand.isEnabled = false
    clear()
  }

  func perform(_ action: Action, for id: Int) -> MPRemoteCommandHandlerStatus {
    guard Self.active === self, let player, player.current.isOnline else { return .noActionableNowPlayingItem }
    switch action {
    case .play:
      player.requestPlay()
      if !player.playbackRequested { return .commandFailed }
    case .pause: player.pauseIfPlaying()
    case .toggle:
      let requested = player.playbackRequested
      player.toggle()
      if !requested && !player.playbackRequested { return .commandFailed }
    case .next:
      guard player.queue.count > 1 || player.roaming else { return .commandFailed }
      player.move(1, autoplay: player.playbackRequested)
    case .previous: player.previousTrack(autoplay: player.playbackRequested)
    case .scan(let forward, let began):
      guard player.current.id == id else { return .commandFailed }
      if !began {
        if scanningForward == forward { stopScan(); player.save() }
      } else {
        guard player.duration > 0 else { return .commandFailed }
        if scanningForward != forward { startScan(forward: forward, id: id) }
      }
    case .seek(let seconds):
      guard seconds.isFinite, seconds >= 0, player.duration > 0, player.current.id == id else { return .commandFailed }
      player.seek(seconds, for: id)
      if player.current.id != id { return .commandFailed }
    case .like(let desired):
      guard player.current.id == id else { return .commandFailed }
      let sources = player.likedSources(player.current)
      if desired == !sources.isEmpty { return .success }
      guard sources.count < 2 else { return .commandFailed }
      let target = sources.first ?? player.current
      if target.platform == .qq {
        guard player.musicAccounts?.qqSession != nil, target.remote != nil else { return .commandFailed }
        player.like()
        return .success
      }
      player.like()
      guard player.favorite == desired else { return .commandFailed }
    case .repeatMode(let type):
      guard !player.roaming else { return .commandFailed }
      if type == .one { player.setMode(.repeatOne) }
      else if type == .all { player.setMode(.repeatAll) }
      else if player.mode != .shuffle { player.setMode(.sequence) }
    case .shuffle(let enabled):
      guard !player.roaming else { return .commandFailed }
      if enabled { player.setMode(.shuffle) }
      else if player.mode == .shuffle { player.setMode(.sequence) }
    }
    return .success
  }

  func stopScan() {
    scanTask?.cancel()
    scanTask = nil
    scanningForward = nil
  }

  // Headsets may send one begin/end pair rather than repeated skip events.
  // Bound the operation even if a disconnected device loses its end event.
  private func startScan(forward: Bool, id: Int) {
    stopScan()
    scanningForward = forward
    scanTask = Task { [weak self] in
      for tick in 0..<60 {
        guard !Task.isCancelled, let player = self?.player, player.current.id == id else { return }
        let step = tick < 6 ? 5.0 : 10.0
        let end = max(0, player.duration - 0.1)
        let target = min(end, max(0, player.playbackTime + (forward ? step : -step)))
        player.seek(target, persist: false, for: id)
        if target <= 0 || target >= end { break }
        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
      }
      guard !Task.isCancelled else { return }
      self?.player?.save()
      self?.stopScan()
    }
  }

  /// The system extrapolates the clock. Only correct drift, not every playback tick.
  func reconcile(_ player: Player, now: ContinuousClock.Instant = .now) {
    let delta = lastUpdate.duration(to: now).components
    let seconds = Double(delta.seconds) + Double(delta.attoseconds) / 1e18
    if (rate > 0) != player.advancing || abs(player.playbackTime - elapsed - rate * seconds) > 0.5 {
      refresh(player)
    }
  }

  func refresh(_ player: Player, artwork reload: Bool = false) {
    guard Self.active === self, self.player === player else { return }
    let song = player.current
    guard song.isOnline else { return clear() }
    let changed = displayed.withLock { previous in
      defer { previous.id = song.id }
      return previous.id != song.id
    }
    if changed { stopScan() }
    let track = song.remote
    if changed || coverURL != track?.artwork {
      artwork = nil
      coverURL = track?.artwork
      loadArtwork(song.id)
    } else if reload && artwork == nil && artworkTask == nil {
      loadArtwork(song.id)
    }
    let c = MPRemoteCommandCenter.shared()
    c.playCommand.isEnabled = true
    c.pauseCommand.isEnabled = true
    c.togglePlayPauseCommand.isEnabled = true
    c.changePlaybackPositionCommand.isEnabled = player.duration > 0
    c.seekForwardCommand.isEnabled = player.duration > 0
    c.seekBackwardCommand.isEnabled = player.duration > 0
    c.nextTrackCommand.isEnabled = player.queue.count > 1 || player.roaming
    c.previousTrackCommand.isEnabled = !player.queue.isEmpty
    c.likeCommand.isEnabled = true
    c.likeCommand.isActive = player.favorite
    c.changeRepeatModeCommand.isEnabled = !player.roaming
    c.changeShuffleModeCommand.isEnabled = !player.roaming
    c.changeRepeatModeCommand.currentRepeatType = player.roaming ? .off :
      player.mode == .repeatOne ? .one : player.mode == .repeatAll ? .all : .off
    c.changeShuffleModeCommand.currentShuffleType = !player.roaming && player.mode == .shuffle ? .items : .off

    lastUpdate = .now
    elapsed = max(0, player.playbackTime)
    if player.duration > 0 { elapsed = min(elapsed, player.duration) }
    rate = player.advancing ? 1 : 0
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: song.title,
      MPMediaItemPropertyArtist: song.artist,
      MPNowPlayingInfoPropertyExternalContentIdentifier: "\(song.platform.rawValue):\(song.id)",
      MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
      MPNowPlayingInfoPropertyPlaybackRate: rate,
      MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
      MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
    ]
    if player.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = player.duration }
    if let number = track?.trackNumber { info[MPMediaItemPropertyAlbumTrackNumber] = number }
    if let album = track?.album { info[MPMediaItemPropertyAlbumTitle] = album }
    if let i = player.queue.firstIndex(of: song) {
      info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = i
      info[MPNowPlayingInfoPropertyPlaybackQueueCount] = player.queue.count
    }
    if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    MPNowPlayingInfoCenter.default().playbackState = player.advancing ? .playing : .paused
  }

  var imageLoader: (Int) async -> UIImage? = { await OnlineCatalog.shared.loadImage($0) }

  private func loadArtwork(_ id: Int) {
    artworkTask?.cancel()
    let loader = imageLoader
    artworkTask = Task { [weak self] in
      let image = await loader(id)
      guard !Task.isCancelled, let self, Self.active === self else { return }
      self.artworkTask = nil
      guard let image, let player = self.player, player.current.id == id else { return }
      self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
      // Rebuild elapsed time and rate instead of republishing the old clock with the new image.
      self.refresh(player)
    }
  }

  func clear() {
    guard Self.active === self else { return }
    stopScan()
    displayed.withLock { $0 = (nil, UUID()) }
    artworkTask?.cancel()
    artworkTask = nil
    coverURL = nil
    artwork = nil
    for (command, _) in Self.targets { command.isEnabled = false }
    let c = MPRemoteCommandCenter.shared()
    c.likeCommand.isActive = false
    c.changeRepeatModeCommand.currentRepeatType = .off
    c.changeShuffleModeCommand.currentShuffleType = .off
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    MPNowPlayingInfoCenter.default().playbackState = .stopped
  }
}
