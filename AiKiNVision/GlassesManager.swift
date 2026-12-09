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

  @ObservationIgnored private let wearables: WearablesInterface
  @ObservationIgnored private let deviceSelector: AutoDeviceSelector
  @ObservationIgnored private var deviceSession: DeviceSession?
  @ObservationIgnored private var camera: MWDATCamera.Camera?
  @ObservationIgnored private var display: Display?
  @ObservationIgnored private let sessionTokenBag = ListenerTokenBag()
  @ObservationIgnored private let streamTokenBag = ListenerTokenBag()
  @ObservationIgnored private let displayTokenBag = ListenerTokenBag()
  @ObservationIgnored private let decoder = VideoFrameDecoder()
  @ObservationIgnored private var lastFramePost = Date.distantPast
  @ObservationIgnored private var feedTask: Task<Void, Never>?
  @ObservationIgnored private var registrationTask: Task<Void, Never>?
  @ObservationIgnored private var deviceMonitorTask: Task<Void, Never>?
  @ObservationIgnored private var lastFeedTimestamp: Double = 0
  @ObservationIgnored private var displayReady: Bool = false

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
    lastErrorText = ""
    do {
      let session = try wearables.createSession(deviceSelector: deviceSelector)
      deviceSession = session

      session.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.handleSessionState(state) }
      }.store(in: sessionTokenBag)

      session.errorPublisher.listen { [weak self] error in
        Task { @MainActor in self?.reportError(error.localizedDescription) }
      }.store(in: sessionTokenBag)

      sessionStateText = "starting"
      try session.start()
    } catch {
      reportError(error.localizedDescription)
      cleanupSession()
    }
  }

  func endSession() {
    feedTask?.cancel()
    feedTask = nil
    deviceSession?.stop()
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
    sessionTokenBag.clear()
    streamTokenBag.clear()
    displayTokenBag.clear()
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

    // Bluetooth Classic transport (see Info.plist): raw codec like Meta's
    // CameraAccess sample, low resolution, modest frame rate. The bridge
    // only needs about one frame every 1.5 s, so this keeps the Bluetooth
    // link comfortably inside its bandwidth.
    let config = StreamConfiguration(
      videoCodec: VideoCodec.raw,
      resolution: StreamingResolution.low,
      frameRate: 15
    )
    do {
      guard let newCamera = try session.addCamera(config: config) else {
        reportError("Couldn't create the camera. Try again.")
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
          guard let image else { return }
          self.previewImage = image
          if Date().timeIntervalSince(self.lastFramePost) >= 1.5 {
            self.lastFramePost = Date()
            BridgeClient.postFrame(image)
            self.framesSent += 1
          }
        }
      }.store(in: streamTokenBag)

      newCamera.stream.errorPublisher.listen { [weak self] error in
        Task { @MainActor in self?.reportError(error.localizedDescription) }
      }.store(in: streamTokenBag)

      streamStateText = "starting"
      newCamera.stream.start()
      startFeedPolling()
    } catch {
      camera = nil
      reportError(error.localizedDescription)
    }
  }

  private func handleStreamState(_ state: StreamState) {
    switch state {
    case .streaming: streamStateText = "streaming"
    case .starting: streamStateText = "starting"
    case .waitingForDevice: streamStateText = "waiting for device"
    case .stopping: streamStateText = "stopping"
    case .stopped:
      streamStateText = "stopped"
      streamTokenBag.clear()
      camera?.stop()
      camera = nil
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
      displayTokenBag.clear()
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
        try? await Task.sleep(for: .seconds(1.2))
      }
    }
  }

  private func sendToLens(_ text: String) {
    guard displayReady, let display else { return }
    Task {
      do {
        try await display.send(
          FlexBox(direction: .column, spacing: 12) {
            Text("AiKiN", style: .heading)
            Text(text, style: .body)
          }
        )
      } catch {
        reportError("Lens send failed: \(error.localizedDescription)")
      }
    }
  }
}
