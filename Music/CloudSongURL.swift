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
  }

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

  /// Builds a signed eapi request. Signed-in requests carry the web session the way NetEase's
  /// desktop client does, which is what a web sign-in cookie belongs to.
  static func eapi(
    _ path: String, data: [String: Any], session: [String: String]
  ) throws -> URLRequest {
    let now = Date().timeIntervalSince1970
    let signedIn = session["MUSIC_U"] != nil
    var header: [String: String]
    if signedIn {
      header = [
        "osver": "Microsoft-Windows-10-Professional-build-19045-64bit", "deviceId": deviceID,
        "os": "pc", "appver": "3.1.17.204416", "versioncode": "140", "mobilename": "",
        "buildver": String(Int(now)), "resolution": "1920x1080", "__csrf": session["__csrf"] ?? "",
        "channel": "netease", "requestId": "\(Int64(now * 1000))_\(Int.random(in: 1000...9999))",
      ]
      header["MUSIC_U"] = session["MUSIC_U"]
    } else {
      // Anonymous requests present as the iPhone client.
      header = [
        "os": "ios", "appver": "9.0.90", "osver": "18.0", "buildver": String(Int(now)),
        "channel": "distribution", "requestId": "\(Int64(now * 1000))_0000", "__csrf": "",
      ]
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
    request.setValue(
      signedIn
        ? "NeteaseMusic 9.0.90/5038 (iPhone; iOS 16.2; zh_CN)"
        : "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
      forHTTPHeaderField: "User-Agent")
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
        let url: String?
        let br: Int?
        let level: String?
        let type: String?
        let size: Int?
        let gain: Double?
        let peak: Double?
        let freeTrialInfo: Trial?
      }
      struct Trial: Decodable {}
      let code: Int
      let data: [Item]?
    }
    let reply = try JSONDecoder().decode(Reply.self, from: data)
    if reply.code == 301 { throw ServiceError.invalidSession }
    guard reply.code == 200 else { throw LoginIssue.server(reply.code) }
    guard let item = reply.data?.first(where: { $0.id == id }), let raw = item.url,
      let url = URL(string: raw), let media = CloudRedirect.allowed(url)
    else { return nil }
    return Source(
      url: media, level: item.level, bitrate: item.br, format: item.type,
      isTrial: item.freeTrialInfo != nil, size: item.size, gain: item.gain, peak: item.peak)
  }

}

extension CloudSongURL.Source {
  func resource() -> PlaybackResource {
    PlaybackResource(
      url: url, quality: CloudSongURL.quality(level), expiresAt: Date.now.addingTimeInterval(20 * 60),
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
