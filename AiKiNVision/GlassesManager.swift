import SwiftUI
import MWDATCore
import MWDATCamera
import MWDATDisplay

@MainActor
final class GlassesManager: ObservableObject {
    @Published var status = "Idle"
    @Published var lensText = ""
    private var session: DeviceSession?
    private var stream: Stream?
    private var lastPost = Date.distantPast
    private var feedTask: Task<Void, Never>?

    func register() async {
        do { try await Wearables.shared.startRegistration(); status = "Registered" }
        catch { status = "Registration failed: \(error)" }
    }
    func start() async {
        let wearables = Wearables.shared
        do {
            let granted = try await wearables.requestCameraPermission()
            guard granted else { status = "Camera permission denied"; return }
            let s = try wearables.createSession(deviceSelector: AutoDeviceSelector(wearables: wearables))
            try s.start()
            for await state in s.stateStream() { if state == .started { break } }
            session = s
            let config = StreamConfiguration(resolution: .low, frameRate: 5, codec: .hvc1)
            let st = try s.addStream(config: config)
            stream = st
            status = "Streaming"
            Task { await consumeFrames(st) }
            startFeedPolling(s)
        } catch { status = "Start failed: \(error)" }
    }
    private func consumeFrames(_ st: Stream) async {
        for await frame in st.videoFrames {
            if Date().timeIntervalSince(lastPost) < 1.5 { continue }
            lastPost = Date()
            if let img = frame.makeUIImage() { BridgeClient.postFrame(img) }
        }
    }
    private func startFeedPolling(_ s: DeviceSession) {
        feedTask?.cancel()
        feedTask = Task {
            var shown = ""
            while !Task.isCancelled {
                let text = await BridgeClient.fetchFeed()
                if !text.isEmpty && text != shown {
                    shown = text
                    lensText = text
                    if let display = try? s.addDisplay() {
                        try? await display.show(Text(text))
                    }
                }
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
        }
    }
    func stop() {
        feedTask?.cancel()
        stream = nil
        session?.stop()
        session = nil
        status = "Stopped"
    }
}
