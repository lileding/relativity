#if os(iOS)
import AVFoundation
import SwiftUI

struct QRScannerView: View {
    @Environment(\.dismiss) private var dismiss
    let onScan: (String) -> Void
    @State private var manualURI: String = ""
    @State private var cameraUnavailableReason: String?
    @State private var showManualEntry: Bool = false

    var body: some View {
        NavigationStack {
            ZStack {
                if cameraUnavailableReason == nil && !showManualEntry {
                    CameraPreviewRepresentable(
                        onCodeDetected: { code in
                            onScan(code)
                        },
                        onUnavailable: { reason in
                            cameraUnavailableReason = reason
                        }
                    )
                    .ignoresSafeArea()

                    VStack(spacing: 20) {
                        Text("Align relativityd QR code inside frame")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .relativityGlassCapsule()
                            .padding(.top, 20)

                        Spacer()

                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .strokeBorder(
                                Color.accentColor.opacity(0.9),
                                style: StrokeStyle(lineWidth: 2.5, dash: [10, 6])
                            )
                            .frame(width: 224, height: 224)

                        Spacer()

                        Button {
                            showManualEntry = true
                        } label: {
                            Label("Paste pairing URI instead", systemImage: "doc.on.clipboard")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.plain)
                        .relativityGlassCapsule(interactive: true)
                        .padding(.bottom, 28)
                    }
                    .padding(.horizontal, 16)
                } else {
                    VStack(spacing: 16) {
                        Image(systemName: cameraUnavailableReason != nil ? "camera.metering.unknown" : "link.badge.plus")
                            .font(.largeTitle)
                            .foregroundStyle(cameraUnavailableReason != nil ? Color.secondary : Color.accentColor)
                        Text(cameraUnavailableReason ?? "Paste Pairing URI")
                            .font(.headline)
                        Text("Paste the pairing URI printed by relativityd below:")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        TextField("relativity://pair?v=2&...", text: $manualURI)
                            .textFieldStyle(.roundedBorder)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(.horizontal)

                        HStack(spacing: 12) {
                            if cameraUnavailableReason == nil {
                                Button("Use Camera") {
                                    showManualEntry = false
                                }
                                .relativityGlassButton(prominent: false)
                            }

                            Button("Pair") {
                                onScan(manualURI)
                            }
                            .relativityGlassButton(prominent: true)
                            .disabled(manualURI.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle("Scan QR Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
}

private struct CameraPreviewRepresentable: UIViewControllerRepresentable {
    let onCodeDetected: (String) -> Void
    let onUnavailable: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerViewController {
        let vc = ScannerViewController()
        vc.onCodeDetected = onCodeDetected
        vc.onUnavailable = onUnavailable
        return vc
    }

    func updateUIViewController(_ uiViewController: ScannerViewController, context: Context) {}
}

private final class ScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCodeDetected: ((String) -> Void)?
    var onUnavailable: ((String) -> Void)?

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var hasDelivered = false

    override func viewDidLoad() {
        super.viewDidLoad()
        setupCamera()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if session.isRunning {
            DispatchQueue.global(qos: .userInitiated).async { [session] in
                session.stopRunning()
            }
        }
    }

    private func setupCamera() {
        guard let device = AVCaptureDevice.default(for: .video) else {
            onUnavailable?("No camera available on this device")
            return
        }
        guard let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            onUnavailable?("Unable to access camera")
            return
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            onUnavailable?("Unable to initialize QR metadata scanner")
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer

        DispatchQueue.global(qos: .userInitiated).async { [session] in
            session.startRunning()
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !hasDelivered,
              let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              obj.type == .qr,
              let value = obj.stringValue,
              !value.isEmpty else {
            return
        }
        hasDelivered = true
        session.stopRunning()
        onCodeDetected?(value)
    }
}
#endif
