import CAdwaita
import Foundation

/// The one place for dApps: paste a pairing code of either kind and see every connection.
/// Octez Connect (Tezos) and WalletConnect (EVM dApps on the Layer 2) codes look nothing alike,
/// so Signet tells them apart itself (`DAppCodeKind`) and nobody has to know which a dApp uses.
/// Pairing hands over to the dashboard, which shows the wait until the dApp's request opens.
/// The GTK counterpart of upstream's `Views/DAppsSheet.swift`.
@MainActor
final class DAppsSheet: Sheet {
    private var isPairing = false
    private let relayStatus = UI.hbox(spacing: 6)
    private let relayError = UI.vbox(spacing: 6)
    private var codeField: Widget!
    private var connectButton: Widget!
    private let pairingSpinner = Widget(gtk_spinner_new()!)
    private let pairingError = UI.label(classes: ["error-text"], wrap: true)
    private let connected = Form.group([])

    /// One connection in the list, whichever protocol it came through.
    private struct Row {
        let name: String
        let icon: URL?
        let layer: String
        let detail: String
        let disconnect: @MainActor () async -> Void
    }

    init(model: WalletViewModel) {
        super.init(model: model, width: 540)
        // Masked like a password: whoever holds the code can pair their own wallet with that dApp
        // session, so it should not sit readable on screen.
        codeField = Form.password("Pairing code (paste the code from the dApp)", onChange: { [unowned self] in self.update() },
                                  onSubmit: { [unowned self] in self.connect() })
        codeField.classes("monospace")
        connectButton = UI.button("Connect", classes: ["suggested-action"]) { [unowned self] in self.connect() }
        let pairRow = Form.row(UI.hbox(spacing: 8, [pairingSpinner, pairingError.expand(h: true), connectButton.align(v: GTK_ALIGN_CENTER)]))
        let pairing = Form.group([
            codeField,
            Form.note("In the dApp, choose Signet, Octez Connect, Beacon or WalletConnect, and copy the pairing code (for Octez Connect, under “Pair wallet on another device”). Signet works out which kind it is. A link from the dApp in your browser connects without this window.").row,
            pairRow,
        ])
        let title = UI.hbox(spacing: 8, [Sheet.title("dApps").expand(h: true), relayStatus.align(v: GTK_ALIGN_CENTER)])
        content.setChildren([
            title, relayError, pairing,
            UI.vbox(spacing: 6, [UI.label("Connected dApps", classes: ["heading"]), connected]),
        ])
        setButtons([button("Done", isDefault: true) { [unowned self] in self.dismiss() }])
        focus(codeField)
        trackers.append(Tracker { [unowned self] in self.update() })
        Task { [model] in
            await model.dapps.reloadPermissions()
            await model.walletConnect.refresh()
        }
    }

    private var dapps: DAppConnectionManager { model.dapps }
    private var walletConnect: WalletConnectManager { model.walletConnect }
    private var code: String { Form.text(codeField) }
    private var canConnect: Bool { !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isPairing }

    private var rows: [Row] {
        let tezos = dapps.permissions.map { permission in
            Row(name: permission.appName, icon: permission.appIcon,
                layer: permission.networkType.hasPrefix("tezosx") ? Brand.l2 : "Tezos",
                detail: "\(walletName(for: permission.address)) · \(permission.networkType) · \(permission.scopes.joined(separator: ", "))",
                disconnect: { [dapps] in await dapps.disconnect(permission) })
        }
        let evm = walletConnect.sessions.map { session in
            Row(name: session.peer.name, icon: session.peer.icons.first.flatMap(URL.init(string:)),
                layer: "\(Brand.l2) EVM", detail: sessionDetail(session),
                disconnect: { [walletConnect] in await walletConnect.disconnect(session) })
        }
        return tezos + evm
    }

    private func update() {
        let light = UI.vbox().classes("node-light", dapps.isStarted ? "green" : (dapps.lastError == nil ? "grey" : "red")).align(v: GTK_ALIGN_CENTER)
        relayStatus.setChildren([light, UI.label(dapps.isStarted ? "Connected to the relay" : (dapps.lastError == nil ? "Starting…" : "Octez Connect failed"), classes: ["dim-label", "caption"])])
        relayStatus.tooltip(dapps.lastError ?? "Signet is listening for Tezos dApps")
        if let error = dapps.lastError, !dapps.isStarted {
            relayError.setChildren([UI.label(error, classes: ["error-text"], wrap: true),
                                    UI.button("Try again") { [dapps] in Task { await dapps.restart() } }.align(h: GTK_ALIGN_START)])
            relayError.isVisible = true
        } else {
            relayError.isVisible = false
        }

        connectButton.isSensitive = canConnect
        pairingSpinner.isVisible = isPairing
        isPairing ? gtk_spinner_start(pairingSpinner.opaque) : gtk_spinner_stop(pairingSpinner.opaque)
        pairingError.isVisible = !(gtk_label_get_text(pairingError.opaque).map { String(cString: $0) } ?? "").isEmpty

        let rows = rows
        if rows.isEmpty {
            Form.setRows(connected, [Form.note("None yet.").row])
        } else {
            var widgets = rows.map { row in
                Form.row(UI.hbox(spacing: 10, [
                    DAppIconView.make(url: row.icon, size: 28),
                    UI.vbox(spacing: 2, [
                        UI.hbox(spacing: 6, [UI.label(row.name), UI.label(row.layer, classes: ["standard-tag"]).align(v: GTK_ALIGN_CENTER)]),
                        UI.label(row.detail, classes: ["dim-label", "caption"], wrap: true),
                    ]).expand(h: true),
                    UI.button("Disconnect") { Task { await row.disconnect() } }.align(v: GTK_ALIGN_CENTER),
                ]))
            }
            widgets.append(Form.row(UI.button("Disconnect all", classes: ["destructive-action"]) { [unowned self] in
                Task { await self.disconnectAll() }
            }.align(h: GTK_ALIGN_START)))
            Form.setRows(connected, widgets)
        }
    }

    private func walletName(for address: String) -> String {
        model.wallets.first { $0.address.value == address }?.alias ?? Address(address).shortened()
    }

    private func sessionDetail(_ session: WalletConnect.Session) -> String {
        let account = model.wallets.first { $0.address.value == session.account }?.alias ?? session.account
        let chain = model.walletConnectChains.first { $0.chainID == session.chain }?.name ?? "chain \(session.chain)"
        let host = session.peer.host.map { "\($0) · " } ?? ""
        return "\(host)\(account) as \((try? EVMAddress(session.alias))?.shortened ?? session.alias) · \(chain)"
    }

    /// Pairs, then steps aside: the dashboard shows the wait, and the dApp's request is the next
    /// sheet. A code refused at once keeps the sheet up with the reason.
    private func connect() {
        guard canConnect else { return }
        isPairing = true
        UI.setText(pairingError, "")
        update()
        let code = code
        Task {
            defer { isPairing = false; update() }
            do {
                try await model.startPairing(code)
                Form.clear(codeField)
                dismiss()
            } catch {
                UI.setText(pairingError, error.localizedDescription)
            }
        }
    }

    private func disconnectAll() async {
        await dapps.disconnectAll()
        for session in walletConnect.sessions { await walletConnect.disconnect(session) }
    }

    override func closed() { Form.clear(codeField) }
}

/// dApp icon or a generic placeholder.
@MainActor
enum DAppIconView {
    static func make(url: URL?, size: Int32 = 44) -> Widget {
        RemoteImage.make(urls: url.map { [$0] } ?? [], size: size, round: false) {
            let globe = UI.image(icon: "web-browser-symbolic", pixelSize: size / 2).classes("dim-label")
            globe.align(h: GTK_ALIGN_CENTER, v: GTK_ALIGN_CENTER).expand(h: true, v: true)
            return UI.vbox(spacing: 0, [globe]).size(width: size, height: size).classes("dapp-icon-placeholder")
        }.classes("dapp-icon")
    }
}
