import SwiftUI

/// A NetEase comment thread (song, playlist, album or MV).
enum CommentThread: Hashable, Sendable {
  case song(Int64), playlist(Int64), album(Int64), mv(Int64)
  var key: String {
    switch self {
    case .song(let id): "R_SO_4_\(id)"
    case .playlist(let id): "A_PL_0_\(id)"
    case .album(let id): "R_AL_3_\(id)"
    case .mv(let id): "R_MV_5_\(id)"
    }
  }
}

enum CommentSort: Int, CaseIterable, Sendable {
  case hot = 2, new = 3
  var title: String { self == .hot ? "最热" : "最新" }
}

struct ThreadComment: Decodable, Identifiable, Hashable, Sendable {
  struct User: Decodable, Hashable, Sendable {
    let userId: Int64?
    let nickname: String?
    let avatarUrl: String?
  }
  struct Quote: Decodable, Hashable, Sendable {
    let content: String?
    let user: User?
  }
  struct Floor: Decodable, Hashable, Sendable { let replyCount: Int? }
  struct Place: Decodable, Hashable, Sendable { let location: String? }
  let commentId: Int64
  let content: String?
  let time: Int64?
  var likedCount: Int?
  var liked: Bool?
  let user: User?
  let beReplied: [Quote]?
  var showFloorComment: Floor?
  let ipLocation: Place?
  var id: Int64 { commentId }
  var date: Date? { time.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
  var replies: Int { showFloorComment?.replyCount ?? 0 }

  func visibleQuote(under parent: ThreadComment?) -> Quote? {
    guard let quote = beReplied?.first else { return nil }
    if let parent, let uid = quote.user?.userId, uid == parent.user?.userId,
       quote.content == parent.content { return nil }
    return quote
  }
}

struct CommentPage: Sendable {
  var comments: [ThreadComment]
  var total: Int
  var more: Bool
  /// Opaque position for the next page of newest comments.
  var cursor: String?
}

extension CloudService {
  /// A page of a comment thread. Hot pages by number; newest pages by NetEase's cursor.
  func comments(_ thread: CommentThread, sort: CommentSort, page: Int, cursor: String?, size: Int = 20)
    async throws -> CommentPage
  {
    struct Reply: Decodable {
      struct Payload: Decodable {
        let comments: [ThreadComment]?
        let totalCount: Int?
        let hasMore: Bool?
        let cursor: String?
      }
      let data: Payload?
    }
    let position: String = sort == .new ? (cursor ?? "0") : String((page - 1) * size)
    let reply = try await fetch(
      Reply.self, "/api/v2/resource/comments",
      ["threadId": thread.key, "pageNo": page, "pageSize": size, "showInner": true, "sortType": sort.rawValue,
       "cursor": position])
    return CommentPage(
      comments: reply.data?.comments ?? [], total: reply.data?.totalCount ?? 0,
      more: reply.data?.hasMore ?? false, cursor: reply.data?.cursor)
  }

  /// Replies under one comment.
  func floor(_ thread: CommentThread, parent: Int64, before time: Int64 = -1) async throws
    -> (comments: [ThreadComment], more: Bool, time: Int64?)
  {
    struct Reply: Decodable {
      struct Payload: Decodable {
        let comments: [ThreadComment]?
        let hasMore: Bool?
        let time: Int64?
      }
      let data: Payload?
    }
    let reply = try await fetch(
      Reply.self, "/api/resource/comment/floor/get",
      ["parentCommentId": parent, "threadId": thread.key, "time": time, "limit": 20])
    return (reply.data?.comments ?? [], reply.data?.hasMore ?? false, reply.data?.time)
  }

  // Account writes. Called only from a signed-in user's own taps.
  func likeComment(_ thread: CommentThread, id: Int64, like: Bool) async throws {
    struct Reply: Decodable {}
    _ = try await fetch(
      Reply.self, like ? "/api/v1/comment/like" : "/api/v1/comment/unlike",
      ["threadId": thread.key, "commentId": id], needsLogin: true)
  }

  func postComment(_ thread: CommentThread, text: String, replyTo: Int64? = nil) async throws -> ThreadComment? {
    struct Reply: Decodable { let comment: ThreadComment? }
    var body: [String: Any] = ["threadId": thread.key, "content": text]
    if let replyTo { body["commentId"] = replyTo }
    return try await fetch(
      Reply.self, replyTo == nil ? "/api/resource/comments/add" : "/api/resource/comments/reply", body,
      needsLogin: true
    ).comment
  }

  func deleteComment(_ thread: CommentThread, id: Int64) async throws {
    struct Reply: Decodable {}
    _ = try await fetch(
      Reply.self, "/api/resource/comments/delete", ["threadId": thread.key, "commentId": id], needsLogin: true)
  }
}

/// Song comments, either inside an existing navigation stack or on their own.
struct SongComments: View {
  let song: Song
  var body: some View {
    if let raw = song.remote?.id.rawID, let id = Int64(raw) {
      CommentsView(thread: .song(id), song: song).id(id)
    } else {
      ContentUnavailableView("暂无评论", systemImage: "text.bubble")
    }
  }
}

struct CommentFeed {
  var items: [ThreadComment] = []
  var total = 0
  var page = 1
  var cursor: String?
  var more = true
  private var removed = Set<Int64>()
  private var idle = 0

  mutating func append(_ next: CommentPage, requiresCursor: Bool, parentID: Int64? = nil) {
    var seen = Set(items.map(\.id)).union(removed)
    if let parentID { seen.insert(parentID) }
    let fresh = next.comments.filter { seen.insert($0.id).inserted }
    items += fresh
    total = max(total, next.total, items.count)
    idle = fresh.isEmpty ? idle + 1 : 0
    let advanced = next.cursor?.isEmpty == false && next.cursor != cursor && next.cursor != "-1"
    more = next.more && !next.comments.isEmpty && idle < 3 && (!requiresCursor || advanced)
    cursor = next.cursor
    page += 1
  }

  mutating func adjustReplies(_ id: Int64, by delta: Int) {
    guard let i = items.firstIndex(where: { $0.id == id }) else { return }
    items[i].showFloorComment = .init(replyCount: max(0, items[i].replies + delta))
  }

  mutating func posted(_ comment: ThreadComment?, target: Int64?, insert: Bool) {
    if let target { adjustReplies(target, by: 1) }
    if let comment, items.contains(where: { $0.id == comment.id }) { return }
    total += 1
    if insert, let comment { items.insert(comment, at: 0) }
  }

  mutating func remove(_ id: Int64) {
    guard removed.insert(id).inserted else { return }
    items.removeAll { $0.id == id }
    total = max(0, total - 1)
  }
}

struct CommentsView: View {
  let thread: CommentThread
  var song: Song? = nil
  @Environment(CloudConnection.self) private var cloud
  var body: some View {
    CommentPanel(thread: thread, song: song).id(thread.key + "-" + (cloud.account?.userID ?? "guest"))
  }
}

private struct CommentPanel: View {
  let thread: CommentThread
  let song: Song?
  var parent: ThreadComment? = nil
  var onReplyChange: (Int, Int64?) -> Void = { _, _ in }
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @State private var sort = CommentSort.hot
  @State private var feed = CommentFeed()
  @State private var failure: String?
  @State private var draft = ""
  @State private var replyTo: ThreadComment?
  @State private var sending = false
  @State private var deleting: ThreadComment?
  @State private var generation = 0
  @State private var replyDelta = 0
  private var me: Int64? { cloud.account.flatMap { Int64($0.userID) } }

  private enum Detail: Identifiable {
    case profile(Int64, String), replies(ThreadComment)
    var id: String {
      switch self {
      case .profile(let uid, _): "user-\(uid)"
      case .replies(let comment): "thread-\(comment.id)"
      }
    }
  }
  @State private var detail: Detail?
  @FocusState private var composing: Bool

  var body: some View {
    VStack(spacing: 0) {
      if parent == nil {
        HStack {
          Text(feed.total > 0 ? "\(feed.total.formatted()) 条评论" : "评论")
            .font(.subheadline.bold()).accessibilityIdentifier("commentTotal")
          Spacer(minLength: 8)
          Picker("排序", selection: $sort) {
            ForEach(CommentSort.allCases, id: \.self) { Text($0.title).tag($0) }
          }.pickerStyle(.segmented).frame(maxWidth: 144)
        }.padding(.horizontal, 16).padding(.vertical, 7)
      }
      List {
        if let parent {
          VStack(alignment: .leading, spacing: 8) {
            Text("原评论").font(.caption.bold()).foregroundStyle(.secondary)
            row(parent, original: true)
            Text("\(max(feed.items.count, parent.replies + replyDelta)) 条回复").font(.headline)
              .padding(.top, 12).accessibilityIdentifier("floorTotal")
          }.listRowBackground(Color.clear)
        }
        ForEach(feed.items) { comment in
          row(comment).listRowBackground(Color.clear)
        }
        if let failure {
          VStack(spacing: 8) {
            Label(failure, systemImage: "exclamationmark.circle").font(.footnote)
            Button("重试") { self.failure = nil }.buttonStyle(.bordered)
          }.frame(maxWidth: .infinity).listRowBackground(Color.clear)
        } else if feed.more {
          ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear)
            .task(id: "\(generation)-\(feed.page)") { await load() }
        } else if feed.items.isEmpty {
          ContentUnavailableView(parent == nil ? "暂无评论" : "暂无回复", systemImage: "text.bubble")
            .listRowBackground(Color.clear)
        }
      }
      .listStyle(.plain).scrollContentBackground(.hidden)
      .scrollDismissesKeyboard(.interactively)
      .id(sort)
      composer
    }
    .sheet(item: $detail) { destination in
      NavigationStack {
        Group {
          switch destination {
          case .profile(let id, let name): UserPage(userID: id, name: name)
          case .replies(let root):
            CommentPanel(thread: thread, song: song, parent: root) { delta, deletedID in
              feed.adjustReplies(root.id, by: delta)
              if let deletedID { feed.remove(deletedID) } else { feed.total += delta }
            }.navigationTitle("回复").navigationBarTitleDisplayMode(.inline)
          }
        }.toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("关闭", systemImage: "xmark") { detail = nil }
          }
        }
      }.presentationDragIndicator(.visible)
    }
    .onChange(of: sort) { reset() }
    .confirmationDialog("删除这条评论？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
      Button("删除", role: .destructive) { if let deleting { remove(deleting) } }
    }
  }

  @ViewBuilder private var composer: some View {
    if cloud.account != nil {
      VStack(alignment: .leading, spacing: 4) {
        if let replyTo {
          HStack {
            Text("回复 \(replyTo.user?.nickname ?? "网易云用户")").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("取消", systemImage: "xmark.circle.fill") { self.replyTo = nil }.labelStyle(.iconOnly)
          }
        }
        HStack {
          TextField(parent == nil ? "写评论…" : "回复原评论…", text: $draft, axis: .vertical).lineLimit(1...4).textFieldStyle(.plain)
            .focused($composing).accessibilityIdentifier("commentField")
          Button("发送", systemImage: "paperplane.fill") { send() }.labelStyle(.iconOnly)
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending)
        }
      }.disabled(sending).padding(.horizontal, 14).padding(.vertical, 10).glassEffect(in: .rect(cornerRadius: 20))
        .padding(.horizontal, 12).padding(.bottom, 6)
    }
  }

  private func row(_ comment: ThreadComment, original: Bool = false) -> some View {
    CommentRow(comment: comment, thread: thread, song: song,
               mine: !original && me != nil && comment.user?.userId == me,
               signedIn: cloud.account != nil, original: original, parent: parent,
               reply: { if !sending { replyTo = comment; composing = true } },
               delete: { deleting = comment },
               liked: { updated in
                 if let i = feed.items.firstIndex(where: { $0.id == updated.id }) {
                   feed.items[i].liked = updated.liked
                   feed.items[i].likedCount = updated.likedCount
                 }
               }, openUser: { detail = .profile($0, $1) },
               openReplies: parent == nil ? { detail = .replies(comment) } : nil)
  }

  private func reset() {
    generation += 1
    feed = CommentFeed()
    failure = nil
  }

  private func load() async {
    let ticket = generation
    let page = feed.page
    do {
      let next: CommentPage
      if let parent {
        let result = try await cloud.service.floor(thread, parent: parent.id, before: feed.cursor.flatMap(Int64.init) ?? -1)
        let time = result.time ?? result.comments.last?.time
        next = CommentPage(comments: result.comments, total: 0, more: result.more, cursor: time.map(String.init))
      } else {
        next = try await cloud.service.comments(thread, sort: sort, page: page, cursor: feed.cursor)
      }
      guard !Task.isCancelled, ticket == generation, page == feed.page else { return }
      feed.append(next, requiresCursor: parent != nil || sort == .new, parentID: parent?.id)
    } catch {
      if !Task.isCancelled && ticket == generation { failure = StreamDeck.describe(error) }
    }
  }

  private func send() {
    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sending, !text.isEmpty, let owner = cloud.account?.userID else { return }
    sending = true
    let target = replyTo?.id ?? parent?.id
    Task {
      defer { sending = false }
      guard cloud.account?.userID == owner else { return }
      do {
        let posted = try await player.cloud.service.postComment(thread, text: text, replyTo: target)
        guard cloud.account?.userID == owner else { return }
        composing = false
        draft = ""
        replyTo = nil
        feed.posted(posted, target: target, insert: parent != nil || sort == .new)
        if parent != nil {
          replyDelta += 1
          onReplyChange(1, nil)
          if posted == nil { reset() }
        }
        player.show("评论已发送")
      } catch {
        player.show("评论发送失败：\(StreamDeck.describe(error))")
      }
    }
  }

  private func remove(_ comment: ThreadComment) {
    guard let owner = me, owner == comment.user?.userId else { return }
    Task {
      guard me == owner else { return }
      do {
        try await player.cloud.service.deleteComment(thread, id: comment.id)
        guard me == owner else { return }
        feed.remove(comment.id)
        if replyTo?.id == comment.id { replyTo = nil }
        if parent != nil {
          replyDelta -= 1
          onReplyChange(-1, comment.id)
        }
      } catch {
        player.show("删除失败：\(StreamDeck.describe(error))")
      }
    }
  }
}

private struct CommentRow: View {
  let comment: ThreadComment
  let thread: CommentThread
  let song: Song?
  let mine: Bool
  let signedIn: Bool
  let original: Bool
  let parent: ThreadComment?
  let reply: () -> Void
  let delete: () -> Void
  let liked: (ThreadComment) -> Void
  let openUser: (Int64, String) -> Void
  let openReplies: (() -> Void)?
  @Environment(Player.self) private var player
  @State private var busy = false
  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      avatar.frame(width: 34, height: 34)
      VStack(alignment: .leading, spacing: 5) {
        HStack(alignment: .firstTextBaseline) {
          VStack(alignment: .leading, spacing: 1) {
            Text(comment.user?.nickname ?? "网易云用户").font(.subheadline.weight(.medium)).lineLimit(1)
            HStack(spacing: 6) {
              if let date = comment.date { Text(date, format: .relative(presentation: .named)) }
              if let place = comment.ipLocation?.location, !place.isEmpty { Text(place) }
            }.font(.caption2).foregroundStyle(.secondary)
          }
          Spacer()
          if !original {
            let likes = Label("\(comment.likedCount ?? 0)", systemImage: comment.liked == true ? "hand.thumbsup.fill" : "hand.thumbsup")
              .font(.caption).foregroundStyle(comment.liked == true ? Color.pink : .secondary)
            if signedIn {
              Button { toggleLike() } label: { likes }
                .buttonStyle(.plain).disabled(busy).accessibilityIdentifier("commentLike")
            } else {
              likes.accessibilityIdentifier("commentLikes")
            }
          }
        }
        Text(comment.content ?? "").font(.callout).lineSpacing(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        if let quote = comment.visibleQuote(under: parent), let text = quote.content {
          Text("@\(quote.user?.nickname ?? "网易云用户")：\(text)").font(.caption).foregroundStyle(.secondary)
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(.secondary.opacity(0.12), in: .rect(cornerRadius: 8))
        }
        let stamps = Array(Set(RichLyrics.timestamps(in: comment.content ?? ""))).sorted()
        if let song, !stamps.isEmpty {
          LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), alignment: .leading)]) {
            ForEach(stamps.prefix(3), id: \.self) { t in
              Button(String(format: "跳到 %d:%02d", Int(t) / 60, Int(t) % 60), systemImage: "play.circle") {
                if player.current == song { player.seek(t) } else { player.show("先播放这首歌，再跳到评论提到的时间") }
              }.font(.caption2).buttonStyle(.bordered).controlSize(.mini)
            }
          }
        }
        HStack(spacing: 14) {
          if let openReplies, comment.replies > 0 {
            Button(action: openReplies) {
              Text("\(comment.replies) 条回复").font(.caption.bold()).foregroundStyle(.pink)
            }.buttonStyle(.plain).accessibilityIdentifier("openReplies")
          }
          if signedIn { Button("回复", action: reply).font(.caption).foregroundStyle(.secondary).buttonStyle(.plain) }
          if mine { Button("删除", role: .destructive, action: delete).font(.caption).buttonStyle(.plain) }
        }
      }.frame(maxWidth: .infinity, alignment: .leading)
    }.padding(.vertical, 6)
      .alignmentGuide(.listRowSeparatorLeading) { _ in 44 }
      .accessibilityElement(children: .contain).accessibilityIdentifier("comment")
  }

  @ViewBuilder private var avatar: some View {
    let image = CloudCover(url: comment.user?.avatarUrl.flatMap(CloudService.cover), seed: String(comment.id), side: 34)
      .clipShape(Circle())
    if let uid = comment.user?.userId {
      Button { openUser(uid, comment.user?.nickname ?? "网易云用户") } label: { image }
        .buttonStyle(.plain)
    } else {
      image
    }
  }

  /// Optimistic; a failure puts the count back and says why.
  private func toggleLike() {
    guard let owner = player.cloud.account?.userID else { return }
    let before = comment
    var after = comment
    let now = !(comment.liked ?? false)
    after.liked = now
    after.likedCount = max(0, (comment.likedCount ?? 0) + (now ? 1 : -1))
    liked(after)
    busy = true
    Task {
      defer { busy = false }
      guard player.cloud.account?.userID == owner else { return }
      do {
        try await player.cloud.service.likeComment(thread, id: comment.id, like: now)
      } catch {
        liked(before)
        player.show("点赞失败：\(StreamDeck.describe(error))")
      }
    }
  }
}
