import AVFoundation
import Foundation

/// Phone-microphone capture for the voice loop.
///
/// Two ways to talk:
/// - Hands-free: continuous listening with simple energy voice-activity
///   detection. Speech is segmented on silence and each utterance is
///   handed to `onUtterance` as 16 kHz mono WAV data.
/// - Push-to-talk: `beginPushToTalk()` / `endPushToTalk()` capture exactly
///   while the button is held.
///
/// Reply playback is separate: `playReply(_:)` plays MP3 data from the
/// bridge through the phone speaker (or the glasses if they are the
/// current audio route).
final class VoiceEngine: NSObject {
  var onUtterance: ((Data) -> Void)?
  var onStateChange: ((String) -> Void)?

  private let engine = AVAudioEngine()
  private var player: AVAudioPlayer?
  private var isRunning = false

  // Capture state. All touched on the audio tap thread, then handed off.
  private var samples: [Int16] = []
  private var speechStarted = false
  private var silenceFrames = 0
  private var pushToTalkActive = false
  private var handsFree = false

  private var interrupted = false

  private let sampleRate: Double = 16000
  // ~30 ms frames at 16 kHz.
  private let frameSize = 480
  private var noiseFloor: Float = 0.004

  // MARK: - Session

  // Static and nonisolated: it touches no instance state, and calling it
  // via the instance from a @MainActor class tripped Swift 6 "sending
  // 'self.voiceEngine' risks causing data races" errors (run #38).
  static func requestPermission() async -> Bool {
    await AVAudioApplication.requestRecordPermission()
  }

  private func configureSession() throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(
      .playAndRecord, mode: .voiceChat,
      options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]
    )
    try session.setActive(true)
  }

  // MARK: - Start / stop

  func start(handsFree: Bool) {
    self.handsFree = handsFree
    guard !isRunning else {
      onStateChange?(handsFree ? "listening" : "ready")
      return
    }
    do {
      try configureSession()
    } catch {
      onStateChange?("mic error: \(error.localizedDescription)")
      return
    }

    let input = engine.inputNode
    let inputFormat = input.outputFormat(forBus: 0)
    guard let targetFormat = AVAudioFormat(
      commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true
    ), let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
      onStateChange?("mic format unsupported")
      return
    }

    input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
      guard let self else { return }
      let ratio = self.sampleRate / inputFormat.sampleRate
      let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
      guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity)
      else { return }
      var error: NSError?
      converter.convert(to: converted, error: &error) { _, outStatus in
        outStatus.pointee = .haveData
        return buffer
      }
      guard error == nil, let channel = converted.int16ChannelData else { return }
      let count = Int(converted.frameLength)
      let frame = Array(UnsafeBufferPointer(start: channel[0], count: count))
      self.consume(frame)
    }

    engine.prepare()
    do {
      try engine.start()
      isRunning = true
      observeInterruptions()
      onStateChange?(handsFree ? "listening" : "ready")
    } catch {
      onStateChange?("mic error: \(error.localizedDescription)")
    }
  }

  /// A live Muse call (or any phone call) takes the microphone. Pause
  /// cleanly while it owns the mic, then resume listening when it ends.
  /// The glasses camera stream is unaffected: it rides Bluetooth, not
  /// the audio session.
  private func observeInterruptions() {
    NotificationCenter.default.removeObserver(
      self, name: AVAudioSession.interruptionNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(handleInterruption(_:)),
      name: AVAudioSession.interruptionNotification, object: nil)
    NotificationCenter.default.removeObserver(
      self, name: AVAudioSession.routeChangeNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(handleRouteChange(_:)),
      name: AVAudioSession.routeChangeNotification, object: nil)
  }

  @objc private func handleInterruption(_ notification: Notification) {
    guard let info = notification.userInfo,
      let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
      let type = AVAudioSession.InterruptionType(rawValue: typeValue)
    else { return }
    switch type {
    case .began:
      interrupted = true
      samples = []
      speechStarted = false
      onStateChange?("paused: live call has the mic")
    case .ended:
      interrupted = false
      let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
      let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
      if options.contains(.shouldResume), isRunning {
        try? configureSession()
        try? engine.start()
        onStateChange?(handsFree ? "listening" : "ready")
      }
    @unknown default:
      break
    }
  }

  @objc private func handleRouteChange(_ notification: Notification) {
    // Route changes (glasses connect, call starts on another route) can
    // invalidate the tap format. Restart the engine on the new route.
    guard isRunning, !interrupted else { return }
    engine.inputNode.removeTap(onBus: 0)
    engine.stop()
    isRunning = false
    start(handsFree: handsFree)
  }

  func stop() {
    guard isRunning else { return }
    engine.inputNode.removeTap(onBus: 0)
    engine.stop()
    isRunning = false
    samples = []
    speechStarted = false
    pushToTalkActive = false
    onStateChange?("off")
  }

  // MARK: - Push to talk

  func beginPushToTalk() {
    guard isRunning else { return }
    pushToTalkActive = true
    samples = []
    speechStarted = true
    silenceFrames = 0
    onStateChange?("recording")
  }

  func endPushToTalk() {
    guard pushToTalkActive else { return }
    pushToTalkActive = false
    emitUtterance()
    onStateChange?(handsFree ? "listening" : "ready")
  }

  // MARK: - Voice activity detection

  private func consume(_ frame: [Int16]) {
    if interrupted { return }
    if pushToTalkActive {
      samples.append(contentsOf: frame)
      if samples.count > Int(sampleRate) * 60 { emitUtterance() }
      return
    }
    guard handsFree else { return }

    // Process in ~30 ms frames for stable energy readings.
    var offset = 0
    while offset + frameSize <= frame.count {
      let slice = Array(frame[offset..<(offset + frameSize)])
      offset += frameSize
      let rms = Self.rms(slice)

      if !speechStarted {
        // Track the noise floor slowly so a quiet room does not trigger.
        noiseFloor = noiseFloor * 0.98 + rms * 0.02
        if rms > max(noiseFloor * 4, 0.012) {
          speechStarted = true
          silenceFrames = 0
          samples = slice
          onStateChange?("hearing you")
        }
      } else {
        samples.append(contentsOf: slice)
        if rms < max(noiseFloor * 2.5, 0.008) {
          silenceFrames += 1
        } else {
          silenceFrames = 0
        }
        let tooLong = samples.count > Int(sampleRate) * 30
        if silenceFrames >= 30 || tooLong {  // ~0.9 s of silence
          emitUtterance()
          speechStarted = false
          silenceFrames = 0
          onStateChange?("listening")
        }
      }
    }
  }

  private static func rms(_ frame: [Int16]) -> Float {
    guard !frame.isEmpty else { return 0 }
    var sum: Float = 0
    for sample in frame {
      let value = Float(sample) / 32768.0
      sum += value * value
    }
    return sqrt(sum / Float(frame.count))
  }

  private func emitUtterance() {
    let captured = samples
    samples = []
    // Ignore blips shorter than 0.35 s.
    guard captured.count > Int(sampleRate * 0.35) else { return }
    let wav = Self.wavData(from: captured, sampleRate: Int(sampleRate))
    onStateChange?("sent, thinking")
    onUtterance?(wav)
  }

  // MARK: - WAV encoding

  static func wavData(from samples: [Int16], sampleRate: Int) -> Data {
    var data = Data()
    let byteCount = samples.count * 2
    func appendString(_ string: String) { data.append(string.data(using: .ascii)!) }
    func appendUInt32(_ value: UInt32) {
      var little = value.littleEndian
      data.append(Data(bytes: &little, count: 4))
    }
    func appendUInt16(_ value: UInt16) {
      var little = value.littleEndian
      data.append(Data(bytes: &little, count: 2))
    }
    appendString("RIFF")
    appendUInt32(UInt32(36 + byteCount))
    appendString("WAVE")
    appendString("fmt ")
    appendUInt32(16)
    appendUInt16(1)  // PCM
    appendUInt16(1)  // mono
    appendUInt32(UInt32(sampleRate))
    appendUInt32(UInt32(sampleRate * 2))
    appendUInt16(2)
    appendUInt16(16)
    appendString("data")
    appendUInt32(UInt32(byteCount))
    samples.withUnsafeBufferPointer { buffer in
      data.append(Data(buffer: buffer))
    }
    return data
  }

  // MARK: - Reply playback

  func playReply(_ data: Data) {
    do {
      try configureSession()
      player = try AVAudioPlayer(data: data)
      player?.play()
    } catch {
      onStateChange?("reply audio failed")
    }
  }
}
