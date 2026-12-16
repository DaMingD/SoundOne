import CommonCrypto
import CryptoKit
import Foundation

/// Requests NetEase's in-app song URL endpoint with the signed-in session, so playable
/// tracks (including member tracks for member accounts) stream inside MusicStudio.
/// Session values stay in memory: they are read from the isolated web store per request
/// and never logged or written elsewhere.
enum CloudSongURL {
  struct Source: Equatable {
    let url: URL
    let level: String?
    let bitrate: Int?
    let format: String?
    let isTrial: Bool
    var size: Int? = nil
    var gain: Double? = nil
    var peak: Double? = nil
    /// Seconds the link stays valid, as NetEase states it (`expi`).
    var expiresIn: Int? = nil
  }
  /// Used only when NetEase does not state how long a link lasts: deliberately short.
  static let fallbackLifetime: TimeInterval = 10 * 60

  /// Quality tiers to try by default, best first.
  static let levels = ["lossless", "exhigh", "standard"]

  static func encrypt(path: String, json: String) -> String? {
    let message = "nobody" + path + "use" + json + "md5forencrypt"
    let digest = Insecure.MD5.hash(data: Data(message.utf8)).map { String(format: "%02x", $0) }
      .joined()
    let body = Data((path + "-36cd479b6b5-" + json + "-36cd479b6b5-" + digest).utf8)
    guard let sealed = aesECB(body, key: "e82ckenh8dichen8") else { return nil }
    return sealed.map { String(format: "%02X", $0) }.joined()
  }

  private static func aesECB(_ data: Data, key: String) -> Data? {
    var out = Data(count: data.count + kCCBlockSizeAES128)
    let capacity = out.count
    var written = 0
    let status = out.withUnsafeMutableBytes { o in
      data.withUnsafeBytes { d in
        Data(key.utf8).withUnsafeBytes { k in
          CCCrypt(
            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
            CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode),
            k.baseAddress, kCCKeySizeAES128, nil, d.baseAddress, data.count,
            o.baseAddress, capacity, &written)
        }
      }
    }
    guard status == kCCSuccess else { return nil }
    return out.prefix(written)
  }

  private static func component(_ value: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-_.!~*'()")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
  }

  /// A stable per-install device ID, as NetEase clients send one with every request.
  static let deviceID: String = {
    let key = "cloud.deviceID"
    if let saved = UserDefaults.standard.string(forKey: key), saved.count == 52 { return saved }
    let made = String((0..<52).map { _ in "0123456789ABCDEF".randomElement()! })
    UserDefaults.standard.set(made, forKey: key)
    return made
  }()

  /// The same app and OS identify the request in both the HTTP and payload metadata.
  private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
  private static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
  private static let systemVersion: String = {
    let v = ProcessInfo.processInfo.operatingSystemVersion
    return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
  }()

  static func eapi(
    _ path: String, data: [String: Any], session: [String: String]
  ) throws -> URLRequest {
    let now = Date().timeIntervalSince1970
    var header = [
      "os": "ios", "osver": systemVersion, "appver": version, "versioncode": build,
      "requestId": "\(Int64(now * 1000))_\(Int.random(in: 1000...9999))",
      "__csrf": session["__csrf"] ?? "",
    ]
    if let login = session["MUSIC_U"], !login.isEmpty {
      header["MUSIC_U"] = login
      header["deviceId"] = deviceID
    }
    var payload = data
    payload["header"] = header
    payload["e_r"] = false
    let json = String(
      decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
      as: UTF8.self)
    guard let params = encrypt(path: path, json: json) else { throw CloudError.response }
    let eapiPath = path.replacingOccurrences(of: "/api/", with: "/eapi/")
    guard let url = URL(string: "https://interface.music.163.com" + eapiPath) else {
      throw CloudError.response
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.timeoutInterval = 15
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue("SoundOne/\(version) (iOS \(systemVersion); build \(build))", forHTTPHeaderField: "User-Agent")
    request.setValue(
      header.keys.sorted().map { component($0) + "=" + component(header[$0] ?? "") }
        .joined(separator: "; "), forHTTPHeaderField: "Cookie")
    request.httpBody = Data(("params=" + params).utf8)
    return request
  }

  static func request(id: Int64, level: String, session: [String: String]) throws -> URLRequest {
    try eapi(
      "/api/song/enhance/player/url/v1",
      data: ["ids": "[\(id)]", "level": level, "encodeType": "flac"], session: session)
  }

  static func decode(_ data: Data, id: Int64) throws -> Source? {
    struct Reply: Decodable {
      struct Item: Decodable {
        let id: Int64
        /// The song's own status; non-200 means this song was not served (refused, no rights…).
        let code: Int?
        let url: String?
        let br: Int?
        let level: String?
        let type: String?
        let size: Int?
        let gain: Double?
        let peak: Double?
        let expi: Int?
        let freeTrialInfo: Trial?
      }
      struct Trial: Decodable {}
      let code: Int
      let data: [Item]?
    }
    let reply = try JSONDecoder().decode(Reply.self, from: data)
    if reply.code == 301 { throw ServiceError.invalidSession }
    guard reply.code == 200 else { throw LoginIssue.server(reply.code) }
    guard let item = reply.data?.first(where: { $0.id == id }) else { return nil }
    // A refusal or failure reported for the song itself is passed on with its code.
    if let code = item.code, code != 200 { throw LoginIssue.server(code) }
    // No link with a success code: not available to this account at this level (no rights or
    // member-only). Reported as unavailable; not retried at other levels.
    guard let raw = item.url, let url = URL(string: raw), let media = CloudRedirect.allowed(url) else { return nil }
    return Source(
      url: media, level: item.level, bitrate: item.br, format: item.type,
      isTrial: item.freeTrialInfo != nil, size: item.size, gain: item.gain, peak: item.peak, expiresIn: item.expi)
  }

}

extension CloudSongURL.Source {
  func resource() -> PlaybackResource {
    PlaybackResource(
      url: url, quality: CloudSongURL.quality(level),
      expiresAt: Date.now.addingTimeInterval(expiresIn.map { TimeInterval(max(0, $0)) } ?? CloudSongURL.fallbackLifetime),
      isPreview: isTrial, level: level, bitrate: bitrate, format: format?.lowercased(), size: size,
      gain: gain, peak: peak)
  }
}

extension CloudSongURL {
  static func quality(_ level: String?) -> MusicQuality {
    switch level {
    case "standard": return .standard
    case "higher", "exhigh": return .high
    case "lossless": return .lossless
    case "hires", "jyeffect", "sky", "jymaster": return .hiRes
    default: return .unknown
    }
  }
}
