import AVFoundation

/// Times are on the track's original media clock, including the tail window's offset.
struct MixProfile: Sendable {
  struct Pulse: Sendable {
    let period: Double
    let anchor: Double
    var bpm: Double { 60 / period }
  }
  let pulse: Pulse?
  let gain: Double?
  let firstSound: Double?
  let lastSound: Double?

  /// 10 ms RMS envelope. Ignore quiet frames when estimating a conservative gain.
  static func analyze(_ rms: [Double], offset: Double = 0) -> MixProfile {
    let peak = rms.max() ?? 0
    let gate = max(0.001, peak * 0.035)
    let active = rms.indices.filter { rms[$0] > gate }
    let power = active.reduce(0.0) { $0 + rms[$1] * rms[$1] } / Double(max(1, active.count))
    let gain = active.count >= 100 ? max(-9, min(0, -18 - 10 * log10(power))) : nil
    return MixProfile(pulse: detect(rms, gate: gate, offset: offset), gain: gain,
                      firstSound: active.first.map { offset + Double($0) / 100 },
                      lastSound: active.last.map { offset + Double($0 + 1) / 100 })
  }

  private static func detect(_ rms: [Double], gate: Double, offset: Double) -> Pulse? {
    guard rms.count >= 400 else { return nil }
    var attacks = [Int]()
    for i in 6..<(rms.count - 2) {
      let previous = rms[(i-6)..<i].reduce(0, +) / 6
      guard rms[i] > max(gate * 2, previous * 1.55), rms[i] >= rms[i-1],
            rms[i] >= rms[i+1], i - (attacks.last ?? -16) >= 15 else { continue }
      attacks.append(i)
    }
    guard attacks.count >= 6 else { return nil }
    // Vote for a common pulse, penalizing missing beats and isolated pairs.
    var best = 0.0
    var pulse: Pulse?
    for lag in 33...86 {
      for anchor in attacks.prefix(8) {
        var aligned = [(beat: Double, time: Double)]()
        for attack in attacks {
          let beat = (Double(attack - anchor) / Double(lag)).rounded()
          if abs(Double(attack - anchor) - beat * Double(lag)) <= 4 {
            aligned.append((beat, Double(attack)))
          }
        }
        guard aligned.count >= 6, let first = aligned.first, let last = aligned.last,
              last.time - first.time >= Double(rms.count) * 0.48 else { continue }
        let score = 2 * Double(aligned.count) / (Double(attacks.count) + last.beat - first.beat + 1)
        guard score > max(0.69, best) else { continue }
        let period = (last.time - first.time) / (last.beat - first.beat)
        let phase = aligned.reduce(0.0) { $0 + $1.time - $1.beat * period } / Double(aligned.count)
        best = score
        pulse = Pulse(period: period / 100, anchor: offset + phase / 100)
      }
    }
    return pulse
  }

  /// Caller supplies a local asset or a cache-only loader. Never open an online URL here.
  static func read(_ asset: AVURLAsset, start: Double, length: Double) async throws -> MixProfile? {
    guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return nil }
    let reader = try AVAssetReader(asset: asset)
    reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 60000),
                                   duration: CMTime(seconds: length, preferredTimescale: 60000))
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
      AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
      AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false
    ])
    guard reader.canAdd(output) else { return nil }
    reader.add(output)
    guard reader.startReading() else { return nil }
    defer { reader.cancelReading() }
    var envelope = [Double]()
    var sum = 0.0, count = 0
    var origin: Double?
    while envelope.count < 1500, let buffer = output.copyNextSampleBuffer() {
      try Task.checkCancellation()
      guard let format = buffer.formatDescription,
            let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
            let block = buffer.dataBuffer else { return nil }
      let frame = Int((pcm.mSampleRate / 100).rounded()) * Int(pcm.mChannelsPerFrame)
      guard frame > 0, frame <= 100000 else { return nil }
      if origin == nil { origin = buffer.presentationTimeStamp.seconds }
      var pointer: UnsafeMutablePointer<Int8>?
      var size = 0
      guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &size,
        totalLengthOut: nil, dataPointerOut: &pointer) == noErr, let pointer, size == block.dataLength else { return nil }
      let samples = UnsafeRawBufferPointer(start: pointer, count: size).bindMemory(to: Float.self)
      for sample in samples {
        sum += Double(sample * sample)
        count += 1
        if count == frame {
          envelope.append(sqrt(sum / Double(frame)))
          count = 0
          sum = 0
        }
      }
      withExtendedLifetime(block) {}
    }
    guard reader.status != .failed, envelope.count >= Int(length * 95), let origin,
          origin.isFinite, abs(origin - start) < 0.2 else { return nil }
    return analyze(envelope, offset: origin)
  }
}

struct MixPlan: Equatable {
  let seconds: Double
  var rate = 1.0
  var matched = false

  static func make(limit: Double, duration: Double, tail: MixProfile?, head: MixProfile?) -> MixPlan {
    let none = MixPlan(seconds: 0)
    guard limit >= 0.8, duration.isFinite else { return none }
    if let tail, tail.lastSound == nil { return none }
    if let head, head.firstSound == nil { return none }
    guard let tail, let head else { return MixPlan(seconds: min(2, limit)) }
    guard let end = tail.lastSound, let start = head.firstSound else { return none }
    let quiet = max(0, duration - end) + max(0, start)
    guard quiet < limit else { return none }
    guard let a = tail.pulse, let b = head.pulse else { return MixPlan(seconds: min(limit, quiet + 2)) }
    let rate = b.period / a.period
    guard abs(rate - 1) <= 0.020001 else { return none }
    // Start the incoming track so its beat lands on the outgoing grid. No samples skipped.
    let phase = duration - a.anchor + b.anchor / rate
    let maxOverlap = limit / max(1, rate)
    let aligned = phase + floor((maxOverlap - phase) / a.period) * a.period
    guard aligned >= max(1.2, quiet + a.period * 2) else { return none }
    return MixPlan(seconds: aligned, rate: rate, matched: true)
  }
}

/// One bounded probe per deck and window. A partially filled cache can be retried later.
@MainActor final class MixProbe {
  private var task: Task<Void, Never>?
  private var tries = 0
  private var nextTry = ContinuousClock.now
  private(set) var profile: MixProfile?
  func cancel() {
    task?.cancel()
    task = nil
    profile = nil
    tries = 0
    nextTry = .now
  }
  func request(_ media: PlaybackResource, track: String, duration: Double, tail: Bool, owner: String? = nil) {
    guard profile == nil, task == nil, tries < 3, ContinuousClock.now >= nextTry,
          duration.isFinite, duration >= 4, !media.isPreview else { return }
    let loader = ListeningLoader(media, owner: owner ?? DownloadCenter.shared.owner, track: track, cacheOnly: true)
    guard media.url.isFileURL || loader != nil else { tries = 3; return }
    let asset = loader?.asset ?? AVURLAsset(url: media.url)
    let length = min(duration, 12)
    let start = tail ? duration - length : 0
    tries += 1
    task = Task(priority: .utility) { [weak self] in
      let result = try? await MixProfile.read(asset, start: start, length: length)
      loader?.cancel()
      guard let self, !Task.isCancelled else { return }
      self.profile = result
      self.task = nil
      self.nextTry = .now.advanced(by: .seconds(4))
    }
  }
}
