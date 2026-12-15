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

// MARK: - Settings Camera Preview

struct SettingsCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.previewLayer.session = session
        if let conn = uiView.previewLayer.connection, conn.isVideoRotationAngleSupported(90) {
            conn.videoRotationAngle = 90
        }
    }

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}

// MARK: - Optical Mouse Tracker

final class OpticalMouseTracker: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var isConnected = false
    @Published var statusText = "Disconnected"
    @Published var activeFPS: Int = 60
    @Published var isTorchOn = false
    @Published var lastDeltaText = "dx: 0.00  dy: 0.00"

    let session = AVCaptureSession()

    var hostIP = "172.20.10.2"
    var port: UInt16 = 5005
    var targetFPS: Int = 60
    var useUltraWide = true
    var torchBrightness: Double = 0.75
    var flipX = false
    var flipY = false
    var sensitivity: Double = 1.6
    var acceleration: Double = 1.4
    var smoothing: Double = 0.50
    var deadzone: Double = 0.0005
    var scrollSpeed: Double = 1.0

    private let udp = UDPClient()
    private let videoQueue = DispatchQueue(label: "optimouse.camera.queue", qos: .userInteractive)
    private let sequenceHandler = VNSequenceRequestHandler()
    private let wheelDetentGenerator = UISelectionFeedbackGenerator()

    private var previousPixelBuffer: CVPixelBuffer?
    private var smoothDX: Double = 0
    private var smoothDY: Double = 0
    private var remainderX: Double = 0
    private var remainderY: Double = 0
    private var activeDevice: AVCaptureDevice?
    private var lastFrameTimestamp: CFTimeInterval = 0

    func startSession() {
        DispatchQueue.main.async {
            self.wheelDetentGenerator.prepare()
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession(ultraWide: useUltraWide, fps: targetFPS)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                if granted {
                    DispatchQueue.main.async {
                        self.configureSession(ultraWide: self.useUltraWide, fps: self.targetFPS)
                    }
                }
            }
        default:
            statusText = "Camera access denied"
        }
    }

    func reconfigureCamera(ultraWide: Bool, fps: Int) {
        useUltraWide = ultraWide
        targetFPS = fps
        previousPixelBuffer = nil
        smoothDX = 0
        smoothDY = 0
        remainderX = 0
        remainderY = 0
        lastFrameTimestamp = 0
        configureSession(ultraWide: ultraWide, fps: fps)
    }

    func toggleTorch() {
        videoQueue.async {
            guard let device = self.activeDevice, device.hasTorch else { return }
            let nextState = !device.isTorchActive
            do {
                try device.lockForConfiguration()
                if nextState {
                    let level = Float(min(max(self.torchBrightness, 0.05), Double(AVCaptureDevice.maxAvailableTorchLevel)))
                    try device.setTorchModeOn(level: level)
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

    func setTorchLevel(_ brightness: Double) {
        torchBrightness = brightness
        videoQueue.async {
            guard let device = self.activeDevice, device.hasTorch, device.isTorchActive else { return }
            do {
                try device.lockForConfiguration()
                let level = Float(min(max(brightness, 0.05), Double(AVCaptureDevice.maxAvailableTorchLevel)))
                try device.setTorchModeOn(level: level)
                device.unlockForConfiguration()
            } catch {
                // Ignore torch lock errors
            }
        }
    }

    private func applyFrameRate(for device: AVCaptureDevice, requestedFPS: Int) -> Int {
        let desired = Double(requestedFPS)
        var chosenFormat: AVCaptureDevice.Format?
        var bestMatchFPS: Double = 30.0

        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width <= 1920 else { continue }
            for range in format.videoSupportedFrameRateRanges {
                if range.minFrameRate <= desired && desired <= range.maxFrameRate {
                    chosenFormat = format
                    bestMatchFPS = desired
                    break
                }
                if range.maxFrameRate > bestMatchFPS {
                    chosenFormat = format
                    bestMatchFPS = min(range.maxFrameRate, desired)
                }
            }
            if bestMatchFPS == desired { break }
        }

        let finalFPS = Int(round(bestMatchFPS))

        do {
            try device.lockForConfiguration()
            if let chosenFormat {
                device.activeFormat = chosenFormat
                let duration = CMTime(value: 1, timescale: CMTimeScale(finalFPS))
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            device.unlockForConfiguration()
        } catch {
            // Keep existing configuration if format lock fails
        }

        return finalFPS
    }

    private func configureSession(ultraWide: Bool, fps: Int) {
        videoQueue.async {
            let wasTorchOn = self.isTorchOn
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

            let appliedFPS = self.applyFrameRate(for: device, requestedFPS: fps)

            if wasTorchOn, device.hasTorch {
                do {
                    try device.lockForConfiguration()
                    let level = Float(min(max(self.torchBrightness, 0.05), Double(AVCaptureDevice.maxAvailableTorchLevel)))
                    try device.setTorchModeOn(level: level)
                    device.unlockForConfiguration()
                } catch {
                    DispatchQueue.main.async {
                        self.isTorchOn = false
                    }
                }
            } else {
                DispatchQueue.main.async {
                    self.isTorchOn = false
                }
            }

            DispatchQueue.main.async {
                self.activeFPS = appliedFPS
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

    func sendScrollStep(direction: Int) {
        guard direction != 0 else { return }
        DispatchQueue.main.async {
            self.wheelDetentGenerator.selectionChanged()
            self.wheelDetentGenerator.prepare()
        }
        let stepAmount = max(1.0, 3.0 * scrollSpeed) * Double(-direction)
        let formatted = String(format: "%.2f", stepAmount)
        udp.send("SCROLL:0,\(formatted)")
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
        let dt = lastFrameTimestamp > 0 ? min(max(now - lastFrameTimestamp, 1.0 / 240.0), 0.1) : (1.0 / Double(max(activeFPS, 30)))
        lastFrameTimestamp = now

        guard let prevBuffer = previousPixelBuffer else {
            previousPixelBuffer = pixelBuffer
            return
        }

        let request = VNTranslationalImageRegistrationRequest(targetedCVPixelBuffer: pixelBuffer)

        do {
            try sequenceHandler.perform([request], on: prevBuffer)
            if let obs = request.results?.first as? VNImageTranslationAlignmentObservation {
                let width = Double(CVPixelBufferGetWidth(pixelBuffer))
                let height = Double(CVPixelBufferGetHeight(pixelBuffer))

                let normX = Double(obs.alignmentTransform.tx) / max(width, 1.0)
                let normY = Double(obs.alignmentTransform.ty) / max(height, 1.0)

                var screenDX = -normX
                var screenDY = normY

                if flipX { screenDX = -screenDX }
                if flipY { screenDY = -screenDY }

                let mag = hypot(screenDX, screenDY)
                let filteredDX = mag >= deadzone ? screenDX : 0.0
                let filteredDY = mag >= deadzone ? screenDY : 0.0

                let speed = mag / dt

                let precisionDamping = min(max(0.32 + (speed / 0.25) * 0.68, 0.32), 1.0)
                let excessSpeed = max(0.0, speed - 0.22)
                let flickBoost = 1.0 + acceleration * pow(min(excessSpeed * 2.4, 4.5), 1.85)
                let effectiveGain = 1400.0 * sensitivity * precisionDamping * flickBoost

                let targetDX = filteredDX * effectiveGain
                let targetDY = filteredDY * effectiveGain

                let dynamicAlpha = speed > 0.45 ? 0.92 : min(max(smoothing, 0.12), 0.85)
                smoothDX = dynamicAlpha * targetDX + (1.0 - dynamicAlpha) * smoothDX
                smoothDY = dynamicAlpha * targetDY + (1.0 - dynamicAlpha) * smoothDY

                if filteredDX == 0 && filteredDY == 0 {
                    smoothDX *= 0.3
                    smoothDY *= 0.3
                    if abs(smoothDX) < 0.1 { smoothDX = 0 }
                    if abs(smoothDY) < 0.1 { smoothDY = 0 }
                }

                remainderX += smoothDX
                remainderY += smoothDY

                let sendX = abs(remainderX) >= 0.35 ? remainderX : 0.0
                let sendY = abs(remainderY) >= 0.35 ? remainderY : 0.0

                if sendX != 0 { remainderX = 0 }
                if sendY != 0 { remainderY = 0 }

                DispatchQueue.main.async {
                    self.lastDeltaText = String(format: "dx: %.2f  dy: %.2f", sendX, sendY)
                }

                if isConnected && (sendX != 0 || sendY != 0) {
                    let sx = String(format: "%.2f", sendX)
                    let sy = String(format: "%.2f", sendY)
                    udp.send("MOVE:\(sx),\(sy)")
                }
            }
        } catch {
            // Skip frame if registration fails on low-texture surfaces
        }

        previousPixelBuffer = pixelBuffer
    }
}

// MARK: - Settings Sheet

struct OptiMouseSettingsView: View {
    let session: AVCaptureSession
    @Binding var targetIP: String
    @Binding var targetPort: String
    @Binding var useUltraWide: Bool
    @Binding var targetFPS: Int
    @Binding var torchBrightness: Double
    @Binding var flipX: Bool
    @Binding var flipY: Bool
    @Binding var sensitivity: Double
    @Binding var acceleration: Double
    @Binding var smoothing: Double
    @Binding var deadzone: Double
    @Binding var scrollSpeed: Double

    let onApply: () -> Void
    let onCameraChange: (Bool, Int) -> Void
    let onBrightnessChange: (Double) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Camera View (Diagnostic)") {
                    SettingsCameraPreview(session: session)
                        .frame(height: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                    VStack(alignment: .leading) {
                        Text("Flashlight Brightness: \(Int(torchBrightness * 100))%")
                        Slider(value: $torchBrightness, in: 0.1...1.0, step: 0.05)
                            .onChange(of: torchBrightness) { _, newBrightness in
                                onBrightnessChange(newBrightness)
                            }
                    }
                }

                Section("Connection (UDP)") {
                    TextField("Target IP", text: $targetIP)
                        .keyboardType(.decimalPad)
                    TextField("Port", text: $targetPort)
                        .keyboardType(.numberPad)
                }

                Section("Lens, Frame Rate & Axes") {
                    Picker("Lens", selection: $useUltraWide) {
                        Text("0.5x Ultra Wide").tag(true)
                        Text("1x Main").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: useUltraWide) { _, newLens in
                        onCameraChange(newLens, targetFPS)
                    }

                    Picker("Frame Rate", selection: $targetFPS) {
                        Text("30 FPS").tag(30)
                        Text("60 FPS").tag(60)
                        Text("120 FPS").tag(120)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: targetFPS) { _, newFPS in
                        onCameraChange(useUltraWide, newFPS)
                    }

                    Toggle("Flip X Axis", isOn: $flipX)
                    Toggle("Flip Y Axis", isOn: $flipY)
                }

                Section("Manual Tuning") {
                    VStack(alignment: .leading) {
                        Text("Base Sensitivity (Slow Precision): \(sensitivity, specifier: "%.1f")x")
                        Slider(value: $sensitivity, in: 0.4...4.0, step: 0.1)
                    }

                    VStack(alignment: .leading) {
                        Text("Fast Flick Boost (3-TV Sweep): \(acceleration, specifier: "%.2f")")
                        Slider(value: $acceleration, in: 0.0...3.0, step: 0.05)
                    }

                    VStack(alignment: .leading) {
                        Text("Slow-Move Smoothing: \(smoothing, specifier: "%.2f")")
                        Slider(value: $smoothing, in: 0.1...0.95, step: 0.05)
                    }

                    VStack(alignment: .leading) {
                        Text("Deadzone: \(deadzone, specifier: "%.4f")")
                        Slider(value: $deadzone, in: 0.0...0.005, step: 0.0002)
                    }

                    VStack(alignment: .leading) {
                        Text("Scroll Speed: \(scrollSpeed, specifier: "%.1f")x")
                        Slider(value: $scrollSpeed, in: 0.5...3.0, step: 0.1)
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
    @AppStorage("targetFPS") private var targetFPS = 60
    @AppStorage("torchBrightness") private var torchBrightness = 0.75
    @AppStorage("flipX") private var flipX = false
    @AppStorage("flipY") private var flipY = false
    @AppStorage("sensitivity") private var sensitivity = 1.6
    @AppStorage("acceleration") private var acceleration = 1.4
    @AppStorage("smoothing") private var smoothing = 0.50
    @AppStorage("deadzone") private var deadzone = 0.0005
    @AppStorage("scrollSpeed") private var scrollSpeed = 1.0

    @State private var showSettings = false
    @State private var prevDragY: CGFloat = 0
    @State private var scrollAccumulator: CGFloat = 0
    @State private var totalWheelTurns: Int = 0

    private let detentStepPoints: CGFloat = 16.0

    var body: some View {
        VStack(spacing: 14) {
            // Top bar: Connect, Status, Light, and Settings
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
                    Text("\(targetIP):\(targetPort) • \(tracker.activeFPS) FPS")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    tracker.torchBrightness = torchBrightness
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

            // Equal-Sized Left Click | Endless Tactile Scroll Wheel | Equal-Sized Right Click
            HStack(spacing: 12) {
                Button {
                    tracker.sendClick("LEFT")
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "computermouse.fill")
                            .font(.title2)
                        Text("LEFT CLICK")
                            .font(.headline.bold())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Endless Scroll Wheel with Tactile Detent Clicks
                ZStack {
                    RoundedRectangle(cornerRadius: 18)
                        .fill(Color(.secondarySystemBackground))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18)
                                .stroke(Color(.separator), lineWidth: 1)
                        )

                    VStack(spacing: 12) {
                        ForEach(-7...7, id: \.self) { idx in
                            let phase = ((idx + totalWheelTurns) % 4 + 4) % 4
                            Capsule()
                                .fill(phase == 0 ? Color.accentColor : Color.secondary.opacity(0.45))
                                .frame(width: phase == 0 ? 34 : 24, height: phase == 0 ? 4 : 3)
                        }
                    }

                    VStack {
                        Text("SCROLL")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                        Spacer()
                        Text("\(totalWheelTurns)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.bottom, 8)
                    }
                    .padding(.top, 8)
                }
                .frame(width: 78)
                .frame(maxHeight: .infinity)
                .contentShape(RoundedRectangle(cornerRadius: 18))
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            let deltaY = value.translation.height - prevDragY
                            prevDragY = value.translation.height
                            scrollAccumulator += deltaY

                            while abs(scrollAccumulator) >= detentStepPoints {
                                if scrollAccumulator >= detentStepPoints {
                                    totalWheelTurns += 1
                                    tracker.sendScrollStep(direction: 1)
                                    scrollAccumulator -= detentStepPoints
                                } else if scrollAccumulator <= -detentStepPoints {
                                    totalWheelTurns -= 1
                                    tracker.sendScrollStep(direction: -1)
                                    scrollAccumulator += detentStepPoints
                                }
                            }
                        }
                        .onEnded { _ in
                            prevDragY = 0
                        }
                )

                Button {
                    tracker.sendClick("RIGHT")
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "hand.tap.fill")
                            .font(.title2)
                        Text("RIGHT CLICK")
                            .font(.headline.bold())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxHeight: .infinity)
        }
        .padding()
        .sheet(isPresented: $showSettings) {
            OptiMouseSettingsView(
                session: tracker.session,
                targetIP: $targetIP,
                targetPort: $targetPort,
                useUltraWide: $useUltraWide,
                targetFPS: $targetFPS,
                torchBrightness: $torchBrightness,
                flipX: $flipX,
                flipY: $flipY,
                sensitivity: $sensitivity,
                acceleration: $acceleration,
                smoothing: $smoothing,
                deadzone: $deadzone,
                scrollSpeed: $scrollSpeed,
                onApply: {
                    applySettingsToTracker()
                    if tracker.isConnected {
                        tracker.connectUDP()
                    }
                },
                onCameraChange: { newLens, newFPS in
                    tracker.reconfigureCamera(ultraWide: newLens, fps: newFPS)
                },
                onBrightnessChange: { newBrightness in
                    tracker.setTorchLevel(newBrightness)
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
        tracker.targetFPS = targetFPS
        tracker.torchBrightness = torchBrightness
        tracker.flipX = flipX
        tracker.flipY = flipY
        tracker.sensitivity = sensitivity
        tracker.acceleration = acceleration
        tracker.smoothing = smoothing
        tracker.deadzone = deadzone
        tracker.scrollSpeed = scrollSpeed
    }
}
