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
    if input.category == "综合", !retrying, let hit = recent.first(where: { $0.term == input.term }) {
      page = hit.page
      return
    }
    do {
      let value = try await fetch()
      guard token == generation, !Task.isCancelled else { return }
      page = value
      if input.category == "综合", value.count > 0, value.unavailable.isEmpty {
        recent.removeAll { $0.term == input.term }
        recent.insert(Recent(term: input.term, page: value, expires: .now.advanced(by: .seconds(90))), at: 0)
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

/// Search over NetEase: hot searches, live suggestions and results by kind.
struct MusicSearch: View {
  @Environment(Player.self) private var player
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
  @State private var retry = 0
  private var input: SearchResults.Request {
    .init(term: key, category: category, owner: player.cloud.account?.userID, retry: retry)
  }
  @State private var hqOnly = false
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
    if value == key, category == "综合", resultsState.needsRetry(input) { retry += 1 }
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
    await resultsState.append(request) { offset in
      try await player.cloud.service.searchPage(request.term, kind, offset: offset)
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
                         if resultsState.needsRetry(input) { retry += 1 }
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
    if input != resultsState.request {
      CatalogLoading(title: "正在搜索")
    } else if let failure = resultsState.failure {
      ContentUnavailableView {
        Label("搜索失败", systemImage: "wifi.exclamationmark")
      } description: {
        Text(failure)
      } actions: {
        Button("重试") { retry += 1 }
      }.frame(maxWidth: .infinity).padding(.top, 40)
    } else if let result = resultsState.page {
      let songs = hqOnly ? resultsState.lossless : resultsState.songs
      if resultsState.localFallback {
        RetryBanner(message: "网易云搜索暂不可用（405），先显示本机匹配的歌曲。") {
          retry += 1
        }.padding(.horizontal, Layout.margin)
      } else if !result.unavailable.isEmpty {
        RetryBanner(message: result.unavailable.joined(separator: "、") + "暂未加载") {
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
      if shows("艺人") && !result.artists.isEmpty {
        VStack(alignment: .leading, spacing: 12) {
          Text(category == "综合" ? "最佳结果" : "艺人").font(Layout.section)
          ForEach(result.artists) { artist in
            NavigationLink {
              CloudArtistView(artist: artist).onAppear { commit() }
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
      if shows("歌曲") && (!result.songs.isEmpty) {
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Button {
              category = "歌曲"
              focused = false
            } label: {
              SectionTitle(title: "歌曲", arrow: category == "综合")
            }.buttonStyle(.plain)
            Spacer()
            Toggle(isOn: $hqOnly) { Text("无损 / Hi-Res").font(.caption) }.toggleStyle(.button)
              .buttonStyle(.bordered).controlSize(.small).tint(.orange).accessibilityIdentifier("hqOnly")
          }
          if songs.isEmpty { Text("当前结果中没有无损或 Hi-Res 歌曲").font(.footnote).foregroundStyle(.secondary) }
          if songs.count > 1 { PlayAllBar(songs: songs, playTitle: "播放全部").simultaneousGesture(TapGesture().onEnded { commit() }) }
          SongList(songs: songs).simultaneousGesture(TapGesture().onEnded { commit() })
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
        if !result.albums.isEmpty {
          shelf("专辑") { ForEach(result.albums) { CloudAlbumTile(album: $0, width: 118) } }
        }
        if !result.lists.isEmpty {
          shelf("歌单") { ForEach(result.lists) { CloudListTile(list: $0, width: 118) } }
        }
        if !result.mvs.isEmpty {
          shelf("MV") { ForEach(result.mvs) { MVTile(mv: $0, width: 180) } }
        }
      } else if ["专辑", "歌单", "MV"].contains(category) {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .top)], spacing: 20) {
          if category == "专辑" {
            ForEach(result.albums) { CloudAlbumTile(album: $0, width: 160) }
          } else if category == "歌单" {
            ForEach(result.lists) { CloudListTile(list: $0, width: 160) }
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
        if let error = resultsState.moreFailure {
          Text(error).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 20)
        }
        Button(resultsState.loadingMore ? "正在加载…" : resultsState.moreFailure == nil ? "加载更多" : "重试加载") { Task { await loadMore() } }
          .disabled(resultsState.loadingMore).frame(maxWidth: .infinity).padding(.vertical, 8)
          .accessibilityIdentifier("searchMore")
          .task(id: result.cursor) {
            if resultsState.moreFailure == nil && result.idlePages == 0 && (!hqOnly || category != "歌曲") { await loadMore() }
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
