import SwiftUI

extension Notification.Name {
  /// Asks the main view to open 漫游 on 心动模式.
  static let openHeartMode = Notification.Name("openHeartMode")
}

/// The one queue view, used by the full-screen player and 个人中心: source, total length,
/// played and upcoming sections, swipe to remove, multi-select, clear, save as playlist,
/// reorder and jump back to the playing song.
struct QueueList: View {
  var dark = false
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @State private var editing = false
  @State private var picked = Set<Int>()
  @State private var saving = false
  @State private var confirmClear = false
  @State private var showPlayed = false

  var body: some View {
    let index = player.queue.firstIndex(of: player.current) ?? 0
    let played = Array(player.queue.prefix(index))
    let upcoming = Array(player.queue.dropFirst(index + 1))
    let total = player.queue.reduce(0) { $0 + ($1.remote?.durationMS ?? 0) }
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline) {
        VStack(alignment: .leading, spacing: 2) {
          Text(player.roaming ? "漫游队列" : "播放队列").font(.title2.bold())
          Text(([player.queueSource, "\(player.queue.count) 首", total > 0 ? CloudPlaylist.length(total) : nil, player.mode.title]
            .compactMap { $0 }).joined(separator: " · "))
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        Spacer()
        if !player.queue.isEmpty { menu }
      }
      ScrollViewReader { proxy in
        List(selection: editing ? $picked : nil) {
          if !played.isEmpty {
            Section {
              if showPlayed || editing {
                ForEach(played) { row($0) }.onMove { from, to in player.reorder(from, to: to) }
              }
            } header: {
              Button(showPlayed || editing ? "收起已播放（\(played.count)）" : "显示已播放（\(played.count)）") {
                withAnimation { showPlayed.toggle() }
              }.font(.caption.bold()).foregroundStyle(.secondary)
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
        }.listStyle(.plain).scrollContentBackground(.hidden)
          .environment(\.editMode, .constant(editing ? .active : .inactive))
          .onAppear { proxy.scrollTo(player.current.id, anchor: .center) }
          .overlay(alignment: .bottomTrailing) {
            if !editing && player.current.isOnline {
              Button {
                withAnimation { proxy.scrollTo(player.current.id, anchor: .center) }
              } label: {
                Image(systemName: "scope").font(.headline).frame(width: 40, height: 40).crystal()
              }.accessibilityLabel("定位到正在播放").padding(6)
            }
          }
      }
      if editing {
        HStack {
          Button(picked.count == player.queue.count ? "取消全选" : "全选") {
            picked = picked.count == player.queue.count ? [] : Set(player.queue.map(\.id))
          }
          Spacer()
          Button("移除 \(picked.count) 首", role: .destructive) {
            player.remove(picked)
            picked = []
          }.disabled(picked.isEmpty).accessibilityIdentifier("removeQueued")
          Button("完成") { withAnimation { editing = false; picked = [] } }.fontWeight(.semibold)
        }.padding(.vertical, 6)
      }
    }
    .overlay {
      if player.queue.isEmpty { ContentUnavailableView("队列为空", systemImage: "music.note.list") }
    }
    .sheet(isPresented: $saving) {
      NavigationStack { AddToPlaylist(songs: player.queue) }
    }
    .confirmationDialog("清空播放队列？", isPresented: $confirmClear, titleVisibility: .visible) {
      Button("清空即将播放", role: .destructive) { player.clearUpcoming() }
      Button("停止并清空全部", role: .destructive) { player.clearQueue() }
    }
  }

  private var menu: some View {
    Menu {
      Button(editing ? "完成编辑" : "选择与排序", systemImage: "checklist") {
        withAnimation { editing.toggle(); picked = [] }
      }
      Picker("播放模式", selection: Binding(get: { player.mode }, set: { player.setMode($0) })) {
        ForEach(PlayMode.allCases, id: \.self) { Label($0.title, systemImage: $0.icon).tag($0) }
      }
      if cloud.account != nil {
        Button("保存为歌单", systemImage: "text.badge.plus") { saving = true }
      }
      Button("清空队列", systemImage: "trash", role: .destructive) { confirmClear = true }
        .accessibilityIdentifier("clearQueue")
    } label: {
      Image(systemName: "ellipsis").font(.headline).frame(width: 36, height: 36)
        .background { if dark { Circle().fill(.clear).crystal() } }
    }.accessibilityIdentifier("queueMenu")
  }

  private func row(_ song: Song) -> some View {
    Button {
      if !editing { player.jump(to: song) }
    } label: {
      HStack(spacing: 12) {
        Artwork(id: song.id, radius: 7).frame(width: 44, height: 44)
        VStack(alignment: .leading, spacing: 3) {
          Text(song.title).font(.body.weight(.medium))
            .foregroundStyle(player.current == song ? Color.pink : .primary)
          Text(song.artist).font(.caption).foregroundStyle(.secondary)
        }.lineLimit(1)
        Spacer()
        if player.current == song && !editing {
          Image(systemName: "waveform").symbolEffect(.variableColor, isActive: player.playing)
        } else if !editing {
          Text(song.sampleLength).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
      }.contentShape(Rectangle())
    }.buttonStyle(.plain).id(song.id).tag(song.id)
      .listRowBackground(Color.clear)
      .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
      .swipeActions {
        if song != player.current || player.queue.count > 1 {
          Button("移除", role: .destructive) { player.remove([song.id]) }
        }
      }
      .swipeActions(edge: .leading) {
        if song != player.current { Button("下一首播放") { player.playNext(song) }.tint(.indigo) }
      }
      .accessibilityIdentifier("queued-\(song.id)")
  }
}
