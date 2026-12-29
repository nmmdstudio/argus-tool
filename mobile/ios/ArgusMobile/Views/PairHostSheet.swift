import ArgusShared
import SwiftUI

/// Pairs a new host, either by scanning the QR code Argus shows on the Mac or by pasting /
/// typing the same credentials.
struct PairHostSheet: View {
    let hostStore: HostStore
    /// Host picked from the Bonjour list, if any. Bonjour only advertises a name and a
    /// fingerprint prefix, so the credentials still have to come from the QR code.
    var discovered: DiscoveredHost?

    private enum Mode: String, CaseIterable, Identifiable {
        case scan = "Scan QR"
        case manual = "Paste / Manual"

        var id: Self { self }

        static var initial: Mode {
            #if targetEnvironment(simulator)
            .manual
            #else
            .scan
            #endif
        }
    }

    @Environment(\.dismiss) private var dismiss

    @State private var mode: Mode = .initial
    @State private var errorMessage: String?

    @State private var pastedCode = ""

    @State private var name = ""
    @State private var hostAddresses = ""
    @State private var portText = String(SyncConstants.defaultPort)
    @State private var fingerprint = ""
    @State private var token = ""
    @State private var permission: SyncPermission = .ro

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(spacing: ArgusTheme.Space.md) {
                    if let discovered {
                        discoveredHint(for: discovered)
                    }
                    Picker("Pairing method", selection: $mode) {
                        ForEach(Mode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                .padding(.horizontal)
                .padding(.vertical, ArgusTheme.Space.md)

                switch mode {
                case .scan:
                    scanPane
                case .manual:
                    manualForm
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Pair a Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onChange(of: mode) {
                errorMessage = nil
            }
            .onAppear {
                if name.isEmpty, let discovered {
                    name = discovered.name
                }
            }
        }
    }

    // MARK: - Scan

    private var scanPane: some View {
        // Scan errors are shown inside the scanner's own floating status pill.
        QRScannerPane(
            status: errorMessage,
            onCode: pairFromCode,
            onUseManualEntry: { mode = .manual },
            onCancel: { dismiss() }
        )
        .padding([.horizontal, .bottom])
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Paste / manual

    private var manualForm: some View {
        Form {
            Section {
                TextField("Paste the pairing code (JSON)", text: $pastedCode, axis: .vertical)
                    .lineLimit(3...6)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Decode & Pair") {
                    pairFromCode(pastedCode)
                }
                .disabled(pastedCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("Pairing Code")
            } footer: {
                Text("Copy the pairing code from Argus on your Mac and paste it here.")
            }

            Section {
                TextField("Name", text: $name)
                TextField("Host / Tailscale IP", text: $hostAddresses)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                LabeledContent("Port") {
                    TextField("Port", text: $portText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                }
                TextField("SHA-256 Fingerprint", text: $fingerprint, axis: .vertical)
                    .lineLimit(1...3)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Bearer Token", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("Access", selection: $permission) {
                    Text("Read-Only").tag(SyncPermission.ro)
                    Text("Allow Remote Stop").tag(SyncPermission.rw)
                }
                Button("Pair") {
                    pairFromManualFields()
                }
            } header: {
                Text("Manual Entry")
            } footer: {
                Text("Separate several addresses with commas; they are tried in order (for example a LAN IP, then a Tailscale IP). The Mac decides what this device may do — Access only records what it granted you.")
            }

            if let errorMessage {
                Section {
                    errorLabel(errorMessage)
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: - Shared pieces

    private func discoveredHint(for host: DiscoveredHost) -> some View {
        Label {
            Text("Found “\(host.name)” on your network. Discovery doesn't share credentials — scan or paste the pairing code shown by Argus on that Mac to finish.")
                .font(.footnote)
        } icon: {
            Image(systemName: "dot.radiowaves.left.and.right")
                .foregroundStyle(.tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ArgusTheme.Space.md)
        .argusContentCard()
    }

    private func errorLabel(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(ArgusTheme.destructive)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Pairing

    private func pairFromCode(_ code: String) {
        do {
            pair(try PairingPayload.decode(from: code))
        } catch let error as SyncProtocolError {
            errorMessage = Self.message(for: error)
        } catch {
            errorMessage = "That isn't an Argus pairing code."
        }
    }

    private func pairFromManualFields() {
        do {
            let fields = try ManualPairingFields(
                name: name,
                hostAddresses: hostAddresses,
                portText: portText,
                fingerprint: fingerprint,
                token: token,
                permission: permission
            )
            pair(fields.payload)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func pair(_ payload: PairingPayload) {
        var payload = payload

        guard !payload.tok.isEmpty else {
            errorMessage = "The pairing code has no token."
            return
        }
        if let discovered {
            // The Bonjour record carries the first characters of the host's certificate
            // fingerprint, so a code from some other Mac can be caught before saving it.
            if let prefix = discovered.fingerprintPrefix?.lowercased(), !prefix.isEmpty,
               !payload.fp.lowercased().hasPrefix(prefix) {
                errorMessage = "That pairing code belongs to a different Mac than “\(discovered.name)”. Use the code shown on that Mac, or close this and tap + to pair another one."
                return
            }
            if payload.name?.isEmpty ?? true {
                payload.name = discovered.name
            }
        }

        do {
            try hostStore.addHost(from: payload)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static func message(for error: SyncProtocolError) -> String {
        switch error {
        case let .unsupportedVersion(version):
            "This pairing code uses sync protocol v\(version), but this app supports v\(SyncConstants.protocolVersion). Update Argus on both devices."
        case .missingHosts:
            "The pairing code doesn't list any host addresses."
        case .invalidEncoding, .unknownFrameType, .missingField:
            "That isn't an Argus pairing code."
        }
    }
}

/// Validates the manual-entry fields and turns them into a `PairingPayload`.
struct ManualPairingFields {
    struct ValidationError: LocalizedError {
        let errorDescription: String?

        init(_ message: String) {
            errorDescription = message
        }
    }

    let payload: PairingPayload

    init(
        name: String,
        hostAddresses: String,
        portText: String,
        fingerprint: String,
        token: String,
        permission: SyncPermission
    ) throws {
        var hosts: [String] = []
        var inlinePort: UInt16?
        for entry in hostAddresses.split(whereSeparator: { $0 == "," || $0.isWhitespace }) {
            let (host, port) = try Self.splitPort(String(entry))
            hosts.append(host)
            inlinePort = inlinePort ?? port
        }
        guard !hosts.isEmpty else {
            throw ValidationError("Enter the Mac's IP address or hostname.")
        }

        let port: UInt16
        if let inlinePort {
            port = inlinePort
        } else if let parsed = UInt16(portText.trimmingCharacters(in: .whitespaces)), parsed > 0 {
            port = parsed
        } else {
            throw ValidationError("Port must be a number between 1 and 65535.")
        }

        let normalizedFingerprint = fingerprint
            .lowercased()
            .filter { !$0.isWhitespace && $0 != ":" }
        guard normalizedFingerprint.count == 64, normalizedFingerprint.allSatisfy(\.isHexDigit) else {
            throw ValidationError("The fingerprint must be the 64 hexadecimal characters of the Mac's SHA-256 certificate fingerprint.")
        }

        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw ValidationError("Enter the bearer token shown by Argus on your Mac.")
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        payload = PairingPayload(
            hosts: hosts,
            port: port,
            fp: normalizedFingerprint,
            tok: trimmedToken,
            perm: permission,
            name: trimmedName.isEmpty ? nil : trimmedName
        )
    }

    /// Accepts `host`, `host:port`, `[v6]` and `[v6]:port`. A bare IPv6 literal (several
    /// colons, no brackets) is taken as a host with no port.
    private static func splitPort(_ entry: String) throws -> (host: String, port: UInt16?) {
        var host = entry
        var portText: String?

        if entry.hasPrefix("["), let close = entry.firstIndex(of: "]") {
            host = String(entry[entry.index(after: entry.startIndex)..<close])
            let rest = entry[entry.index(after: close)...]
            if rest.hasPrefix(":") {
                portText = String(rest.dropFirst())
            }
        } else if entry.filter({ $0 == ":" }).count == 1, let colon = entry.firstIndex(of: ":") {
            host = String(entry[..<colon])
            portText = String(entry[entry.index(after: colon)...])
        }

        guard !host.isEmpty else {
            throw ValidationError("“\(entry)” isn't a valid host address.")
        }
        guard let portText else {
            return (host, nil)
        }
        guard let port = UInt16(portText), port > 0 else {
            throw ValidationError("“\(entry)” has an invalid port.")
        }
        return (host, port)
    }
}
