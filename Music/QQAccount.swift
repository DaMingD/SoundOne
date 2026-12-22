import SwiftUI
import WebKit

enum QQLoginMethod: String, Codable, CaseIterable, Identifiable {
  case qq = "QQ", wechat = "微信"
  var id: Self { self }
}

struct QQSession: Codable {
  let method: QQLoginMethod
  let user: String
  let key: String
  var phoneLoginType: Int? = nil
  var loginLabel: String { phoneLoginType == nil ? method.rawValue + " 登录" : "手机号登录" }
  var encryptedUser: String? = nil

  var valid: Bool {
    !user.isEmpty && user.utf8.allSatisfy { (48...57).contains($0) } && user != "0"
      && !key.isEmpty && key.utf8.allSatisfy { (33...126).contains($0) && $0 != 59 }
  }
}

final class QQRedirectPolicy: NSObject, URLSessionTaskDelegate {
  // OAuth returns a Location to inspect. Never forward a session to a redirect destination.
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }
}

@MainActor final class QQAccountService: AccountVerifier {
  let platform = MusicPlatform.qq
  enum Failure: Error {
    case response, expired, rejected, exchange, missingTicket, missingCookie
    case graphConsent, graphError, graphLoop, graphPage(Int)
    case noRedirect(Int), malformedURL, unexpectedScheme, unexpectedAuthority, graphRedirect, loginRedirect, otherHost, unexpectedPath, missingState, mismatchedState, missingCode, authorizationError
  }
  enum Poll: Equatable { case waiting, scanned, authorized(String) }
  struct Challenge {
    let method: QQLoginMethod
    let image: Data
    let identifier: String
  }

  typealias Consent = @MainActor (URL, [HTTPCookie]) async throws -> URL
  var presentConsent: Consent?
  var stage: ((String) -> Void)?
  private let includeAppFriends: Bool
  private var loginSession: (uid: String, sid: String)?
  private let session: URLSession
  init(configuration config: URLSessionConfiguration = .ephemeral, includeAppFriends: Bool = false) {
    self.includeAppFriends = includeAppFriends
    config.urlCache = nil
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.timeoutIntervalForRequest = 40
    config.timeoutIntervalForResource = 45
    session = URLSession(configuration: config, delegate: QQRedirectPolicy(), delegateQueue: nil)
  }
  deinit { session.invalidateAndCancel() }

  private static let wxApp = "wx48db31d50e334801"
  private static let qqApp = "100497308"
  private static let callback = "https://y.qq.com/portal/wx_redirect.html"
  private static let ref = "https://xui.ptlogin2.qq.com/"
  private static var stamp: String { String(Int64(Date.now.timeIntervalSince1970 * 1000)) }
  private static func token(_ value: String, seed: UInt32 = 0) -> String {
    String(value.utf8.reduce(seed) { ($0 &* 33 &+ UInt32($1)) & 0x7fffffff })
  }

  private static func form(_ params: [String: String]) -> String {
    // Encode nested redirect URLs as one form field, including their own query delimiters.
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    func encode(_ value: String) -> String {
      value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }
    return params.map { encode($0.key) + "=" + encode($0.value) }.joined(separator: "&")
  }

  private func send(_ url: String, query: [String: String] = [:], ref: String? = nil,
                    cookie: String? = nil, form: [String: String]? = nil, json: [String: Any]? = nil,
                    redirect: Bool = false) async throws -> (Data, HTTPURLResponse) {
    try Task.checkCancellation()
    guard let endpoint = URL(string: url + (query.isEmpty ? "" : "?" + Self.form(query))) else { throw Failure.response }
    var request = URLRequest(url: endpoint)
    request.setValue(ref, forHTTPHeaderField: "Referer")
    request.setValue(cookie, forHTTPHeaderField: "Cookie")
    if let form {
      request.httpMethod = "POST"
      request.httpBody = Data(Self.form(form).utf8)
      request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    } else if let json {
      request.httpMethod = "POST"
      request.httpBody = try JSONSerialization.data(withJSONObject: json)
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let (data, response) = try await session.data(for: request)
    try Task.checkCancellation()
    guard let http = response as? HTTPURLResponse,
          http.statusCode == 200 || (redirect && [301,302,303,307,308].contains(http.statusCode))
    else { throw Failure.response }
    return (data, http)
  }

  private func cookies(_ http: HTTPURLResponse) -> [HTTPCookie] {
    guard let url = http.url, let header = http.value(forHTTPHeaderField: "Set-Cookie") else { return [] }
    return HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url)
  }

  // Prepare only the QQ login attempt. A one-time authorization code must never be retried.
  func prepareQQ() async throws {
    loginSession = nil
    for attempt in 0...1 {
      do {
        stage?("session")
        let result = try await api("music.getSession.session", "GetSession",
                                   params: ["uid":"", "caller":2, "vkey":0])
        guard let info = result["session"] as? [String: Any],
              let uid = info["uid"] as? String ?? (info["uid"] as? NSNumber)?.stringValue,
              !uid.isEmpty, let sid = info["sid"] as? String, !sid.isEmpty else { throw Failure.response }
        loginSession = (uid, sid)
        stage?("preflight")
        _ = try await api("music.pf_song_detail_svr", "get_song_detail_yqq", params: ["song_id":97773])
        return
      } catch {
        loginSession = nil
        try Task.checkCancellation()
        guard attempt == 0, let network = error as? URLError,
              [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(network.code) else { throw error }
        try await Task.sleep(for: .seconds(2))
      }
    }
  }

  func challenge(_ method: QQLoginMethod) async throws -> Challenge {
    switch method {
    case .qq:
      try await prepareQQ()
      stage?("qr")
      let (image, response) = try await send("https://ssl.ptlogin2.qq.com/ptqrshow", query: [
        "appid":"716027609", "e":"2", "l":"M", "s":"3", "d":"72", "v":"4",
        "t":String(Double.random(in: 0..<1)), "daid":"383", "pt_3rd_aid":Self.qqApp], ref: Self.ref)
      guard let value = cookies(response).first(where: { $0.name == "qrsig" })?.value, !value.isEmpty
      else { throw Failure.response }
      return Challenge(method: method, image: image, identifier: value)
    case .wechat:
      let (html, _) = try await send("https://open.weixin.qq.com/connect/qrconnect", query: [
        "appid":Self.wxApp, "redirect_uri":Self.callback + "?login_type=2&surl=https://y.qq.com/",
        "response_type":"code", "scope":"snsapi_login", "state":UUID().uuidString,
        "href":"https://y.qq.com/mediastyle/music_v17/src/css/popup_wechat.css"], ref: "https://y.qq.com/")
      let text = String(decoding: html, as: UTF8.self)
      guard let match = text.firstMatch(of: #/(?:uuid=|/connect/qrcode/)([a-zA-Z0-9_-]{8,80})/#)
      else { throw Failure.response }
      let id = String(match.1)
      let (image, _) = try await send("https://open.weixin.qq.com/connect/qrcode/" + id, ref: "https://open.weixin.qq.com/")
      return Challenge(method: method, image: image, identifier: id)
    }
  }

  static func parse(_ text: String, method: QQLoginMethod) throws -> Poll {
    let status: String
    let payload: String
    switch method {
    case .qq:
      guard let match = text.firstMatch(of: #/ptuiCB\('([0-9]+)',\s*'[^']*',\s*'([^']*)'/#) else { throw Failure.response }
      status = String(match.1)
      payload = String(match.2)
    case .wechat:
      guard let match = text.firstMatch(of: #/window\.wx_errcode=([0-9]+);\s*window\.wx_code='([^']*)'/#) else { throw Failure.response }
      status = String(match.1)
      payload = String(match.2)
    }
    switch (method, status) {
    case (.qq, "66"), (.wechat, "408"): return .waiting
    case (.qq, "67"), (.wechat, "404"): return .scanned
    case (.qq, "65"), (.wechat, "402"): throw Failure.expired
    case (.qq, "68"), (.wechat, "403"): throw Failure.rejected
    case (.qq, "0"), (.wechat, "405"):
      guard !payload.isEmpty else { throw Failure.response }
      return .authorized(payload)
    default: throw Failure.response
    }
  }

  func poll(_ qr: Challenge) async throws -> Poll {
    let data: Data
    do {
      switch qr.method {
      case .qq:
        data = try await send("https://ssl.ptlogin2.qq.com/ptqrlogin", query: [
          "u1":"https://graph.qq.com/oauth2.0/login_jump", "ptqrtoken":Self.token(qr.identifier),
          "ptredirect":"0", "h":"1", "t":"1", "g":"1", "from_ui":"1", "ptlang":"2052",
          "action":"0-0-" + Self.stamp, "js_ver":"20102616", "js_type":"1", "pt_uistyle":"40",
          "aid":"716027609", "daid":"383", "pt_3rd_aid":Self.qqApp, "has_onekey":"1"],
          ref: Self.ref, cookie: "qrsig=" + qr.identifier).0
      case .wechat:
        data = try await send("https://lp.open.weixin.qq.com/connect/l/qrconnect",
                                query: ["uuid":qr.identifier, "_":Self.stamp], ref: "https://open.weixin.qq.com/").0
      }
    } catch URLError.timedOut {
      // Only retry status checks. The caller owns the QR deadline and polling interval.
      try Task.checkCancellation()
      return .waiting
    }
    return try Self.parse(String(decoding: data, as: UTF8.self), method: qr.method)
  }

  private static func checkedLocation(_ location: String) throws -> URLComponents {
    guard let parts = URLComponents(string: location), let host = parts.host?.lowercased() else {
      throw Failure.malformedURL
    }
    guard parts.scheme?.lowercased() == "https" else { throw Failure.unexpectedScheme }
    guard parts.port == nil || parts.port == 443, parts.user == nil, parts.password == nil else {
      throw Failure.unexpectedAuthority
    }
    guard !host.isEmpty else { throw Failure.malformedURL }
    return parts
  }

  static func callbackCode(_ location: String, state: String) throws -> String {
    let parts = try checkedLocation(location)
    switch parts.host?.lowercased() {
    case "y.qq.com": break
    case "graph.qq.com": throw Failure.graphRedirect
    case "xui.ptlogin2.qq.com", "ssl.ptlogin2.qq.com": throw Failure.loginRedirect
    default: throw Failure.otherHost
    }
    guard parts.percentEncodedPath == "/portal/wx_redirect.html" else { throw Failure.unexpectedPath }
    let items = parts.queryItems ?? []
    if items.contains(where: { $0.name == "error" }) { throw Failure.authorizationError }
    let states = items.filter { $0.name == "state" }
    guard let returned = states.first?.value, !returned.isEmpty else { throw Failure.missingState }
    guard states.count == 1, returned == state else { throw Failure.mismatchedState }
    let codes = items.filter { $0.name == "code" }
    guard codes.count == 1, let code = codes.first?.value, !code.isEmpty else { throw Failure.missingCode }
    return code
  }

  private func qqCode(_ response: String) async throws -> String {
    guard let items = URLComponents(string: response)?.queryItems,
          let uid = items.first(where: { $0.name == "uin" })?.value,
          let ticket = items.first(where: { $0.name == "ptsigx" })?.value,
          !uid.isEmpty, !ticket.isEmpty else { throw Failure.missingTicket }
    stage?("ticket")
    let (_, checked) = try await send("https://ssl.ptlogin2.graph.qq.com/check_sig", query: [
      "uin":uid, "pttype":"1", "service":"ptqrlogin", "nodirect":"0", "ptsigx":ticket,
      "s_url":"https://graph.qq.com/oauth2.0/login_jump", "ptlang":"2052", "ptredirect":"100",
      "aid":"716027609", "daid":"383", "j_later":"0", "low_login_hour":"0", "regmaster":"0",
      "pt_login_type":"3", "pt_aid":"0", "pt_aaid":"16", "pt_light":"0", "pt_3rd_aid":Self.qqApp],
      ref: Self.ref, redirect: true)
    // Keep this exchange isolated. Apply replacements and deletions before selecting
    // cookies for the actual OAuth path, so the token and header use the same key.
    let endpoint = "https://graph.qq.com/oauth2.0/authorize"
    guard let destination = URL(string: endpoint),
          let jar = URLSessionConfiguration.ephemeral.httpCookieStorage else { throw Failure.missingCookie }
    for cookie in cookies(checked) {
      let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
      if domain == "qq.com" || domain == "graph.qq.com" { jar.setCookie(cookie) }
    }
    let values = jar.cookies(for: destination) ?? []
    let keys = values.filter { $0.name == "p_skey" }
    guard keys.count == 1, let key = keys.first?.value, !key.isEmpty else { throw Failure.missingCookie }
    let state = UUID().uuidString
    var form = [
      "response_type":"code", "client_id":Self.qqApp,
      "redirect_uri":Self.callback + "?login_type=1&surl=https://y.qq.com/",
      "scope":"get_user_info", "state":state, "switch":"", "from_ptlogin":"1",
      "src":"1", "update_auth":"1", "g_tk":Self.token(key, seed: 5381),
      "auth_time":String(Int64(Date.now.timeIntervalSince1970) * 1000), "ui":UUID().uuidString.lowercased()
    ]
    if includeAppFriends {
      form["scope"] = "get_user_info,get_app_friends"
      form["openapi"] = "1010_1030"
    }
    stage?("authorize")
    let (_, auth) = try await send(endpoint, cookie: HTTPCookie.requestHeaderFields(with: values)["Cookie"],
                                   form: form, redirect: true)
    return try await resolveAuthorization(auth, state: state, jar: jar)
  }

  // Follow only the known QQ login handoff, once. Never replay the authorization POST.
  func resolveAuthorization(_ auth: HTTPURLResponse, state: String, jar: HTTPCookieStorage) async throws -> String {
    var response = auth
    for step in 0...1 {
      guard let location = response.value(forHTTPHeaderField: "Location"), !location.isEmpty else {
        if step == 1 { throw Failure.graphPage(response.statusCode) }
        throw Failure.noRedirect(response.statusCode)
      }
      let parts = try Self.checkedLocation(location)
      guard parts.host?.lowercased() == "graph.qq.com" else {
        return try Self.callbackCode(location, state: state)
      }
      let items = parts.queryItems ?? []
      if items.contains(where: { ["error", "error_code", "error_description"].contains($0.name) }) {
        throw Failure.graphError
      }
      switch parts.percentEncodedPath {
      case "/oauth2.0/show", "/oauth2.0/authorize":
        guard let presentConsent else { throw Failure.graphConsent }
        let page = try Self.consentURL(parts, state: state, includeAppFriends: includeAppFriends)
        for cookie in cookies(response) where cookie.domain.lowercased() == ".graph.qq.com" ||
          cookie.domain.lowercased() == "graph.qq.com" { jar.setCookie(cookie) }
        let callback = try await presentConsent(page, jar.cookies(for: page) ?? [])
        try Task.checkCancellation()
        return try Self.callbackCode(callback.absoluteString, state: state)
      case "/oauth2.0/login_jump": break
      default: throw Failure.graphRedirect
      }
      guard step == 0 else { throw Failure.graphLoop }
      guard [301, 302, 303].contains(response.statusCode), let url = parts.url,
            parts.fragment == nil, !items.contains(where: { $0.name == "code" }) else { throw Failure.graphRedirect }
      let states = items.filter { $0.name == "state" }
      guard states.isEmpty || (states.count == 1 && states[0].value == state) else { throw Failure.mismatchedState }
      let header = HTTPCookie.requestHeaderFields(with: jar.cookies(for: url) ?? [])["Cookie"]
      response = try await send(url.absoluteString, cookie: header, redirect: true).1
    }
    throw Failure.graphLoop
  }

  static func consentURL(_ parts: URLComponents, state: String, includeAppFriends: Bool = false) throws -> URL {
    let expected = [
      "client_id": qqApp, "response_type": "code", "state": state,
      "scope": includeAppFriends ? "get_user_info,get_app_friends" : "get_user_info",
      "redirect_uri": callback + "?login_type=1&surl=https://y.qq.com/"
    ]
    var page = parts
    let items = parts.queryItems ?? []
    guard parts.host?.lowercased() == "graph.qq.com", parts.scheme == "https",
          parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
          ["/oauth2.0/show", "/oauth2.0/authorize"].contains(parts.percentEncodedPath),
          parts.fragment == nil, !items.contains(where: { $0.name == "code" }) else { throw Failure.graphRedirect }
    for (name, value) in expected {
      let fields = items.filter { $0.name == name }
      if !fields.isEmpty && (fields.count != 1 || fields.first?.value != value) { throw Failure.graphError }
    }
    // Let QQ choose the mobile login or consent screen for this session.
    page.path = "/oauth2.0/authorize"
    page.percentEncodedQuery = form(expected.merging(["display": "mobile"]) { _, new in new })
    guard let url = page.url else { throw Failure.malformedURL }
    return url
  }

  private func api(_ module: String, _ method: String, params: [String: Any], methodID: String? = nil,
                   login: QQSession? = nil) async throws -> [String: Any] {
    let token = login.map { Self.token($0.key, seed: 5381) } ?? "5381"
    var comm = ["ct":"24", "cv":"4747474", "platform":"yqq.json", "uin":login?.user ?? "0",
                "g_tk":token, "g_tk_new_20200303":token, "format":"json", "chid":"0",
                "inCharset":"utf-8", "outCharset":"utf-8", "notice":"0", "need_new_code":"1"]
    comm["tmeLoginType"] = methodID
    if ["GetSession", "get_song_detail_yqq", "QQLogin"].contains(method) {
      comm["tmeAppID"] = "qqmusic"
      comm["uid"] = loginSession?.uid
      comm["sid"] = loginSession?.sid
    }
    let req: [String: Any] = ["module":module, "method":method, "param":params]
    let (data, _) = try await send("https://u.y.qq.com/cgi-bin/musicu.fcg", cookie: login?.cookie,
                                   json: ["comm":comm, "req_0":req])
    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], root["code"] as? Int == 0,
          let reply = root["req_0"] as? [String: Any], reply["code"] as? Int == 0,
          let result = reply["data"] as? [String: Any] else { throw Failure.response }
    return result
  }

  func exchange(_ result: String, method: QQLoginMethod) async throws -> Data {
    let data: [String: Any]
    switch method {
    case .qq:
      defer { loginSession = nil }
      let code = try await qqCode(result)
      stage?("exchange")
      data = try await api("QQConnectLogin.LoginServer", "QQLogin", params: ["code":code], methodID: "2")
    case .wechat:
      data = try await api("music.login.LoginServer", "Login", params: ["code":result, "strAppid":Self.wxApp], methodID: "1")
    }
    return try Self.credential(data, method:method)
  }

  enum SMSFailure: LocalizedError {
    case challenge(URL), limited, invalid, rejected(Int)
    var errorDescription: String? {
      switch self {
      case .challenge: "请先完成 QQ 音乐安全验证。收到短信后直接输入验证码，未收到可重新获取。"
      case .limited: "请求过于频繁，请稍后再试。"
      case .invalid: "请检查手机号和短信验证码。"
      case .rejected(let code): "QQ 音乐未接受本次请求（\(code)），请检查验证码或更换登录方式。"
      }
    }
  }

  static func validPhone(_ phone: String) -> Bool {
    phone.count == 11 && phone.first == "1" && phone.utf8.allSatisfy { (48...57).contains($0) }
  }

  static func phoneReply(_ bytes: Data) throws -> [String:Any] {
    guard let root = try JSONSerialization.jsonObject(with:bytes) as? [String:Any],
          let status = root["code"] as? Int else { throw Failure.response }
    let result = root["req_0"] as? [String:Any]
    guard let code = status == 0 ? result?["code"] as? Int : status else { throw Failure.response }
    let body = result?["data"] as? [String:Any] ?? [:]
    if code == 0 { return body }
    if code == 100001 || code == 104604 { throw SMSFailure.limited }
    if code == 20276, let text = body["securityURL"] as? String, let url = URL(string:text),
       url.scheme == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443,
       let host = url.host?.lowercased(), host.hasSuffix(".qq.com") || host.hasSuffix(".tencent.com") {
      throw SMSFailure.challenge(url)
    }
    throw SMSFailure.rejected(code)
  }

  func phone(_ number: String, code: String?) async throws -> Data? {
    guard Self.validPhone(number) else { throw SMSFailure.invalid }
    var comm: [String:Any] = ["ct":11, "cv":20090008, "tmeLoginMethod":3, "format":"json"]
    var params: [String:Any] = ["phoneNo":number]
    if let code {
      guard (4...8).contains(code.count), code.utf8.allSatisfy({ (48...57).contains($0) }) else { throw SMSFailure.invalid }
      comm["tmeLoginType"] = 0
      params["code"] = code
      params["loginMode"] = 1
    } else {
      params["areaCode"] = "86"
      params["tmeAppid"] = "qqmusic"
    }
    let req: [String:Any] = ["module":"music.login.LoginServer",
      "method":code == nil ? "SendPhoneAuthCode" : "Login", "param":params]
    let (bytes, _) = try await send("https://u.y.qq.com/cgi-bin/musicu.fcg", json:["comm":comm,"req_0":req])
    let body = try Self.phoneReply(bytes)
    guard code != nil else { return nil }
    return try Self.credential(body, method:nil)
  }

  static func credential(_ data: [String:Any], method: QQLoginMethod?) throws -> Data {
    let key = data["musickey"] as? String ?? ""
    let type = data["loginType"] as? Int ?? (key.hasPrefix("W_X") ? 1 : 2)
    let user = (data["musicid"] as? NSNumber)?.stringValue ?? data["musicid"] as? String ?? ""
    let login = QQSession(method: method ?? (type == 1 ? .wechat : .qq), user: user, key:key,
                          phoneLoginType:method == nil ? type : nil,
                          encryptedUser: data["encryptUin"] as? String ?? data["encrypt_uin"] as? String)
    guard login.valid else { throw Failure.exchange }
    return try JSONEncoder().encode(login)
  }

  static func membership(_ info: [String: Any]) -> String? {
    let identity = info["identity"] as? [String: Any]
    if info["svip"] as? Int == 1 { return "超级会员" }
    if identity?["HugeVip"] as? Int == 1 { return "豪华绿钻" }
    if identity?["vip"] as? Int == 1 { return "绿钻会员" }
    return nil
  }

  static func profile(_ data: Data, login: QQSession) throws -> MusicAccount {
    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          root["code"] as? Int == 0, let body = root["data"] as? [String: Any],
          let creator = body["creator"] as? [String: Any] else { throw Failure.response }
    let name = (creator["nick"] as? String ?? creator["nickname"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    var parts = (creator["headpic"] as? String).flatMap { URLComponents(string:$0) }
    if parts?.scheme == "http" { parts?.scheme = "https" }
    let photo = parts?.url
    return MusicAccount(platform: .qq, userID: login.user, nickname: name.isEmpty ? "QQ 音乐用户" : name,
                        membership: nil, avatar: photo?.scheme == "https" ? photo : nil)
  }

  func verify(session: Data) async throws -> MusicAccount {
    guard let login = try? JSONDecoder().decode(QQSession.self, from: session), login.valid
    else { throw ServiceError.invalidSession }
    let (data, _) = try await send("https://c6.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg", query: [
      "g_tk":Self.token(login.key, seed: 5381), "format":"json", "inCharset":"utf-8", "outCharset":"utf-8",
      "notice":"0", "cid":"205360838", "needNewCode":"0", "loginUin":login.user, "hostUin":"0",
      "userid":login.user, "reqfrom":"1"], cookie: login.cookie)
    let profile = try Self.profile(data, login: login)
    let info = try? await api("VipLogin.VipLoginInter", "vip_login_base", params: [:], login: login)
    try Task.checkCancellation()
    return MusicAccount(platform: .qq, userID: profile.userID, nickname: profile.nickname,
                        membership: info.flatMap(Self.membership), avatar: profile.avatar)
  }
}

extension QQSession {
  var cookie: String { "uin=\(user); qqmusic_uin=\(user); qm_keyst=\(key); qqmusic_key=\(key)" }
}

struct QQAvatar: View {
  let account: MusicAccount
  let side: CGFloat
  var body: some View {
    AsyncImage(url:account.avatar) { image in
      image.resizable().scaledToFill()
    } placeholder: { PlatformLogo(platform:.qq,side:side) }
      .frame(width:side,height:side).clipShape(Circle())
  }
}

struct QQAccountEntry: View {
  @Environment(MusicAccounts.self) private var accounts
  @State private var presented = false

  var body: some View {
    let account = accounts.verified[.qq]
    Button { presented = true } label: {
      HStack(spacing: 12) {
        if let account { QQAvatar(account:account,side:36) }
        else { PlatformLogo(platform:.qq) }
        VStack(alignment: .leading, spacing: 3) {
          Text("QQ 音乐").font(.headline)
          Text(account.map { [$0.nickname, $0.membership].compactMap { $0 }.joined(separator: " · ") }
               ?? (accounts.restoringQQ ? "正在恢复登录…" : accounts.qqIssue ?? "未连接"))
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        Spacer()
        if account != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
      }.contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityIdentifier("openQQ")
      .sheet(isPresented: $presented) { QQAccountSheet() }
  }
}

struct QQAccountSheet: View {
  @Environment(MusicAccounts.self) private var accounts
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var phase
  @State private var method: QQLoginMethod?
  @State private var attempt = UUID()
  @State private var image: UIImage?
  @State private var status = ""
  @State private var failed = false
  @State private var confirm = false
  @State private var issue: String?
  @State private var retry = false
  @State private var includeAppFriends = false
  @State private var scanned = false
  @State var switching = false
  @State private var phoneForm = false
  @State private var resendAfter = Date.distantPast

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 18) {
          if phoneForm {
            QQPhoneForm(resendAfter:$resendAfter) { phoneForm = false; switching = false }
            Button("更换登录方式") { phoneForm = false }
          } else if let method {
            Text(method == .wechat ? "用微信摄像头扫码" : "用 QQ 扫一扫").font(.title2.bold())
            Text("请确认授权对象为 QQ 音乐").foregroundStyle(.secondary)
            ZStack {
              RoundedRectangle(cornerRadius: 20).fill(.white)
              if let image, phase == .active {
                Image(uiImage: image).interpolation(.none).resizable().scaledToFit().padding(16)
                  .accessibilityLabel("登录二维码").accessibilityIdentifier("qqCode")
              } else if failed {
                Image(systemName: "arrow.clockwise.circle").font(.largeTitle).foregroundStyle(.gray)
              } else { ProgressView().tint(.gray) }
            }.aspectRatio(1, contentMode: .fit).frame(maxWidth: 260)
              .overlay(RoundedRectangle(cornerRadius: 20).stroke(.quaternary))
            Text(status).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if method == .wechat, let image, !scanned {
              VStack(alignment:.leading, spacing:10) {
                Text("微信不支持长按或从相册识别此码。").font(.subheadline.bold())
                Text("① 选「隔空投送」，只发到自己的 Mac 或 iPad，打开图片。\n② 用本机微信「扫一扫」对准另一块屏幕。\n③ 确认授权后回到听一，无需刷新。")
                  .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal:false, vertical:true)
                let code = Image(uiImage:image)
                ShareLink(item:code, preview:SharePreview("QQ 音乐登录码", image:code)) {
                  Label("将二维码传到自己的设备", systemImage:"square.and.arrow.up")
                    .frame(maxWidth:.infinity, minHeight:32)
                }.buttonStyle(.bordered).accessibilityIdentifier("wechatTransfer")
                Text("请勿转发给他人，登录后删除图片。").font(.caption).foregroundStyle(.secondary)
              }.padding(14).background(.quaternary, in:.rect(cornerRadius:16))
            }
            if method == .qq {
              Toggle("QQ 兼容授权", isOn: Binding(
                get: { includeAppFriends },
                set: { includeAppFriends = $0; start(.qq) }
              )).font(.footnote)
              Text("普通扫码后遇到白屏时可开启。QQ 会额外请求应用好友权限，听一不读取好友列表。切换后请扫新码。")
                .font(.caption).foregroundStyle(.secondary)
            }
            Button("刷新二维码") { start(method) }.accessibilityIdentifier("qqRefresh")
            Button("更换登录方式") { start(nil) }.accessibilityIdentifier("qqBack")
          } else {
            if let account = accounts.verified[.qq], !switching {
              QQAvatar(account:account,side:88)
              Text(account.nickname).font(.title2.bold())
              if let membership = account.membership {
                Label(membership, systemImage: "crown.fill").font(.subheadline.bold()).foregroundStyle(.orange)
              }
              if let session = accounts.qqSession {
                Text(session.loginLabel + " · 音乐号 " + account.userID).font(.subheadline).foregroundStyle(.secondary)
              }
              QQProfileLinks()
              Button("切换账号") { switching = true }.buttonStyle(.bordered)
              if let issue { Text(issue) }
              Button("退出 QQ 音乐", role:.destructive) { confirm = true }
            } else {
              PlatformLogo(platform:.qq, side:68)
              Text(switching ? "切换账号" : "连接 QQ 音乐").font(.title2.bold())
              if switching, let current = accounts.verified[.qq] {
                Text("当前账号 · " + current.nickname).font(.headline)
                Text("新账号验证成功后再切换，取消会保留当前账号。").font(.footnote).foregroundStyle(.secondary)
              }
              Text("选择你在 QQ 音乐使用的登录方式，会员权益跟随对应账号。")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
              if accounts.restoringQQ { ProgressView("正在恢复登录…") }
              else {
                if let message = issue ?? accounts.qqIssue {
                  Text(message).foregroundStyle(.secondary)
                  Button("重新验证") { retry.toggle() }
                }
                Button { phoneForm = true } label: {
                  Label("手机号登录", systemImage:"iphone").font(.headline).frame(maxWidth:.infinity,minHeight:38)
                }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).accessibilityIdentifier("qqPhone")
                ForEach(QQLoginMethod.allCases) { option in
                  Button { start(option) } label: {
                    Label(option.rawValue + " 扫码登录", systemImage: "qrcode.viewfinder")
                      .font(.headline).frame(maxWidth: .infinity, minHeight: 38)
                  }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                    .tint(option == .qq ? .blue : .green)
                    .accessibilityIdentifier(option == .qq ? "qqScan" : "wechatScan")
                }
                Text("微信扫码需要另一块屏幕展示二维码，可使用自己的 Mac 或 iPad。")
                  .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("wechatScreenHint")
                if switching { Button("取消切换") { switching = false } } else if accounts.qqIssue != nil {
                  Button("退出 QQ 音乐", role: .destructive) { confirm = true }.padding(.top)
                }
              }
            }
          }
        }.padding(24).frame(maxWidth: 450).frame(maxWidth: .infinity)
      }.navigationTitle("QQ 音乐").navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("关闭", systemImage: "xmark") { start(nil); dismiss() }.accessibilityIdentifier("closeQQ")
          }
        }
        .confirmationDialog("退出 QQ 音乐？网易云账号将保持登录。", isPresented: $confirm, titleVisibility: .visible) {
          Button("退出 QQ 音乐", role: .destructive) {
            do { try accounts.disconnect(.qq); dismiss() } catch { issue = "退出失败，请重试" }
          }
        }
        .task(id: attempt) { if let method { await run(method, attempt) } }
        .task(id: retry) { if retry { await accounts.restoreQQ(); retry = false } }
    }
  }

  private func start(_ new: QQLoginMethod?) {
    attempt = UUID()
    scanned = false
    image = nil
    failed = false
    issue = nil
    status = "正在获取二维码…"
    if new == nil { includeAppFriends = false }
    method = new
  }

  private func run(_ method: QQLoginMethod, _ token: UUID) async {
    let service = QQAccountService(includeAppFriends: method == .qq && includeAppFriends)
    service.stage = { step in
      guard token == attempt, !Task.isCancelled else { return }
      switch step {
      case "session", "preflight": status = "正在检查 QQ 音乐连接…"
      case "qr": status = "正在获取二维码…"
      default: break
      }
    }
    service.presentConsent = QQConsentController.authorize
    do {
      let qr = try await service.challenge(method)
      guard token == attempt, !Task.isCancelled else { return }
      guard let picture = UIImage(data: qr.image) else { throw QQAccountService.Failure.response }
      image = picture
      status = "等待扫码"
      let deadline = ContinuousClock.now.advanced(by: .seconds(180))
      var interruptions = 0
      while ContinuousClock.now < deadline {
        guard token == attempt, !Task.isCancelled else { return }
        if method == .wechat && phase != .active {
          try await Task.sleep(for:.milliseconds(350))
          continue
        }
        let progress: QQAccountService.Poll
        do {
          progress = try await service.poll(qr)
          interruptions = 0
        } catch let error as URLError where method == .wechat && interruptions < 3 &&
          [.cancelled, .networkConnectionLost, .notConnectedToInternet].contains(error.code) {
          try Task.checkCancellation()
          guard token == attempt else { return }
          interruptions += 1
          status = "正在恢复扫码状态…"
          try await Task.sleep(for:.seconds(1))
          continue
        }
        guard token == attempt, !Task.isCancelled else { return }
        switch progress {
        case .waiting: status = scanned ? "已扫码，请在手机上确认" : "等待扫码"
        case .scanned:
          scanned = true
          status = "已扫码，请在手机上确认"
        case .authorized(let value):
          image = nil
          status = "正在验证账号…"
          let data = try await service.exchange(value, method: method)
          guard token == attempt, !Task.isCancelled else { return }
          try await accounts.connect(data, using: service)
          guard token == attempt, !Task.isCancelled else { return }
          switching = false
          start(nil)
          return
        }
        try await Task.sleep(for: .seconds(2))
      }
      throw QQAccountService.Failure.expired
    } catch {
      guard token == attempt, !Task.isCancelled else { return }
      image = nil
      failed = true
      switch error {
      case QQAccountService.Failure.expired: status = "二维码已过期，请刷新"
      case QQAccountService.Failure.rejected: status = "已取消授权"
      case QQAccountService.Failure.graphConsent, QQAccountService.Failure.graphPage(_):
        status = "QQ 授权页未返回登录结果，请更换登录方式"
      case QQAccountService.Failure.graphRedirect, QQAccountService.Failure.graphError, QQAccountService.Failure.graphLoop:
        status = "QQ 未返回音乐登录授权，请稍后重试"
      case is URLError: status = "连接失败，请检查网络后刷新"
      case is SessionStore.Failure: status = "无法保存登录，请解锁设备后重试"
      default: status = "未能完成登录，请刷新或更换方式"
      }
    }
  }
}

// The scan and the web prompt belong to one attempt. No shared browser data or JS bridge.
@MainActor final class QQConsentController: UIViewController, WKNavigationDelegate {
  private var pending: CheckedContinuation<URL, Error>?
  private var initialPage: URL?
  private var loadingHint: Task<Void, Never>?
  private var timer: Task<Void, Never>?
  private let browser: WKWebView = {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    return WKWebView(frame: .zero, configuration: config)
  }()

  private lazy var notice: UIStackView = {
    let message = UILabel()
    message.text = "授权页未加载，请刷新或退出后尝试兼容授权"
    message.numberOfLines = 0
    message.preferredMaxLayoutWidth = 240
    message.font = .preferredFont(forTextStyle: .headline)
    let retry = UIButton(type: .system)
    retry.configuration = .filled()
    retry.setTitle("重新加载", for: .normal)
    retry.addTarget(self, action: #selector(refreshPage), for: .touchUpInside)
    let close = UIButton(type: .system)
    close.setTitle("退出本次授权", for: .normal)
    close.addTarget(self, action: #selector(cancelConsent), for: .touchUpInside)
    let stack = UIStackView(arrangedSubviews: [message, retry, close])
    stack.axis = .vertical
    stack.spacing = 16
    stack.isLayoutMarginsRelativeArrangement = true
    stack.directionalLayoutMargins = .init(top: 22, leading: 24, bottom: 16, trailing: 24)
    stack.backgroundColor = .secondarySystemBackground
    stack.layer.cornerRadius = 18
    stack.translatesAutoresizingMaskIntoConstraints = false
    stack.accessibilityIdentifier = "qqConsentUnavailable"
    stack.isHidden = true
    return stack
  }()

  // Inspect layout only. Do not collect the page text, input values or cookies.
  static func hasContent(_ web: WKWebView) async -> Bool {
    let script = """
      (() => {
        if (!document.body) return false;
        const visible = el => {
          const r = el.getBoundingClientRect();
          return r.width > 10 && r.height > 10 && r.top < innerHeight && r.bottom > 0 &&
            r.left < innerWidth && r.right > 0 &&
            el.checkVisibility({opacityProperty:true,visibilityProperty:true});
        };
        return Array.from(document.querySelectorAll('button,input,a,[role=button],canvas,img,iframe'))
          .some(el => visible(el) && (el.tagName !== 'IMG' || el.naturalWidth > 0)) ||
          (visible(document.body) && document.body.innerText.trim().length > 0);
      })()
      """
    return await withCheckedContinuation { continuation in
      web.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
        continuation.resume(returning: (try? result.get() as? Bool) == true)
      }
    }
  }

  override func loadView() {
    view = browser
    browser.navigationDelegate = self
    browser.addSubview(notice)
    NSLayoutConstraint.activate([
      notice.centerXAnchor.constraint(equalTo: browser.centerXAnchor),
      notice.centerYAnchor.constraint(equalTo: browser.centerYAnchor)
    ])
    title = "QQ 音乐授权"
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      barButtonSystemItem: .refresh, target: self, action: #selector(refreshPage))
    navigationItem.leftBarButtonItem = UIBarButtonItem(
      barButtonSystemItem: .cancel, target: self, action: #selector(cancelConsent))
  }

  static func authorize(_ page: URL, cookies: [HTTPCookie]) async throws -> URL {
    let prompt = QQConsentController()
    let store = prompt.browser.configuration.websiteDataStore.httpCookieStore
    for cookie in cookies { await store.setCookie(cookie) }
    try Task.checkCancellation()
    guard var host = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
      .first(where: { $0.activationState == .foregroundActive })?.keyWindow?.rootViewController
    else { throw QQAccountService.Failure.graphConsent }
    while let next = host.presentedViewController { host = next }
    guard host.viewIfLoaded?.window != nil, !host.isBeingDismissed else {
      throw QQAccountService.Failure.graphConsent
    }
    let nav = UINavigationController(rootViewController: prompt)
    nav.isModalInPresentation = true
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        prompt.pending = continuation
        prompt.timer = Task { [weak prompt] in
          do { try await Task.sleep(for: .seconds(180)) } catch { return }
          prompt?.finish(.failure(QQAccountService.Failure.expired))
        }
        host.present(nav, animated: true) {
          guard prompt.pending != nil else { return }
          prompt.initialPage = page
          prompt.refreshPage()
        }
      }
    } onCancel: {
      Task { @MainActor in prompt.finish(.failure(CancellationError())) }
    }
  }

  @objc private func refreshPage() {
    guard let initialPage, pending != nil else { return }
    browser.stopLoading()
    notice.isHidden = true
    browser.load(URLRequest(url: initialPage, cachePolicy: .reloadIgnoringLocalCacheData))
  }

  @objc private func cancelConsent() { finish(.failure(QQAccountService.Failure.rejected)) }

  private func finish(_ result: Result<URL, Error>) {
    guard let pending else { return }
    self.pending = nil
    timer?.cancel()
    loadingHint?.cancel()
    browser.navigationDelegate = nil
    browser.stopLoading()
    navigationController?.dismiss(animated: true)
    pending.resume(with: result)
  }

  static func allowed(_ url: URL) -> Bool {
    guard url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
          url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return false }
    return ["graph.qq.com", "connect.qq.com", "openmobile.qq.com", "xui.ptlogin2.qq.com", "ssl.ptlogin2.qq.com",
            "ssl.ptlogin2.graph.qq.com", "ui.ptlogin2.qq.com"].contains(host)
  }

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
               decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    guard let url = action.request.url, let frame = action.targetFrame else {
      decisionHandler(.cancel)
      return
    }
    if frame.isMainFrame && url.host?.lowercased() == "y.qq.com" {
      decisionHandler(.cancel)
      finish(.success(url)) // Validated against the original request before exchange.
      return
    }
    if Self.allowed(url) || (!frame.isMainFrame && url.absoluteString == "about:blank") {
      decisionHandler(.allow)
    } else {
      decisionHandler(.cancel)
      if frame.isMainFrame { finish(.failure(QQAccountService.Failure.otherHost)) }
    }
  }

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    title = webView.url?.host ?? "QQ 音乐授权"
    loadingHint?.cancel()
    notice.isHidden = true
    navigationItem.subtitle = "正在加载 QQ 授权页…"
    loadingHint = Task { [weak self] in
      for second in 1...15 {
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
        guard let self, self.pending != nil else { return }
        let visible = await Self.hasContent(self.browser)
        guard !Task.isCancelled, self.pending != nil else { return }
        if visible {
          self.navigationItem.subtitle = nil
          return
        }
        if second == 15 { self.showRetry() }
      }
    }
  }

  private func showRetry() {
    guard pending != nil else { return }
    loadingHint?.cancel()
    browser.stopLoading()
    navigationItem.subtitle = nil
    browser.bringSubviewToFront(notice)
    notice.isHidden = false
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
               withError error: Error) {
    if (error as? URLError)?.code != .cancelled { showRetry() }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    if (error as? URLError)?.code != .cancelled { showRetry() }
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    finish(.failure(QQAccountService.Failure.response))
  }
}

private struct QQPhoneForm: View {
  @Environment(MusicAccounts.self) private var accounts
  @Binding var resendAfter: Date
  let done: () -> Void
  @State private var number = ""
  @State private var code = ""
  @State private var message = ""
  @State private var challenge: URL?
  @State private var action: Bool?
  @State private var sent = ""
  @State private var service = QQAccountService()

  @ViewBuilder private var fields: some View {
    Text("手机号登录").font(.title2.bold())
    Text("使用 QQ 音乐绑定的中国大陆手机号").foregroundStyle(.secondary)
    HStack {
      Text("+86")
      TextField("手机号", text:$number).keyboardType(.numberPad).textContentType(.telephoneNumber)
        .onChange(of:number) {
          number = String(number.filter { $0.isASCII && $0.isNumber }.prefix(11))
          code = ""; challenge = nil; message = ""
        }
    }.padding().background(.quaternary,in:.rect(cornerRadius:14))
    HStack {
      TextField("短信验证码", text:$code).keyboardType(.numberPad).textContentType(.oneTimeCode)
      TimelineView(.periodic(from:.now, by:1)) { tick in
        let seconds = Int(ceil(resendAfter.timeIntervalSince(tick.date)))
        Button(seconds > 0 ? "\(seconds) 秒" : "获取验证码") { action = false }
          .disabled(seconds > 0 || !QQAccountService.validPhone(number))
          .accessibilityIdentifier("qqSendSMS")
      }
    }.padding().background(.quaternary,in:.rect(cornerRadius:14))
    if let challenge { Link("前往安全验证",destination:challenge) }
    if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary) }
    if action != nil { ProgressView() }
    Button("登录") { action = true }.buttonStyle(.borderedProminent)
      .disabled(number.isEmpty || sent != number || !(4...8).contains(code.count))
  }

  var body: some View {
    VStack(spacing:18) { fields }.disabled(action != nil)
      .task(id:action) {
        guard let verify = action else { return }
        defer { action = nil }
        challenge = nil
        message = ""
        do {
          let data = try await service.phone(number,code:verify ? code : nil)
          try Task.checkCancellation()
          if let data {
            try await accounts.connect(data,using:service)
            try Task.checkCancellation()
            code = ""
            done()
          } else {
            sent = number
            resendAfter = Date().addingTimeInterval(60)
            message = "验证码已发送"
          }
        } catch let failure as QQAccountService.SMSFailure {
          if case .challenge(let url) = failure { challenge = url; sent = number }
          if case .limited = failure { resendAfter = Date().addingTimeInterval(60) }
          message = failure.localizedDescription
        } catch {
          message = verify ? "登录验证失败，请检查验证码或重试。" : "短信请求失败，请稍后重试。"
        }
      }
  }
}
