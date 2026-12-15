import SwiftUI

/// Search over NetEase: hot searches, live suggestions and results by kind.
struct MusicSearch: View {
  @Environment(Player.self) private var player
  @State private var confirmClear = false
  @State private var expanded = false
  @State private var query = UserDefaults.standard.string(forKey: "previewSearch") ?? ""
  @State private var category = "综合"
  @State private var hints: [String] = []
  @State private var hot: [String] = []
  @State private var result: CloudService.SearchPage?
  @State private var failure: String?
  @State private var loadingMore = false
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
    query = value
    focused = false
    category = "综合"
    if !value.isEmpty { player.activity.search(value) }
  }
  private func shows(_ name: String) -> Bool { category == "综合" || category == name }

  private func search(_ term: String, _ category: String) async throws -> CloudService.SearchPage {
    let service = player.cloud.service
    if let kind = type(category) { return try await service.searchPage(term, kind, offset: 0) }
    async let songs = service.searchPage(term, .songs, offset: 0, limit: 20)
    async let artists = try? service.searchPage(term, .artists, offset: 0, limit: 2)
    async let albums = try? service.searchPage(term, .albums, offset: 0, limit: 12)
    async let lists = try? service.searchPage(term, .lists, offset: 0, limit: 12)
    async let mvs = try? service.searchPage(term, .mvs, offset: 0, limit: 6)
    var all = try await songs
    all.artists = await artists?.artists ?? []
    all.albums = await albums?.albums ?? []
    all.lists = await lists?.lists ?? []
    all.mvs = await mvs?.mvs ?? []
    return all
  }

  /// Appends the next page of the selected kind.
  private func loadMore() async {
    guard let kind = type(category), let current = result, current.more, !loadingMore else { return }
    loadingMore = true
    defer { loadingMore = false }
    let (term, scope) = (key, category)
    do {
      let next = try await player.cloud.service.searchPage(term, kind, offset: current.cursor)
      // The query or the tab changed while this page was loading: drop it.
      guard term == key, scope == category, var latest = result else { return }
      CloudService.merge(&latest, next)
      result = latest
    } catch {
      guard term == key, scope == category else { return }
      player.show("加载更多失败：" + StreamDeck.describe(error))
    }
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 19) {
        VStack(alignment: .leading, spacing: 12) {
          Text("搜索").font(.largeTitle.bold())
          HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("歌曲、艺人、专辑或歌单", text: $query).focused($focused).autocorrectionDisabled()
              .submitLabel(.search).onSubmit { commit() }.accessibilityIdentifier("searchInput")
            if !query.isEmpty {
              Button {
                choose("")
                focused = true
              } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
              }.accessibilityLabel("清除")
            }
          }.padding(.horizontal, 12).frame(height: 42).background(Layout.panel, in: Capsule())
        }.padding(.horizontal, 20)
        if key.isEmpty {
          if !player.activity.searches.isEmpty { history }
          if !hot.isEmpty { hotList }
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
                    .background(category == cat ? Color.pink : Layout.panel, in: Capsule())
                }.buttonStyle(.plain).accessibilityIdentifier("scope-\(cat)")
              }
            }.padding(.horizontal, 20)
          }.scrollIndicators(.hidden)
          results
        }
      }.padding(.vertical, 14)
    }.scrollDismissesKeyboard(.immediately).toolbar(.hidden, for: .navigationBar)
      .environment(\.queueSource, key.isEmpty ? "搜索" : "搜索 · " + key)
      .task { if hot.isEmpty { hot = (try? await player.cloud.service.hotSearches()) ?? [] } }
      .task(id: key) {
        hints = []
        guard !key.isEmpty else { return }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        hints = Array(((try? await player.cloud.service.suggestions(key)) ?? []).prefix(6))
      }
      .task(id: key + "|" + category) {
        result = nil
        failure = nil
        guard !key.isEmpty else { return }
        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        do { result = try await search(key, category) } catch {
          if !Task.isCancelled { failure = StreamDeck.describe(error) }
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
    if let failure {
      ContentUnavailableView {
        Label("搜索失败", systemImage: "wifi.exclamationmark")
      } description: {
        Text(failure)
      }.frame(maxWidth: .infinity).padding(.top, 40)
    } else if let result {
      let filtered = hqOnly
        ? result.songs.filter { QualityPolicy.rank($0.maxLevel ?? "") >= QualityPolicy.rank("lossless") } : result.songs
      let songs = OnlineCatalog.shared.songs(for: filtered)
      if result.count == 0 {
        ContentUnavailableView.search(text: key).padding(.top, 40)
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
          SongList(songs: songs).simultaneousGesture(TapGesture().onEnded { commit() })
        }.padding(.horizontal, 20)
      }
      if category == "歌词" {
        VStack(alignment: .leading, spacing: 14) {
          ForEach(result.lyrics) { hit in
            let song = OnlineCatalog.shared.song(for: hit.track)
            if let song {
              VStack(alignment: .leading, spacing: 4) {
                SongRow(song: song, queue: [song])
                ForEach(hit.lines, id: \.self) { line in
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
        Button(loadingMore ? "正在加载…" : "加载更多") { Task { await loadMore() } }
          .disabled(loadingMore).frame(maxWidth: .infinity).padding(.vertical, 8)
          .accessibilityIdentifier("searchMore")
          .onAppear { Task { await loadMore() } }
      }
      if let total = result.total, type(category) != nil {
        Text("共 \(total) 条结果").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
      }
    } else {
      ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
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
