import AVFoundation
import SwiftUI
import UIKit

/// Camera pane for the pairing sheet. Resolves camera availability and permission first and
/// shows an explanatory fallback instead of a black preview when scanning isn't possible.
struct QRScannerPane: View {
    /// Problem with the last scanned code, shown in the overlay; `nil` while searching.
    let status: String?
    /// Called on the main actor with each newly seen QR string.
    let onCode: (String) -> Void
    /// Sends the user to the paste / manual tab.
    let onUseManualEntry: () -> Void
    /// Dismisses pairing altogether.
    let onCancel: () -> Void

    private enum Access: Equatable {
        case checking
        case authorized
        case denied
        case unavailable(String)
    }

    @State private var access: Access = .checking
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            switch access {
            case .checking:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .authorized:
                scanner

            case .denied:
                ContentUnavailableView {
                    Label("Camera Access Needed", systemImage: "camera.fill")
                } description: {
                    Text("Allow camera access in Settings to scan the pairing QR code, or paste the pairing code instead.")
                } actions: {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Paste Code Instead", action: onUseManualEntry)
                }

            case let .unavailable(reason):
                ContentUnavailableView {
                    Label("Camera Unavailable", systemImage: "qrcode.viewfinder")
                } description: {
                    Text(reason)
                } actions: {
                    Button("Paste Code Instead", action: onUseManualEntry)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .task {
            access = await Self.resolveAccess()
        }
    }

    /// The live camera feed is the content layer here; the hint, status and buttons float on
    /// it as glass, which is exactly the kind of rich, moving backdrop Liquid Glass is for.
    private var scanner: some View {
        QRScannerRepresentable(onCode: onCode) {
            access = .unavailable("The camera couldn't be started. Paste the pairing code instead.")
        }
        .overlay {
            RoundedRectangle(cornerRadius: ArgusTheme.Radius.lg, style: .continuous)
                .strokeBorder(.white, lineWidth: 3)
                .aspectRatio(1, contentMode: .fit)
                .padding(ArgusTheme.Space.xxxl)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .overlay {
            QRScannerOverlay(status: status, onUseManualEntry: onUseManualEntry, onCancel: onCancel)
        }
        .clipShape(.rect(cornerRadius: ArgusTheme.Radius.lg, style: .continuous))
    }

    private static func resolveAccess() async -> Access {
        #if targetEnvironment(simulator)
        return .unavailable("The iOS Simulator has no camera. Paste the pairing code or enter the host details manually.")
        #else
        guard AVCaptureDevice.default(for: .video) != nil else {
            return .unavailable("This device has no camera. Paste the pairing code or enter the host details manually.")
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return .authorized
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video) ? .authorized : .denied
        default:
            return .denied
        }
        #endif
    }
}

/// Floating glass controls over the camera preview: scan status and a close button at the top,
/// the hint and the manual-entry escape hatch at the bottom. All of them share one container,
/// so no glass surface ever sits on another.
///
/// The two buttons are interactive glass surfaces rather than `argusGlassButtonStyle()`: its
/// pre-iOS 26 fallback is a tinted bordered button, which is not legible over a camera feed,
/// whereas the surface falls back to a material.
struct QRScannerOverlay: View {
    let status: String?
    let onUseManualEntry: () -> Void
    let onCancel: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ArgusGlassContainer(spacing: ArgusTheme.Space.md) {
            VStack(spacing: ArgusTheme.Space.md) {
                HStack(alignment: .top, spacing: ArgusTheme.Space.md) {
                    statusPill
                    Spacer(minLength: 0)
                    Button(action: onCancel) {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .frame(width: ArgusTheme.minimumHitTarget, height: ArgusTheme.minimumHitTarget)
                            .argusGlassSurface(in: Circle(), interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel Pairing")
                }

                Spacer(minLength: 0)

                Text("Point the camera at the pairing QR code shown by Argus on your Mac.")
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, ArgusTheme.Space.lg)
                    .padding(.vertical, ArgusTheme.Space.md)
                    .argusGlassSurface(in: RoundedRectangle(cornerRadius: ArgusTheme.Radius.lg, style: .continuous))

                Button(action: onUseManualEntry) {
                    Label("Enter Code Manually", systemImage: "keyboard")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, ArgusTheme.Space.lg)
                        .frame(minHeight: ArgusTheme.minimumHitTarget)
                        .argusGlassSurface(interactive: true)
                }
                .buttonStyle(.plain)
            }
            .padding(ArgusTheme.Space.md)
        }
        // A camera feed can be any brightness, so the controls always use the dark glass
        // appearance (light text), as camera interfaces conventionally do.
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : .smooth, value: status)
        .onChange(of: status) { _, newStatus in
            if let newStatus {
                AccessibilityNotification.Announcement(newStatus).post()
            }
        }
    }

    private var statusPill: some View {
        Label {
            Text(status ?? "Looking for a pairing code…")
        } icon: {
            Image(systemName: status == nil ? "qrcode.viewfinder" : "exclamationmark.triangle.fill")
                .foregroundStyle(status == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(ArgusTheme.destructive))
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, ArgusTheme.Space.lg)
        .padding(.vertical, ArgusTheme.Space.md)
        .argusGlassSurface(in: RoundedRectangle(cornerRadius: ArgusTheme.Radius.lg, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// SwiftUI wrapper around the AVFoundation QR scanner view controller.
private struct QRScannerRepresentable: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onFailure: () -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let controller = QRScannerViewController()
        controller.onCode = onCode
        controller.onFailure = onFailure
        return controller
    }

    func updateUIViewController(_ controller: QRScannerViewController, context: Context) {
        controller.onCode = onCode
        controller.onFailure = onFailure
    }

    static func dismantleUIViewController(_ controller: QRScannerViewController, coordinator: ()) {
        controller.stopScanning()
    }
}

/// Shows the camera preview and reports QR payloads via `onCode`.
private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    var onFailure: (() -> Void)?

    private let capture: QRCaptureController
    private let previewLayer: AVCaptureVideoPreviewLayer

    /// The camera reports the same code many times per second; repeats of the last value are
    /// ignored for a short window so one bad code produces one error, not a stream of them.
    private var lastCode: String?
    private var lastCodeTime: Date = .distantPast
    private static let repeatInterval: TimeInterval = 2

    init() {
        let capture = QRCaptureController()
        self.capture = capture
        previewLayer = AVCaptureVideoPreviewLayer(session: capture.session)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        previewLayer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(previewLayer)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer.frame = view.bounds
        updatePreviewRotation()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        capture.start(delegate: self) { [weak self] started in
            guard let self else { return }
            if started {
                updatePreviewRotation()
            } else {
                onFailure?()
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopScanning()
    }

    func stopScanning() {
        capture.stop()
    }

    private func updatePreviewRotation() {
        guard let connection = previewLayer.connection else { return }
        let angle: CGFloat = switch view.window?.windowScene?.interfaceOrientation {
        case .landscapeRight: 0
        case .landscapeLeft: 180
        case .portraitUpsideDown: 270
        default: 90
        }
        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }

    private func handleScanned(_ code: String) {
        let now = Date()
        if code == lastCode, now.timeIntervalSince(lastCodeTime) < Self.repeatInterval {
            lastCodeTime = now
            return
        }
        lastCode = code
        lastCodeTime = now
        onCode?(code)
    }

    nonisolated func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        let code = metadataObjects
            .lazy
            .compactMap { $0 as? AVMetadataMachineReadableCodeObject }
            .first { $0.type == .qr }?
            .stringValue
        guard let code else { return }
        // `QRCaptureController` registers this delegate on the main queue.
        MainActor.assumeIsolated {
            handleScanned(code)
        }
    }
}

/// Owns the capture session.
///
/// `AVCaptureSession` is not `Sendable` and its `startRunning()` / `stopRunning()` calls block,
/// so every configuration and start/stop call is confined to the private serial `queue`.
/// That confinement is what makes the `@unchecked Sendable` conformance sound; the only use
/// outside the queue is handing `session` to the preview layer, which AVFoundation supports.
private final class QRCaptureController: @unchecked Sendable {
    let session = AVCaptureSession()

    private let queue = DispatchQueue(label: "com.example.argus.mobile.qr-capture")
    private var isConfigured = false

    /// Configures the session on first use and starts it. `completion` reports on the main
    /// actor whether the camera is delivering QR metadata.
    func start(
        delegate: any AVCaptureMetadataOutputObjectsDelegate & Sendable,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        queue.async { [self] in
            if !isConfigured {
                isConfigured = configure(delegate: delegate)
            }
            let ready = isConfigured
            if ready, !session.isRunning {
                session.startRunning()
            }
            Task { @MainActor in
                completion(ready)
            }
        }
    }

    func stop() {
        queue.async { [self] in
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    private func configure(delegate: any AVCaptureMetadataOutputObjectsDelegate & Sendable) -> Bool {
        guard
            let device = AVCaptureDevice.default(for: .video),
            let input = try? AVCaptureDeviceInput(device: device)
        else {
            return false
        }
        let output = AVCaptureMetadataOutput()

        guard session.canAddInput(input), session.canAddOutput(output) else {
            return false
        }
        session.addInput(input)
        session.addOutput(output)

        // Available types are only populated once the output is attached to a session.
        guard output.availableMetadataObjectTypes.contains(.qr) else {
            return false
        }
        output.setMetadataObjectsDelegate(delegate, queue: .main)
        output.metadataObjectTypes = [.qr]
        return true
    }
}
