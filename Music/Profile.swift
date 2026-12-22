import SwiftUI
import CryptoKit

struct ProfileView: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(Player.self) private var player
  @AppStorage("theme") private var theme = 0
  @Environment(MusicAccounts.self) private var accounts
  @State private var edit = false
  @State private var switchCloud = false
  @State private var switchQQ = false
  #if DEBUG
    @State private var storage = UserDefaults.standard.bool(forKey: "previewStorage")
  #endif
  var body: some View {
    NavigationStack {
      List {
        AccountHeader().listRowBackground(Color.clear)
        Section("音乐账号") {
          CloudEntry()
          QQAccountEntry()
          if !accounts.verified.isEmpty {
            Menu("切换账号",systemImage:"person.2") {
              if let net = accounts.verified[.cloud] {
                Button("网易云音乐 · " + net.nickname) { switchCloud = true }
              }
              if let qq = accounts.verified[.qq] {
                Button("QQ 音乐 · " + qq.nickname) { switchQQ = true }
              }
            }.accessibilityIdentifier("switchMusicAccount")
          }
          if accounts.verified[.cloud] != nil {
            NavigationLink {
              AccountDetail()
            } label: {
              Label("账号详情与同步", systemImage: "person.text.rectangle")
            }.accessibilityIdentifier("accountDetail")
          }
        }
        Section("播放与资料库") {
          NavigationLink {
            StorageView()
          } label: {
            Label("下载与缓存", systemImage: "arrow.down.circle")
          }.accessibilityIdentifier("storage")
          NavigationLink {
            PlaybackPreferences()
          } label: {
            Label("播放与音质", systemImage: "waveform")
          }
          NavigationLink {
            LikedSongsView()
          } label: {
            Label("我喜欢的音乐", systemImage: "heart").badge(player.likedSongs.count)
          }
          NavigationLink {
            PlaybackHistory()
          } label: {
            Label("播放历史", systemImage: "clock.arrow.circlepath").badge(player.activity.recent.filter(\.isOnline).count)
          }
          NavigationLink {
            ListeningRecordsView()
          } label: {
            Label("听歌记录与统计", systemImage: "chart.bar")
          }.accessibilityIdentifier("listeningRecords")
          NavigationLink {
            QueueList().padding(.horizontal, 20).navigationTitle("播放队列")
              .navigationBarTitleDisplayMode(.inline)
          } label: {
            Label("播放队列", systemImage: "music.note.list")
          }
        }
        Section("应用设置") {
          NavigationLink {
            SoundOneNewsView()
          } label: {
            Label("公告与版本", systemImage: "megaphone")
          }.accessibilityIdentifier("soundOneNews")
          Picker(selection: $theme) {
            Text("跟随系统").tag(0)
            Text("浅色").tag(1)
            Text("深色").tag(2)
          } label: {
            Label("外观与显示", systemImage: "paintpalette")
          }
          Button {
            edit = true
          } label: {
            Label("重新查看欢迎页", systemImage: "rectangle.stack")
          }.accessibilityIdentifier("replay")
        }
      }
      #if DEBUG
        .navigationDestination(isPresented: $storage) { StorageView() }
      #endif
      .navigationTitle("个人中心").toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("关闭", systemImage: "xmark") { dismiss() }.accessibilityIdentifier("close")
        }
      }
      .sheet(isPresented:$switchCloud) { CloudSignInSheet() }
      .sheet(isPresented:$switchQQ) { QQAccountSheet(switching:true) }
      .fullScreenCover(isPresented: $edit) { WelcomeView { edit = false } }
    }.preferredColorScheme(theme == 0 ? nil : theme == 1 ? .light : .dark)
  }
}

struct SoundOneNews: Decodable {
  struct Notice: Decodable, Identifiable, Equatable {
    let id: String
    let title: String
    let body: String
  }

  let schema: Int
  let version: String
  let build: Int
  let notes: String
  let announcements: [Notice]

  private struct Envelope: Decodable {
    let signedPayload: Data
    let signature: Data
  }

  private struct Revision: Decodable { let revision: Int64 }

  static func verified(_ data: Data, previous: Data = Data()) throws -> Self {
    let decoder = JSONDecoder()
    let key = try Curve25519.Signing.PublicKey(
      rawRepresentation: Data(base64Encoded: "5QcQqyQhNaFh9gFSi68wWKQIfsgXH43swVgSu1yBem0=")!)
    func unpack(_ bytes: Data) throws -> (Self, Int64) {
      let envelope = try decoder.decode(Envelope.self, from: bytes)
      let payload = envelope.signedPayload
      guard key.isValidSignature(envelope.signature, for: payload) else { throw URLError(.badServerResponse) }
      let news = try parse(payload)
      let revision = try decoder.decode(Revision.self, from: payload).revision
      let legacy = try parse(bytes)
      guard revision > 0, news.version == legacy.version, news.build == legacy.build,
        news.notes == legacy.notes, news.announcements == legacy.announcements
      else { throw URLError(.badServerResponse) }
      return (news, revision)
    }
    let (news, revision) = try unpack(data)
    if !previous.isEmpty, let (_, last) = try? unpack(previous), revision < last {
      throw URLError(.badServerResponse)
    }
    return news
  }

  static func parse(_ data: Data) throws -> Self {
    let news = try JSONDecoder().decode(Self.self, from: data)
    guard news.schema == 1, news.build > 0, !news.version.isEmpty,
      news.announcements.count <= 30,
      Set(news.announcements.map(\.id)).count == news.announcements.count
    else { throw URLError(.cannotParseResponse) }
    return news
  }

  static func fetch() async throws -> Data {
    let url = URL(string: "https://soundone.cn/v1/announcements.json")!
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.timeoutIntervalForResource = 10
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let (bytes, response) = try await session.bytes(from: url)
    guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200,
      response.mimeType == "application/json" else { throw URLError(.badServerResponse) }
    var data = Data()
    for try await byte in bytes {
      guard data.count < 65536 else { throw URLError(.dataLengthExceedsMaximum) }
      data.append(byte)
    }
    return data
  }
}

private struct SoundOneNewsView: View {
  @AppStorage("soundOneNews.signed.v1") private var cached = Data()
  @State private var failed = false
  @State private var loading = false
  private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
  private let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"

  var body: some View {
    List {
      Section {
        LabeledContent("当前版本", value: "\(version) (\(build))")
        if loading { ProgressView("正在检查更新") }
        if failed {
          Text(cached.isEmpty ? "暂时无法获取公告，请下拉重试。" : "更新失败，正在显示上次保存的内容。")
            .foregroundStyle(.secondary)
        }
      }
      if let news = try? SoundOneNews.verified(cached) {
        Section(news.build > (Int(build) ?? 0) ? "有新版本" : "版本记录") {
          Text("SoundOne \(news.version) (\(news.build))").font(.headline)
          Text(verbatim: news.notes)
        }
        Section("公告") {
          if news.announcements.isEmpty { Text("暂无公告").foregroundStyle(.secondary) }
          ForEach(news.announcements) { notice in
            VStack(alignment: .leading, spacing: 6) {
              Text(verbatim: notice.title).font(.headline)
              Text(verbatim: notice.body)
            }
          }
        }
      }
    }
    .navigationTitle("公告与版本")
    .refreshable { await refresh() }
    .task { await refresh() }
  }

  @MainActor private func refresh() async {
    guard !loading else { return }
    loading = true
    failed = false
    defer { loading = false }
    do {
      let data = try await SoundOneNews.fetch()
      _ = try SoundOneNews.verified(data, previous: cached)
      try Task.checkCancellation()
      cached = data
    } catch { failed = !Task.isCancelled }
  }
}
