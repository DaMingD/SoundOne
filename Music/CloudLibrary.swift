import CoreImage.CIFilterBuiltins
import OSLog
import SwiftUI
import WebKit

/// The NetEase account entry. Signed out, it opens phone sign-in directly; signed in, it
/// opens the account page with search and the account's playlists.
struct CloudEntry: View {
  @Environment(MusicAccounts.self) private var accounts
  @Environment(CloudConnection.self) private var cloud
  @State private var open = false
  @State private var signIn = false
  var query = ""
  var body: some View {
    let account = accounts.verified[.cloud]
    Button {
      if account == nil && query.isEmpty { signIn = true } else { open = true }
    } label: {
      HStack(spacing: 12) {
        if account != nil {
          AccountAvatar(side: 36)
        } else {
          PlatformLogo(platform: .cloud)
        }
        VStack(alignment: .leading, spacing: 3) {
          Text(query.isEmpty ? (account?.nickname ?? "网易云音乐") : "在网易云音乐搜索「\(query)」")
            .font(.headline).lineLimit(1)
          HStack(spacing: 5) {
            if account != nil, let vip = cloud.profile?.vip {
              VIPBadge(vip: vip)
            }
            Text(
              account != nil ? "已连接网易云音乐" : (cloud.restoring ? "正在恢复登录…" : "手机号登录，同步歌单与收藏")
            ).font(.caption).foregroundStyle(.secondary).lineLimit(1)
          }
        }
        Spacer()
        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
      }.contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityIdentifier("openCloud")
      .sheet(isPresented: $open) { CloudLibrary(query: query) }
      .sheet(isPresented: $signIn) { CloudSignInSheet() }
  }
}

/// Phone sign-in in its own sheet. Closes itself once the account is verified; the app then
/// reloads 主页, 资料库 and 个人中心 for the new account.
struct CloudSignInSheet: View {
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    NavigationStack {
      CloudLogin { dismiss() }
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("关闭", systemImage: "xmark") { dismiss() }.accessibilityIdentifier("closeLogin")
          }
        }
    }
  }
}

struct CloudLibrary: View {
  @Environment(Player.self) private var player
  @Environment(MusicAccounts.self) private var accounts
  @Environment(CloudConnection.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  @State var query: String
  @State private var results = [MusicTrack]()
  @State private var loading = false
  @State private var error: String?
  @State private var signIn = false
  @State private var disconnect = false
  @State private var retry = 0
  @State private var showingPlayer = false
  private var service: CloudService { player.cloud.service }
  private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
  var body: some View {
    NavigationStack {
      List {
        if term.isEmpty {
          Section {
            if let account = accounts.verified[.cloud] {
              NavigationLink {
                AccountDetail()
              } label: {
                HStack(spacing: 12) {
                  AccountAvatar(side: 44)
                  VStack(alignment: .leading, spacing: 3) {
                    Text(cloud.profile?.nickname ?? account.nickname).font(.headline)
                    if let vip = cloud.profile?.vip { VIPBadge(vip: vip) }
                  }
                }
              }
              Button("切换网易云账号") { signIn = true }
              Button("断开", role: .destructive) { disconnect = true }
            } else {
              // Never disabled: restoring or syncing in the background must not block sign-in.
              Button("手机号登录", systemImage: "person.crop.circle") { signIn = true }
                .accessibilityIdentifier("cloudLogin")
              if cloud.restoring {
                Label("正在恢复上次的登录…", systemImage: "arrow.triangle.2.circlepath")
                  .font(.footnote).foregroundStyle(.secondary)
              }
            }
            if let problem = cloud.problem {
              Text(problem).foregroundStyle(.secondary).font(.footnote)
              Button("重新载入") { Task { await cloud.refresh() } }
            }
          } footer: {
            Text("登录后可查看个人歌单，并按账号权益播放完整音质。")
          }
          Section("发现") {
            NavigationLink {
              CloudPlaylist(id: 3_778_678, name: "热歌榜", personal: false)
            } label: {
              Label("热歌榜", systemImage: "chart.line.uptrend.xyaxis").foregroundStyle(.primary)
            }.accessibilityIdentifier("cloudHot")
          }
          if cloud.account != nil {
            Section("我的歌单") {
              if cloud.lists.isEmpty {
                if cloud.pending.contains(.lists) {
                  ProgressView()
                } else if cloud.failures.contains(.lists) {
                  Button("歌单同步失败，轻点重试") { Task { await cloud.refresh() } }
                } else {
                  Text("暂无歌单").foregroundStyle(.secondary)
                }
              }
              ForEach(cloud.lists) { list in
                NavigationLink {
                  CloudPlaylist(id: list.id, name: list.name, personal: true)
                } label: {
                  HStack {
                    CloudCover(url: list.cover, seed: String(list.id), side: 46)
                    VStack(alignment: .leading) {
                      Text(list.name).lineLimit(1)
                      if let count = list.trackCount {
                        Text("\(count) 首").font(.caption).foregroundStyle(.secondary)
                      }
                    }
                  }
                }
              }
            }
          }
        } else if loading {
          ProgressView("正在搜索")
        } else if let error {
          Text(error)
          Button("重试") { retry += 1 }
        } else if results.isEmpty {
          ContentUnavailableView.search(text: term)
        } else {
          CloudRows(tracks: results)
        }
      }
      .navigationTitle("网易云音乐")
      .navigationBarTitleDisplayMode(.inline)
      .searchable(
        text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索歌曲或歌手"
      )
      .scrollDismissesKeyboard(.immediately)
      .refreshable { await cloud.refresh() }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("关闭", systemImage: "xmark") { dismiss() }
        }
      }
      .navigationDestination(isPresented: $signIn) { CloudLogin { signIn = false } }
      .confirmationDialog("从此设备断开网易云音乐？", isPresented: $disconnect, titleVisibility: .visible) {
        Button("断开网易云音乐", role: .destructive) { cloud.disconnect(accounts) }
      }
      .task(id: "\(retry):\(term)") {
        results = []
        error = nil
        guard !term.isEmpty else {
          loading = false
          return
        }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
          try await Task.sleep(for: .milliseconds(400))
          let tracks = try await service.search(term)
          try Task.checkCancellation()
          results = tracks
          loading = false
          if let detailed = try? await service.enrich(tracks), !Task.isCancelled {
            _ = OnlineCatalog.shared.songs(for: detailed)
            results = detailed
          }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
      }
    }.safeAreaInset(edge: .bottom) {
      if !signIn, player.current.isOnline {
        let song = player.current
        HStack {
          Button {
            showingPlayer = true
          } label: {
            HStack {
              Artwork(id: song.id, radius: 7, thumbnail: true).frame(width: 38, height: 38)
              VStack(alignment: .leading) {
                Text(song.title).font(.headline)
                Text(player.buffering ? "正在缓冲…" : song.artist).font(.caption)
                  .foregroundStyle(.secondary)
              }.lineLimit(1)
              Spacer()
            }.contentShape(Rectangle())
          }.buttonStyle(.plain).accessibilityIdentifier("cloudMini")
          Transport(compact: true)
        }.padding(.horizontal, 18).padding(.vertical, 10).glassEffect().padding(.horizontal, 12)
      }
    }.fullScreenCover(isPresented: $showingPlayer) { NowPlaying() }
  }
}

private struct CloudRows: View {
  let tracks: [MusicTrack]
  @Environment(Player.self) private var player
  var body: some View {
    let songs = OnlineCatalog.shared.songs(for: tracks)
    ForEach(songs) { song in
      SongRow(song: song, queue: songs, detail: [song.artist, song.remote?.album].compactMap { $0 }.joined(separator: " · "))
        .accessibilityIdentifier("cloudSong-" + (song.remote?.id.rawID ?? ""))
    }
  }
}

struct CloudLogin: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(Player.self) private var player
  @Environment(MusicAccounts.self) private var accounts
  @State private var candidate = CloudBrowser(id: UUID())
  @State private var qr: UIImage?
  @State private var message = "正在获取二维码"
  @State private var attempt = 0
  @State private var failed = false
  @State private var verifyOnly = false
  @State private var stage = "获取二维码"
  @State private var useWeb = true
  @State private var blocked = false

  let connected: () -> Void
  private var showingWeb: Bool { useWeb && !verifyOnly && !failed }

  private func makeQR(_ key: String) throws -> UIImage {
    let code = CIFilter.qrCodeGenerator()
    code.message = Data(("https://music.163.com/login?codekey=" + key).utf8)
    guard let image = code.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
      let cg = CIContext().createCGImage(image, from: image.extent)
    else { throw CloudError.response }
    return UIImage(cgImage: cg)
  }
  var body: some View {
    Group {
      if showingWeb {
        CloudWebPage(browser: candidate).ignoresSafeArea(edges: .bottom)
          .accessibilityIdentifier("cloudWebLogin")
      } else {
        qrPanel
      }
    }.navigationTitle(showingWeb ? "手机号登录" : "网易云音乐登录").navigationBarTitleDisplayMode(.inline)
      .toolbar {
        if showingWeb {
          ToolbarItem(placement: .primaryAction) {
            Button("扫码登录") { switchMode(web: false) }
          }
        }
      }
      .task(id: attempt) { await run() }
      .onDisappear {
        if player.cloud.service.browser !== candidate { clearCandidate() }
      }
  }

  private func switchMode(web: Bool) {
    clearCandidate()
    candidate = CloudBrowser(id: UUID())
    verifyOnly = false
    blocked = false
    qr = nil
    failed = false
    useWeb = web
    attempt += 1
  }

  private var qrPanel: some View {
    VStack(spacing: 22) {
      Spacer()
      PlatformLogo(platform: .cloud, side: 54)
      Text(verifyOnly ? "验证网易云账号" : (useWeb ? "网易云音乐网页登录" : "用网易云音乐扫码登录")).font(.title2.bold())
      ZStack {
        RoundedRectangle(cornerRadius: 24).fill(.white).shadow(
          color: .black.opacity(0.08), radius: 16)
        if let qr {
          Image(uiImage: qr).interpolation(.none).resizable().scaledToFit().padding(20)
            .accessibilityLabel("网易云音乐登录二维码")
        } else if failed {
          Image(systemName: "arrow.clockwise").font(.largeTitle).foregroundStyle(.pink)
        } else {
          ProgressView().tint(.gray)
        }
      }.frame(maxWidth: 244, maxHeight: 244).aspectRatio(1, contentMode: .fit)
      Text(message).font(.headline).multilineTextAlignment(.center)
      if failed {
        if verifyOnly && !blocked {
          Button("重新验证账号") { attempt += 1 }.buttonStyle(.borderedProminent)
        }
        if useWeb {
          Button("改用扫码登录") { switchMode(web: false) }
        } else if blocked {
          Button("改用手机号登录") { switchMode(web: true) }.buttonStyle(.borderedProminent)
            .accessibilityIdentifier("cloudUseWeb")
        }
        if useWeb || !blocked {
          Button(useWeb ? "重新打开登录页" : "刷新二维码") { switchMode(web: useWeb) }.buttonStyle(.bordered)
        }
      }
      Spacer()
      if !useWeb && !verifyOnly && !blocked {
        Button("手机号登录") { switchMode(web: true) }.font(.subheadline)
          .accessibilityIdentifier("cloudWebEntry")
      }
      if !useWeb && !verifyOnly && !failed {
        Text("请在网易云音乐 App 内确认登录。\n登录后可在此查看你的歌单。")
        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
      }
    }.padding(24)
  }

  private func run() async {
        failed = false
        do {
          if useWeb && !verifyOnly {
            stage = "网页登录"
            message = "请在网易云登录页完成登录"
            candidate.openLoginPage()
            try await waitForWebSession()
            try Task.checkCancellation()
            candidate.start()
            verifyOnly = true
          } else if !verifyOnly {
            stage = "获取二维码"
            message = "正在获取二维码"
            candidate.start()
            #if DEBUG
            let env = ProcessInfo.processInfo.environment
            if env["MUSIC_TEST_SUITE"]?.hasPrefix("MusicUITest.") == true && env["TEST_QR_BLOCKED"] == "1" {
              throw LoginIssue.server(8821)
            }
            #endif
            let key = try await candidate.challenge()
            try Task.checkCancellation()
            qr = try makeQR(key)
            stage = "检查扫码状态"
            message = "请扫码"
            try await waitForScan(key)
            try Task.checkCancellation()
            verifyOnly = true
          }
          qr = nil
          stage = "验证账号"
          message = "正在验证账号"
          let service = CloudService()
          service.browser = candidate
          let session = Data(candidate.id.uuidString.utf8)
          for index in 0..<3 {
            do {
              try await accounts.connect(session, using: service)
              player.cloud.connected(candidate)
              loginLog.info("account verified")
              connected()
              dismiss()
              return
            } catch ServiceError.invalidSession {
              guard index < 2 else { throw LoginIssue.notReady }
              try await Task.sleep(for: .seconds(index + 1))
            }
          }
        } catch {
          guard !Task.isCancelled else { return }
          qr = nil
          failed = true
          let reason: String
          if let issue = error as? LoginIssue {
            reason = issue.localizedDescription
          } else if let issue = error as? CloudError {
            reason = issue.localizedDescription
          } else if let issue = error as? SessionStore.Failure {
            reason = "无法保存登录状态（\(issue.status)）"
          } else if error is DecodingError {
            reason = LoginIssue.malformed.localizedDescription
          } else {
            reason = "网络请求未完成（\((error as NSError).code)）"
          }
          if useWeb, case CloudError.expired = error {
            message = "登录页已超时，请重新打开登录页"
          } else if case LoginIssue.server(8821) = error {
            blocked = true
            message = useWeb ? "网易云未完成验证（8821），请重新打开官方登录页。" : "网易云未确认扫码登录（8821），请改用手机号在官方页面完成验证。"
          } else {
            message = "\(stage)失败：\(reason)"
          }
          loginLog.error("\(stage, privacy: .public)失败：\(reason, privacy: .public)")
        }
  }

  private func waitForWebSession() async throws {
    #if DEBUG
      let env = ProcessInfo.processInfo.environment
      if env["MUSIC_TEST_SUITE"]?.hasPrefix("MusicUITest.") == true && env["TEST_WEB_TIMEOUT"] == "1" {
        throw CloudError.expired
      }
    #endif
    let deadline = ContinuousClock.now + .seconds(600)
    while ContinuousClock.now < deadline {
      try await Task.sleep(for: .seconds(1))
      if candidate.loginPageFailed { throw CloudError.wrongPage }
      if await candidate.hasSession() {
        loginLog.info("web session found")
        return
      }
    }
    throw CloudError.expired
  }

  private func clearCandidate() {
    candidate.web.stopLoading()
    candidate.web.configuration.websiteDataStore.removeData(
      ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast
    ) {}
  }

  private func waitForScan(_ key: String) async throws {
    let deadline = ContinuousClock.now + .seconds(160)
    var interruptions = 0
    while ContinuousClock.now < deadline {
      try await Task.sleep(for: .seconds(2))
      let status: QRState
      do {
        status = try await candidate.checkedStatus(key)
        interruptions = 0
      } catch {
        try Task.checkCancellation()
        if case LoginIssue.server = error { throw error }
        if case LoginIssue.http(let code) = error, (400...499).contains(code) { throw error }
        interruptions += 1
        guard interruptions <= 2 else { throw error }
        message = "连接中断，正在重试…"
        continue
      }
      try Task.checkCancellation()
      switch status {
      case .waiting: message = "等待扫码"
      case .scanned: message = "已扫码，请在手机上确认"
      case .confirmed: return
      case .expired: throw CloudError.expired
      }
    }
    throw CloudError.expired
  }
}

private struct CloudWebPage: UIViewRepresentable {
  let browser: CloudBrowser
  func makeUIView(context: Context) -> WKWebView { browser.web }
  func updateUIView(_ view: WKWebView, context: Context) {}
}
