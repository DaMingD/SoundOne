import SwiftUI

struct StorageView: View {
  @Environment(Player.self) private var player
  @AppStorage(ListeningCache.enabledKey) private var audioEnabled = true
  @AppStorage(ListeningCache.lyricsKey) private var lyricsEnabled = true
  @AppStorage(ListeningCache.limitKey) private var limit = 1000
  @AppStorage(ListeningCache.policyKey) private var oldest = false
  @State private var amounts = Array(repeating: 0, count: StoragePart.allCases.count)
  @State private var target: StoragePart?
  @State private var clearFailed = false
  @State private var available: Int?
  @State private var selected: StoragePart?
  @State private var confirm = false
  @State private var clearing = false
  @Environment(\.accessibilityReduceMotion) private var reduce
  private var total: Int { amounts.reduce(0, +) }
  private var owner: [String] { DownloadCenter.owners }
  private var clearable: [StoragePart] { [.audio, .lyrics, .covers] }
  private func removable(_ part: StoragePart?) -> Int {
    if let part { return amounts[part.id] }
    return clearable.reduce(0) { $0 + amounts[$1.id] }
  }
  private func size(_ bytes: Int) -> String {
    bytes == 0 ? "0 MB" : ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
  }
  private func percent(_ value: Double) -> String {
    value.formatted(.percent.precision(.fractionLength(0...1)))
  }
  private func refresh() async {
    let account = owner
    let cache = ListeningCache.shared
    var audio = 0, lyrics = 0
    for name in account {
      let usage = await cache.usage(name)
      audio += usage.0
      lyrics += usage.1
    }
    let info = OnlineCatalog.shared.infoBytes
    let (covers, free) = await Task.detached(priority: .utility) {
      let free = try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        .volumeAvailableCapacity
      return (OnlineCatalog.coverBytes(), free)
    }.value
    guard !Task.isCancelled, account == owner else { return }
    let values = [covers, info, DownloadCenter.bytesUsed, audio, lyrics]
    if let selected, values[selected.id] == 0 { self.selected = nil }
    amounts = values
    available = free
  }
  var body: some View {
    let shares = amounts.map { Double($0) / Double(max(total, 1)) }
    List {
      VStack(spacing: 8) {
        StorageRing(shares: shares, selected: $selected)
          .frame(height: 238)
          .overlay {
            VStack(spacing: 4) {
              Text(size(selected.map { amounts[$0.id] } ?? total)).font(
                .system(.title2, design: .rounded, weight: .bold)
              )
              .lineLimit(1).minimumScaleFactor(0.65).contentTransition(.numericText())
              Text(selected?.label ?? "已用空间").font(.subheadline).foregroundStyle(.secondary)
              if let selected {
                Text(percent(shares[selected.id])).font(.footnote.bold()).foregroundStyle(
                  selected.colors[1])
              }
            }.frame(width: 120).allowsHitTesting(false)
              .animation(reduce ? nil : .smooth(duration: 0.25), value: selected)
          }.accessibilityElement(children: .ignore).accessibilityLabel(selected?.label ?? "已用空间")
          .accessibilityValue(size(selected.map { amounts[$0.id] } ?? total))
          .accessibilityIdentifier("usage-ring")
        if let available {
          Text("设备剩余 " + size(available)).foregroundStyle(.secondary).font(.subheadline)
        }
      }.frame(maxWidth: .infinity).listRowBackground(Color.clear)
      Section {
        ForEach(StoragePart.allCases) { part in
          let active = selected == part
          Button {
            selected = active ? nil : part
          } label: {
            HStack(spacing: 10) {
              Image(systemName: active ? "checkmark.circle.fill" : "circle.fill")
                .font(.system(size: active ? 19 : 12)).foregroundStyle(part.colors[1]).frame(
                  width: 20)
              Text(part.label).foregroundStyle(.primary)
              Text(percent(shares[part.id])).font(.footnote).foregroundStyle(.secondary)
              Spacer(minLength: 0)
              Text(size(amounts[part.id])).foregroundStyle(active ? Color.primary : .secondary)
            }.frame(minHeight: 40).contentShape(Rectangle())
          }.buttonStyle(.plain).accessibilityIdentifier("usage-\(part.id)").disabled(
            amounts[part.id] == 0
          )
          .accessibilityAddTraits(active ? .isSelected : [])
        }
        NavigationLink("管理已下载歌曲") { DownloadsView() }.accessibilityIdentifier("manageDownloads")
      }
      Section {
        Toggle("播放时自动缓存", isOn: $audioEnabled)
        Picker("每个账号的播放缓存上限", selection: $limit) {
          ForEach([250, 500, 1000, 2000, 5000, 10000], id: \.self) { mb in
            Text(size(mb * 1_000_000)).tag(mb)
          }
        }
        Picker("自动清理", selection: $oldest) {
          Text("优先清理最久未听").tag(false)
          Text("优先清理最早缓存").tag(true)
        }
        Toggle("缓存逐字歌词与翻译", isOn: $lyricsEnabled)
      } header: { Text("缓存设置") } footer: {
        Text("播放缓存按当前账号管理，音源链接有效时可复用已听片段。开关从下次加载音源时生效。离线收听请使用下载。")
      }
      Section {
        ForEach(clearable) { part in
          Button {
            target = part
            confirm = true
          } label: {
            LabeledContent("清理" + part.label, value: size(amounts[part.id]))
          }.disabled(clearing || amounts[part.id] == 0)
            .accessibilityIdentifier(part == .covers ? "clearCovers" : "clear-" + part.label)
        }
        Button("清理全部缓存", role: .destructive) {
          target = nil
          confirm = true
        }.disabled(clearing || removable(nil) == 0)
      } header: { Text("空间管理") } footer: {
        Text("清理会移除两个平台当前账号的播放、歌词缓存或设备共享的封面缓存。已下载歌曲、歌曲信息、歌单和播放记录都会保留。")
      }
    }
    .task(id: owner) { await refresh() }
    .onChange(of: owner) { confirm = false; target = nil; selected = nil }
    .onChange(of: DownloadCenter.bytesUsed) { _, bytes in
      amounts[StoragePart.downloads.id] = bytes
    }
    .refreshable { await refresh() }
    .onChange(of: limit) { Task { for name in owner { await ListeningCache.shared.trim(name, limit: limit * 1_000_000) }; await refresh() } }
    .navigationTitle("下载与缓存").navigationBarTitleDisplayMode(.inline)
    .confirmationDialog("清理" + (target?.label ?? "全部缓存") + "？", isPresented: $confirm, titleVisibility: .visible) {
      Button("清理 " + size(removable(target)), role: .destructive) {
        let account = owner
        let part = target
        clearing = true
        Task {
          var ok = true
          if part == nil || part == .audio { for name in account { ok = await ListeningCache.shared.clear(name, .audio) && ok } }
          if part == nil || part == .lyrics {
            player.clearLyricMemory()
            for name in account { ok = await ListeningCache.shared.clear(name, .lyrics) && ok }
          }
          if part == nil || part == .covers {
            let cleared = await Task.detached(priority: .utility) { OnlineCatalog.clearCovers() }.value
            ok = cleared && ok
          }
          await refresh()
          clearFailed = !ok
          clearing = false
        }
      }
    } message: {
      Text("已下载的歌曲和随下载保存的歌词、封面会保留。")
    }
    .alert("部分缓存未能清理，请稍后重试", isPresented: $clearFailed) { Button("好") {} }
  }
}
