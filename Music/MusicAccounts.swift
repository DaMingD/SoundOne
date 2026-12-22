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

@MainActor protocol AuthorizedMusicService: MusicService, AccountVerifier {}

@MainActor protocol AccountVerifier {
  var platform: MusicPlatform { get }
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
  @ObservationIgnored var onSessionChange: ((MusicPlatform) -> Void)?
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

  @ObservationIgnored private(set) var qqSession: QQSession?
  private(set) var restoringQQ = false
  private(set) var qqIssue: String?

  func restoreQQ(using candidate: (any AccountVerifier)? = nil) async {
    let service = candidate ?? QQAccountService()
    guard service.platform == .qq, !restoringQQ, connecting[.qq] == nil else { return }
    restoringQQ = true
    defer { restoringQQ = false }
    do {
      try await restore(using: service)
      qqIssue = nil
    } catch is CancellationError {
    } catch ServiceError.superseded {
    } catch ServiceError.invalidSession {
      qqIssue = "登录已失效，请重新扫码"
    } catch {
      qqIssue = "未能恢复 QQ 音乐，请重试"
    }
  }

  // The keychain record is written only after verification. Offline access never enables online requests.
  func savedQQOwner() -> String? {
    guard let data = try? store.read(.qq), let login = try? JSONDecoder().decode(QQSession.self, from:data),
          login.valid else { return nil }
    return login.user
  }

  func savedCloudSession() throws -> Data? { try store.read(.cloud) }

  func restore(using service: any AccountVerifier) async throws {
    let platform = service.platform
    guard connecting[platform] == nil else { throw ServiceError.superseded }
    guard let session = try store.read(platform) else {
      if platform == .qq { qqSession = nil }
      if verified.removeValue(forKey: platform) != nil { onSessionChange?(platform) }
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

  func connect(_ session: Data, using service: any AccountVerifier) async throws {
    let token = UUID()
    let platform = service.platform
    connecting[platform] = token
    defer { if connecting[platform] == token { connecting[platform] = nil } }
    try await validate(session, using: service, persist: true)
  }

  private func validate(_ session: Data, using service: any AccountVerifier, persist: Bool)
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
    if platform == .qq {
      qqIssue = nil
      let candidate = try? JSONDecoder().decode(QQSession.self, from: session)
      qqSession = candidate?.valid == true && candidate?.user == account.userID ? candidate : nil
    }
    verified[platform] = account
    onSessionChange?(platform)
  }

  func disconnect(_ platform: MusicPlatform) throws {
    revisions[platform] = UUID()
    try store.remove(platform)
    if platform == .cloud {
      prefs.removeObject(forKey: "home.binding.v1")
      prefs.removeObject(forKey: "home.localOwner.v1")
    }
    if platform == .qq { qqIssue = nil; qqSession = nil }
    verified[platform] = nil
    onSessionChange?(platform)
  }
}
