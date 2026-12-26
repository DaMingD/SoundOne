import SwiftUI

@MainActor @Observable final class SearchResults {
  struct Request: Equatable {
    let term: String
    let category: String
    let owner: String?
    let retry: Int
  }
  private(set) var request: Request?
  private(set) var songs = [Song]()
  private(set) var lossless = [Song]()
  private(set) var lyricSongs = [Song]()
  private(set) var page: CloudService.SearchPage? {
    didSet {
      let tracks = page?.songs ?? []
      songs = OnlineCatalog.shared.songs(for: tracks)
      let qualityIDs = Set(tracks.filter {
        QualityPolicy.rank($0.maxLevel ?? "") >= QualityPolicy.rank("lossless")
      }.map(\.id))
      lossless = songs.filter { $0.remote.map { qualityIDs.contains($0.id) } ?? false }
      lyricSongs = OnlineCatalog.shared.songs(for: page?.lyrics.map(\.track) ?? [])
    }
  }
  private(set) var failure: String?
  private(set) var loadingMore = false
  private(set) var moreFailure: String?
  private var generation = 0
  private(set) var localFallback = false
  private struct Recent {
    let category: String
    let term: String
    let page: CloudService.SearchPage
    let expires: ContinuousClock.Instant
  }
  private var recent: [Recent] = []

  func needsRetry(_ input: Request) -> Bool {
    guard input == request else { return false }
    return localFallback || failure != nil || page?.count == 0 || page?.unavailable.isEmpty == false
  }

  private func message(_ error: Error) -> String {
    if request?.category == "QQ 音乐" {
      if case QQCatalog.Failure.rejected(let code) = error { return "QQ 音乐暂未接受搜索请求（\(code)），请稍后重试。" }
      return "QQ 音乐搜索暂不可用，请检查网络后重试。"
    }
    switch error {
    case LoginIssue.server(405), LoginIssue.http(405):
      return "网易云暂未接受搜索请求（405），请稍后再试。"
    case let issue as LoginIssue: return issue.localizedDescription
    case ServiceError.invalidSession: return "网易云登录已过期，请重新登录。"
    case is URLError: return "网络连接失败，请检查网络后重试。"
    default: return "网易云暂时无法返回搜索结果，请稍后重试。"
    }
  }

  func load(_ input: Request, local: () -> [Song] = { [] }, fetch: () async throws -> CloudService.SearchPage) async {
    if request == input, page != nil { return }
    generation += 1
    let token = generation
    let retrying = request?.term == input.term && input.retry != request?.retry
    if input.owner != request?.owner { recent.removeAll() }
    localFallback = false
    request = input
    page = nil
    failure = nil
    loadingMore = false
    moreFailure = nil
    guard !input.term.isEmpty else { return }
    recent.removeAll { $0.expires <= .now }
    let cacheable = input.category == "综合" || input.category == "QQ 音乐"
    if cacheable, !retrying, let hit = recent.first(where: { $0.term == input.term && $0.category == input.category }) {
      page = hit.page
      return
    }
    do {
      let value = try await fetch()
      guard token == generation, !Task.isCancelled else { return }
      page = value
      if cacheable, value.count > 0, value.unavailable.isEmpty {
        recent.removeAll { $0.term == input.term && $0.category == input.category }
        recent.insert(Recent(category:input.category,term: input.term, page: value, expires: .now.advanced(by: .seconds(90))), at: 0)
        recent = Array(recent.prefix(8))
      }
    } catch {
      guard token == generation, !Task.isCancelled else { return }
      switch error {
      case LoginIssue.http(405), LoginIssue.server(405):
        if input.category == "综合" || input.category == "歌曲" {
          let words = input.term.split(whereSeparator: { $0.isWhitespace }).map(String.init)
          var ids = Set<Int>()
          let hits = local().filter { song in
            words.allSatisfy { (song.title + " " + song.artist).localizedCaseInsensitiveContains($0) }
              && ids.insert(song.id).inserted
          }.compactMap(\.remote).prefix(30)
          if !hits.isEmpty {
            localFallback = true
            page = .init(songs: SongSearchOrder.ranked(Array(hits), term: input.term), more: false)
            return
          }
        }
      default: break
      }
      failure = message(error)
    }
  }

  func append(_ input: Request, fetch: (Int) async throws -> CloudService.SearchPage) async {
    guard request == input, var current = page, current.more, !loadingMore else { return }
    let token = generation
    loadingMore = true
    moreFailure = nil
    defer { if generation == token { loadingMore = false } }
    do {
      let next = try await fetch(current.cursor)
      guard token == generation, !Task.isCancelled else { return }
      CloudService.merge(&current, next)
      page = current
    } catch {
      guard token == generation, !Task.isCancelled else { return }
      moreFailure = message(error)
    }
  }
}

/// Combined song results with platform-specific tabs.
struct MusicSearch: View {
  @Environment(Player.self) private var player
  @Environment(MusicAccounts.self) private var accounts
  @State private var confirmClear = false
  @State private var expanded = false
  @State private var query = UserDefaults.standard.string(forKey: "previewSearch") ?? ""
  @State private var category = "综合"
  @State private var hints: [String] = []
  @State private var hot: [String] = []
  @State private var loadingHot = false
  @State private var hotFailed = false

  private func loadHot() async {
    guard hot.isEmpty, !loadingHot else { return }
    loadingHot = true
    defer { loadingHot = false }
    do {
      let terms = try await player.cloud.service.hotSearches()
      guard !Task.isCancelled else { return }
      var seen = Set<String>()
      hot = terms.filter { !$0.isEmpty && seen.insert($0).inserted }
      hotFailed = false
    } catch {
      if !Task.isCancelled { hotFailed = true }
    }
  }

  @State private var resultsState = SearchResults()
  @State private var qqResults = SearchResults()
  @State private var retry = 0
  private var combined: Bool {
    shows("歌曲") || ["艺人","专辑"].contains(category) || (accounts.verified[.qq] != nil && category == "歌单")
  }
  private var qqInput: SearchResults.Request {
    .init(term: combined ? key : "", category:shows("歌曲") ? "QQ 音乐" : category, owner:accounts.verified[.qq]?.userID, retry:retry)
  }
  private var partialQQ: SearchResults? {
    combined && qqResults.request == qqInput ? qqResults : nil
  }
  private var retryNeeded: Bool {
    resultsState.needsRetry(input) || partialQQ?.failure != nil
  }
  private var visiblePage: CloudService.SearchPage? {
    let main = input == resultsState.request ? resultsState.page : nil
    guard combined else { return main }
    let extra = partialQQ?.page
    guard main != nil || extra != nil else { return nil }
    var result = main ?? .init(more:false)
    if let extra {
      var ids = Set(result.songs.map(\.id))
      result.more = result.more || extra.more
      result.total = nil
      result.qqItems = extra.qqItems
      result.songs += extra.songs.filter { ids.insert($0.id).inserted }
    }
    if resultsState.failure != nil { result.unavailable.append("网易云音乐") }
    if partialQQ?.failure != nil { result.unavailable.append("QQ 音乐") }
    return result
  }
  private var input: SearchResults.Request {
    .init(term: key, category: category, owner: player.cloud.account?.userID, retry: retry)
  }
  @State private var hqOnly = false
  @State private var songSource: MusicPlatform?
  @FocusState private var focused: Bool
  private let categories = ["综合", "歌曲", "歌词", "艺人", "专辑", "歌单", "MV", "用户", "播客"]
  private func type(_ category: String) -> CloudService.SearchType? {
    switch category {
    case "歌曲": .songs
    case "歌词": .lyrics
    case "艺人": .artists
    case "专辑": .albums
    case "歌单": .lists
    case "MV": .mvs
    case "用户": .users
    case "播客": .radios
    default: nil
    }
  }
  private var key: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
  private func commit() {
    if !key.isEmpty { player.activity.search(key) }
    focused = false
  }
  private func choose(_ value: String) {
    if value == key, category == "综合", retryNeeded { retry += 1 }
    query = value
    focused = false
    category = "综合"
    if !value.isEmpty { player.activity.search(value) }
  }
  private func shows(_ name: String) -> Bool { category == "综合" || category == name }

  private func search(_ term: String, _ category: String) async throws -> CloudService.SearchPage {
    let service = player.cloud.service
    if let kind = type(category) { return try await service.searchPage(term, kind, offset: 0) }
    return try await service.combinedSearch(term)
  }

  private func loadMore() async {
    let request = input
    guard let kind = type(request.category) else { return }
    async let extra: Void = appendQQ(qqInput)
    await resultsState.append(request) { offset in
      try await player.cloud.service.searchPage(request.term, kind, offset: offset)
    }
    await extra
  }

  private func appendQQ(_ request: SearchResults.Request) async {
    guard !request.term.isEmpty else { return }
    await qqResults.append(request) { offset in
      try await player.qqCatalog.searchPage(request.term,offset:offset,category:request.category)
    }
  }

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 19) {
        VStack(spacing: 14) {
          PageHeader(title: "搜索") {
            if focused {
              Button("取消") { focused = false }.font(.subheadline.weight(.semibold))
                .foregroundStyle(.pink).frame(minWidth: 44, minHeight: 44)
            }
          }
          CatalogField(prompt: "歌曲、艺人、专辑或歌单", identifier: "searchInput", query: $query,
                       focus: $focused, clear: { category = "综合" }, submit: {
                         if retryNeeded { retry += 1 }
                         commit()
                       })
        }
        if key.isEmpty {
          if !player.activity.searches.isEmpty { history }
          NavigationLink {
            PlaylistSquare()
          } label: {
            HStack(spacing: 12) {
              Image(systemName: "square.grid.2x2.fill").foregroundStyle(.pink)
              Text("歌单广场").font(.headline)
              Spacer()
              Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.secondary)
            }.padding(.horizontal, 16).frame(minHeight: 54)
              .background(.pink.opacity(0.09), in: .rect(cornerRadius: 16))
          }.buttonStyle(.plain).padding(.horizontal, Layout.margin)
          if !hot.isEmpty {
            hotList
          } else if hotFailed {
            RetryBanner(message: "热门搜索加载失败") { await loadHot() }.padding(.horizontal, Layout.margin)
          } else if loadingHot {
            CatalogLoading(title: "正在加载热门搜索")
          }
        } else {
          if focused && !hints.isEmpty { hintChips }
          ScrollView(.horizontal) {
            HStack {
              ForEach(categories, id: \.self) { cat in
                Button {
                  hqOnly = false
                  category = cat
                  focused = false
                } label: {
                  Text(cat).font(.subheadline.bold()).padding(.horizontal, 15).frame(height: 34)
                    .foregroundStyle(category == cat ? Color.white : .primary)
                    .background(category == cat ? Color(red: 0.79, green: 0.07, blue: 0.29) : Layout.panel, in: Capsule())
                    .frame(minHeight: 44).contentShape(Rectangle())
                    .accessibilityAddTraits(category == cat ? .isSelected : [])
                }.buttonStyle(.plain).accessibilityIdentifier("scope-\(cat)")
              }
            }.padding(.horizontal, 20)
          }.scrollIndicators(.hidden)
          results
        }
      }.padding(.top, 14).padding(.bottom, 28)
    }.scrollDismissesKeyboard(.immediately).toolbar(.hidden, for: .navigationBar)
      .environment(\.queueSource, key.isEmpty ? "搜索" : "搜索 · " + key)
      .task(id: key.isEmpty) { if key.isEmpty { await loadHot() } }
      .task(id: focused ? key : "") {
        hints = []
        let term = key
        guard focused, !term.isEmpty else { return }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        let values = (try? await player.cloud.service.suggestions(term)) ?? []
        guard !Task.isCancelled, term == key, focused else { return }
        hints = Array(values.prefix(6))
      }
      .task(id: qqInput) {
        let request = qqInput
        await qqResults.load(request) {
          if focused { try await Task.sleep(for:.milliseconds(550)) }
          return try await player.qqCatalog.searchPage(request.term, offset:0,category:request.category)
        }
      }
      .onChange(of:key) { songSource = nil }
      .task(id: input) {
        let request = input
        await resultsState.load(request, local: {
          player.queue + player.activity.recent + player.likedSongs
        }) {
          if focused { try await Task.sleep(for: .milliseconds(550)) }
          return try await search(request.term, request.category)
        }
      }
  }

  private var hintChips: some View {
    ScrollView(.horizontal) {
      HStack {
        ForEach(hints, id: \.self) { hint in
          Button {
            choose(hint)
          } label: {
            HStack(spacing: 5) {
              Image(systemName: "arrow.up.left").font(.caption)
              SearchHit(value: hint, query: key)
            }.font(.subheadline).padding(.horizontal, 12).frame(height: 36)
              .background(Layout.panel, in: Capsule())
          }.buttonStyle(.plain).accessibilityIdentifier("hint-\(hint)")
        }
      }.padding(.horizontal, 20)
    }.scrollIndicators(.hidden)
  }

  private var hotList: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("热门搜索").font(Layout.section).padding(.bottom, 6)
      ForEach(Array(hot.prefix(10).enumerated()), id: \.element) { index, term in
        Button {
          choose(term)
        } label: {
          HStack(spacing: 14) {
            Text("\(index + 1)").font(.headline.monospacedDigit()).frame(width: 22)
              .foregroundStyle(index < 3 ? Color.pink : .secondary)
            Text(term).lineLimit(1)
            Spacer()
          }.frame(minHeight: 40).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("suggest-\(term)")
        if index < min(hot.count, 10) - 1 { Divider().padding(.leading, 36) }
      }
    }.padding(.horizontal, 20)
  }

  private var history: some View {
    let items = player.activity.searches
    return VStack(spacing: 6) {
      HStack {
        Text("最近搜索").font(Layout.section)
        Spacer()
        Button("清空") { confirmClear = true }.font(.subheadline).foregroundStyle(.secondary)
      }.confirmationDialog("清空最近搜索？", isPresented: $confirmClear, titleVisibility: .visible) {
        Button("清空搜索记录", role: .destructive) { player.activity.clearSearches() }
      }
      ForEach(items.prefix(expanded ? items.count : 3), id: \.self) { term in
        HStack {
          Button {
            choose(term)
          } label: {
            HStack(spacing: 12) {
              Image(systemName: "clock").foregroundStyle(.secondary)
              Text(term).lineLimit(1)
              Spacer()
            }.frame(minHeight: 42).contentShape(Rectangle())
          }.accessibilityIdentifier("history-\(term)")
          Button {
            player.activity.removeSearch(term)
          } label: {
            Image(systemName: "xmark").font(.footnote).foregroundStyle(.secondary)
              .frame(width: 42, height: 42).contentShape(Rectangle())
          }.accessibilityLabel("删除搜索记录" + term)
        }.buttonStyle(.plain)
      }
      if items.count > 3 {
        Button(expanded ? "收起" : "查看全部搜索记录") { expanded.toggle() }.font(.subheadline)
      }
    }.padding(.horizontal, 20)
  }

  @ViewBuilder private var results: some View {
    let overview = combined
    let waiting = overview && ((partialQQ?.page == nil && partialQQ?.failure == nil) ||
      (resultsState.page == nil && resultsState.failure == nil))
    let visible = visiblePage
    if input != resultsState.request || (waiting && (visible?.count ?? 0) == 0) {
      CatalogLoading(title: "正在搜索")
    } else if visible == nil, let failure = resultsState.failure {
      ContentUnavailableView {
        Label("搜索失败", systemImage: "wifi.exclamationmark")
      } description: {
        Text(overview ? "搜索暂时不可用，请稍后重试。" : failure)
      } actions: {
        Button("重试") { retry += 1 }
      }.frame(maxWidth: .infinity).padding(.top, 40)
    } else if let result = visible {
      if waiting {
        HStack {
          ProgressView().controlSize(.small)
          Text("正在查找更多结果…").font(.footnote).foregroundStyle(.secondary)
        }.padding(.horizontal,20)
      }
      if resultsState.localFallback {
        RetryBanner(message: "网易云搜索暂不可用（405），先显示本机匹配的歌曲。") {
          retry += 1
        }.padding(.horizontal, Layout.margin)
      } else if !result.unavailable.isEmpty {
        RetryBanner(message: "部分结果暂未加载") {
          retry += 1
        }.padding(.horizontal, Layout.margin)
      } else if result.count == 0 {
        ContentUnavailableView {
          Label("未找到“\(key)”的相关结果", systemImage: "magnifyingglass")
        } description: {
          Text("检查拼写或尝试其他搜索词。")
        } actions: {
          Button("重新搜索") { retry += 1 }
        }.frame(maxWidth: .infinity).padding(.top, 40)
      }
      let artistOptions = category == "艺人" ? result.qqItems : UnifiedSearch.related(result.songs,term:key).artists
      let visibleArtists = result.artists.prefix(category == "综合" ? 1 : result.artists.count)
      let merged = Set(visibleArtists.compactMap { ArtistCatalog.match($0,artistOptions) })
      let additionalArtists = artistOptions.filter { !merged.contains($0.id) }
      if category == "艺人" && !additionalArtists.isEmpty && visibleArtists.isEmpty {
        QQCollectionStrip(title:"艺人",items:additionalArtists)
      }
      if shows("艺人") && !result.artists.isEmpty {
        VStack(alignment: .leading, spacing: 12) {
          Text(category == "综合" ? "最佳结果" : "艺人").font(Layout.section)
          ForEach(visibleArtists) { artist in
            NavigationLink {
              CloudArtistView(artist: artist, candidates:artistOptions).onAppear { commit() }
            } label: {
              HStack(spacing: 13) {
                CloudCover(url: artist.cover, seed: String(artist.id), side: 62).clipShape(Circle())
                VStack(alignment: .leading, spacing: 3) {
                  SearchHit(value: artist.name, query: key).font(.headline)
                  if let alias = artist.alias?.first {
                    Text(alias).font(.subheadline).foregroundStyle(.secondary)
                  }
                  Text("艺人").font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 5)
                    .background(Layout.panel, in: .rect(cornerRadius: 4))
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
              }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("artist-\(artist.name)")
          }
        }.padding(.horizontal, 20)
      }
      if category == "艺人" && !additionalArtists.isEmpty && !visibleArtists.isEmpty {
        QQCollectionStrip(title:"相关艺人",items:additionalArtists)
      }
      if shows("歌曲") && !result.songs.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Button {
              category = "歌曲"
              focused = false
            } label: {
              SectionTitle(title: "歌曲", arrow: category == "综合")
            }.buttonStyle(.plain)
            Spacer()
            if Set(result.songs.map(\.id.platform)).count > 1 {
              SourceMenu(source:$songSource).accessibilityIdentifier("songSourcePicker")
            }
            Toggle(isOn: $hqOnly) { Text("无损 / Hi-Res").font(.caption) }.toggleStyle(.button)
              .buttonStyle(.bordered).controlSize(.small).tint(.orange).accessibilityIdentifier("hqOnly")
          }
          UnifiedSongs(tracks:result.songs, term:key, hqOnly:hqOnly, commit:commit, source:$songSource)
            .id([key, category, input.owner ?? "", qqInput.owner ?? ""])
        }.padding(.horizontal, 20)
      }
      if category == "歌词" {
        VStack(alignment: .leading, spacing: 14) {
          let matches = resultsState.lyricSongs
          let lines = Dictionary(result.lyrics.map { ($0.id, $0.lines) }, uniquingKeysWith: { first, _ in first })
          ForEach(matches) { song in
            VStack(alignment: .leading, spacing: 4) {
              SongRow(song: song, queue: matches).simultaneousGesture(TapGesture().onEnded { commit() })
              if let id = song.remote?.id {
                ForEach(Array((lines[id] ?? []).enumerated()), id: \.offset) { _, line in
                  SearchHit(value: line, query: key).font(.footnote).foregroundStyle(.secondary).padding(.leading, 64)
                }
              }
            }
          }
        }.padding(.horizontal, 20)
      }
      if category == "综合" {
        let related = UnifiedSearch.related(result.songs,term:key)
        if !additionalArtists.isEmpty {
          QQCollectionStrip(title:"相关艺人",items:additionalArtists)
        }
        if !result.albums.isEmpty || !related.albums.isEmpty {
          shelf("专辑") {
            ForEach(0..<max(result.albums.count,related.albums.count),id:\.self) { i in
              if i < related.albums.count { QQItemLink(item:related.albums[i],width:118) }
              if i < result.albums.count { CloudAlbumTile(album:result.albums[i],width:118) }
            }
          }
        }
        if !result.lists.isEmpty {
          shelf("歌单") { ForEach(result.lists) { CloudListTile(list: $0, width: 118) } }
        }
        if !result.mvs.isEmpty {
          shelf("MV") { ForEach(result.mvs) { MVTile(mv: $0, width: 180) } }
        }
      } else if ["专辑", "歌单", "MV"].contains(category) {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .top)], spacing: 20) {
          if category == "专辑" || category == "歌单" {
            let count = category == "专辑" ? result.albums.count : result.lists.count
            ForEach(0..<max(count,result.qqItems.count),id:\.self) { i in
              if i < result.qqItems.count { QQItemLink(item:result.qqItems[i],width:160) }
              if category == "专辑", i < result.albums.count { CloudAlbumTile(album:result.albums[i],width:160) }
              if category == "歌单", i < result.lists.count { CloudListTile(list:result.lists[i],width:160) }
            }
          } else {
            ForEach(result.mvs) { MVTile(mv: $0, width: 165) }
          }
        }.padding(.horizontal, 20)
      } else if category == "用户" {
        VStack(spacing: 4) { ForEach(result.users) { UserRow(user: $0) } }.padding(.horizontal, 20)
      } else if category == "播客" {
        VStack(spacing: 4) { ForEach(result.radios) { RadioRow(radio: $0) } }.padding(.horizontal, 20)
      }
      if type(category) != nil && result.count > 0 && result.more {
        if let error = resultsState.moreFailure ?? partialQQ?.moreFailure {
          Text(error).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 20)
        }
        Button(resultsState.loadingMore ? "正在加载…" : resultsState.moreFailure == nil ? "加载更多" : "重试加载") { Task { await loadMore() } }
          .disabled(resultsState.loadingMore || partialQQ?.loadingMore == true).frame(maxWidth: .infinity).padding(.vertical, 8)
          .accessibilityIdentifier("searchMore")
          .task(id: [result.cursor,partialQQ?.page?.cursor ?? -1]) {
            if !waiting && partialQQ?.moreFailure == nil && resultsState.moreFailure == nil && result.idlePages == 0 && (!hqOnly || category != "歌曲") { await loadMore() }
          }
      }
      if let total = result.total, type(category) != nil {
        Text("共 \(total) 条结果").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
      }
    } else {
      CatalogLoading(title: "正在搜索")
    }
  }

  private func shelf<Content: View>(_ title: String, @ViewBuilder content: () -> Content)
    -> some View
  {
    VStack(alignment: .leading, spacing: 12) {
      Button {
        category = title
        focused = false
      } label: {
        SectionTitle(title: title)
      }.buttonStyle(.plain).padding(.leading, 20)
      ScrollView(.horizontal) {
        LazyHStack(alignment: .top, spacing: 12, content: content).padding(.horizontal, 20)
      }.scrollIndicators(.hidden)
    }
  }
}

struct SectionTitle: View {
  let title: String
  var arrow = true
  var body: some View {
    HStack(spacing: 5) {
      Text(title).font(Layout.section)
      if arrow {
        Image(systemName: "chevron.right").font(.subheadline.bold()).foregroundStyle(.secondary)
      }
    }
  }
}
struct SearchHit: View {
  let value: String
  let query: String
  var body: some View {
    if query.isEmpty { Text(value) } else { Text(marked) }
  }
  private var marked: AttributedString {
    var result = AttributedString(value)
    for term in query.split(whereSeparator: { $0.isWhitespace }) {
      if let range = result.range(of: String(term), options: .caseInsensitive) {
        result[range].foregroundColor = .pink
      }
    }
    return result
  }
}

/// The group is presentation-only. Playback, likes and lyrics retain the selected platform's ID.
enum UnifiedSearch {
  struct Match {
    let primary: MusicTrack
    var alternate: MusicTrack?
  }

  nonisolated static func key(_ value: String) -> String {
    value.folding(options:[.widthInsensitive, .caseInsensitive], locale:Locale(identifier:"en_US_POSIX"))
      .filter { !$0.isWhitespace }
  }

  nonisolated static func sameRecording(_ a: MusicTrack, _ b: MusicTrack) -> Bool {
    guard a.id.platform != b.id.platform, !key(a.title).isEmpty, key(a.title) == key(b.title) else { return false }
    func artists(_ track: MusicTrack) -> [String] {
      (track.artists?.map(\.name) ?? [track.artist]).map(key).filter { !$0.isEmpty }.sorted()
    }
    guard !artists(a).isEmpty, artists(a) == artists(b) else { return false }
    func versions(_ track: MusicTrack) -> Set<String> {
      let labels = (track.aliases ?? []).map(key)
      return Set(["live","现场","翻唱","伴奏","remix","demo","instrumental","acoustic","演唱会","钢琴版"]
        .filter { marker in labels.contains { $0.contains(marker) } })
    }
    guard versions(a) == versions(b), a.versionTags == b.versionTags else { return false }
    if let x = a.isrc, let y = b.isrc, !x.isEmpty, !y.isEmpty { return key(x) == key(y) }
    if let x = a.durationMS, let y = b.durationMS, x > 0, y > 0 { return abs(x - y) <= 2500 }
    let album = key(a.album ?? "")
    return !album.isEmpty && album == key(b.album ?? "")
  }

  static func matches(_ tracks: [MusicTrack], term: String) -> [Match] {
    let cloud = tracks.filter { $0.id.platform == .cloud }
    let qq = tracks.filter { $0.id.platform == .qq }
    var interleaved = [MusicTrack]()
    // Break otherwise equal title matches with the leading exact result from the music catalog.
    let firstQQ = qq.first.map { key($0.title) == key(term) && $0.durationMS != nil && $0.album?.isEmpty == false } ?? false
    for index in 0..<max(cloud.count, qq.count) {
      if index == 0 && firstQQ { interleaved.append(qq[0]) }
      if index < cloud.count { interleaved.append(cloud[index]) }
      if index < qq.count && (index > 0 || !firstQQ) { interleaved.append(qq[index]) }
    }
    return grouped(SongSearchOrder.ranked(interleaved, term:term))
  }

  static func grouped(_ ordered:[MusicTrack]) -> [Match] {
    var groups = [Match]()
    var byTitle = [String:[Int]]()
    var seen = Set<TrackID>()
    for track in ordered where seen.insert(track.id).inserted {
      let title = key(track.title)
      if let index = byTitle[title]?.first(where: { groups[$0].alternate == nil && sameRecording(groups[$0].primary, track) }) {
        groups[index].alternate = track
      } else {
        byTitle[title,default:[]].append(groups.count)
        groups.append(Match(primary:track))
      }
    }
    return groups
  }

  static func related(_ tracks:[MusicTrack], term:String) -> (artists:[QQPage.Item], albums:[QQPage.Item]) {
    var artists = [QQPage.Item](), albums = [QQPage.Item]()
    var seen = Set<QQSection>()
    for track in tracks where track.id.platform == .qq {
      for artist in track.artists ?? [] {
        guard let mid = artist.qqMID, QQCatalog.valid(mid), seen.insert(.singer(mid)).inserted else { continue }
        artists.append(.artist(mid,artist.name))
      }
      if let mid = track.qqAlbumMID, QQCatalog.valid(mid), let name = track.album, !name.isEmpty,
         seen.insert(.album(mid)).inserted {
        albums.append(.album(mid,name))
      }
    }
    func best(_ items:[QQPage.Item]) -> [QQPage.Item] {
      let query = key(term)
      return Array((items.filter { key($0.name) == query } + items.filter { key($0.name) != query }).prefix(4))
    }
    return (best(artists),best(albums))
  }

  private static let requiresLogin = -100

  static func selection(_ choices: [MusicTrack], manual: TrackID?, score: (MusicTrack) -> Int) -> Song? {
    let pinned = choices.first { $0.id == manual }
    guard let track = pinned ?? choices.max(by: { score($0) < score($1) }),
          let slot = OnlineCatalog.shared.slot(of:track.id),
          var song = OnlineCatalog.shared.song(slot) else { return nil }
    if pinned == nil, let other = choices.first(where: { $0.id != track.id }), score(other) > requiresLogin {
      song.alternateID = OnlineCatalog.shared.slot(of:other.id)
    }
    return song
  }

  static func preference(_ track: MusicTrack, qqSignedIn: Bool, qqVIP: Bool, cloudVIP: Bool,
                         downloaded: String? = nil, ceiling: String? = nil, coolingDown: Bool = false) -> Int {
    if let downloaded { return 100 + QualityPolicy.rank(downloaded) }
    if track.unplayable != nil { return -150 }
    if track.id.platform == .qq && !qqSignedIn { return requiresLogin }
    if coolingDown { return -50 }
    let quality = min(QualityPolicy.rank(track.maxLevel ?? ""), ceiling.map(QualityPolicy.rank) ?? Int.max)
    if track.id.platform == .qq { return qqVIP ? 20 + quality : quality }
    if track.fee == 4 || (track.fee == 1 && !cloudVIP) { return -10 }
    return (cloudVIP ? 20 : 0) + quality
  }
}

struct UnifiedSongs: View {
  let tracks: [MusicTrack]
  let term: String?
  let hqOnly: Bool
  let commit: () -> Void
  @Environment(Player.self) private var player
  @Environment(MusicAccounts.self) private var accounts
  @State private var presentLogin = false
  @Binding var source: MusicPlatform?
  var albumOrder: [MusicTrack]? = nil
  @State private var selections = [TrackID:TrackID]()
  @State private var groups = [UnifiedSearch.Match]()

  private struct Row: Identifiable {
    let id: TrackID
    let song: Song
    let choices: [MusicTrack]
  }

  private struct DiscPosition {
    let name:String
    let index:Int
    let first:Bool
  }
  private func orderedDiscs(_ rows:[Row],metadata:[TrackID:MusicTrack]) -> [TrackID:DiscPosition] {
    guard !metadata.isEmpty else { return [:] }
    var counts = [String:Int]()
    var result = [TrackID:DiscPosition]()
    for row in rows {
      let name = AlbumDisc.key(metadata[row.id]?.disc)
      counts[name,default:0] += 1
      result[row.id] = DiscPosition(name:name,index:metadata[row.id]?.trackNumber ?? counts[name] ?? 1,first:counts[name] == 1)
    }
    return result
  }

  private func availableOffline(_ song: Song) -> Bool {
    DownloadCenter.center(song.platform).isDownloaded(song)
  }

  private var rows: [Row] {
    let qq = accounts.verified[.qq]
    let cloudVIP = player.cloud.profile?.vip != nil
    let ceiling = QualityPolicy.current.ladder.first
    func score(_ track: MusicTrack) -> Int {
      UnifiedSearch.preference(track, qqSignedIn:qq != nil, qqVIP:qq?.membership != nil, cloudVIP:cloudVIP,
        downloaded: DownloadCenter.center(track.id.platform).record(for:track.id).map { $0.level ?? "" },
        ceiling:ceiling, coolingDown:player.resolver.coolingDown(for:track.id.platform))
    }
    return groups.compactMap { group in
      let choices = [group.primary, group.alternate].compactMap { $0 }.filter {
        (source == nil || $0.id.platform == source) && (!hqOnly || QualityPolicy.rank($0.maxLevel ?? "") >= QualityPolicy.rank("lossless"))
      }
      let id = group.primary.id
      guard let song = UnifiedSearch.selection(choices, manual:selections[id], score:score) else { return nil }
      // After failover the visible row, red heart and actions follow the audible source.
      if player.replacedSourceID == song.id, song.alternateID == player.current.id {
        return Row(id:id, song:player.current, choices:choices)
      }
      return Row(id:id, song:song, choices:choices)
    }
  }

  var body: some View {
    let list = rows
    let guest = accounts.verified[.qq] == nil
    let queue = list.map(\.song).filter {
      ((!guest || $0.platform != .qq) && $0.remote?.unplayable == nil) || availableOffline($0)
    }
    let metadata = Dictionary((albumOrder ?? []).map { ($0.id,$0) },uniquingKeysWith:{ a,_ in a })
    let discs = orderedDiscs(list,metadata:metadata)
    VStack(alignment:.leading, spacing:8) {
      if hqOnly && list.isEmpty { Text("当前结果中没有无损或 Hi-Res 歌曲").font(.footnote).foregroundStyle(.secondary) }
      if !queue.isEmpty && (queue.count > 1 || albumOrder != nil) {
        PlayAllBar(songs:queue, playTitle:albumOrder == nil ? "播放全部" : "顺序播放", orderedAlbum:albumOrder != nil).simultaneousGesture(TapGesture().onEnded { commit() }) }
      LazyVStack(spacing:0) {
        ForEach(list) { row in
          if let disc = discs[row.id], disc.first, discs.values.contains(where:{ $0.name != disc.name }) {
            HStack {
              Text("CD " + disc.name).font(.headline)
              Spacer()
              Button("播放本碟",systemImage:"play.circle.fill") {
                let ids = Set(list.filter { discs[$0.id]?.name == disc.name }.map { $0.song.id })
                let tracks = queue.filter { ids.contains($0.id) }
                guard let first = tracks.first else { return }
                player.setMode(.sequence)
                player.select(first,in:tracks,from:"CD " + disc.name)
              }.font(.subheadline)
            }
          }
          HStack(spacing:6) {
            let needsLogin = guest && row.song.platform == .qq && !availableOffline(row.song)
            let blocked = availableOffline(row.song) ? nil : row.song.remote?.unplayable
            SongRow(song:row.song, queue:queue, trackIndex:discs[row.id]?.index, loginAction:needsLogin ? { presentLogin = true } : blocked.map { reason in
              { player.show(reason.isEmpty ? "当前音源暂不可播放，请尝试其他版本" : reason) }
            })
              .simultaneousGesture(TapGesture().onEnded { commit() })
            if row.choices.count > 1 {
              Menu {
                Button {
                  selections[row.id] = nil
                } label: {
                  Label("自动选择", systemImage:selections[row.id] == nil ? "checkmark" : "wand.and.stars")
                }
                ForEach(row.choices) { track in
                  Button {
                    selections[row.id] = track.id
                  } label: {
                    let name = track.id.platform.displayName
                    let quality = track.maxLevel.map { " · " + QualityPolicy.title($0) } ?? ""
                    let login = track.id.platform == .qq && guest && DownloadCenter.qq.record(for:track.id) == nil
                    Label(name + quality + (login ? " · 需登录" : ""), systemImage:selections[row.id] == track.id ? "checkmark" : track.id.platform == row.song.platform ? "speaker.wave.2" : "music.note")
                  }.disabled(track.id.platform == .qq && guest && DownloadCenter.qq.record(for:track.id) == nil)
                }
              } label: {
                Image(systemName:"arrow.left.arrow.right.circle")
                  .frame(width:40,height:44).accessibilityLabel("切换音源")
              }.accessibilityIdentifier("searchSources")
            } else if needsLogin {
              Image(systemName:"lock").font(.caption).foregroundStyle(.secondary)
                .accessibilityLabel("登录后播放")
            }
          }.padding(.vertical,6)
          if row.id != list.last?.id { Divider().padding(.leading,albumOrder == nil ? 64 : 36) }
        }
      }
    }
    .sheet(isPresented:$presentLogin) { QQAccountSheet() }
    .onChange(of:tracks, initial:true) {
      if let source, !tracks.contains(where:{ $0.id.platform == source }) { self.source = nil }
      if let term { groups = UnifiedSearch.matches(tracks,term:term) }
      else {
        _ = OnlineCatalog.shared.songs(for:tracks)
        let matched = UnifiedSearch.grouped(tracks)
        if let albumOrder {
          let ids = Set(albumOrder.map(\.id))
          groups = matched.filter { ids.contains($0.primary.id) }
        } else { groups = matched }
      }
    }
  }
}
