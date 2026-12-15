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
    @Published var trackedPoint = CGPoint(x: 0.5, y: 0.5)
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

    // 70% central ROI balances speed with enough surface texture to prevent frame bounce
    private let trackingROI = CGRect(x: 0.15, y: 0.15, width: 0.70, height: 0.70)

    private var previousPixelBuffer: CVPixelBuffer?
    private var smoothDX: Double = 0
    private var smoothDY: Double = 0
    private var activeDevice: AVCaptureDevice?
    private var lastFrameTimestamp: CFTimeInterval = 0

    func startSession() {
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
        DispatchQueue.main.async {
            self.trackedPoint = CGPoint(x: 0.5, y: 0.5)
        }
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

            // Moderate shutter speed (1/240s) keeps fast sweeps crisp without starving the sensor of light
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

    func sendScroll(dx: Double, dy: Double) {
        triggerHaptic(.soft)
        let fmtX = String(format: "%.2f", dx)
        let fmtY = String(format: "%.2f", dy)
        udp.send("SCROLL:\(fmtX),\(fmtY)")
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

                // Clamp per-frame normalized shift to prevent single-frame registration spikes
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

        let dotX = min(max(0.5 + filteredDX * 3.0, 0.15), 0.85)
        let dotY = min(max(0.5 + filteredDY * 3.0, 0.15), 0.85)

        DispatchQueue.main.async {
            self.trackedPoint = CGPoint(x: dotX, y: dotY)
        }

        if filteredDX == 0 && filteredDY == 0 {
            // Immediately bleed off residual velocity when stationary so cursor doesn't drift or bounce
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

    @State private var lastScrollDrag: CGFloat = 0

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("OptiMouse v2")
                    .font(.title2.bold())
                Text("\(Int(tracker.activeFPS)) FPS")
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.green.opacity(0.18))
                    .clipShape(Capsule())
                Spacer()
                Button {
                    tracker.toggleTorch()
                } label: {
                    Label(tracker.isTorchOn ? "Light On" : "Light", systemImage: tracker.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                }
                .buttonStyle(.bordered)
            }

            Text(tracker.statusText)
                .font(.subheadline)
                .foregroundStyle(tracker.isConnected ? .green : .secondary)

            HStack {
                TextField("Target IP", text: $targetIP)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.decimalPad)
                TextField("Port", text: $targetPort)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                    .keyboardType(.numberPad)
            }

            HStack(spacing: 12) {
                Button(tracker.isConnected ? "Disconnect" : "Connect") {
                    tracker.hostIP = targetIP
                    tracker.port = UInt16(targetPort) ?? 5005
                    tracker.useUltraWide = useUltraWide
                    tracker.flipX = flipX
                    tracker.flipY = flipY
                    tracker.sensitivity = sensitivity
                    tracker.acceleration = acceleration
                    if tracker.isConnected {
                        tracker.disconnectUDP()
                    } else {
                        tracker.connectUDP()
                    }
                }
                .buttonStyle(.borderedProminent)

                Picker("Lens", selection: $useUltraWide) {
                    Text("0.5x Ultra Wide").tag(true)
                    Text("1x Main").tag(false)
                }
                .pickerStyle(.segmented)
                .onChange(of: useUltraWide) { _, newValue in
                    tracker.switchLens(ultraWide: newValue)
                }
            }

            HStack(spacing: 16) {
                Toggle("Flip X", isOn: $flipX)
                Toggle("Flip Y", isOn: $flipY)
            }
            .onChange(of: flipX) { _, v in tracker.flipX = v }
            .onChange(of: flipY) { _, v in tracker.flipY = v }

            VStack(alignment: .leading, spacing: 6) {
                Text("Sensitivity: \(sensitivity, specifier: "%.1f")x")
                    .font(.caption)
                Slider(value: $sensitivity, in: 0.4...3.5, step: 0.1)
                    .onChange(of: sensitivity) { _, v in tracker.sensitivity = v }

                Text("Flick Acceleration: \(acceleration, specifier: "%.2f")")
                    .font(.caption)
                Slider(value: $acceleration, in: 0.0...1.5, step: 0.05)
                    .onChange(of: acceleration) { _, v in tracker.acceleration = v }
            }

            // Headless Tracking Telemetry Pad (no live camera feed)
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(.secondarySystemBackground))
                    .frame(height: 110)

                GeometryReader { geo in
                    Circle()
                        .fill(.green)
                        .frame(width: 10, height: 10)
                        .position(
                            x: tracker.trackedPoint.x * geo.size.width,
                            y: tracker.trackedPoint.y * geo.size.height
                        )
                }
                .frame(height: 110)
            }

            // Dedicated Scroll Pad
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(.tertiarySystemFill))
                .frame(height: 85)
                .overlay(Text("Drag Vertically to Scroll").font(.footnote).foregroundStyle(.secondary))
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            let delta = value.translation.height - lastScrollDrag
                            lastScrollDrag = value.translation.height
                            let scrollSteps = Double(delta) / 14.0
                            if abs(scrollSteps) >= 0.25 {
                                tracker.sendScroll(dx: 0, dy: scrollSteps)
                            }
                        }
                        .onEnded { _ in
                            lastScrollDrag = 0
                        }
                )

            HStack(spacing: 16) {
                Button("Left Click") {
                    tracker.sendClick("LEFT")
                }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity, minHeight: 54)

                Button("Right Click") {
                    tracker.sendClick("RIGHT")
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity, minHeight: 54)
            }
        }
        .padding()
        .onAppear {
            tracker.hostIP = targetIP
            tracker.port = UInt16(targetPort) ?? 5005
            tracker.useUltraWide = useUltraWide
            tracker.flipX = flipX
            tracker.flipY = flipY
            tracker.sensitivity = sensitivity
            tracker.acceleration = acceleration
            tracker.startSession()
        }
    }
}
