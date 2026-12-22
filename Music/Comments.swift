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
    if let track = song.remote, track.id.platform == .qq {
      QQSongComments(track:track).id(track.id)
    } else if let id = song.remote?.id.netEaseNumber {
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

enum QQDiscussion: Hashable {
  case song(Int), playlist(Int)
  var id: Int { switch self { case .song(let id), .playlist(let id): id } }
  var type: Int { switch self { case .song: 1; case .playlist: 3 } }

  func payload(text:String, reply:String?) throws -> [String:Any] {
    let value = text.trimmingCharacters(in:.whitespacesAndNewlines)
    guard id > 0, !value.isEmpty, reply?.isEmpty != true else { throw QQCatalog.Failure.malformed }
    var fields: [String:Any] = ["BizType":type,"BizId":String(id),"Content":value]
    fields["RepliedCmId"] = reply
    return fields
  }

  static func accepted(_ body:[String:Any]) -> Bool {
    guard let id = body["AddedCmId"] as? String, !id.isEmpty, id != "0" else { return false }
    return body["SubCode"] as? Int == 0
  }
}

struct QQCommentPage {
  struct Reply: Identifiable {
    let id: String
    let author: String
    let text: String
  }
  struct Entry: Identifiable {
    let id: String
    let author: String
    let avatar: URL?
    let text: String
    let date: Date?
    let likes: Int
    let replies: Int
    let preview: [Reply]
  }
  let items: [Entry]
  let next: String?
  let total: Int?

  init(_ data: [String:Any]) throws {
    guard let list = data["CommentList"] as? [String:Any] else { throw QQCatalog.Failure.malformed }
    let rows = list["Comments"] as? [[String:Any]] ?? []
    total = list["Total"] as? Int
    var ids = Set<String>()
    items = rows.compactMap { row in
      guard let id = row["CmId"] as? String, !id.isEmpty,
            let text = row["Content"] as? String, !text.isEmpty, ids.insert(id).inserted else { return nil }
      let photo = (row["Avatar"] as? String).flatMap { URL(string:$0) }
      var seen = Set<String>()
      let preview = (row["SubComments"] as? [[String:Any]] ?? []).compactMap { child -> Reply? in
        guard let key = child["CmId"] as? String, !key.isEmpty, seen.insert(key).inserted,
              let text = child["Content"] as? String, !text.isEmpty else { return nil }
        return Reply(id:key,author:child["Nick"] as? String ?? "QQ 音乐用户",text:text)
      }
      return Entry(id:id,author:row["Nick"] as? String ?? "QQ 音乐用户",
                   avatar:photo?.scheme == "https" ? photo : nil,text:text,
                   date:(row["PubTime"] as? NSNumber).map { Date(timeIntervalSince1970:$0.doubleValue) },
                   likes:row["PraiseNum"] as? Int ?? 0,replies:row["ReplyCnt"] as? Int ?? 0,preview:preview)
    }
    if items.isEmpty && (!rows.isEmpty || (total ?? 0) > 0) { throw QQCatalog.Failure.malformed }
    next = (list["HasMore"] as? NSNumber)?.boolValue == true ? rows.last?["SeqNo"] as? String : nil
  }
}

struct QQSongComments: View {
  let track: MusicTrack?
  let playlist: Int?

  init(track: MusicTrack) {
    self.track = track
    playlist = nil
    _hot = State(initialValue:true)
  }

  init(playlist: Int) {
    track = nil
    self.playlist = playlist
    _hot = State(initialValue:false)
  }
  @Environment(MusicAccounts.self) private var accounts
  @State private var target: QQDiscussion?
  @State private var composing = false
  @State private var login = false
  @State private var reply: QQCommentPage.Reply?
  @State private var sent = false
  private func write(_ entry:QQCommentPage.Reply? = nil) {
    guard accounts.verified[.qq] != nil else { login = true; return }
    reply = entry
    composing = true
  }
  @State private var hot: Bool
  @State private var rows = [QQCommentPage.Entry]()
  @State private var total: Int?
  @State private var page = 0
  @State private var cursor: String?
  @State private var failed = false
  @State private var loading = true
  @State private var retry = 0

  var body: some View {
    VStack(spacing:10) {
      HStack {
        if let total { Text("\(total) 条评论").font(.caption) }
        Picker("评论排序",selection:$hot) {
          Text("热门").tag(true)
          Text("最新").tag(false)
        }.pickerStyle(.segmented).frame(maxWidth:140)
        Button("写评论",systemImage:"square.and.pencil") { write() }
          .labelStyle(.iconOnly).frame(width:40,height:40).disabled(target == nil)
      }
      if sent { Text("评论已提交，展示时间以 QQ 音乐为准").font(.caption) }
      ScrollView {
        LazyVStack(alignment:.leading,spacing:14) {
          ForEach(rows) { entry in
            HStack(alignment:.top,spacing:10) {
              AsyncImage(url:entry.avatar) { image in image.resizable().scaledToFill() }
                placeholder: { Image(systemName:"person.crop.circle.fill").resizable().foregroundStyle(.secondary) }
                .frame(width:32,height:32).clipShape(Circle())
              VStack(alignment:.leading,spacing:5) {
                HStack {
                  Text(entry.author).lineLimit(1)
                  Spacer()
                  Label(String(entry.likes),systemImage:"hand.thumbsup")
                }.font(.caption).foregroundStyle(.secondary)
                Text(entry.text).font(.subheadline).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                ForEach(entry.preview) { child in
                  Button { write(child) } label: {
                    Text(child.author + "：" + child.text).font(.caption).multilineTextAlignment(.leading)
                      .frame(maxWidth:.infinity,alignment:.leading).padding(10)
                      .background(.quaternary,in:.rect(cornerRadius:10))
                  }.buttonStyle(.plain).accessibilityHint("回复这条评论")
                }
                HStack {
                  if let date = entry.date { Text(date,style:.date) }
                  if entry.replies > 0 { Text("\(entry.replies) 条回复") }
                  Spacer()
                  Button("回复") { write(.init(id:entry.id,author:entry.author,text:entry.text)) }
                    .frame(minWidth:44,minHeight:34)
                }.font(.caption2).foregroundStyle(.secondary)
              }
            }
            Divider()
          }
          Group {
            if loading { ProgressView() }
            else if failed { Button("评论加载失败，轻点重试") { retry += 1 } }
            else if rows.isEmpty && hot { Button("暂无热门评论，查看最新") { hot = false } }
            else if rows.isEmpty { Text("暂无评论").foregroundStyle(.secondary) }
            else if cursor != nil { Button("加载更多评论") { page += 1 } }
          }.frame(maxWidth:.infinity,minHeight:44)
        }
      }.id(hot)
    }.padding(.horizontal,12)
      .sheet(isPresented:$login) { QQAccountSheet() }
      .sheet(isPresented:$composing) {
        if let target, let user = accounts.verified[.qq]?.userID {
          QQCommentComposer(target:target,reply:reply,user:user) {
            sent = true
            hot = false
            page = 0; rows = []; cursor = nil; total = nil; retry += 1
          }
        }
      }
      .onChange(of:accounts.verified[.qq]?.userID) { composing = false; sent = false }
      .onChange(of:hot) { page = 0; cursor = nil; rows = []; total = nil }
      .task(id:"\(hot)-\(page)-\(retry)") {
        loading = true
        failed = false
        let catalog = QQCatalog()
        do {
          if let playlist { target = .playlist(playlist) }
          else if let track, target == nil {
            if let id = track.qqSongID { target = .song(id) }
            else {
              let detail = try await catalog.detail(track.id)
              try Task.checkCancellation()
              target = detail.qqSongID.map(QQDiscussion.song)
            }
          }
          guard let target else { throw QQCatalog.Failure.malformed }
          let data = try await catalog.comments(target,hot:hot,page:page,cursor:cursor)
          try Task.checkCancellation()
          let known = Set(rows.map(\.id))
          let fresh = data.items.filter { !known.contains($0.id) }
          rows += fresh
          total = data.total
          cursor = fresh.isEmpty || cursor == data.next ? nil : data.next
        } catch {
          guard !Task.isCancelled else { return }
          failed = true
        }
        loading = false
      }
  }
}

private struct QQCommentComposer: View {
  let target: QQDiscussion
  let reply: QQCommentPage.Reply?
  let user: String
  let sent: () -> Void
  @Environment(Player.self) private var player
  @Environment(\.dismiss) private var dismiss
  @State private var draft = ""
  @State private var sending = false
  @State private var failed = false
  @FocusState private var focused: Bool

  var body: some View {
    NavigationStack {
      VStack(alignment:.leading,spacing:14) {
        if let reply {
          Text(reply.author + "：" + reply.text).font(.callout).foregroundStyle(.secondary).lineLimit(3)
        }
        TextField("写下你的想法",text:$draft,axis:.vertical)
          .lineLimit(4...10).focused($focused).disabled(sending)
        if failed { Text("QQ 音乐未确认提交，请先检查评论区再决定是否重试。").foregroundStyle(.secondary) }
        Spacer()
      }.padding().navigationTitle(reply == nil ? "发表评论" : "回复评论")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() }.disabled(sending) }
          ToolbarItem(placement:.confirmationAction) {
            if sending { ProgressView() }
            else {
              Button("发布") { sending = true }
                .disabled(draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
          }
        }
    }.interactiveDismissDisabled(sending)
      .onAppear { focused = true }
      .task(id:sending) {
        guard sending else { return }
        defer { sending = false }
        do {
          let catalog = player.qqCatalog
          guard let account = catalog.login?(),account.user == user else { throw ServiceError.invalidSession }
          let body = try await catalog.rpc("music.globalComment.CommentWriteServer","AddComment",
            target.payload(text:draft,reply:reply?.id),account:account)
          guard QQDiscussion.accepted(body) else { throw QQCatalog.Failure.malformed }
          try Task.checkCancellation()
          sent()
          dismiss()
        } catch { failed = true }
      }
  }
}
