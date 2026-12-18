import SwiftUI

enum Layout {
  static let margin: CGFloat = 20
  static let gap: CGFloat = 10
  static let sectionGap: CGFloat = 26
  static let coverRadius: CGFloat = 8
  static let panelRadius: CGFloat = 12
  static let panel = Color(uiColor: .secondarySystemFill)
  static let section = Font.title3.bold()
  static let caption = Font.caption
}

struct PageHeader<Action: View>: View {
  let title: String
  var subtitle: String? = nil
  @ViewBuilder let action: () -> Action

  var body: some View {
    HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
        if let subtitle { Text(subtitle).font(.subheadline).foregroundStyle(.secondary) }
      }
      Spacer(minLength: 0)
      action()
    }.frame(minHeight: 44).padding(.horizontal, Layout.margin)
  }
}

struct CatalogField: View {
  let prompt: String
  let identifier: String
  @Binding var query: String
  var focus: FocusState<Bool>.Binding
  var clear: () -> Void = {}
  var submit: () -> Void = {}
  @Environment(\.accessibilityReduceTransparency) private var solid
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceMotion) private var reduce

  var body: some View {
    HStack(spacing: 9) {
      Image(systemName: "magnifyingglass").foregroundStyle(focus.wrappedValue ? Color.pink : .secondary)
        .accessibilityHidden(true)
      TextField(prompt, text: $query, prompt: Text(prompt).foregroundStyle(Color.primary.opacity(contrast == .increased ? 0.85 : 0.61)))
        .focused(focus).autocorrectionDisabled()
        .submitLabel(.search).onSubmit(submit).accessibilityIdentifier(identifier)
      if !query.isEmpty {
        Button {
          query = ""
          clear()
          focus.wrappedValue = true
        } label: {
          Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("清除")
      }
    }.padding(.leading, 15).padding(.trailing, query.isEmpty ? 14 : 0)
      .frame(minHeight: 46)
      .background {
        if solid {
          Capsule().fill(Color(uiColor: .secondarySystemBackground))
        } else {
          Capsule().fill(Layout.panel.opacity(0.28)).glassEffect(.regular, in: Capsule())
        }
      }
      .overlay {
        Capsule().strokeBorder(focus.wrappedValue ? Color.pink.opacity(0.8) : .primary.opacity(contrast == .increased ? 0.48 : 0.09),
                               lineWidth: focus.wrappedValue || contrast == .increased ? 1.5 : 0.7)
          .allowsHitTesting(false)
      }
      .animation(reduce ? nil : .easeOut(duration: 0.16), value: focus.wrappedValue)
      .padding(.horizontal, Layout.margin)
  }
}

struct RetryBanner: View {
  let message: String
  let retry: () async -> Void
  @State private var busy = false
  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityHidden(true)
      Text(message).font(.footnote).fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
      Button {
        guard !busy else { return }
        busy = true
        Task {
          await retry()
          busy = false
        }
      } label: {
        Group {
          if busy { ProgressView().controlSize(.small) }
          else { Text("重试").font(.subheadline.bold()).foregroundStyle(.pink) }
        }.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
      }.buttonStyle(.plain).disabled(busy).accessibilityLabel("重试")
    }.padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 5)
      .background(Layout.panel, in: .rect(cornerRadius: 16))
  }
}

struct CatalogLoading: View {
  let title: String
  @State private var visible = false
  var body: some View {
    VStack(spacing: 12) {
      if visible {
        ProgressView().tint(.pink).accessibilityHidden(true)
        Text(title).font(.subheadline).foregroundStyle(.secondary)
      }
    }.frame(maxWidth: .infinity, minHeight: 164)
      .task {
        do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
        visible = true
      }
  }
}
