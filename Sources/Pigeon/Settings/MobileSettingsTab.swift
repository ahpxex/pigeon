import CoreImage
import CoreImage.CIFilterBuiltins
import PigeonLink
import SwiftUI

/// Settings → iPhone: turn the phone link on, pair phones with a QR code,
/// see and unpair them.
struct MobileSettingsTab: View {
    @ObservedObject private var service = MobileService.shared
    @State private var showingPairing = false

    var body: some View {
        Form {
            Section {
                Toggle("Allow paired iPhones to connect", isOn: Binding(
                    get: { service.isEnabled },
                    set: { service.setEnabled($0) }))
                if service.isEnabled {
                    LabeledContent("Status") {
                        if let port = service.port {
                            Text("Listening on port \(String(port))")
                        } else {
                            Text("Starting…")
                        }
                    }
                    Button("Pair an iPhone…") {
                        service.beginPairing()
                        showingPairing = true
                    }
                    .disabled(service.port == nil && service.relayURL == nil)
                }
                if let error = service.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } footer: {
                Text("A paired iPhone shows this Mac's terminals live and can type into them. "
                    + "Connections are end-to-end encrypted and only phones paired here are answered.\n\n"
                    + "While this is on and an iPhone is paired, coding agents' approvals, questions "
                    + "and plans wait in Pigeon (the tab's banner, or the iPhone) instead of the "
                    + "agent's own prompt — Codex shows no prompt of its own meanwhile.")
            }

            if service.isEnabled {
                RelaySection()
            }

            Section("Paired iPhones") {
                if service.devices.isEmpty {
                    Text("None yet")
                        .foregroundStyle(.secondary)
                }
                ForEach(service.devices) { device in
                    DeviceRow(device: device, connected: service.connected.contains(device.id)) {
                        service.unpair(device.id)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingPairing, onDismiss: { service.endPairing() }) {
            PairingSheet(isPresented: $showingPairing)
        }
    }
}

/// Away from this network: the relay, its address, and how the seat is.
private struct RelaySection: View {
    @ObservedObject private var service = MobileService.shared
    @State private var address = MobileService.shared.relayAddress
    @State private var invalid = false

    var body: some View {
        Section {
            Toggle("Reach this Mac through the relay", isOn: Binding(
                get: { service.relayEnabled },
                set: { service.relayEnabled = $0 }))
            if service.relayEnabled {
                TextField("Relay", text: $address, prompt: Text(Relay.defaultURL.absoluteString))
                    .onSubmit(save)
                    .onChange(of: address) { _ in invalid = false }
                if invalid {
                    Text("A relay address starts with wss://")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                LabeledContent("Status") {
                    Text(status)
                        .foregroundStyle(service.relayState == .seated ? .primary : .secondary)
                }
            }
        } header: {
            Text("Away From This Network")
        } footer: {
            Text("A paired iPhone that isn't on this Mac's network reaches it through the relay. "
                + "Everything passing through is end-to-end encrypted: the relay can't read or change it, "
                + "but it sees when this Mac and its iPhones connect and how much they send. "
                + "The Mac connects to it only while an iPhone is paired.")
        }
        .onDisappear(perform: save)
    }

    private func save() {
        guard address != service.relayAddress else { return }
        invalid = !service.setRelayAddress(address)
    }

    private var status: String {
        switch service.relayState {
        case nil:
            return service.devices.isEmpty ? "Not connected (no iPhone paired)" : "Not connected"
        case .connecting:
            return "Connecting…"
        case .seated:
            return "Connected"
        case .waiting(let reason, _):
            return "Reconnecting — \(reason)"
        case .stopped:
            return "Not connected"
        }
    }
}

private struct DeviceRow: View {
    let device: MobileIdentity.Device
    let connected: Bool
    let unpair: () -> Void

    var body: some View {
        HStack {
            Circle()
                .fill(connected ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Unpair", role: .destructive, action: unpair)
        }
    }

    private var detail: String {
        if connected { return "Connected" }
        guard let lastSeen = device.lastSeen else { return "Never connected" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Last seen \(formatter.localizedString(for: lastSeen, relativeTo: Date()))"
    }
}

private struct PairingSheet: View {
    @ObservedObject private var service = MobileService.shared
    @Binding var isPresented: Bool

    var body: some View {
        VStack(spacing: 14) {
            if let pairing = service.pairing {
                if let device = pairing.paired {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.green)
                    Text("Paired \(device.name)")
                        .font(.headline)
                } else {
                    Text("Scan with Pigeon on your iPhone")
                        .font(.headline)
                    if let image = QRCode.image(for: pairing.code.url.absoluteString) {
                        // Scanners need the light quiet zone around the
                        // code, dark mode or not.
                        Image(nsImage: image)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 240, height: 240)
                            .padding(12)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                    }
                    // The phone shows the same before pairing from a link it
                    // didn't scan, so a look-alike Mac can be told apart.
                    Text("This Mac: \(pairing.code.fingerprint)")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(remaining(until: pairing.expires, now: context.date))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Text("Anyone who scans this code can pair until it's used or closed.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            } else {
                Text("The pairing code expired.")
                    .font(.headline)
                Button("New Code") { service.beginPairing() }
            }
            Button(service.pairing?.paired == nil ? "Cancel" : "Done") { isPresented = false }
                .keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .frame(width: 320)
    }

    private func remaining(until date: Date, now: Date) -> String {
        let seconds = max(0, Int(date.timeIntervalSince(now)))
        return String(format: "Expires in %d:%02d", seconds / 60, seconds % 60)
    }
}

enum QRCode {
    /// A crisp QR code: one pixel per module, scaled up by the view with
    /// interpolation off.
    static func image(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let cgImage = CIContext().createCGImage(output, from: output.extent)
        else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: output.extent.width, height: output.extent.height))
    }
}
