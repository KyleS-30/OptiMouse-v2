import AVFoundation
import Network
import SwiftUI
import UIKit
import Vision

// MARK: - UDP Client

final class UDPClient {
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "optimouse.udp.queue", qos: .userInteractive)

    func connect(host: String, port: UInt16) {
        connection?.cancel()
        let nwHost = NWEndpoint.Host(host)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let conn = NWConnection(host: nwHost, port: nwPort, using: .udp)
        conn.start(queue: queue)
        connection = conn
    }

    func send(_ message: String) {
        guard let connection, let data = (message + "\n").data(using: .utf8) else { return }
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
    }
}

// MARK: - Stabilized Optical Tracker

final class OpticalMouseTracker: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var isConnected = false
    @Published var statusText = "Disconnected"
    @Published var activeFPS: Double = 60
    @Published var isTorchOn = false

    private let session = AVCaptureSession()

    var hostIP = "172.20.10.2"
    var port: UInt16 = 5005
    var useUltraWide = true
    var flipX = false
    var flipY = false
    var sensitivity: Double = 1.4
    var acceleration: Double = 0.45
    var deadzone: Double = 0.0015

    private let udp = UDPClient()
    private let videoQueue = DispatchQueue(label: "optimouse.camera.queue", qos: .userInteractive)
    private let sequenceHandler = VNSequenceRequestHandler()
    private let wheelDetentGenerator = UISelectionFeedbackGenerator()

    // 70% central ROI balances speed with enough surface texture to prevent frame bounce
    private let trackingROI = CGRect(x: 0.15, y: 0.15, width: 0.70, height: 0.70)

    private var previousPixelBuffer: CVPixelBuffer?
    private var smoothDX: Double = 0
    private var smoothDY: Double = 0
    private var activeDevice: AVCaptureDevice?
    private var lastFrameTimestamp: CFTimeInterval = 0

    func startSession() {
        DispatchQueue.main.async {
            self.wheelDetentGenerator.prepare()
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession(ultraWide: useUltraWide)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                if granted {
                    DispatchQueue.main.async {
                        self.configureSession(ultraWide: self.useUltraWide)
                    }
                }
            }
        default:
            statusText = "Camera access denied"
        }
    }

    func switchLens(ultraWide: Bool) {
        useUltraWide = ultraWide
        previousPixelBuffer = nil
        smoothDX = 0
        smoothDY = 0
        lastFrameTimestamp = 0
        configureSession(ultraWide: ultraWide)
    }

    func toggleTorch() {
        videoQueue.async {
            guard let device = self.activeDevice, device.hasTorch else { return }
            let nextState = !device.isTorchActive
            do {
                try device.lockForConfiguration()
                if nextState {
                    try device.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
                } else {
                    device.torchMode = .off
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.isTorchOn = nextState
                }
                self.triggerHaptic(.light)
            } catch {
                // Ignore torch lock errors
            }
        }
    }

    private func configureHighSpeedFormat(for device: AVCaptureDevice) -> Double {
        var bestFormat: AVCaptureDevice.Format?
        var bestFPS: Double = 30.0

        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width <= 1920 else { continue }
            for range in format.videoSupportedFrameRateRanges {
                if range.maxFrameRate > bestFPS {
                    bestFPS = range.maxFrameRate
                    bestFormat = format
                } else if range.maxFrameRate == bestFPS, let current = bestFormat {
                    let currentDims = CMVideoFormatDescriptionGetDimensions(current.formatDescription)
                    if dims.width < currentDims.width {
                        bestFormat = format
                    }
                }
            }
        }

        let targetFPS = min(bestFPS, 120.0)

        do {
            try device.lockForConfiguration()
            if let bestFormat {
                device.activeFormat = bestFormat
                let frameDuration = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
                device.activeVideoMinFrameDuration = frameDuration
                device.activeVideoMaxFrameDuration = frameDuration
            }

            let minExposure = device.activeFormat.minExposureDuration
            let maxExposure = device.activeFormat.maxExposureDuration
            let desiredShutter = CMTime(value: 1, timescale: 240)
            let clampedShutter = CMTimeClampToRange(
                desiredShutter,
                range: CMTimeRange(start: minExposure, end: maxExposure)
            )
            if device.isExposureModeSupported(.custom) {
                device.setExposureModeCustom(duration: clampedShutter, iso: AVCaptureDevice.currentISO, completionHandler: nil)
            }

            if device.isFocusModeSupported(.locked) {
                device.focusMode = .locked
            }
            device.unlockForConfiguration()
        } catch {
            // Fallback to default format if locked configuration is unsupported
        }

        return targetFPS
    }

    private func configureSession(ultraWide: Bool) {
        videoQueue.async {
            self.session.beginConfiguration()

            for input in self.session.inputs {
                self.session.removeInput(input)
            }

            let deviceType: AVCaptureDevice.DeviceType = ultraWide ? .builtInUltraWideCamera : .builtInWideAngleCamera
            guard let device = AVCaptureDevice.default(deviceType, for: .video, position: .back),
                  let input = try? AVCaptureDeviceInput(device: device),
                  self.session.canAddInput(input) else {
                DispatchQueue.main.async {
                    self.activeDevice = nil
                    self.isTorchOn = false
                    self.statusText = "Selected camera lens unavailable"
                }
                self.session.commitConfiguration()
                return
            }

            self.activeDevice = device
            self.session.addInput(input)

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            ]
            output.setSampleBufferDelegate(self, queue: self.videoQueue)

            for oldOut in self.session.outputs {
                self.session.removeOutput(oldOut)
            }
            if self.session.canAddOutput(output) {
                self.session.addOutput(output)
            }

            if let conn = output.connection(with: .video), conn.isVideoRotationAngleSupported(90) {
                conn.videoRotationAngle = 90
            }

            self.session.commitConfiguration()

            let configuredFPS = self.configureHighSpeedFormat(for: device)
            DispatchQueue.main.async {
                self.activeFPS = configuredFPS
                self.isTorchOn = false
            }

            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    func connectUDP() {
        udp.connect(host: hostIP.trimmingCharacters(in: .whitespaces), port: port)
        isConnected = true
        statusText = "Connected \(hostIP):\(port)"
        triggerHaptic(.medium)
    }

    func disconnectUDP() {
        udp.disconnect()
        isConnected = false
        statusText = "Disconnected"
        triggerHaptic(.light)
    }

    func sendClick(_ button: String) {
        triggerHaptic(.medium)
        udp.send("CLICK:\(button)")
    }

    func sendScrollDetent(steps: Int) {
        guard steps != 0 else { return }
        DispatchQueue.main.async {
            self.wheelDetentGenerator.selectionChanged()
            self.wheelDetentGenerator.prepare()
        }
        // Negative dy scrolls down on natural drag-up; positive dy scrolls up on drag-down
        let dy = -steps * 3
        udp.send("SCROLL:0,\(dy)")
    }

    private func triggerHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        DispatchQueue.main.async {
            let gen = UIImpactFeedbackGenerator(style: style)
            gen.prepare()
            gen.impactOccurred()
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let now = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let dt = lastFrameTimestamp > 0 ? min(max(now - lastFrameTimestamp, 1.0 / 240.0), 0.1) : (1.0 / max(activeFPS, 60.0))
        lastFrameTimestamp = now

        guard let prevBuffer = previousPixelBuffer else {
            previousPixelBuffer = pixelBuffer
            return
        }

        let request = VNTranslationalImageRegistrationRequest(targetedCVPixelBuffer: pixelBuffer)
        request.regionOfInterest = trackingROI

        var filteredDX: Double = 0
        var filteredDY: Double = 0
        var mag: Double = 0

        do {
            try sequenceHandler.perform([request], on: prevBuffer)
            if let obs = request.results?.first as? VNImageTranslationAlignmentObservation,
               obs.confidence > 0.25 {
                let width = Double(CVPixelBufferGetWidth(pixelBuffer))
                let height = Double(CVPixelBufferGetHeight(pixelBuffer))

                let rawNormX = min(max(Double(obs.alignmentTransform.tx) / max(width, 1.0), -0.15), 0.15)
                let rawNormY = min(max(Double(obs.alignmentTransform.ty) / max(height, 1.0), -0.15), 0.15)

                var screenDX = -rawNormX
                var screenDY = rawNormY

                if flipX { screenDX = -screenDX }
                if flipY { screenDY = -screenDY }

                mag = hypot(screenDX, screenDY)
                if mag >= deadzone {
                    filteredDX = screenDX
                    filteredDY = screenDY
                } else {
                    mag = 0
                }
            }
        } catch {
            // Leave filteredDX/DY at zero on failed registration frames
        }

        if filteredDX == 0 && filteredDY == 0 {
            smoothDX = 0
            smoothDY = 0
        } else {
            let speed = mag / dt
            let accelBoost = 1.0 + acceleration * min(speed * 0.65, 2.2)
            let gain = 950.0 * sensitivity * accelBoost
            let rawMoveX = min(max(filteredDX * gain, -85.0), 85.0)
            let rawMoveY = min(max(filteredDY * gain, -85.0), 85.0)

            let alpha = min(max(0.25 + min(speed * 0.3, 0.45), 0.25), 0.70)
            smoothDX = alpha * rawMoveX + (1.0 - alpha) * smoothDX
            smoothDY = alpha * rawMoveY + (1.0 - alpha) * smoothDY

            if isConnected && (abs(smoothDX) >= 0.40 || abs(smoothDY) >= 0.40) {
                let sx = String(format: "%.2f", smoothDX)
                let sy = String(format: "%.2f", smoothDY)
                udp.send("MOVE:\(sx),\(sy)")
            }
        }

        previousPixelBuffer = pixelBuffer
    }
}

// MARK: - Settings Sheet

struct OptiMouseSettingsView: View {
    @Binding var targetIP: String
    @Binding var targetPort: String
    @Binding var useUltraWide: Bool
    @Binding var flipX: Bool
    @Binding var flipY: Bool
    @Binding var sensitivity: Double
    @Binding var acceleration: Double

    let onApply: () -> Void
    let onLensChange: (Bool) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Connection (UDP)") {
                    TextField("Target IP", text: $targetIP)
                        .keyboardType(.decimalPad)
                    TextField("Port", text: $targetPort)
                        .keyboardType(.numberPad)
                }

                Section("Camera & Axes") {
                    Picker("Lens", selection: $useUltraWide) {
                        Text("0.5x Ultra Wide").tag(true)
                        Text("1x Main").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: useUltraWide) { _, newValue in
                        onLensChange(newValue)
                    }

                    Toggle("Flip X Axis", isOn: $flipX)
                    Toggle("Flip Y Axis", isOn: $flipY)
                }

                Section("Tracking Tuning") {
                    VStack(alignment: .leading) {
                        Text("Sensitivity: \(sensitivity, specifier: "%.1f")x")
                        Slider(value: $sensitivity, in: 0.4...3.5, step: 0.1)
                    }

                    VStack(alignment: .leading) {
                        Text("Flick Acceleration: \(acceleration, specifier: "%.2f")")
                        Slider(value: $acceleration, in: 0.0...1.5, step: 0.05)
                    }
                }
            }
            .navigationTitle("OptiMouse Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        onApply()
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - SwiftUI Interface

struct ContentView: View {
    @StateObject private var tracker = OpticalMouseTracker()
    @AppStorage("targetIP") private var targetIP = "172.20.10.2"
    @AppStorage("targetPort") private var targetPort = "5005"
    @AppStorage("useUltraWide") private var useUltraWide = true
    @AppStorage("flipX") private var flipX = false
    @AppStorage("flipY") private var flipY = false
    @AppStorage("sensitivity") private var sensitivity = 1.4
    @AppStorage("acceleration") private var acceleration = 0.45

    @State private var showSettings = false
    @State private var prevDragY: CGFloat = 0
    @State private var scrollAccumulator: CGFloat = 0
    @State private var wheelVisualOffset: CGFloat = 0

    private let detentStepPoints: CGFloat = 18.0

    var body: some View {
        VStack(spacing: 14) {
            // Top bar: Connect, Status, Light, and Settings Menu trigger
            HStack(spacing: 10) {
                Button(tracker.isConnected ? "Disconnect" : "Connect") {
                    applySettingsToTracker()
                    if tracker.isConnected {
                        tracker.disconnectUDP()
                    } else {
                        tracker.connectUDP()
                    }
                }
                .buttonStyle(.borderedProminent)

                VStack(alignment: .leading, spacing: 2) {
                    Text(tracker.isConnected ? "Connected" : "Disconnected")
                        .font(.subheadline.bold())
                        .foregroundStyle(tracker.isConnected ? .green : .secondary)
                    Text("\(targetIP):\(targetPort) • \(Int(tracker.activeFPS)) FPS")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    tracker.toggleTorch()
                } label: {
                    Image(systemName: tracker.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                        .font(.body.bold())
                }
                .buttonStyle(.bordered)

                Button {
                    showSettings = true
                } label: {
                    Label("Settings", systemImage: "slider.horizontal.3")
                        .font(.subheadline.bold())
                }
                .buttonStyle(.bordered)
            }

            // Main Ergonomic Mouse Deck: Large Left Click | Tactile Scroll Wheel | Right Click
            HStack(spacing: 12) {
                Button {
                    tracker.sendClick("LEFT")
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "computermouse.fill")
                            .font(.title2)
                        Text("LEFT CLICK")
                            .font(.headline.bold())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)

                // Center Tactile Scroll Wheel
                ZStack {
                    RoundedRectangle(cornerRadius: 18)
                        .fill(Color(.secondarySystemBackground))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18)
                                .stroke(Color(.separator), lineWidth: 1)
                        )

                    VStack(spacing: 10) {
                        ForEach(-5...5, id: \.self) { idx in
                            Capsule()
                                .fill(idx == 0 ? Color.accentColor : Color.secondary.opacity(0.45))
                                .frame(width: idx == 0 ? 34 : 24, height: idx == 0 ? 4 : 3)
                        }
                    }
                    .offset(y: wheelVisualOffset)
                    .clipped()

                    VStack {
                        Text("SCROLL")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                        Spacer()
                    }
                    .padding(.top, 8)
                }
                .frame(width: 78)
                .frame(maxHeight: .infinity)
                .contentShape(RoundedRectangle(cornerRadius: 18))
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { value in
                            let deltaY = value.translation.height - prevDragY
                            prevDragY = value.translation.height
                            scrollAccumulator += deltaY

                            withAnimation(.interactiveSpring(response: 0.15, dampingFraction: 0.75)) {
                                wheelVisualOffset = max(-24, min(24, wheelVisualOffset + deltaY * 0.45))
                            }

                            while abs(scrollAccumulator) >= detentStepPoints {
                                if scrollAccumulator >= detentStepPoints {
                                    tracker.sendScrollDetent(steps: 1)
                                    scrollAccumulator -= detentStepPoints
                                } else if scrollAccumulator <= -detentStepPoints {
                                    tracker.sendScrollDetent(steps: -1)
                                    scrollAccumulator += detentStepPoints
                                }
                            }
                        }
                        .onEnded { _ in
                            prevDragY = 0
                            scrollAccumulator = 0
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                                wheelVisualOffset = 0
                            }
                        }
                )

                Button {
                    tracker.sendClick("RIGHT")
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "hand.tap.fill")
                            .font(.title2)
                        Text("RIGHT CLICK")
                            .font(.subheadline.bold())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(.bordered)
                .frame(width: 96)
            }
            .frame(maxHeight: .infinity)
        }
        .padding()
        .sheet(isPresented: $showSettings) {
            OptiMouseSettingsView(
                targetIP: $targetIP,
                targetPort: $targetPort,
                useUltraWide: $useUltraWide,
                flipX: $flipX,
                flipY: $flipY,
                sensitivity: $sensitivity,
                acceleration: $acceleration,
                onApply: {
                    applySettingsToTracker()
                    if tracker.isConnected {
                        tracker.connectUDP()
                    }
                },
                onLensChange: { newLens in
                    tracker.switchLens(ultraWide: newLens)
                }
            )
        }
        .onAppear {
            applySettingsToTracker()
            tracker.startSession()
        }
    }

    private func applySettingsToTracker() {
        tracker.hostIP = targetIP
        tracker.port = UInt16(targetPort) ?? 5005
        tracker.useUltraWide = useUltraWide
        tracker.flipX = flipX
        tracker.flipY = flipY
        tracker.sensitivity = sensitivity
        tracker.acceleration = acceleration
    }
}
