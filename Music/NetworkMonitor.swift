import Network
import Observation

/// Whether the device is online and whether the connection is cellular (or otherwise costly).
@MainActor @Observable final class NetworkMonitor {
  static let shared = NetworkMonitor()
  private(set) var connected = true
  /// Cellular, personal hotspot or a connection marked as metered.
  private(set) var expensive = false
  private(set) var constrained = false
  /// Called when the device goes from offline back to online.
  @ObservationIgnored var onRestore: (() -> Void)?
  @ObservationIgnored private let monitor = NWPathMonitor()

  private init() {
    monitor.pathUpdateHandler = { [weak self] path in
      let online = path.status == .satisfied
      let costly = path.isExpensive
      let low = path.isConstrained
      Task { @MainActor in self?.update(online: online, expensive: costly, constrained: low) }
    }
    monitor.start(queue: DispatchQueue(label: "dev.daming.MusicStudio.network"))
  }

  private func update(online: Bool, expensive: Bool, constrained: Bool) {
    let back = online && !connected
    connected = online
    self.expensive = expensive
    self.constrained = constrained
    if back { onRestore?() }
  }
}
