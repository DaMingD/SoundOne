import SwiftUI

/// Listening on this device: time per day and plays per song and artist.
struct ListeningStats: Codable, Equatable, Sendable {
  /// "yyyy-MM-dd" (local calendar) → seconds actually heard.
  var seconds: [String: Double] = [:]
  var songPlays: [String: Int] = [:]
  var artistPlays: [String: Int] = [:]
  /// Song ID → "title\tartist", so stats read well even after the song left the catalog.
  var titles: [String: String] = [:]
  static let songLimit = 2000

  static func day(_ date: Date, calendar: Calendar = .current) -> String {
    let c = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
  }

  mutating func add(seconds: Double, at date: Date, calendar: Calendar = .current) {
    seconds_(Self.day(date, calendar: calendar), seconds)
  }
  private mutating func seconds_(_ key: String, _ value: Double) { self.seconds[key, default: 0] += value }

  mutating func play(id: String, title: String, artist: String) {
    songPlays[id, default: 0] += 1
    titles[id] = title + "\t" + artist
    for name in artist.components(separatedBy: " / ") where !name.isEmpty { artistPlays[name, default: 0] += 1 }
    // Keep the record bounded: drop the least played songs beyond the limit.
    if songPlays.count > Self.songLimit {
      let drop = songPlays.sorted { $0.value < $1.value }.prefix(songPlays.count - Self.songLimit)
      for (id, _) in drop {
        songPlays[id] = nil
        titles[id] = nil
      }
    }
  }

  /// Seconds heard on each of the last `days` days, oldest first.
  func recent(days: Int, now: Date = .now, calendar: Calendar = .current) -> [(day: Date, seconds: Double)] {
    (0..<days).reversed().compactMap { back in
      guard let d = calendar.date(byAdding: .day, value: -back, to: now) else { return nil }
      return (calendar.startOfDay(for: d), seconds[Self.day(d, calendar: calendar)] ?? 0)
    }
  }
  func total(days: Int, now: Date = .now, calendar: Calendar = .current) -> Double {
    recent(days: days, now: now, calendar: calendar).reduce(0) { $0 + $1.seconds }
  }
  var allTime: Double { seconds.values.reduce(0, +) }
  func topArtists(_ n: Int) -> [(String, Int)] {
    artistPlays.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(n).map { ($0.key, $0.value) }
  }
  func topSongs(_ n: Int) -> [(id: String, title: String, artist: String, plays: Int)] {
    songPlays.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(n).map {
      let parts = (titles[$0.key] ?? "").components(separatedBy: "\t")
      return ($0.key, parts.first ?? "", parts.count > 1 ? parts[1] : "", $0.value)
    }
  }
}

struct PlayRecord: Identifiable, Sendable {
  let track: MusicTrack
  let plays: Int
  let score: Int
  var id: TrackID { track.id }
}

extension CloudService {
  /// NetEase's listening ranking for a user: this week or all time. Read-only.
  func playRecords(user: Int64, allTime: Bool) async throws -> [PlayRecord] {
    struct Reply: Decodable {
      struct Item: Decodable {
        let playCount: Int?
        let score: Int?
        let song: CloudSong?
      }
      let weekData: [Item]?
      let allData: [Item]?
    }
    let reply = try await fetch(Reply.self, "/api/v1/play/record", ["uid": user, "type": allTime ? 0 : 1])
    return ((allTime ? reply.allData : reply.weekData) ?? []).compactMap { item in
      item.song.map { PlayRecord(track: $0.track, plays: item.playCount ?? 0, score: item.score ?? 0) }
    }
  }

  /// Songs the signed-in account played recently on any device.
  func cloudRecentSongs(limit: Int = 100) async throws -> [MusicTrack] {
    struct Reply: Decodable {
      struct Payload: Decodable {
        struct Item: Decodable { let data: CloudSong? }
        let list: [Item]?
      }
      let data: Payload?
    }
    return try await fetch(Reply.self, "/api/play-record/song/list", ["limit": limit], needsLogin: true)
      .data?.list?.compactMap { $0.data?.track } ?? []
  }
}

/// 听歌记录与个人统计.
struct ListeningRecordsView: View {
  @Environment(Player.self) private var player
  @Environment(CloudConnection.self) private var cloud
  @State private var tab = 0
  var body: some View {
    List {
      Picker("", selection: $tab) {
        Text("本机统计").tag(0)
        Text("最近一周").tag(1)
        Text("所有时间").tag(2)
        Text("云端最近").tag(3)
      }.pickerStyle(.segmented).listRowBackground(Color.clear)
      switch tab {
      case 0: LocalStats(stats: player.activity.stats)
      case 1, 2:
        if let uid = cloud.account.flatMap({ Int64($0.userID) }) {
          RecordRanking(user: uid, allTime: tab == 2).id(tab)
        } else {
          CloudSignInPrompt(message: "登录后查看网易云音乐的听歌排行。")
        }
      default:
        if cloud.account != nil {
          CloudRecent()
        } else {
          CloudSignInPrompt(message: "登录后查看在所有设备上最近播放的歌曲。")
        }
      }
    }.navigationTitle("听歌记录").environment(\.queueSource, "听歌记录")
  }
}

private struct LocalStats: View {
  let stats: ListeningStats
  var body: some View {
    let week = stats.recent(days: 7)
    let peak = max(60, week.map(\.seconds).max() ?? 0)
    Section {
      LabeledContent("今天", value: minutes(week.last?.seconds ?? 0))
      LabeledContent("最近 7 天", value: minutes(stats.total(days: 7)))
      LabeledContent("最近 30 天", value: minutes(stats.total(days: 30)))
      LabeledContent("累计", value: minutes(stats.allTime))
      HStack(alignment: .bottom, spacing: 8) {
        ForEach(week, id: \.day) { d in
          VStack(spacing: 4) {
            Capsule().fill(.pink.gradient).frame(width: 18, height: max(3, 90 * d.seconds / peak))
            Text(d.day, format: .dateTime.weekday(.narrow)).font(.caption2).foregroundStyle(.secondary)
          }.frame(maxWidth: .infinity).accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(d.day, format: .dateTime.weekday(.wide)))
            .accessibilityValue(minutes(d.seconds))
        }
      }.frame(height: 116).padding(.vertical, 6)
    } header: {
      Text("收听时长")
    } footer: {
      Text("只统计这台设备上实际播放的时间，按账号分开。")
    }
    if !stats.artistPlays.isEmpty {
      Section("最常听的艺人") {
        ForEach(stats.topArtists(5), id: \.0) { LabeledContent($0.0, value: "\($0.1) 次") }
      }
      Section("最常听的歌曲") {
        ForEach(stats.topSongs(10), id: \.id) { s in
          LabeledContent {
            Text("\(s.plays) 次")
          } label: {
            VStack(alignment: .leading) {
              Text(s.title)
              Text(s.artist).font(.caption).foregroundStyle(.secondary)
            }
          }
        }
      }
    }
  }
  private func minutes(_ s: Double) -> String {
    s < 3600 ? "\(Int(s / 60)) 分钟" : String(format: "%.1f 小时", s / 3600)
  }
}

private struct RecordRanking: View {
  let user: Int64
  let allTime: Bool
  @Environment(Player.self) private var player
  @State private var records: [PlayRecord]?
  @State private var failure: String?
  var body: some View {
    Section {
      if let records {
        let songs = OnlineCatalog.shared.songs(for: records.map(\.track))
        if records.isEmpty {
          Text("暂无记录，或对方未公开听歌排行。").foregroundStyle(.secondary)
        }
        ForEach(Array(songs.enumerated()), id: \.element.id) { i, song in
          SongRow(song: song, queue: songs, rank: i + 1,
                  detail: records.first { $0.track.id == song.remote?.id }.map { $0.plays > 0 ? "播放 \($0.plays) 次" : "" })
        }
      } else if let failure {
        Button("加载失败：\(failure)，轻点重试") { self.failure = nil; Task { await load() } }
      } else {
        ProgressView().frame(maxWidth: .infinity)
      }
    } footer: {
      Text("排行由网易云音乐统计。")
    }.task { await load() }
  }
  private func load() async {
    do { records = try await player.cloud.service.playRecords(user: user, allTime: allTime) }
    catch { failure = StreamDeck.describe(error) }
  }
}

private struct CloudRecent: View {
  @Environment(Player.self) private var player
  @State private var tracks: [MusicTrack]?
  @State private var failure: String?
  var body: some View {
    Section {
      if let tracks {
        let songs = OnlineCatalog.shared.songs(for: tracks)
        if songs.isEmpty { Text("暂无云端播放记录").foregroundStyle(.secondary) }
        ForEach(songs) { SongRow(song: $0, queue: songs) }
      } else if let failure {
        Button("加载失败：\(failure)，轻点重试") { self.failure = nil; Task { await load() } }
      } else {
        ProgressView().frame(maxWidth: .infinity)
      }
    }.task { await load() }
  }
  private func load() async {
    do { tracks = try await player.cloud.service.cloudRecentSongs() }
    catch { failure = StreamDeck.describe(error) }
  }
}

struct SavedMVsView: View {
  @Environment(CloudConnection.self) private var cloud
  @Environment(Player.self) private var player
  var body: some View {
    let c = cloud.collections
    ScrollView {
      if cloud.account == nil {
        CloudSignInPrompt(message: "登录后查看收藏的 MV。")
      } else if c.mvs.isEmpty {
        if c.failed.contains(.mv) {
          ContentUnavailableView {
            Label("加载失败", systemImage: "wifi.exclamationmark")
          } actions: {
            Button("重试") { Task { await c.load(.mv, from: player.cloud.service, force: true) } }
          }
        } else if c.loading.contains(.mv) || !c.loaded.contains(.mv) {
          ProgressView().padding(.top, 80)
        } else {
          ContentUnavailableView("还没有收藏的 MV", systemImage: "play.rectangle")
        }
      } else {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), alignment: .top)], spacing: 16) {
          ForEach(c.mvs) { MVTile(mv: $0) }
        }.padding()
      }
    }
    .navigationTitle("收藏的 MV")
    .task { await c.load(.mv, from: player.cloud.service) }
    .refreshable { await c.load(.mv, from: player.cloud.service, force: true) }
  }
}

struct SavedPodcastsView: View {
  @Environment(CloudConnection.self) private var cloud
  @Environment(Player.self) private var player
  var body: some View {
    Group {
      if cloud.account == nil {
        ScrollView { CloudSignInPrompt(message: "登录后查看订阅的播客。") }
      } else {
        CloudLoader(load: { try await player.cloud.service.savedRadios() }) { radios in
          if radios.isEmpty {
            ContentUnavailableView("还没有订阅的播客", systemImage: "mic")
          } else {
            List(radios) { RadioRow(radio: $0) }
          }
        }
      }
    }.navigationTitle("订阅的播客")
  }
}
