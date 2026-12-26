import Network
import Observation

/// Whether the device is online and whether the connection is cellular (or otherwise costly).
@MainActor @Observable final class NetworkMonitor {
  static let shared = NetworkMonitor()
  private(set) var connected = true
  private(set) var recovery = 0
  /// Cellular, personal hotspot or a connection marked as metered.
  private(set) var expensive = false
  private(set) var constrained = false
  enum Link: String, Codable, Sendable {
    case unknown, offline, wifi, cellular, wired, other
  }
  private(set) var link: Link = .unknown
  /// Fired once per real reconnect or interface change, never on the first online sample.
  @ObservationIgnored var onCostChange: (() -> Void)?
  @ObservationIgnored var onRestore: (() -> Void)?
  @ObservationIgnored private let monitor = NWPathMonitor()

  init(monitoring: Bool = true) {
    guard monitoring else { return }
    monitor.pathUpdateHandler = { [weak self] path in
      let online = path.status == .satisfied
      let link: Link = !online ? .offline : path.usesInterfaceType(.wifi) ? .wifi :
        path.usesInterfaceType(.cellular) ? .cellular : path.usesInterfaceType(.wiredEthernet) ? .wired : .other
      let costly = path.isExpensive
      let low = path.isConstrained
      Task { @MainActor in self?.update(link, expensive: costly, constrained: low) }
    }
    monitor.start(queue: DispatchQueue(label: "dev.daming.MusicStudio.network"))
  }

  func update(_ next: Link, expensive: Bool = false, constrained: Bool = false) {
    let back = next != .offline && next != .unknown && link != .unknown && link != next
    let costChanged = expensive != self.expensive || constrained != self.constrained || connected != (next != .offline)
    link = next
    connected = next != .offline
    self.expensive = expensive
    self.constrained = constrained
    if costChanged { onCostChange?() }
    if back { recovery += 1; onRestore?() }
  }
}
