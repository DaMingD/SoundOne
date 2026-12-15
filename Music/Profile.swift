import SwiftUI

struct ProfileView: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(Player.self) private var player
  @AppStorage("theme") private var theme = 0
  @Environment(MusicAccounts.self) private var accounts
  @State private var edit = false
  #if DEBUG
    @State private var storage = UserDefaults.standard.bool(forKey: "previewStorage")
  #endif
  var body: some View {
    NavigationStack {
      List {
        AccountHeader().listRowBackground(Color.clear)
        Section("音乐账号") {
          CloudEntry()
          if accounts.verified[.cloud] != nil {
            NavigationLink {
              AccountDetail()
            } label: {
              Label("账号详情与同步", systemImage: "person.text.rectangle")
            }.accessibilityIdentifier("accountDetail")
          }
        }
        Section("播放与资料库") {
          NavigationLink {
            StorageView()
          } label: {
            Label("下载与缓存", systemImage: "arrow.down.circle")
          }.accessibilityIdentifier("storage")
          NavigationLink {
            PlaybackPreferences()
          } label: {
            Label("播放与音质", systemImage: "waveform")
          }
          NavigationLink {
            LikedSongsView()
          } label: {
            Label("我喜欢的音乐", systemImage: "heart").badge(player.likedSongs.count)
          }
          NavigationLink {
            PlaybackHistory()
          } label: {
            Label("播放历史", systemImage: "clock.arrow.circlepath").badge(player.activity.recent.filter(\.isOnline).count)
          }
          NavigationLink {
            ListeningRecordsView()
          } label: {
            Label("听歌记录与统计", systemImage: "chart.bar")
          }.accessibilityIdentifier("listeningRecords")
          NavigationLink {
            QueueList().padding(.horizontal, 20).navigationTitle("播放队列")
              .navigationBarTitleDisplayMode(.inline)
          } label: {
            Label("播放队列", systemImage: "music.note.list")
          }
        }
        Section("应用设置") {
          Picker(selection: $theme) {
            Text("跟随系统").tag(0)
            Text("浅色").tag(1)
            Text("深色").tag(2)
          } label: {
            Label("外观与显示", systemImage: "paintpalette")
          }
          Button {
            edit = true
          } label: {
            Label("重新查看欢迎页", systemImage: "rectangle.stack")
          }.accessibilityIdentifier("replay")
        }
      }
      #if DEBUG
        .navigationDestination(isPresented: $storage) { StorageView() }
      #endif
      .navigationTitle("个人中心").toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("关闭", systemImage: "xmark") { dismiss() }.accessibilityIdentifier("close")
        }
      }
      .fullScreenCover(isPresented: $edit) { WelcomeView { edit = false } }
    }.preferredColorScheme(theme == 0 ? nil : theme == 1 ? .light : .dark)
  }
}
