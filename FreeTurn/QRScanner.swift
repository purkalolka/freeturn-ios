import AVFoundation
import SwiftUI
import UIKit

struct QRScanner: View {
    var onResult: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var status = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var unavailable = false

    var body: some View {
        NavigationView {
            Group {
                if unavailable {
                    Text("No camera is available. You can paste the configuration instead.")
                        .padding()
                } else if status == .authorized {
                    CameraPreview(onResult: onResult, onUnavailable: { unavailable = true })
                        .overlay(alignment: .bottom) {
                            Text("Point your camera at the configuration QR code.")
                                .padding(12)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                                .padding()
                                .allowsHitTesting(false)
                        }
                } else if status == .notDetermined {
                    ProgressView("Waiting for camera access…")
                } else {
                    VStack(spacing: 16) {
                        Text("Camera access is off. Enable it in Settings or paste the configuration instead.")
                            .multilineTextAlignment(.center)
                        if status == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
                            Button("Open Settings") { openURL(url) }
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle("Scan QR code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .navigationViewStyle(.stack)
        .onAppear {
            if status == .notDetermined {
                AVCaptureDevice.requestAccess(for: .video) { _ in
                    DispatchQueue.main.async { status = AVCaptureDevice.authorizationStatus(for: .video) }
                }
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { status = AVCaptureDevice.authorizationStatus(for: .video) }
        }
    }
}

private struct CameraPreview: UIViewControllerRepresentable {
    let onResult: (String) -> Void
    let onUnavailable: () -> Void

    func makeUIViewController(context: Context) -> CameraController {
        CameraController(onResult: onResult, onUnavailable: onUnavailable)
    }

    func updateUIViewController(_ controller: CameraController, context: Context) {}
}

private final class CameraController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    private let session = AVCaptureSession()
    private let cameraQueue = DispatchQueue(label: "freeturn.qr.camera", qos: .userInitiated)
    private let onResult: (String) -> Void
    private let onUnavailable: () -> Void
    private var preview: AVCaptureVideoPreviewLayer?
    private var visible = false
    private var delivered = false
    // Accessed only from cameraQueue.
    private var configured = false

    init(onResult: @escaping (String) -> Void, onUnavailable: @escaping () -> Void) {
        self.onResult = onResult
        self.onUnavailable = onUnavailable
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        preview = layer
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        visible = true
        cameraQueue.async { [self] in
            if !configured {
                configured = configure()
                guard configured else {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.visible else { return }
                        self.onUnavailable()
                    }
                    return
                }
            }
            if !session.isRunning { session.startRunning() }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        visible = false
        stopCamera()
        super.viewWillDisappear(animated)
    }

    private func configure() -> Bool {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else { return false }
        let output = AVCaptureMetadataOutput()
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { return false }
        session.addInput(input)
        guard session.canAddOutput(output) else { session.removeInput(input); return false }
        session.addOutput(output)
        guard output.availableMetadataObjectTypes.contains(.qr) else {
            session.removeOutput(output)
            session.removeInput(input)
            return false
        }
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        return true
    }

    private func stopCamera() {
        cameraQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard visible, !delivered,
              let text = metadataObjects.lazy.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first
        else { return }
        delivered = true
        stopCamera()
        onResult(text)
    }
}
