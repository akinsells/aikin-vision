import Foundation
import MWDATCamera
import MWDATCore
import MWDATDisplay
import Observation
import UIKit

/// Drives the glasses session: registration, camera stream to the bridge,
/// and bridge feed text back into the lens.
@Observable
@MainActor
final class GlassesManager {
  var registrationState: RegistrationState = .unavailable
  var sessionStateText: String = "idle"
  var streamStateText: String = "stopped"
  var displayStateText: String = "stopped"
  var hasActiveDevice: Bool = false
  var previewImage: UIImage?
  var lensText: String = ""
  var framesReceived: Int = 0
  var framesSent: Int = 0
  var bridgeFrameAge: Double?
  var cameraPermissionText: String = "not checked"
  var lastErrorText: String = ""
  var errorMessage: String = ""
  var showError: Bool = false
  var streamRestarts: Int = 0
  var backgroundStateText: String = "foreground"
  var voiceStateText: String = "off"
  var handsFreeVoice: Bool = false
  var lastReplyText: String = ""

  @ObservationIgnored private let wearables: WearablesInterface
  @ObservationIgnored private let deviceSelector: AutoDeviceSelector
  @ObservationIgnored private var deviceSession: DeviceSession?
  @ObservationIgnored private var camera: MWDATCamera.Camera?
  @ObservationIgnored private var display: Display?
  @ObservationIgnored private var sessionTokenBag = ListenerTokenBag()
  @ObservationIgnored private var streamTokenBag = ListenerTokenBag()
  @ObservationIgnored private var displayTokenBag = ListenerTokenBag()
  @ObservationIgnored private let decoder = VideoFrameDecoder()
  @ObservationIgnored private var lastFramePost = Date.distantPast
  @ObservationIgnored private var feedTask: Task<Void, Never>?
  @ObservationIgnored private var sessionErrorTask: Task<Void, Never>?
  @ObservationIgnored private var registrationTask: Task<Void, Never>?
  @ObservationIgnored private var deviceMonitorTask: Task<Void, Never>?
  @ObservationIgnored private var lastFeedTimestamp: Double = 0
  @ObservationIgnored private var displayReady: Bool = false
  @ObservationIgnored private var wantStreaming = false
  @ObservationIgnored private var restartTask: Task<Void, Never>?
  @ObservationIgnored private var watchdogTask: Task<Void, Never>?
  @ObservationIgnored private var lastFrameAt = Date.distantPast
  @ObservationIgnored private var restartAttempt = 0
  @ObservationIgnored private var lastReplyId: Double = 0
  @ObservationIgnored private let voiceEngine = VoiceEngine()
  @ObservationIgnored private var backgroundAssertion: UIBackgroundTaskIdentifier = .invalid

  init(wearables: WearablesInterface) {
    self.wearables = wearables
    self.deviceSelector = AutoDeviceSelector(wearables: wearables)
    self.registrationState = wearables.registrationState

    registrationTask = Task { [weak self] in
      guard let self else { return }
      for await state in wearables.registrationStateStream() {
        self.registrationState = state
      }
    }

    deviceMonitorTask = Task { [weak self] in
      guard let self else { return }
      for await deviceId in deviceSelector.activeDeviceStream() {
        self.hasActiveDevice = deviceId != nil
      }
    }

    voiceEngine.onStateChange = { [weak self] state in
      Task { @MainActor in self?.voiceStateText = state }
    }
    voiceEngine.onUtterance = { [weak self] wav in
      Task { @MainActor in
        guard let self else { return }
        let ok = await BridgeClient.postAudio(wav)
        self.voiceStateText = ok ? "sent, thinking" : "send failed, try again"
        if ok { self.sendToLens("Heard you, sir. One moment.") }
      }
    }
  }

  func reportError(_ message: String) {
    // Keep a sticky copy on screen: an alert the user dismisses takes the
    // only diagnostic with it, and a screenshot must show the failure.
    lastErrorText = message
    errorMessage = message
    showError = true
  }

  // MARK: - Registration

  func connectGlasses() {
    guard registrationState != .registering else { return }
    Task { @MainActor in
      do {
        try await wearables.startRegistration()
      } catch let error as RegistrationError {
        reportError(error.description)
      } catch {
        reportError(error.localizedDescription)
      }
    }
  }

  // MARK: - Session

  func startSession() {
    guard deviceSession == nil else { return }
    framesReceived = 0
    framesSent = 0
    streamRestarts = 0
    restartAttempt = 0
    lastErrorText = ""
    wantStreaming = true
    do {
      let session = try wearables.createSession(deviceSelector: deviceSelector)
      deviceSession = session

      session.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.handleSessionState(state) }
      }.store(in: sessionTokenBag)

      sessionErrorTask = Task { [weak self] in
        for await error in session.errorStream() {
          guard let self else { return }
          // Never modal for session/stream errors: backgrounding triggers
          // these while frames keep flowing. Log sticky, restart quietly.
          self.lastErrorText = error.localizedDescription
          self.scheduleStreamRestart(reason: error.localizedDescription)
        }
      }

      sessionStateText = "starting"
      try session.start()
    } catch {
      reportError(error.localizedDescription)
      cleanupSession()
    }
  }

  func endSession() {
    wantStreaming = false
    endBackgroundAssertion()
    restartTask?.cancel()
    restartTask = nil
    watchdogTask?.cancel()
    watchdogTask = nil
    feedTask?.cancel()
    feedTask = nil
    deviceSession?.stop()
  }

  // MARK: - Background streaming

  /// The stream must survive leaving the app: DAT rides Bluetooth, and
  /// the audio + bluetooth background modes keep the process alive. A
  /// background task assertion, renewed on expiry, covers the gaps.
  func scenePhaseChanged(isBackground: Bool) {
    if isBackground {
      backgroundStateText = wantStreaming ? "Streaming in background" : "background"
      beginBackgroundAssertion()
    } else {
      backgroundStateText = "foreground"
      Task { @MainActor in
        bridgeFrameAge = await BridgeClient.fetchStatus()
      }
    }
  }

  private func beginBackgroundAssertion() {
    guard backgroundAssertion == .invalid else { return }
    backgroundAssertion = UIApplication.shared.beginBackgroundTask(
      withName: "vision-stream"
    ) { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        if self.backgroundAssertion != .invalid {
          UIApplication.shared.endBackgroundTask(self.backgroundAssertion)
          self.backgroundAssertion = .invalid
        }
        if self.wantStreaming {
          self.beginBackgroundAssertion()
        }
      }
    }
  }

  private func endBackgroundAssertion() {
    if backgroundAssertion != .invalid {
      UIApplication.shared.endBackgroundTask(backgroundAssertion)
      backgroundAssertion = .invalid
    }
  }

  // MARK: - Voice loop

  func setHandsFreeVoice(_ enabled: Bool) {
    handsFreeVoice = enabled
    Task { @MainActor in
      if enabled {
        guard await VoiceEngine.requestPermission() else {
          voiceStateText = "mic permission denied"
          handsFreeVoice = false
          return
        }
        voiceEngine.start(handsFree: true)
      } else {
        voiceEngine.stop()
      }
    }
  }

  func beginPushToTalk() {
    Task { @MainActor in
      guard await VoiceEngine.requestPermission() else {
        voiceStateText = "mic permission denied"
        return
      }
      voiceEngine.start(handsFree: handsFreeVoice)
      voiceEngine.beginPushToTalk()
    }
  }

  func endPushToTalk() {
    voiceEngine.endPushToTalk()
    if !handsFreeVoice {
      // Leave the engine warm briefly so the reply can play, then idle.
      voiceStateText = "sent, thinking"
    }
  }

  private func handleSessionState(_ state: DeviceSessionState) {
    sessionStateText = state.description
    switch state {
    case .started:
      Task { await startCameraAndDisplay() }
    case .stopped:
      cleanupSession()
    default:
      break
    }
  }

  private func cleanupSession() {
    wantStreaming = false
    endBackgroundAssertion()
    restartTask?.cancel()
    restartTask = nil
    watchdogTask?.cancel()
    watchdogTask = nil
    sessionErrorTask?.cancel()
    sessionErrorTask = nil
    sessionTokenBag = ListenerTokenBag()
    streamTokenBag = ListenerTokenBag()
    displayTokenBag = ListenerTokenBag()
    deviceSession = nil
    camera = nil
    display = nil
    displayReady = false
    streamStateText = "stopped"
    displayStateText = "stopped"
    feedTask?.cancel()
    feedTask = nil
  }

  // MARK: - Camera + Display

  private func startCameraAndDisplay() async {
    guard let session = deviceSession, session.state == .started else { return }

    // Camera permission first; the request redirects to the Meta AI app.
    do {
      let status = try await wearables.checkPermissionStatus(.camera)
      cameraPermissionText = "\(status)"
      if status != .granted {
        let result = try await wearables.requestPermission(.camera)
        cameraPermissionText = "\(result)"
        guard result == .granted else {
          reportError("Camera permission denied. Grant it in the Meta AI app, then start again.")
          return
        }
      }
    } catch {
      cameraPermissionText = "check failed"
      reportError(error.localizedDescription)
      return
    }

    // Display first so status text can land in the lens right away.
    do {
      let newDisplay = try session.addDisplay()
      display = newDisplay
      newDisplay.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.handleDisplayState(state) }
      }.store(in: displayTokenBag)
      newDisplay.start()
    } catch {
      // Display is optional: Ray-Ban Display glasses have it, others do not.
      displayStateText = "unavailable"
    }

    startCamera()
    startFeedPolling()
    startWatchdog()
  }

  private func startCamera() {
    guard let session = deviceSession, session.state == .started, camera == nil else { return }

    // Bluetooth Classic transport (see Info.plist): raw codec like Meta's
    // CameraAccess sample, low resolution. Stream at 5 fps (lowest rate
    // we trust the SDK to accept) and throttle bridge sends to one frame
    // per second: less Bluetooth traffic and battery drain, and the
    // bridge frame age hovering around a second is fine.
    let config = StreamConfiguration(
      videoCodec: VideoCodec.raw,
      resolution: StreamingResolution.low,
      frameRate: 5
    )
    do {
      guard let newCamera = try session.addCamera(config: config) else {
        scheduleStreamRestart(reason: "camera creation returned nil")
        return
      }
      camera = newCamera

      newCamera.stream.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.handleStreamState(state) }
      }.store(in: streamTokenBag)

      newCamera.stream.videoFramePublisher.listen { [weak self] frame in
        guard let self else { return }
        // Raw frames render directly; the HEVC decoder stays as a fallback.
        let image = frame.makeUIImage() ?? self.decoder.decode(frame.sampleBuffer)
        Task { @MainActor [weak self] in
          guard let self else { return }
          // Count every frame the stream delivers, even one that fails to
          // decode: received > 0 with sent == 0 means decode is the problem,
          // received == 0 means the stream itself never started.
          self.framesReceived += 1
          self.lastFrameAt = Date()
          guard let image else { return }
          self.previewImage = image
          let fps = max(1, UserDefaults.standard.integer(forKey: "sendFps"))
          if Date().timeIntervalSince(self.lastFramePost) >= 1.0 / Double(fps) {
            self.lastFramePost = Date()
            BridgeClient.postFrame(image)
            self.framesSent += 1
            self.sendFrameToLens(image)
          }
        }
      }.store(in: streamTokenBag)

      newCamera.stream.errorPublisher.listen { [weak self] error in
        Task { @MainActor in
          guard let self else { return }
          // Stream errors are recoverable: log sticky, restart, and only
          // alert if restarts keep failing (handled in the restart path).
          self.lastErrorText = error.localizedDescription
          self.scheduleStreamRestart(reason: error.localizedDescription)
        }
      }.store(in: streamTokenBag)

      streamStateText = "starting"
      newCamera.stream.start()
    } catch {
      camera = nil
      lastErrorText = error.localizedDescription
      scheduleStreamRestart(reason: error.localizedDescription)
    }
  }

  // MARK: - Stream auto-restart

  /// The DAT stream can die mid-session ("Critical error, the stream
  /// should end"). While the user wants streaming, rebuild the camera
  /// with backoff instead of leaving a dead session on screen.
  private func scheduleStreamRestart(reason: String) {
    guard wantStreaming, deviceSession?.state == .started else { return }
    guard restartTask == nil else { return }
    restartAttempt += 1
    let delays: [Double] = [2, 5, 10, 20, 30]
    let delay = delays[min(restartAttempt - 1, delays.count - 1)]
    streamStateText = "restarting (\(restartAttempt))"
    restartTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard let self, !Task.isCancelled, self.wantStreaming else { return }
      self.restartTask = nil
      self.streamTokenBag = ListenerTokenBag()
      self.camera?.stop()
      self.camera = nil
      self.streamRestarts += 1
      if self.restartAttempt >= 6 {
        self.reportError("Camera stream keeps failing (\(reason)). End the session and start again.")
        return
      }
      self.startCamera()
    }
  }

  /// If frames stop arriving while the stream claims to be up, restart it.
  private func startWatchdog() {
    watchdogTask?.cancel()
    watchdogTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(5))
        guard let self, self.wantStreaming, self.camera != nil else { continue }
        if self.streamStateText == "streaming",
          Date().timeIntervalSince(self.lastFrameAt) > 12
        {
          self.lastErrorText = "Frames stalled; restarting stream."
          self.scheduleStreamRestart(reason: "frame stall")
        }
      }
    }
  }

  private func handleStreamState(_ state: StreamState) {
    switch state {
    case .streaming:
      streamStateText = "streaming"
      lastFrameAt = Date()
      if restartAttempt > 0 {
        restartAttempt = 0
        lastErrorText = ""
        sendToLens("Camera recovered, sir.")
      }
    case .starting: streamStateText = "starting"
    case .waitingForDevice: streamStateText = "waiting for device"
    case .stopping: streamStateText = "stopping"
    case .stopped:
      streamStateText = "stopped"
      streamTokenBag = ListenerTokenBag()
      camera?.stop()
      camera = nil
      if wantStreaming {
        scheduleStreamRestart(reason: "stream stopped")
      }
    case .paused: streamStateText = "paused"
    }
  }

  private func handleDisplayState(_ state: DisplayState) {
    switch state {
    case .starting:
      displayStateText = "starting"
    case .started:
      displayStateText = "started"
      displayReady = true
      if !lensText.isEmpty {
        sendToLens(lensText)
      } else {
        sendToLens("AiKiN connected, sir. I can see what you see.")
      }
    case .stopping:
      displayStateText = "stopping"
      displayReady = false
    case .stopped:
      displayStateText = "stopped"
      displayReady = false
      displayTokenBag = ListenerTokenBag()
      display = nil
    }
  }

  // MARK: - Bridge feed to lens

  private func startFeedPolling() {
    feedTask?.cancel()
    feedTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        if let feed = await BridgeClient.fetchFeed(),
          let ts = feed.ts, ts != self.lastFeedTimestamp
        {
          self.lastFeedTimestamp = ts
          let text = feed.text ?? ""
          if !text.isEmpty {
            self.lensText = text
            self.sendToLens(text)
          }
        }
        self.bridgeFrameAge = await BridgeClient.fetchStatus()
        if let reply = await BridgeClient.fetchReply(),
          let replyId = reply.id, replyId != self.lastReplyId,
          let text = reply.text, !text.isEmpty
        {
          self.lastReplyId = replyId
          self.lastReplyText = text
          self.lensText = text
          self.sendToLens(text)
          self.voiceStateText = self.handsFreeVoice ? "listening" : "ready"
          if reply.audio_ts != nil, let audio = await BridgeClient.fetchReplyAudio() {
            self.voiceEngine.playReply(audio)
          }
        }
        try? await Task.sleep(for: .seconds(1.2))
      }
    }
  }

  private func sendToLens(_ text: String) {
    guard displayReady, let display else { return }
    let showCamera = UserDefaults.standard.object(forKey: "showCameraInLens") as? Bool ?? true
    let thumb = showCamera ? previewImage.flatMap { Self.lensThumbnail($0) } : nil
    Task {
      do {
        if let thumb {
          try await display.send(
            FlexBox(direction: .column, spacing: 12) {
              Image(image: thumb, sizePreset: .fill, cornerRadius: .medium)
              Text("AiKiN", style: .heading)
              Text(text, style: .body)
            }
          )
        } else {
          try await display.send(
            FlexBox(direction: .column, spacing: 12) {
              Text("AiKiN", style: .heading)
              Text(text, style: .body)
            }
          )
        }
      } catch {
        // Image path failed: fall back to text-only so the lens never
        // goes dark because of a picture.
        do {
          try await display.send(
            FlexBox(direction: .column, spacing: 12) {
              Text("AiKiN", style: .heading)
              Text(text, style: .body)
            }
          )
        } catch {
          lastErrorText = "Lens send failed: \(error.localizedDescription)"
        }
      }
    }
  }

  /// Refresh the lens picture at the send cadence, keeping the current
  /// lens text underneath it.
  private func sendFrameToLens(_ image: UIImage) {
    let showCamera = UserDefaults.standard.object(forKey: "showCameraInLens") as? Bool ?? true
    guard showCamera, displayReady, let display,
      let thumb = Self.lensThumbnail(image)
    else { return }
    let text = lensText.isEmpty ? "AiKiN connected, sir. I can see what you see." : lensText
    Task {
      do {
        try await display.send(
          FlexBox(direction: .column, spacing: 12) {
            Image(image: thumb, sizePreset: .fill, cornerRadius: .medium)
            Text("AiKiN", style: .heading)
            Text(text, style: .body)
          }
        )
      } catch {
        // Keep the text path alive; the next text update retries.
        lastErrorText = "Lens image failed: \(error.localizedDescription)"
      }
    }
  }

  /// Downscale for the lens: small payload over Bluetooth, plenty for a
  /// glanceable view.
  private static func lensThumbnail(_ image: UIImage) -> UIImage? {
    let maxWidth: CGFloat = 320
    guard image.size.width > maxWidth else { return image }
    let scale = maxWidth / image.size.width
    let size = CGSize(width: maxWidth, height: image.size.height * scale)
    let renderer = UIGraphicsImageRenderer(size: size)
    return renderer.image { _ in
      image.draw(in: CGRect(origin: .zero, size: size))
    }
  }
}
