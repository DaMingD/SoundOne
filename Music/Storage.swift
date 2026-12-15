import SwiftUI

struct StorageView: View {
  @State private var amounts = [0, 0, 0]
  @State private var available: Int?
  @State private var selected: StoragePart?
  @State private var confirm = false
  @State private var clearing = false
  @Environment(\.accessibilityReduceMotion) private var reduce
  private var total: Int { amounts.reduce(0, +) }
  private var covers: Int { amounts[StoragePart.covers.id] }
  private func size(_ bytes: Int) -> String {
    bytes == 0 ? "0 MB" : ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
  }
  private func percent(_ value: Double) -> String {
    value.formatted(.percent.precision(.fractionLength(0...1)))
  }
  private func refresh() async {
    let info = OnlineCatalog.shared.infoBytes
    let (covers, free) = await Task.detached(priority: .utility) {
      let free = try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        .volumeAvailableCapacity
      return (OnlineCatalog.coverBytes(), free)
    }.value
    guard !Task.isCancelled else { return }
    let values = [covers, info, DownloadCenter.shared.totalBytes]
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
              Text(selected?.label ?? "缓存合计").font(.subheadline).foregroundStyle(.secondary)
              if let selected {
                Text(percent(shares[selected.id])).font(.footnote.bold()).foregroundStyle(
                  selected.colors[1])
              }
            }.frame(width: 120).allowsHitTesting(false)
              .animation(reduce ? nil : .smooth(duration: 0.25), value: selected)
          }.accessibilityElement(children: .ignore).accessibilityLabel(selected?.label ?? "缓存合计")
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
        Button {
          confirm = true
        } label: {
          Text(covers == 0 ? "暂无封面缓存" : "清理封面缓存  " + size(covers)).font(.headline).frame(
            maxWidth: .infinity, minHeight: 34)
        }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).disabled(
          covers == 0 || clearing
        ).accessibilityIdentifier("clearCovers")
        NavigationLink("管理已下载歌曲") { DownloadsView() }.accessibilityIdentifier("manageDownloads")
      } footer: {
        Text("清理封面缓存后，封面会在需要时重新下载。歌单、喜欢和播放记录都会保留。已下载歌曲只计算当前账号。")
      }
    }.task { await refresh() }
      .navigationTitle("缓存").navigationBarTitleDisplayMode(.inline)
      .confirmationDialog("清理封面缓存？", isPresented: $confirm) {
        Button("清理 " + size(covers), role: .destructive) {
          clearing = true
          Task {
            OnlineCatalog.clearCovers()
            await refresh()
            clearing = false
          }
        }
      }
  }
}
