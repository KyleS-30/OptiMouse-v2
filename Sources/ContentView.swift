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

// MARK: - Multi-Point Optical Tracker

final class OpticalMouseTracker: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var isConnected = false
    @Published var statusText = "Disconnected"
    @Published var trackedPoints: [CGPoint] = [] // Normalized (0...1) overlay points

    var hostIP = "172.20.10.2"
    var port: UInt16 = 5005
    var useUltraWide = false
    var flipX = true
    var flipY = true
    var sensitivity: Double = 1.4
    var deadzone: Double = 0.0018
    var smoothing: Double = 0.35

    private let udp = UDPClient()
    private let session = AVCaptureSession()
    private let videoQueue = DispatchQueue(label: "optimouse.camera.queue")
    private var pingTimer: Timer?

    private var previousPixelBuffer: CVPixelBuffer?
    private var currentPoints: [CGPoint] = []
    private var smoothDX: Double = 0
    private var smoothDY: Double = 0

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
        configureSession(ultraWide: ultraWide)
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
                    self.statusText = "Selected camera lens unavailable"
                }
                self.session.commitConfiguration()
                return
            }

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

            self.session.commitConfiguration()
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
        udp.send("PING")
        startPing()
    }

    func disconnectUDP() {
        pingTimer?.invalidate()
        pingTimer = nil
        udp.disconnect()
        isConnected = false
        statusText = "Disconnected"
        triggerHaptic(.light)
    }

    private func startPing() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, self.isConnected else { return }
            self.udp.send("PING")
        }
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

    // Build a 4x4 grid of tracking anchors inside the central 60% of the frame (avoids wide-lens edge warp)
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
        let handler = VNSequenceRequestHandler()

        do {
            try handler.perform([request], on: prevBuffer)
            if let obs = request.results?.first as? VNImageTranslationAlignmentObservation {
                let width = Double(CVPixelBufferGetWidth(pixelBuffer))
                let height = Double(CVPixelBufferGetHeight(pixelBuffer))
                let tx = Double(obs.alignmentTransform.tx) / max(width, 1.0)
                let ty = Double(obs.alignmentTransform.ty) / max(height, 1.0)

                var shifted: [CGPoint] = []
                for pt in currentPoints {
                    var nx = pt.x + tx
                    var ny = pt.y + ty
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

                let mag = hypot(tx, ty)
                var dx = mag >= deadzone ? tx : 0.0
                var dy = mag >= deadzone ? ty : 0.0

                if flipX { dx = -dx }
                if flipY { dy = -dy }

                let scale = 900.0 * sensitivity
                let rawMoveX = dx * scale
                let rawMoveY = dy * scale

                smoothDX = smoothing * rawMoveX + (1.0 - smoothing) * smoothDX
                smoothDY = smoothing * rawMoveY + (1.0 - smoothing) * smoothDY

                if isConnected && (abs(smoothDX) >= 0.4 || abs(smoothDY) >= 0.4) {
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
    @AppStorage("flipX") private var flipX = true
    @AppStorage("flipY") private var flipY = true
    @AppStorage("sensitivity") private var sensitivity = 1.4

    @State private var lastScrollDrag: CGFloat = 0

    var body: some View {
        VStack(spacing: 14) {
            Text("OptiMouse v2")
                .font(.title2.bold())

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

            VStack(alignment: .leading) {
                Text("Sensitivity: \(sensitivity, specifier: "%.1f")x")
                    .font(.caption)
                Slider(value: $sensitivity, in: 0.4...3.0, step: 0.1)
                    .onChange(of: sensitivity) { _, v in tracker.sensitivity = v }
            }

            // Multi-point tracking indicator box
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(.secondarySystemBackground))
                    .frame(height: 110)

                GeometryReader { geo in
                    ForEach(Array(tracker.trackedPoints.enumerated()), id: \.offset) { _, pt in
                        Circle()
                            .fill(.green)
                            .frame(width: 8, height: 8)
                            .position(
                                x: pt.x * geo.size.width,
                                y: (1.0 - pt.y) * geo.size.height
                            )
                    }
                }
                .frame(height: 110)
            }

            // Dedicated Scroll Pad
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(.tertiarySystemFill))
                .frame(height: 90)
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
            tracker.startSession()
        }
    }
}
