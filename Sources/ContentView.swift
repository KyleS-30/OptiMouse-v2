import SwiftUI
import AVFoundation
import CoreVideo
import Vision
import Network
import CoreMotion
import UIKit

struct ContentView: View {
    @StateObject private var tracker = MouseTracker()
    @AppStorage("savedIP") private var ipAddress: String = "172.20.10.2"
    @AppStorage("savedSensitivity") private var sensitivity: Double = 1.25
    @State private var flashlightEnabled: Bool = true

    var body: some View {
        VStack(spacing: 12) {
            Text("OptiMouse")
                .font(.title2.bold())

            HStack(spacing: 8) {
                TextField("PC IPv4 Address", text: $ipAddress)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.decimalPad)

                Button("Connect") {
                    tracker.connect(host: ipAddress, port: 5005)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
            }
            .padding(.horizontal)

            ZStack {
                CameraPreviewView(session: tracker.captureSession)
                    .frame(height: 190)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(tracker.isLifted ? Color.orange : Color.cyan, lineWidth: 2)
                    )

                Circle()
                    .stroke(Color.cyan.opacity(0.8), lineWidth: 1.5)
                    .frame(width: 36, height: 36)

                Circle()
                    .fill(tracker.isLifted ? Color.orange : Color.green)
                    .frame(width: 14, height: 14)
                    .offset(
                        x: CGFloat(max(-75, min(75, tracker.visualOffsetX * 8))),
                        y: CGFloat(max(-75, min(75, tracker.visualOffsetY * 8)))
                    )

                VStack {
                    Spacer()
                    HStack {
                        Text(String(format: "dX: %.1f  dY: %.1f", tracker.visualOffsetX, tracker.visualOffsetY))
                        Spacer()
                        Text("FPS: \(tracker.fps)")
                    }
                    .font(.caption.monospacedDigit().bold())
                    .padding(6)
                    .background(Color.black.opacity(0.65))
                    .foregroundColor(.white)
                    .cornerRadius(8)
                    .padding(8)
                }
            }
            .frame(height: 190)
            .padding(.horizontal)

            VStack(spacing: 8) {
                Toggle("Rear Flashlight (Low Heat)", isOn: $flashlightEnabled)
                    .onChange(of: flashlightEnabled) {
                        tracker.setTorchEnabled(flashlightEnabled)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Speed")
                        Spacer()
                        Text(String(format: "%.2fx", sensitivity))
                            .monospacedDigit()
                    }
                    .font(.subheadline)

                    Slider(value: $sensitivity, in: 0.5...3.5, step: 0.05)
                        .onChange(of: sensitivity) {
                            tracker.sensitivity = sensitivity
                        }
                }
            }
            .padding(.horizontal)

            HStack(spacing: 14) {
                Button(action: { tracker.sendPacket("CLICK:LEFT") }) {
                    Text("LEFT CLICK")
                        .font(.headline)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.blue.opacity(0.2))
                        .cornerRadius(14)
                }

                Button(action: { tracker.sendPacket("CLICK:RIGHT") }) {
                    Text("RIGHT CLICK")
                        .font(.headline)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.orange.opacity(0.2))
                        .cornerRadius(14)
                }
            }
            .padding(.horizontal)

            Text(tracker.statusText)
                .font(.footnote.bold())
                .foregroundColor(tracker.statusColor)
                .padding(.bottom, 6)
        }
        .padding(.top, 10)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            tracker.sensitivity = sensitivity
            tracker.setTorchEnabled(flashlightEnabled)
            tracker.start(host: ipAddress, port: 5005)
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            tracker.stop()
        }
    }
}

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> VideoPreviewUIView {
        let view = VideoPreviewUIView()
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: VideoPreviewUIView, context: Context) {
        if uiView.videoPreviewLayer.session !== session {
            uiView.videoPreviewLayer.session = session
        }
    }
}

final class VideoPreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var videoPreviewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}

final class MouseTracker: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var statusText: String = "Starting..."
    @Published var statusColor: Color = .yellow
    @Published var visualOffsetX: Double = 0
    @Published var visualOffsetY: Double = 0
    @Published var isLifted: Bool = false
    @Published var fps: Int = 0

    var sensitivity: Double = 1.25
    let captureSession = AVCaptureSession()

    private let videoQueue = DispatchQueue(label: "optimouse.video.queue")
    private let networkQueue = DispatchQueue(label: "optimouse.network.queue")
    private let motionManager = CMMotionManager()
    private let sequenceHandler = VNSequenceRequestHandler()

    private var connection: NWConnection?
    private var heartbeatTimer: Timer?
    private var previousPixelBuffer: CVPixelBuffer?
    private var isConnected: Bool = false
    private var isTorchEnabled: Bool = true
    private var activeTarget: String = ""

    private var smoothX: Double = 0
    private var smoothY: Double = 0
    private var accumX: Double = 0
    private var accumY: Double = 0

    private var frameCount: Int = 0
    private var lastFpsTime: Date = Date()

    func start(host: String, port: UInt16) {
        setupMotion()
        setupCamera()
        connect(host: host, port: port)
        startHeartbeat()
    }

    func stop() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        motionManager.stopDeviceMotionUpdates()
        if captureSession.isRunning {
            captureSession.stopRunning()
        }
        applyTorch(on: false)
        connection?.cancel()
    }

    private func startHeartbeat() {
        DispatchQueue.main.async {
            self.heartbeatTimer?.invalidate()
            self.heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                self?.sendPacket("PING")
            }
        }
    }

    func setTorchEnabled(_ enabled: Bool) {
        isTorchEnabled = enabled
        applyTorch(on: enabled && captureSession.isRunning)
    }

    func connect(host: String, port: UInt16) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
            updateStatus("Invalid IP or Port", color: .red)
            return
        }

        connection?.cancel()
        isConnected = false
        activeTarget = "\(trimmedHost):\(port)"
        updateStatus("Connecting (\(activeTarget))...", color: .yellow)

        let newConnection = NWConnection(host: NWEndpoint.Host(trimmedHost), port: nwPort, using: .udp)

        newConnection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.isConnected = true
                if !self.isLifted {
                    self.updateStatus("Connected (\(self.activeTarget))", color: .green)
                }
            case .waiting(let error):
                self.isConnected = false
                self.updateStatus("Waiting: \(error.localizedDescription)", color: .yellow)
            case .failed(let error):
                self.isConnected = false
                self.updateStatus("Failed: \(error.localizedDescription)", color: .red)
            default:
                break
            }
        }

        connection = newConnection
        newConnection.start(queue: networkQueue)
    }

    func sendPacket(_ message: String) {
        guard let connection = connection, isConnected else { return }
        let payload = (message + "\n").data(using: .utf8) ?? Data()
        connection.send(content: payload, completion: .contentProcessed { _ in })
    }

    private func setupMotion() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 60.0
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self = self, let m = motion else { return }
            let g = m.gravity
            let totalG = sqrt(g.x * g.x + g.y * g.y + g.z * g.z)
            let liftedNow = abs(totalG - 1.0) > 0.75 || g.z > -0.45

            if liftedNow != self.isLifted {
                self.isLifted = liftedNow
                if liftedNow {
                    self.videoQueue.async {
                        self.smoothX = 0
                        self.smoothY = 0
                        self.accumX = 0
                        self.accumY = 0
                        self.previousPixelBuffer = nil
                    }
                    self.updateVisuals(x: 0, y: 0)
                    self.updateStatus("PAUSED (PHONE LIFTED)", color: .orange)
                } else if self.isConnected {
                    self.updateStatus("Connected (\(self.activeTarget))", color: .green)
                }
            }
        }
    }

    private func setupCamera() {
        guard captureSession.inputs.isEmpty else {
            if !captureSession.isRunning {
                videoQueue.async {
                    self.captureSession.startRunning()
                    DispatchQueue.main.async { self.applyTorch(on: self.isTorchEnabled) }
                }
            }
            return
        }

        captureSession.beginConfiguration()
        captureSession.sessionPreset = .vga640x480

        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: camera),
              captureSession.canAddInput(input) else {
            captureSession.commitConfiguration()
            updateStatus("Camera Unavailable", color: .red)
            return
        }

        captureSession.addInput(input)

        if (try? camera.lockForConfiguration()) != nil {
            if camera.isFocusModeSupported(.continuousAutoFocus) {
                camera.focusMode = .continuousAutoFocus
            }
            if camera.isExposureModeSupported(.continuousAutoExposure) {
                camera.exposureMode = .continuousAutoExposure
            }
            camera.unlockForConfiguration()
        }

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: videoQueue)

        if captureSession.canAddOutput(output) {
            captureSession.addOutput(output)
        }

        captureSession.commitConfiguration()

        videoQueue.async {
            self.captureSession.startRunning()
            DispatchQueue.main.async { self.applyTorch(on: self.isTorchEnabled) }
        }
    }

    private func applyTorch(on: Bool) {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              device.hasTorch else { return }
        if (try? device.lockForConfiguration()) != nil {
            if on {
                try? device.setTorchModeOn(level: 0.08)
            } else {
                device.torchMode = .off
            }
            device.unlockForConfiguration()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        frameCount += 1
        let now = Date()
        if now.timeIntervalSince(lastFpsTime) >= 1.0 {
            let currentFps = frameCount
            frameCount = 0
            lastFpsTime = now
            DispatchQueue.main.async { self.fps = currentFps }
        }

        guard !isLifted,
              let currentBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            previousPixelBuffer = nil
            return
        }

        guard let prevBuffer = previousPixelBuffer else {
            previousPixelBuffer = currentBuffer
            return
        }

        let request = VNTranslationalImageRegistrationRequest(targetedCVPixelBuffer: currentBuffer)
        do {
            try sequenceHandler.perform([request], on: prevBuffer)
            previousPixelBuffer = currentBuffer

            guard let observation = request.results?.first as? VNImageTranslationAlignmentObservation else {
                return
            }

            let rawX = -Double(observation.alignmentTransform.ty)
            let rawY = -Double(observation.alignmentTransform.tx)

            let alpha = 0.25
            smoothX = alpha * rawX + (1.0 - alpha) * smoothX
            smoothY = alpha * rawY + (1.0 - alpha) * smoothY

            let deadzone = 0.25
            let filteredX = abs(smoothX) < deadzone ? 0 : smoothX
            let filteredY = abs(smoothY) < deadzone ? 0 : smoothY

            updateVisuals(x: filteredX, y: filteredY)

            guard isConnected else { return }

            accumX += filteredX * sensitivity
            accumY += filteredY * sensitivity

            let dx = Int(accumX.rounded(.towardZero))
            let dy = Int(accumY.rounded(.towardZero))

            if dx != 0 || dy != 0 {
                accumX -= Double(dx)
                accumY -= Double(dy)
                sendPacket("MOVE:\(dx),\(dy)")
            }
        } catch {
            previousPixelBuffer = currentBuffer
        }
    }

    private func updateVisuals(x: Double, y: Double) {
        DispatchQueue.main.async {
            self.visualOffsetX = x
            self.visualOffsetY = y
        }
    }

    private func updateStatus(_ text: String, color: Color) {
        DispatchQueue.main.async {
            self.statusText = text
            self.statusColor = color
        }
    }
}
