import AVFoundation
import Network
import SwiftUI
import UIKit
import Vision

// MARK: - UDP Client

final class UDPClient {
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "optimouse.udp.queue")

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

// MARK: - Camera Preview View

struct CameraPreviewView: UIViewRepresentable {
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

// MARK: - Multi-Point Optical Tracker

final class OpticalMouseTracker: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var isConnected = false
    @Published var statusText = "Disconnected"
    @Published var trackedPoints: [CGPoint] = [] // Screen-space (0...1) overlay points
    @Published var isTorchOn = false

    let session = AVCaptureSession()

    var hostIP = "172.20.10.2"
    var port: UInt16 = 5005
    var useUltraWide = false
    var flipX = false
    var flipY = false
    var sensitivity: Double = 1.4
    var acceleration: Double = 0.35 // 0.0 = linear, higher = faster flicks
    var deadzone: Double = 0.0012
    var smoothing: Double = 0.28

    private let udp = UDPClient()
    private let videoQueue = DispatchQueue(label: "optimouse.camera.queue")
    private let sequenceHandler = VNSequenceRequestHandler()

    private var previousPixelBuffer: CVPixelBuffer?
    private var currentPoints: [CGPoint] = []
    private var smoothDX: Double = 0
    private var smoothDY: Double = 0
    private var activeDevice: AVCaptureDevice?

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
        currentPoints = []
        smoothDX = 0
        smoothDY = 0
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

    private func configureSession(ultraWide: Bool) {
        videoQueue.async {
            self.session.beginConfiguration()
            self.session.sessionPreset = .vga640x480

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
            DispatchQueue.main.async {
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

    // Build a 4x4 grid of tracking anchors inside the central 60% of the preview (avoids wide-lens edge warp)
    private func seedGridPoints() -> [CGPoint] {
        var pts: [CGPoint] = []
        let cols = 4
        let rows = 4
        let minCoord = 0.20
        let span = 0.60
        for r in 0..<rows {
            for c in 0..<cols {
                let x = minCoord + span * (Double(c) / Double(cols - 1))
                let y = minCoord + span * (Double(r) / Double(rows - 1))
                pts.append(CGPoint(x: x, y: y))
            }
        }
        return pts
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        if currentPoints.isEmpty {
            currentPoints = seedGridPoints()
        }

        guard let prevBuffer = previousPixelBuffer else {
            previousPixelBuffer = copyPixelBuffer(pixelBuffer)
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

                // Match screen horizontal (X) and vertical (Y) axes to portrait phone motion
                var screenDX = -normY
                var screenDY = -normX

                if flipX { screenDX = -screenDX }
                if flipY { screenDY = -screenDY }

                let mag = hypot(screenDX, screenDY)
                let filteredDX = mag >= deadzone ? screenDX : 0.0
                let filteredDY = mag >= deadzone ? screenDY : 0.0

                var shifted: [CGPoint] = []
                for pt in currentPoints {
                    var nx = pt.x + filteredDX * 2.5
                    var ny = pt.y + filteredDY * 2.5
                    if nx < 0.12 || nx > 0.88 || ny < 0.12 || ny > 0.88 {
                        nx = min(max(0.20 + Double.random(in: 0...0.60), 0.2), 0.8)
                        ny = min(max(0.20 + Double.random(in: 0...0.60), 0.2), 0.8)
                    }
                    shifted.append(CGPoint(x: nx, y: ny))
                }
                currentPoints = shifted

                DispatchQueue.main.async {
                    self.trackedPoints = shifted
                }

                // Pointer acceleration: boosts faster motion relative to slow, precise movement
                let speedFactor = 1.0 + acceleration * min(mag * 45.0, 2.5)
                let scale = 1100.0 * sensitivity * speedFactor
                let rawMoveX = filteredDX * scale
                let rawMoveY = filteredDY * scale

                smoothDX = smoothing * rawMoveX + (1.0 - smoothing) * smoothDX
                smoothDY = smoothing * rawMoveY + (1.0 - smoothing) * smoothDY

                if abs(filteredDX) == 0 && abs(filteredDY) == 0 {
                    smoothDX *= 0.5
                    smoothDY *= 0.5
                }

                if isConnected && (abs(smoothDX) >= 0.35 || abs(smoothDY) >= 0.35) {
                    let sx = String(format: "%.2f", smoothDX)
                    let sy = String(format: "%.2f", smoothDY)
                    udp.send("MOVE:\(sx),\(sy)")
                }
            }
        } catch {
            // Skip frame if registration fails on low-texture surfaces
        }

        previousPixelBuffer = copyPixelBuffer(pixelBuffer)
    }

    private func copyPixelBuffer(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        var copy: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            format,
            nil,
            &copy
        )
        guard status == kCVReturnSuccess, let dst = copy else { return nil }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        let planeCount = CVPixelBufferGetPlaneCount(source)
        if planeCount > 0 {
            for p in 0..<planeCount {
                if let srcBase = CVPixelBufferGetBaseAddressOfPlane(source, p),
                   let dstBase = CVPixelBufferGetBaseAddressOfPlane(dst, p) {
                    let bpr = CVPixelBufferGetBytesPerRowOfPlane(source, p)
                    let h = CVPixelBufferGetHeightOfPlane(source, p)
                    memcpy(dstBase, srcBase, bpr * h)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(dst, [])
        CVPixelBufferUnlockBaseAddress(source, .readOnly)
        return dst
    }
}

// MARK: - SwiftUI Interface

struct ContentView: View {
    @StateObject private var tracker = OpticalMouseTracker()
    @AppStorage("targetIP") private var targetIP = "172.20.10.2"
    @AppStorage("targetPort") private var targetPort = "5005"
    @AppStorage("useUltraWide") private var useUltraWide = false
    @AppStorage("flipX") private var flipX = false
    @AppStorage("flipY") private var flipY = false
    @AppStorage("sensitivity") private var sensitivity = 1.4
    @AppStorage("acceleration") private var acceleration = 0.35

    @State private var lastScrollDrag: CGFloat = 0

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("OptiMouse v2")
                    .font(.title2.bold())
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
                    Text("1x Main").tag(false)
                    Text("0.5x Ultra Wide").tag(true)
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
                Slider(value: $sensitivity, in: 0.4...3.0, step: 0.1)
                    .onChange(of: sensitivity) { _, v in tracker.sensitivity = v }

                Text("Acceleration: \(acceleration, specifier: "%.2f")")
                    .font(.caption)
                Slider(value: $acceleration, in: 0.0...1.5, step: 0.05)
                    .onChange(of: acceleration) { _, v in tracker.acceleration = v }
            }

            // Live Camera Feed + Multi-Point Overlay
            ZStack {
                CameraPreviewView(session: tracker.session)
                    .frame(height: 140)
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                GeometryReader { geo in
                    ForEach(Array(tracker.trackedPoints.enumerated()), id: \.offset) { _, pt in
                        Circle()
                            .fill(.green)
                            .frame(width: 8, height: 8)
                            .position(
                                x: pt.x * geo.size.width,
                                y: pt.y * geo.size.height
                            )
                    }
                }
                .frame(height: 140)
            }

            // Dedicated Scroll Pad
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(.tertiarySystemFill))
                .frame(height: 75)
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
                .frame(maxWidth: .infinity, minHeight: 50)

                Button("Right Click") {
                    tracker.sendClick("RIGHT")
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity, minHeight: 50)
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
