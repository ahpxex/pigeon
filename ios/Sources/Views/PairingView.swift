import AVFoundation
import PigeonLink
import SwiftUI
import UIKit

/// Pair with a Mac: scan the code it shows, or paste its pairing link.
struct PairingView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    /// A scanned code that failed to pair. After a failure the scanner
    /// comes back with the same code likely still in front of it; without
    /// this it would read it again at once and retry in a loop.
    @State private var failedScan: String?

    private var cameraAvailable: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                switch model.pairing {
                case .working(let what):
                    Spacer()
                    ProgressView(what)
                    Spacer()
                case .paired(let name):
                    Spacer()
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green)
                    Text("Paired with \(name)").font(.title3)
                    Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
                    Spacer()
                case .confirm(let code):
                    ConfirmPairing(code: code)
                case .idle, .failed:
                    if case .failed(let message) = model.pairing {
                        Text(message)
                            .font(.callout).foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                    }
                    if cameraAvailable {
                        QRScanner(ignoring: failedScan) { code in
                            Task {
                                await model.pair(link: code)
                                if case .failed = model.pairing { failedScan = code }
                            }
                        }
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .padding(.horizontal)
                        Text("Point the camera at the code in Pigeon's Settings → iPhone on your Mac.")
                            .font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).padding(.horizontal)
                    }
                    VStack(spacing: 10) {
                        TextField("pigeon://pair?…", text: $link)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textFieldStyle(.roundedBorder)
                        HStack {
                            Button("Paste Link") {
                                if let text = UIPasteboard.general.string { link = text }
                            }
                            Spacer()
                            Button("Pair") {
                                Task { await model.pair(link: link) }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(link.isEmpty)
                        }
                    }
                    .padding(.horizontal)
                    Spacer()
                }
            }
            .padding(.top)
            .navigationTitle("Pair a Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
    }
}

/// Asks before pairing from a link that came from outside the app: shows
/// who the link says the Mac is and the fingerprint of its key, which the
/// Mac prints under its pairing code.
private struct ConfirmPairing: View {
    @EnvironmentObject private var model: AppModel
    let code: PairingCode

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "desktopcomputer").font(.system(size: 44)).foregroundStyle(.secondary)
            // The name comes from the link (cleaned by PairingCode, and
            // kept to two lines here), so the fingerprint sits in its own
            // labelled box that the name can neither imitate nor push away.
            Text("Pair with “\(code.name)”?").font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(2).truncationMode(.middle)
            VStack(spacing: 6) {
                Text("KEY FINGERPRINT").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                Text(code.fingerprint).font(.body.monospaced()).lineLimit(1).minimumScaleFactor(0.5)
                Text("The Mac shows this under its pairing code. Pair only if it matches.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            Text("A paired Mac receives everything you type in its terminals here.")
                .font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("Cancel", role: .cancel) { model.pairing = .idle }
                    .buttonStyle(.bordered)
                Button("Pair") { Task { await model.confirmPairing() } }
                    .buttonStyle(.borderedProminent)
            }
            Spacer()
        }
        .padding(.horizontal, 24)
    }
}

/// A camera preview that reports the first QR code it reads.
struct QRScanner: UIViewControllerRepresentable {
    /// A code to look past (one that already failed): a new one is reported.
    var ignoring: String?
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let controller = ScannerController()
        controller.found = found
        controller.ignoring = ignoring
        return controller
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {
        controller.ignoring = ignoring
    }

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var found: ((String) -> Void)?
        var ignoring: String?
        private let session = AVCaptureSession()
        private var preview: AVCaptureVideoPreviewLayer?
        private var reported = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            AVCaptureDevice.requestAccess(for: .video) { granted in
                guard granted else { return }
                DispatchQueue.main.async { self.configure() }
            }
        }

        private func configure() {
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input)
            else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            preview = layer
            DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            let session = session
            DispatchQueue.global(qos: .userInitiated).async { session.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard !reported,
                  let code = objects.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue })
                      .first(where: { $0.hasPrefix("pigeon://pair") && $0 != ignoring })
            else { return }
            reported = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            found?(code)
        }
    }
}
