import OSLog
import SwiftUI
import WebKit

enum LoginIssue: LocalizedError {
  case http(Int)
  case server(Int)
  case malformed, notReady
  var errorDescription: String? {
    switch self {
    case .http(let code): return "请求失败（HTTP \(code)）"
    case .server(let code) where (-462 ... -460).contains(code):
      return "网易云暂时拒绝了这次请求（\(code)），请稍后再试"
    case .server(let code): return "网易云返回状态码 \(code)"
    case .malformed: return "网易云返回的数据格式异常"
    case .notReady: return "尚未取得有效登录状态，请确认手机上的授权"
    }
  }
}

enum QRState: Equatable {
  case waiting, scanned, confirmed, expired
  init(code: Int) throws {
    switch code {
    case 800: self = .expired
    case 801: self = .waiting
    case 802: self = .scanned
    case 803: self = .confirmed
    default: throw LoginIssue.server(code)
    }
  }
}

let loginLog = Logger(subsystem: "dev.daming.MusicStudio", category: "CloudLogin")

// The browser owns all sign-in data. Only its isolated store UUID goes to Keychain.
@MainActor final class CloudBrowser: NSObject, WKNavigationDelegate, WKUIDelegate {
  let id: UUID
  let web: WKWebView
  init(id: UUID) {
    self.id = id
    let config = WKWebViewConfiguration()
    config.websiteDataStore = WKWebsiteDataStore(forIdentifier: id)
    config.defaultWebpagePreferences.preferredContentMode = .desktop
    web = WKWebView(frame: .zero, configuration: config)
    super.init()
    web.navigationDelegate = self
    web.uiDelegate = self
    web.allowsBackForwardNavigationGestures = true
  }
  func start() {
    webLogin = false
    let path = "/robots.txt"
    web.load(URLRequest(url: URL(string: "https://music.163.com" + path)!))
  }
  /// While true, the browser shows NetEase's own sign-in page, which runs its own
  /// security check and may hand off to QQ or Weibo authorization pages.
  var webLogin = false
  static let loginPage = URL(string: "https://music.163.com/m/login")!

  private(set) var loginPageFailed = false

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
               withError error: Error) {
    if webLogin && (error as NSError).code != NSURLErrorCancelled { loginPageFailed = true }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    if webLogin && (error as NSError).code != NSURLErrorCancelled { loginPageFailed = true }
  }

  func openLoginPage() {
    loginPageFailed = false
    webLogin = true
    web.load(URLRequest(url: Self.loginPage))
  }

  /// Whether the isolated store holds a NetEase session. The cookie value is never read out.
  func hasSession() async -> Bool {
    let cookies = await web.configuration.websiteDataStore.httpCookieStore.allCookies()
    return cookies.contains {
      $0.name == "MUSIC_U" && !$0.value.isEmpty
        && ($0.domain == "music.163.com" || $0.domain.hasSuffix(".163.com"))
        && ($0.expiresDate.map { $0 > .now } ?? true)
    }
  }

  // Authorization pages that open a new window stay in this isolated view.
  /// Session values for signed requests, held in memory only for the request.
  func sessionValues() async -> [String: String] {
    let cookies = await web.configuration.websiteDataStore.httpCookieStore.allCookies()
    var values = [String: String]()
    for c in cookies
    where (c.domain.hasSuffix("163.com")) && ["MUSIC_U", "__csrf"].contains(c.name)
      && !c.value.isEmpty && (c.expiresDate.map { $0 > .now } ?? true)
    {
      values[c.name] = c.value
    }
    return values
  }

  func webView(
    _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
    for action: WKNavigationAction, windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if webLogin, action.request.url?.scheme == "https" { webView.load(action.request) }
    return nil
  }

  func webView(
    _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
    preferences: WKWebpagePreferences,
    decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
  ) {
    preferences.preferredContentMode = webLogin ? .mobile : .desktop
    guard action.targetFrame?.isMainFrame != false else {
      decisionHandler(.allow, preferences)
      return
    }
    let u = action.request.url
    let allowed = u?.scheme == "https" && (webLogin || u?.host == "music.163.com")
    decisionHandler(allowed ? .allow : .cancel, preferences)
  }
  func request(_ path: String, form: [String: String]? = nil) async throws -> Data {
    for _ in 0..<160 {
      if web.url != nil && !web.isLoading { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    guard web.url?.host == "music.163.com", web.url?.scheme == "https" else {
      throw CloudError.wrongPage
    }
    try Task.checkCancellation()
    let value = try await web.callAsyncJavaScript(
      """
      if (location.origin !== 'https://music.163.com') return null;
      const options = {credentials:'same-origin', redirect:'error', cache:'no-store',
        signal: AbortSignal.timeout(15000)};
      if (Object.keys(form).length) {
        options.method = 'POST';
        options.body = new URLSearchParams(form);
      }
      const r = await fetch(path, options);
      if (!r.ok) return r.status;
      const j = await r.json();
      if (path === '/api/w/nuser/account/get') {
        return JSON.stringify({code:j.code, accountId:j.account?.id, userId:j.profile?.userId, nickname:j.profile?.nickname, avatarUrl:j.profile?.avatarUrl});
      }
      if (path === '/api/login/qrcode/client/login') return JSON.stringify({code:j.code});
      return JSON.stringify(j);
      """, arguments: ["path": path, "form": form ?? [:]], in: nil, contentWorld: .defaultClient)
    try Task.checkCancellation()
    if let status = value as? Int { throw LoginIssue.http(status) }
    guard let text = value as? String else { throw LoginIssue.malformed }
    return Data(text.utf8)
  }

  func challenge() async throws -> String {
    struct Challenge: Decodable {
      struct Payload: Decodable { let unikey: String? }
      let code: Int
      let unikey: String?
      let data: Payload?
    }
    let bytes = try await request("/api/login/qrcode/unikey", form: ["type": "3"])
    let result = try JSONDecoder().decode(Challenge.self, from: bytes)
    guard result.code == 200 else { throw LoginIssue.server(result.code) }
    guard let key = result.unikey ?? result.data?.unikey,
      key.range(of: "^[a-zA-Z0-9_-]{8,256}$", options: .regularExpression) != nil
    else { throw LoginIssue.malformed }
    return key
  }

  func status(_ key: String) async throws -> QRState {
    struct Reply: Decodable { let code: Int }
    let bytes = try await request(
      "/api/login/qrcode/client/login", form: ["type": "3", "key": key])
    let code = try JSONDecoder().decode(Reply.self, from: bytes).code
    if code != 801 { loginLog.info("poll status \(code, privacy: .public)") }
    return try QRState(code: code)
  }

  static func decodeIdentity(_ bytes: Data) throws -> MusicAccount {
    struct Profile: Decodable {
      let code: Int
      let accountId: Int64?
      let userId: Int64?
      let nickname: String?
      let avatarUrl: String?
    }
    let p = try JSONDecoder().decode(Profile.self, from: bytes)
    if p.code == 301 { throw ServiceError.invalidSession }
    guard p.code == 200 else { throw LoginIssue.server(p.code) }
    guard let uid = p.accountId, uid > 0 else { throw ServiceError.invalidSession }
    if let profileID = p.userId, uid != profileID { throw LoginIssue.malformed }
    let nickname = p.nickname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return MusicAccount(
      platform: .cloud, userID: String(uid),
      nickname: nickname.isEmpty ? "网易云音乐用户" : nickname, membership: nil,
      avatar: p.avatarUrl.flatMap(CloudService.cover))
  }

  func identity() async throws -> MusicAccount {
    try Self.decodeIdentity(await request("/api/w/nuser/account/get"))
  }

  func lists(for account: MusicAccount) async throws -> [CloudList] {
    struct Page: Decodable {
      let code: Int
      let playlist: [CloudList]?
      let more: Bool?
    }
    guard account.platform == .cloud, let id = Int64(account.userID) else {
      throw ServiceError.invalidSession
    }
    var lists = [CloudList]()
    var seen = Set<Int64>()
    while true {
      try Task.checkCancellation()
      let bytes = try await request("/api/user/playlist?uid=\(id)&limit=100&offset=\(lists.count)")
      let page = try JSONDecoder().decode(Page.self, from: bytes)
      guard page.code == 200, let values = page.playlist else { throw CloudError.response }
      let added = values.filter { seen.insert($0.id).inserted }
      lists += added
      if page.more != true || added.isEmpty { return lists }
    }
  }
}

extension CloudService: AuthorizedMusicService {
  func verify(session: Data) async throws -> MusicAccount {
    guard let uuid = UUID(uuidString: String(decoding: session, as: UTF8.self)) else {
      throw ServiceError.invalidSession
    }
    if browser?.id != uuid {
      browser = CloudBrowser(id: uuid)
      browser?.start()
    }
    guard let browser else { throw CloudError.response }
    return try await browser.identity()
  }
}
