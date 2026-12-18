import Foundation
import Observation
import Security

struct MusicAccount: Equatable, Sendable {
  let platform: MusicPlatform
  let userID: String
  let nickname: String
  let membership: String?
  /// Profile picture, when the platform returns one.
  var avatar: URL? = nil
}

@MainActor protocol AuthorizedMusicService: MusicService {
  // Resolve identity using a candidate session before committing an account switch.
  func verify(session: Data) async throws -> MusicAccount
}

struct SessionStore: Sendable {
  let service: String
  struct Failure: Error { let status: OSStatus }

  private func key(_ platform: MusicPlatform) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrAccount as String: platform.rawValue, kSecUseDataProtectionKeychain as String: true,
    ]
  }

  func read(_ platform: MusicPlatform) throws -> Data? {
    var query = key(platform)
    query[kSecReturnData as String] = true
    var value: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &value)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = value as? Data else { throw Failure(status: status) }
    return data
  }

  func save(_ session: Data, for platform: MusicPlatform) throws {
    let query = key(platform)
    let fields = [
      kSecValueData as String: session as Any,
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    var status = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
    if status == errSecItemNotFound {
      status = SecItemAdd(query.merging(fields) { _, new in new } as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw Failure(status: status) }
  }

  func remove(_ platform: MusicPlatform) throws {
    let status = SecItemDelete(key(platform) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw Failure(status: status)
    }
  }
}

@MainActor @Observable final class MusicAccounts {
  private let prefs: UserDefaults
  private let store: SessionStore
  private(set) var verified: [MusicPlatform: MusicAccount] = [:]
  private var revisions: [MusicPlatform: UUID] = [:]
  private var connecting: [MusicPlatform: UUID] = [:]

  init(
    prefs: UserDefaults = .musicPreferences,
    store: SessionStore = .init(service: "dev.daming.MusicStudio.sessions.v1")
  ) {
    self.prefs = prefs
    #if DEBUG
      if let suite = ProcessInfo.processInfo.environment["MUSIC_TEST_SUITE"],
        suite.hasPrefix("MusicUITest.")
      {
        self.store = SessionStore(service: store.service + "." + suite)
      } else {
        self.store = store
      }
    #else
      self.store = store
    #endif
    prefs.removeObject(forKey: "demoAccounts")
  }

  func bindCache(_ folder: String, to digest: String, owner: String) {
    prefs.set(owner, forKey: "home.localOwner.v1")
    prefs.set([digest: folder], forKey: "home.binding.v1")
  }

  var localOwner: String? { prefs.string(forKey: "home.localOwner.v1") }

  func boundCache(for digest: String) -> String? {
    prefs.dictionary(forKey: "home.binding.v1")?[digest] as? String
  }

  func savedCloudSession() throws -> Data? { try store.read(.cloud) }

  func restore(using service: any AuthorizedMusicService) async throws {
    let platform = service.platform
    guard connecting[platform] == nil else { throw ServiceError.superseded }
    guard let session = try store.read(platform) else {
      verified[platform] = nil
      return
    }
    do {
      try await validate(session, using: service, persist: false)
    } catch ServiceError.invalidSession {
      try Task.checkCancellation()
      try disconnect(platform)
      throw ServiceError.invalidSession
    }
  }

  func connect(_ session: Data, using service: any AuthorizedMusicService) async throws {
    let token = UUID()
    let platform = service.platform
    connecting[platform] = token
    defer { if connecting[platform] == token { connecting[platform] = nil } }
    try await validate(session, using: service, persist: true)
  }

  private func validate(_ session: Data, using service: any AuthorizedMusicService, persist: Bool)
    async throws
  {
    guard !session.isEmpty else { throw ServiceError.invalidSession }
    let platform = service.platform
    let revision = UUID()
    revisions[platform] = revision
    let account: MusicAccount
    do {
      account = try await service.verify(session: session)
    } catch {
      try Task.checkCancellation()
      guard revisions[platform] == revision else { throw ServiceError.superseded }
      throw error
    }
    try Task.checkCancellation()
    guard revisions[platform] == revision else { throw ServiceError.superseded }
    guard account.platform == platform, !account.userID.isEmpty else {
      throw ServiceError.invalidSession
    }
    if persist { try store.save(session, for: platform) }
    verified[platform] = account
  }

  func disconnect(_ platform: MusicPlatform) throws {
    revisions[platform] = UUID()
    try store.remove(platform)
    if platform == .cloud {
      prefs.removeObject(forKey: "home.binding.v1")
      prefs.removeObject(forKey: "home.localOwner.v1")
    }
    verified[platform] = nil
  }
}
