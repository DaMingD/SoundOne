import SwiftUI

extension Notification.Name {
  /// Asks the main view to open 漫游 on 心动模式.
  static let openHeartMode = Notification.Name("openHeartMode")
}

enum PlaylistTargets {
  static func available(_ songs:[Song], cloud:Bool, qq:Bool) -> Set<MusicPlatform> {
    var targets = Set<MusicPlatform>()
    if cloud && songs.contains(where:{ $0.platform == .cloud || $0.remote != nil }) { targets.insert(.cloud) }
    if qq && songs.contains(where:{ $0.platform == .qq || $0.remote != nil }) { targets.insert(.qq) }
    return targets
  }
}

/// The one queue view, used by the full-screen player and 个人中心: source, total length,
/// played and upcoming sections, swipe to remove, multi-select, clear, save as playlist,
/// reorder and jump back to the playing song.
struct QueueList: View {
  private func canSave(_ songs:[Song]) -> Bool {
    !PlaylistTargets.available(songs,cloud:cloud.account != nil,qq:player.musicAccounts?.qqSession != nil).isEmpty
  }

  var dark = false
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @State private var editing = false
  @State private var picked = Set<Int>()
  private struct PlaylistSelection: Identifiable {
    let id = UUID()
    let songs: [Song]
  }
  @State private var saving: PlaylistSelection?
  @State private var confirmRemoval = false
  @State private var confirmClear = false
  @State private var showPlayed = false
  @State private var searching = false
  @State private var query = ""
  @FocusState private var searchFocused: Bool
  private var filtering: Bool { searching && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  private func closeSearch() {
    searchFocused = false
    query = ""
    searching = false
  }

  var body: some View {
    let index = player.queue.firstIndex(of: player.current) ?? 0
    let played = Array(player.queue.prefix(index))
    let matches = filtering ? LibrarySongs.match(player.queue, query: query) : player.queue
    let upcoming = Array(player.queue.dropFirst(index + 1))
    let total = player.queue.reduce(0) { $0 + ($1.remote?.durationMS ?? 0) }
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline) {
        VStack(alignment: .leading, spacing: 2) {
          if dark || player.roaming {
            Text(player.roaming ? "漫游队列" : "播放队列").font(.title2.bold())
          }
          Text(([player.usesQQRadio ? "私人漫游" : player.queueSource, "\(player.queue.count) 首", total > 0 ? CloudPlaylist.length(total) : nil, player.mode.title]
            .compactMap { $0 }).joined(separator: " · "))
            .font(.caption).foregroundStyle(.secondary).lineLimit(dark ? 1 : 2)
        }
        Spacer()
        if !player.queue.isEmpty {
          if !editing && !searching {
            Button { searching = true } label: {
              Image(systemName: "magnifyingglass").frame(width: 36, height: 36)
            }.accessibilityLabel("搜索播放队列")
          }
          menu
        }
      }
      if searching {
        HStack {
          TextField("歌曲、艺人或专辑", text: $query)
            .focused($searchFocused).autocorrectionDisabled().submitLabel(.search)
            .onAppear { searchFocused = true }
          if !query.isEmpty {
            Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.accessibilityLabel("清除")
          }
          Button("取消") { closeSearch() }
        }.padding(.horizontal, 14).frame(height: 44).background(.quaternary, in: Capsule())
      }
      if let title = player.queueUndoTitle, !player.queue.isEmpty {
        Button(title, systemImage: "arrow.uturn.backward") { player.undoQueueEdit() }
          .accessibilityIdentifier("undoQueueEdit")
          .font(.subheadline.weight(.medium)).padding(.vertical, 4)
      }
      ScrollViewReader { proxy in
        List(selection: editing ? $picked : nil) {
          if filtering {
            if matches.isEmpty {
              Text("队列中没有匹配的歌曲").foregroundStyle(.secondary).listRowBackground(Color.clear)
            } else {
              Section("找到 \(matches.count) 首") { ForEach(matches) { row($0) } }
            }
          } else {
            if !played.isEmpty {
              Section {
                if showPlayed || editing {
                  ForEach(played) { row($0) }.onMove { from, to in player.reorder(from, to: to) }
                }
              } header: {
                if editing {
                  Text("已播放 · \(played.count)")
                } else {
                  Button(showPlayed ? "收起已播放（\(played.count)）" : "显示已播放（\(played.count)）") {
                    withAnimation { showPlayed.toggle() }
                  }.font(.caption.bold()).foregroundStyle(.secondary)
                }
              }
            }
            if player.queue.indices.contains(index) && player.queue[index] == player.current {
              Section("正在播放") { row(player.current) }
            }
            Section(upcoming.isEmpty ? "" : "即将播放 · \(upcoming.count)") {
              ForEach(upcoming) { row($0) }
                .onMove { from, to in
                  player.reorder(IndexSet(from.map { $0 + index + 1 }), to: to + index + 1)
                }
              if upcoming.isEmpty && !player.queue.isEmpty {
                Text(player.mode == .repeatAll ? "列表循环：播完后从头开始" : "队列中没有更多歌曲").font(.footnote)
                  .foregroundStyle(.secondary).listRowBackground(Color.clear)
              }
            }
          }
        }.listStyle(.plain).scrollContentBackground(.hidden)
          .environment(\.editMode, .constant(editing ? .active : .inactive))
          .onAppear { proxy.scrollTo(player.current.id, anchor: .center) }
          .overlay(alignment: .bottomTrailing) {
            if !editing && !filtering && player.current.isOnline {
              Button {
                withAnimation { proxy.scrollTo(player.current.id, anchor: .center) }
              } label: {
                Image(systemName: "scope").font(.headline).frame(width: 40, height: 40).crystal()
              }.accessibilityLabel("定位到正在播放").padding(6)
            }
          }
      }
      if editing { selectionBar(matches) }
    }
    .overlay {
      if player.queue.isEmpty {
        ContentUnavailableView {
          Label("队列为空", systemImage: "music.note.list")
        } actions: {
          if player.canRestoreClearedQueue {
            Button("恢复上次队列", systemImage: "arrow.uturn.backward") { player.undoQueueEdit() }
              .buttonStyle(.bordered)
          }
        }
      }
    }
    .onChange(of: player.queue) {
      picked.formIntersection(player.queue.map(\.id))
      if player.queue.isEmpty { editing = false; closeSearch() }
    }
    .onChange(of: query) { if editing { picked = [] } }
    .onChange(of:ObjectIdentifier(player.qqLibrary)) { saving = nil; finishEditing() }
    .onChange(of: cloud.account?.userID) { saving = nil; finishEditing() }
    .sheet(item: $saving) { selection in
      NavigationStack { AddToPlaylist(songs: selection.songs) }
    }
    .confirmationDialog("停止播放并移除全部歌曲？", isPresented: $confirmRemoval, titleVisibility: .visible) {
      Button("停止并移除", role: .destructive) { removeSelection() }
    }
    .confirmationDialog("清空播放队列？", isPresented: $confirmClear, titleVisibility: .visible) {
      if player.queue.last != player.current {
        Button("清空即将播放", role: .destructive) { player.clearUpcoming() }
      }
      Button("停止并清空全部", role: .destructive) { player.clearQueue() }
    }
  }

  private var menu: some View {
    Menu {
      Button(editing ? "完成编辑" : "选择与排序", systemImage: "checklist") {
        searchFocused = false
        withAnimation { editing.toggle(); picked = [] }
      }
      Picker("播放模式", selection: Binding(get: { player.mode }, set: { player.setMode($0) })) {
        ForEach(PlayMode.allCases, id: \.self) { Label($0.title, systemImage: $0.icon).tag($0) }
      }
      if canSave(player.queue) {
        let mixed = Set(player.queue.map(\.platform)).count > 1
        Button(mixed ? "按平台保存到歌单" : "保存全部为歌单", systemImage: "text.badge.plus") { saving = PlaylistSelection(songs: player.queue) }
      }
      Button("清空队列", systemImage: "trash", role: .destructive) { confirmClear = true }
        .accessibilityIdentifier("clearQueue")
    } label: {
      Image(systemName: "ellipsis").font(.headline).frame(width: 36, height: 36)
        .background { if dark { Circle().fill(.clear).crystal() } }
    }.accessibilityIdentifier("queueMenu")
  }

  private func finishEditing() {
    editing = false
    picked = []
  }

  private func removeSelection() {
    player.remove(picked)
    finishEditing()
  }

  private func selectionBar(_ matches: [Song]) -> some View {
    let selected = player.queue.filter { picked.contains($0.id) }
    let movable = selected.filter { $0 != player.current }
    let all = !matches.isEmpty && matches.allSatisfy { picked.contains($0.id) }
    return HStack(spacing: 14) {
      Button(all ? "取消全选" : "全选") { picked = all ? [] : Set(matches.map(\.id)) }
        .disabled(matches.isEmpty).accessibilityIdentifier("queueSelectAll")
      Spacer(minLength: 0)
      Menu {
        Section("已选 \(selected.count) 首") {
          Button("接下来播放", systemImage: "text.line.first.and.arrowtriangle.forward") {
            player.playNext(movable)
            finishEditing()
          }.disabled(movable.isEmpty).accessibilityIdentifier("queuePlayNext")
          Button("移到队列末尾", systemImage: "text.line.last.and.arrowtriangle.forward") {
            player.moveToEnd(picked)
            finishEditing()
          }.disabled(movable.isEmpty).accessibilityIdentifier("queueMoveToEnd")
        }
        if canSave(selected) {
          Button("添加到歌单", systemImage: "text.badge.plus") {
            saving = PlaylistSelection(songs: selected)
          }
        }
        DownloadMenuItem(songs: selected)
      } label: {
        Label("更多 · \(selected.count)", systemImage: "ellipsis.circle")
      }.disabled(selected.isEmpty).accessibilityValue("已选 \(selected.count) 首").accessibilityIdentifier("queueBatch")
      Button("移除", role: .destructive) {
        if selected.count == player.queue.count { confirmRemoval = true }
        else { removeSelection() }
      }.disabled(selected.isEmpty).foregroundStyle(.red).accessibilityIdentifier("removeQueued")
      Button("完成") { finishEditing() }.fontWeight(.semibold)
    }.font(.subheadline).padding(.vertical, 6)
  }

  private func row(_ song: Song) -> some View {
    Group {
      if editing {
        rowLabel(song)
      } else {
        Button {
          searchFocused = false
          player.jump(to: song)
        } label: { rowLabel(song) }.buttonStyle(.plain)
      }
    }
    .id(song.id).tag(song.id)
      .listRowBackground(Color.clear)
      .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
      .swipeActions {
        if !editing && (song != player.current || player.queue.count > 1) {
          Button("移除", role: .destructive) { player.remove([song.id]) }
        }
      }
      .swipeActions(edge: .leading) {
        if !editing && song != player.current { Button("下一首播放") { player.playNext(song) }.tint(.indigo) }
      }
      .accessibilityIdentifier("queued-\(song.id)")
  }

  private func rowLabel(_ song: Song) -> some View {
    HStack(spacing: 12) {
      Artwork(id: song.id, radius: 7, thumbnail: true).frame(width: 44, height: 44)
      VStack(alignment: .leading, spacing: 3) {
        Text(song.title).font(.body.weight(.medium))
          .foregroundStyle(player.current == song ? Color.pink : .primary)
        Text(song.artist).font(.caption).foregroundStyle(.secondary)
      }.lineLimit(1)
      Spacer()
      if player.current == song && !editing {
        PlaybackWaveform()
      } else if !editing {
        Text(song.sampleLength).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
      }
    }.contentShape(Rectangle())
  }
}
