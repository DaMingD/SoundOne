import SwiftUI

/// What NetEase says about the signed-in listener. Every field is optional: anything the
/// platform does not return stays empty and is never guessed.
struct CloudProfile: Equatable, Sendable {
  var nickname: String?
  var avatar: URL?
  var background: URL?
  var signature: String?
  /// 听歌等级 (Lv.), a listening level unrelated to membership.
  var level: Int?
  var listenSongs: Int?
  var followers: Int?
  var follows: Int?
  var playlistCount: Int?
  var vip: VIPStatus?
  var syncedAt = Date()
}

/// Membership as the VIP route reports it. Kept apart from the listening level.
struct VIPStatus: Equatable, Sendable {
  /// 黑胶SVIP / 黑胶VIP / 音乐包, from whichever plan is active.
  let name: String
  /// 黑胶 VIP 等级 (redVipLevel), when given.
  let level: Int?
  let expires: Date?
  let icon: URL?
}

extension CloudService {
  /// Public profile details of a user: level, listening count, followers and signature.
  func userDetail(_ uid: Int64) async throws -> CloudProfile {
    struct Reply: Decodable {
      struct Profile: Decodable {
        let nickname: String?
        let avatarUrl: String?
        let backgroundUrl: String?
        let signature: String?
        let followeds: Int?
        let follows: Int?
        let playlistCount: Int?
      }
      let level: Int?
      let listenSongs: Int?
      let profile: Profile?
    }
    let reply = try await fetch(Reply.self, "/api/v1/user/detail/\(uid)")
    let signature = reply.profile?.signature?.trimmingCharacters(in: .whitespacesAndNewlines)
    return CloudProfile(
      nickname: reply.profile?.nickname, avatar: reply.profile?.avatarUrl.flatMap(CloudService.cover),
      background: reply.profile?.backgroundUrl.flatMap(CloudService.cover),
      signature: signature?.isEmpty == false ? signature : nil, level: reply.level,
      listenSongs: reply.listenSongs, followers: reply.profile?.followeds,
      follows: reply.profile?.follows, playlistCount: reply.profile?.playlistCount)
  }

  nonisolated static func decodeVIP(_ bytes: Data, now: Date = .now) -> VIPStatus? {
    struct Plan: Decodable {
      let expireTime: Double?
      let vipCode: Int?
      let iconUrl: String?
    }
    struct Reply: Decodable {
      struct Payload: Decodable {
        let redplus: Plan?
        let associator: Plan?
        let musicPackage: Plan?
        let redVipLevel: Int?
        let redVipLevelIcon: String?
      }
      let code: Int?
      let data: Payload?
    }
    guard let reply = try? JSONDecoder().decode(Reply.self, from: bytes), reply.code == nil || reply.code == 200,
      let data = reply.data
    else { return nil }
    func active(_ plan: Plan?) -> Date? {
      guard let ms = plan?.expireTime, ms > 0 else { return nil }
      let date = Date(timeIntervalSince1970: ms / 1000)
      return date > now ? date : nil
    }
    let icon = (data.redVipLevelIcon ?? data.associator?.iconUrl).flatMap(URL.init(string:))
      .flatMap(CloudRedirect.allowed)
    if let end = active(data.redplus) {
      return VIPStatus(name: "黑胶SVIP", level: data.redVipLevel, expires: end, icon: icon)
    }
    if let end = active(data.associator) {
      return VIPStatus(name: "黑胶VIP", level: data.redVipLevel, expires: end, icon: icon)
    }
    if let end = active(data.musicPackage) {
      return VIPStatus(name: "音乐包", level: nil, expires: end, icon: nil)
    }
    return nil
  }

  /// Active membership of the signed-in account, or nil when none is reported.
  func vipStatus(_ uid: Int64) async throws -> VIPStatus? {
    let bytes = try await signed(
      "/api/music-vip-membership/client/vip/info", ["userId": String(uid)])
    return Self.decodeVIP(bytes)
  }
}

/// Runs `work`, giving up after `seconds` so a stuck request can never hold a screen.
func withTimeout<T: Sendable>(
  _ seconds: Double, _ work: @escaping @Sendable () async throws -> T
) async throws -> T {
  try await withThrowingTaskGroup(of: T.self) { group in
    group.addTask { try await work() }
    group.addTask {
      try await Task.sleep(for: .seconds(seconds))
      throw URLError(.timedOut)
    }
    defer { group.cancelAll() }
    guard let first = try await group.next() else { throw URLError(.timedOut) }
    return first
  }
}

/// The signed-in NetEase avatar, or a neutral symbol when signed out or still loading.
struct AccountAvatar: View {
  @Environment(MusicAccounts.self) private var accounts
  @Environment(CloudConnection.self) private var cloud
  var side: CGFloat = 36
  var body: some View {
    let qq = cloud.account == nil ? accounts.verified[.qq] : nil
    let url = cloud.profile?.avatar ?? cloud.account?.avatar
    ZStack {
      Image(systemName: "person.crop.circle.fill").resizable().scaledToFit()
        .foregroundStyle(.pink.gradient)
      if let qq { QQAvatar(account:qq,side:side) }
      else if let url { RemoteImage(url: url, size: side > 60 ? 300 : 120) }
    }.frame(width: side, height: side).clipShape(Circle())
      .overlay(alignment: .bottomTrailing) {
        if (cloud.profile?.vip != nil || qq?.membership != nil) && side >= 30 {
          Image(systemName: "crown.fill").font(.system(size: side * 0.24)).foregroundStyle(.yellow)
            .padding(side * 0.06).background(.black.opacity(0.75), in: Circle())
            .offset(x: side * 0.06, y: side * 0.06)
        }
      }
      .accessibilityHidden(true)
  }
}

/// A NetEase image that fades in once loaded; shows nothing until then.
struct RemoteImage: View {
  let url: URL
  var size = 300
  private struct Request: Equatable { let url:URL; let size:Int; let recovery:Int }
  @State private var loaded: (url:URL,size:Int,image:UIImage)?
  var body: some View {
    Group {
      if let loaded, loaded.url == url { Image(uiImage:loaded.image).resizable().scaledToFill().transition(.opacity) }
      else { Color.clear }
    }.task(id:Request(url:url,size:size,recovery:NetworkMonitor.shared.recovery)) {
      if let loaded, loaded.url == url, loaded.size >= size { return }
      guard let image = await OnlineCatalog.image(url,size:size), !Task.isCancelled else { return }
      loaded = (url,size,image)
    }
  }
}

/// Membership capsule, only when NetEase reports an active plan.
struct VIPBadge: View {
  let vip: VIPStatus
  var body: some View {
    HStack(spacing: 3) {
      Image(systemName: "crown.fill")
      Text(vip.name + (vip.level.map { " · Lv.\($0)" } ?? ""))
    }.font(.caption.bold()).foregroundStyle(Color(red: 0.36, green: 0.22, blue: 0.05))
      .padding(.horizontal, 8).padding(.vertical, 3)
      .background(
        LinearGradient(
          colors: [Color(red: 1, green: 0.87, blue: 0.6), Color(red: 0.93, green: 0.7, blue: 0.36)],
          startPoint: .leading, endPoint: .trailing), in: Capsule()
      ).accessibilityIdentifier("vipBadge")
  }
}

/// Nickname, avatar, level and membership, as reported by NetEase.
struct AccountHeader: View {
  @Environment(MusicAccounts.self) private var accounts
  @Environment(CloudConnection.self) private var cloud
  var body: some View {
    VStack(spacing: 7) {
      let qq = accounts.verified[.qq]
      if let qq, cloud.account != nil {
        HStack(spacing:20) {
          AccountAvatar(side:70)
          QQAvatar(account:qq,side:70)
        }
      } else { AccountAvatar(side:78) }
      Text(cloud.profile?.nickname ?? cloud.account?.nickname ?? qq?.nickname ?? "未登录").font(.title2.bold())
        .padding(.top, 4).accessibilityIdentifier("accountName")
      if cloud.account != nil {
        HStack(spacing: 6) {
          if let level = cloud.profile?.level {
            Text("Lv.\(level)").font(.caption.bold()).padding(.horizontal, 7).padding(.vertical, 3)
              .background(.quaternary, in: Capsule())
          }
          if let vip = cloud.profile?.vip { VIPBadge(vip: vip) }
        }
        if let qq {
          Text(["QQ 音乐",qq.nickname,qq.membership].compactMap { $0 }.joined(separator:" · "))
            .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
        }
        if cloud.pending.contains(.profile) && cloud.profile == nil {
          Text("正在同步账号资料…").font(.footnote).foregroundStyle(.secondary)
        }
      } else if let qq {
        Text(qq.membership ?? "已连接 QQ 音乐").font(.subheadline).foregroundStyle(.secondary)
      } else {
        Text(cloud.restoring ? "正在恢复登录…" : "登录后同步你的喜欢和歌单").font(.subheadline)
          .foregroundStyle(.secondary)
      }
    }.frame(maxWidth: .infinity)
  }
}

/// Everything NetEase returned about the account, plus sync state and sign-out.
struct AccountDetail: View {
  @Environment(CloudConnection.self) private var cloud
  @Environment(MusicAccounts.self) private var accounts
  @Environment(\.dismiss) private var dismiss
  @State private var confirm = false
  var body: some View {
    List {
      AccountHeader().listRowBackground(Color.clear)
      if let profile = cloud.profile {
        Section("账号") {
          if let level = profile.level { LabeledContent("听歌等级", value: "Lv.\(level)") }
          if let songs = profile.listenSongs { LabeledContent("累计听歌", value: "\(songs) 首") }
          if let n = profile.followers { LabeledContent("粉丝", value: "\(n)") }
          if let n = profile.follows { LabeledContent("关注", value: "\(n)") }
          if let n = profile.playlistCount { LabeledContent("歌单", value: "\(n)") }
          if let signature = profile.signature {
            VStack(alignment: .leading, spacing: 4) {
              Text("个人签名").font(.caption).foregroundStyle(.secondary)
              Text(signature)
            }
          }
        }
        Section("会员") {
          if let vip = profile.vip {
            LabeledContent("会员身份", value: vip.name)
            if let level = vip.level { LabeledContent("会员等级", value: "Lv.\(level)") }
            if let end = vip.expires {
              LabeledContent("有效期至", value: end.formatted(date: .long, time: .omitted))
            }
          } else {
            Text(cloud.failures.contains(.profile) ? "会员信息暂未获取" : "未开通或未返回会员信息")
              .foregroundStyle(.secondary)
          }
        }
      }
      Section {
        LabeledContent("最近同步", value: cloud.syncedAt.map { $0.formatted(date: .omitted, time: .shortened) } ?? "尚未同步")
        if !cloud.pending.isEmpty {
          Label("正在同步：" + cloud.pending.map(\.rawValue).sorted().joined(separator: "、"), systemImage: "arrow.triangle.2.circlepath")
            .foregroundStyle(.secondary)
        }
        if let problem = cloud.problem {
          Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
        }
        Button("立即同步") { Task { await cloud.refresh() } }.disabled(!cloud.pending.isEmpty)
      } header: {
        Text("同步")
      }
      if cloud.account != nil {
        Section {
          Button("退出网易云账号", role: .destructive) { confirm = true }
            .accessibilityIdentifier("signOut")
        } footer: {
          Text("只清除此设备上的登录状态，不会改动你的网易云账号和云端数据。")
        }
      }
    }.navigationTitle("账号详情").navigationBarTitleDisplayMode(.inline)
      .refreshable { await cloud.refresh() }
      .confirmationDialog("从此设备退出网易云音乐？", isPresented: $confirm, titleVisibility: .visible) {
        Button("退出", role: .destructive) {
          cloud.disconnect(accounts)
          dismiss()
        }
      }
  }
}
