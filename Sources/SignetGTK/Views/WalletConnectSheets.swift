import CAdwaita
import Foundation

/// The GTK counterparts of upstream's `Views/WalletConnectSheets.swift`: a WalletConnect dApp's
/// proposal (which account it gets, on which Layer 2 chain) and its requests (a transaction or a
/// message to sign). Like the Octez Connect request sheet, Escape does not close them
/// (`.interactiveDismissDisabled()`); each is answered with Reject or its approve button.
@MainActor
final class WalletConnectProposalSheet: Sheet {
    let proposal: WalletConnect.Proposal
    private var accountID: String?
    private var chainID: Int?
    private var isWorking = false
    private var aliasState: AliasState = .checking
    private var linkEstimate: TransferEstimate?
    private var aliasTask: Task<Void, Never>?
    private let body = UI.vbox(spacing: 0)
    private let aliasRows = UI.vbox(spacing: 6)
    private var password: PasswordField!
    private var linkButton: Widget?
    private var connectButton: Widget!

    /// Whether the account's EVM alias exists on the chosen Etherlink yet.
    enum AliasState: Equatable {
        case checking
        case linked
        case unlinked(fee: Decimal?, unfunded: Bool, problem: String?)
        case linking
        case awaitingUpgrade
        case unknown(String)
    }

    init(model: WalletViewModel, proposal: WalletConnect.Proposal) {
        self.proposal = proposal
        super.init(model: model, width: 520)
        canClose = false
        password = PasswordField(model: model, wallet: nil, onChange: { [unowned self] in self.updateLinkButton() })
        // `.onAppear`: the selected account if it can act on the Layer 2, and the chain of the
        // network in use.
        let usable = model.walletConnectAccounts
        accountID = usable.first { $0.id == model.selectedWallet?.id }?.id ?? usable.first?.id
        chainID = chains.first { $0.network.l2BaseName == model.network.name || $0.network.name.hasPrefix(model.network.name) }?.chainID ?? chains.first?.chainID
        content.setChildren([WalletConnectHeader.make(metadata: proposal.metadata, title: "Connect to \(proposal.metadata.name)"), body])
        connectButton = button("Connect", role: .prominent, isDefault: true) { [unowned self] in self.connect() }
        render()
        checkAlias()
    }

    private var chains: [WalletConnectChain] { model.walletConnectChains.filter { proposal.requestedChains.contains($0.chainID) } }
    private var account: Wallet? { model.walletConnectAccounts.first { $0.id == accountID } }
    private var chain: WalletConnectChain? { chains.first { $0.chainID == chainID } ?? chains.first }

    private func render() {
        if chains.isEmpty {
            body.setChildren([UI.label(noChainText, classes: ["dim-label"], wrap: true)])
        } else if model.walletConnectAccounts.isEmpty {
            body.setChildren([UI.label("Signet has no tz1, tz2 or tz3 account it can sign for. Create or import one first.", classes: ["dim-label"], wrap: true)])
        } else {
            let accounts = model.walletConnectAccounts
            var accountPicker: Widget!
            accountPicker = Form.picker("Account", options: accounts.map(\.alias), selected: accounts.firstIndex { $0.id == accountID } ?? 0) { [unowned self] in
                let index = Form.selected(accountPicker)
                guard accounts.indices.contains(index) else { return }
                self.accountID = accounts[index].id
                self.render()
                self.checkAlias()
            }
            var rows = [accountPicker!]
            let chains = chains
            if chains.count > 1 {
                var chainPicker: Widget!
                chainPicker = Form.picker("Network", options: chains.map(\.name), selected: chains.firstIndex { $0.chainID == chainID } ?? 0) { [unowned self] in
                    let index = Form.selected(chainPicker)
                    guard chains.indices.contains(index) else { return }
                    self.chainID = chains[index].chainID
                    self.checkAlias()
                }
                rows.append(chainPicker)
            } else if let chain = chains.first {
                rows.append(Form.labeled("Network", value: chain.name).row)
            }
            if let account {
                let seenAs = Form.labeled("Seen as", value: (try? EVMAddress(EtherlinkAlias.address(for: account.address)))?.checksummed ?? "", monospaced: true)
                gtk_label_set_selectable(seenAs.value.opaque, 1)
                rows.append(seenAs.row)
                rows.append(Form.row(aliasRows))
            }
            body.setChildren([UI.vbox(spacing: 12, [
                Form.group(rows),
                UI.label("The dApp will see this account's \(Brand.l2) EVM address. It can ask you to send transactions and sign messages; each one waits for your approval here. Transactions are paid in tez from the account on \(Brand.l2).",
                         classes: ["dim-label"], wrap: true),
            ])])
            renderAlias()
        }
        updateButtons()
    }

    /// An alias that does not exist on chain yet can sign in (the dApp checks an ERC-6492
    /// signature), but tez sent to it before it exists are stuck: say so, and offer the link.
    private func renderAlias() {
        let name = chain?.name ?? Brand.l2
        var lines: [Widget] = []
        linkButton = nil
        switch aliasState {
        case .checking:
            lines.append(Self.waiting("Checking this address on \(name)…"))
        case .linked:
            lines.append(Self.note("This address exists on \(name): tez sent to it reach the account.", icon: "object-select-symbolic", style: "success-icon"))
        case .unlinked(let fee, let unfunded, let problem):
            lines.append(Self.note("This address does not exist on \(name) yet. The dApp can sign you in with it, but do not receive anything at it until it is linked: tez sent there before then would be stuck.",
                                   icon: "dialog-warning-symbolic", style: "warning-text"))
            if unfunded {
                lines.append(UI.label("Linking costs a small fee in tez on \(name), and this account has none there. Use Bridge… to move a little across, then link it here or in Receive.", classes: ["dim-label"], wrap: true))
            } else if let account, account.keyKind.canSign {
                if password.wallet != account { password.wallet = account }
                if model.needsPassphrase(for: account) { lines.append(Form.group(password.rows)) }
                let button = UI.button(fee.map { "Link to \(name) (fee \(AssetBalance.format($0, symbol: "tz")))" } ?? "Link to \(name)") { [unowned self] in self.link() }
                linkButton = button.align(h: GTK_ALIGN_START)
                lines.append(button)
            }
            if let problem { lines.append(UI.label(problem, classes: ["error-text"], wrap: true)) }
        case .linking:
            lines.append(Self.waiting("Linking to \(name)…"))
            if account?.keyKind == .ledger { lines.append(UI.label("Confirm the link on your Ledger…", classes: ["dim-label"], wrap: true)) }
        case .awaitingUpgrade:
            lines.append(Self.note("\(name) has not upgraded to Etherlink 8.0 yet, and the upgrade changes this account's EVM address. Connect once it has.",
                                   icon: "dialog-error-symbolic", style: "error-text"))
        case .unknown(let message):
            lines.append(UI.label("Could not check this address on \(name): \(message)", classes: ["dim-label"], wrap: true))
        }
        aliasRows.setChildren(lines)
        updateLinkButton()
        updateButtons()
    }

    private func updateLinkButton() {
        guard let linkButton, case .unlinked(let fee, _, _) = aliasState else { return }
        linkButton.isSensitive = fee != nil && !(model.needsPassphrase(for: account) && password.text.isEmpty) && !isWorking
    }

    private func updateButtons() {
        setBusy(isWorking ? "Connecting…" : nil)
        let reject = button("Reject", role: .cancel) { [unowned self] in
            let reply: WalletConnect.ErrorReply = self.chains.isEmpty ? .unsupportedChains : .userRejected
            Task { await self.model.walletConnect.reject(self.proposal, reply: reply) }
        }
        reject.isSensitive = !isWorking
        if !chains.isEmpty && !model.walletConnectAccounts.isEmpty {
            connectButton.isSensitive = !(isWorking || account == nil || aliasState == .awaitingUpgrade || aliasState == .linking)
            setButtons([reject, connectButton])
        } else {
            setButtons([reject])
        }
    }

    /// `.task(id: account-chain)`: runs again whenever either changes.
    private func checkAlias() {
        aliasTask?.cancel()
        guard let account, let chain else { return }
        aliasState = .checking
        linkEstimate = nil
        renderAlias()
        aliasTask = Task {
            let state: AliasState
            do {
                switch try await model.walletConnectAliasStatus(for: account, on: chain) {
                case .linked: state = .linked
                case .awaitingUpgrade: state = .awaitingUpgrade
                case .unlinked:
                    do {
                        let estimate = try await model.estimateWalletConnectLink(for: account, on: chain)
                        guard !Task.isCancelled else { return }
                        linkEstimate = estimate
                        state = .unlinked(fee: estimate.fee, unfunded: false, problem: nil)
                    } catch ChainError.cannotPayFee {
                        state = .unlinked(fee: nil, unfunded: true, problem: nil)
                    } catch {
                        state = .unlinked(fee: nil, unfunded: false, problem: "The link cannot be estimated: \(error.localizedDescription)")
                    }
                }
            } catch {
                state = .unknown(error.localizedDescription)
            }
            guard !Task.isCancelled else { return }
            aliasState = state
            renderAlias()
        }
    }

    private func link() {
        guard let account, let chain, let linkEstimate else { return }
        let fee = linkEstimate.fee
        let passphrase = model.needsPassphrase(for: account) ? password.text : nil
        aliasState = .linking
        renderAlias()
        Task {
            do {
                try await model.linkForWalletConnect(account, on: chain, estimate: linkEstimate, passphrase: passphrase)
                password.clear()
                checkAlias()
            } catch ChainError.cannotPayFee {
                aliasState = .unlinked(fee: nil, unfunded: true, problem: nil)
                renderAlias()
            } catch {
                aliasState = .unlinked(fee: fee, unfunded: false, problem: error.localizedDescription)
                renderAlias()
            }
        }
    }

    private var noChainText: String {
        if model.walletConnectChains.isEmpty { return "Layer 2 is off for every network. Turn it on in Networks, then connect again." }
        let offered = model.walletConnectChains.map(\.name).joined(separator: " or ")
        return "\(proposal.metadata.name) does not offer \(offered). Choose \(Brand.l2) in the dApp's network list and connect again."
    }

    private func connect() {
        guard let account, let chainID = chainID ?? chains.first?.chainID else { return }
        isWorking = true
        setError(nil)
        updateButtons()
        Task {
            defer { isWorking = false; updateButtons(); updateLinkButton() }
            do { try await model.walletConnect.approve(proposal, account: account.address, chainID: chainID) }
            catch { setError(error.localizedDescription) }
        }
    }

    override func closed() {
        aliasTask?.cancel()
        password.clear()
    }

    static func note(_ text: String, icon: String, style: String) -> Widget {
        UI.hbox(spacing: 6, [UI.image(icon: icon, pixelSize: 14).align(v: GTK_ALIGN_START), UI.label(text, wrap: true).expand(h: true)]).classes(style)
    }

    static func waiting(_ text: String) -> Widget {
        let spinner = Widget(gtk_spinner_new()!)
        gtk_spinner_start(spinner.opaque)
        return UI.hbox(spacing: 6, [spinner, UI.label(text, classes: ["dim-label"], wrap: true).expand(h: true)])
    }
}

/// A dApp's transaction or signing request, for approval.
@MainActor
final class WalletConnectRequestSheet: Sheet {
    let request: WalletConnectManager.PendingRequest
    private var estimate: TransferEstimate?
    private var estimateError: String?
    private var isWorking = false
    private var showsData = false
    private let details = UI.vbox(spacing: 0)
    private var password: PasswordField!
    private var approveButton: Widget!
    private var estimateTask: Task<Void, Never>?

    init(model: WalletViewModel, request: WalletConnectManager.PendingRequest) {
        self.request = request
        super.init(model: model, width: 540)
        canClose = false
        password = PasswordField(model: model, wallet: model.wallets.first { $0.address.value == request.account },
                                 onChange: { [unowned self] in self.updateButtons() })
        content.setChildren([WalletConnectHeader.make(metadata: request.peer, title: title), details])
        approveButton = button(request.kind == .sendTransaction ? "Approve and Send" : "Sign", role: .prominent, isDefault: true) { [unowned self] in self.approve() }
        render()
        // `.task(id: request.id)`: a transaction is simulated on the session's Etherlink first.
        if request.kind == .sendTransaction {
            estimateTask = Task {
                do { estimate = try await model.estimateWalletConnect(request) } catch { estimateError = error.localizedDescription }
                guard !Task.isCancelled else { return }
                render()
            }
        }
    }

    private var wallet: Wallet? { model.wallets.first { $0.address.value == request.account } }
    private var chain: WalletConnectChain? { model.walletConnectChains.first { $0.chainID == request.chain } }

    private var title: String {
        switch request.kind {
        case .sendTransaction: (request.data ?? "").isEmpty ? "Send tez" : "Contract call"
        case .personalSign: "Sign a message"
        case .signTypedData: "Sign typed data"
        }
    }

    private var canApprove: Bool {
        guard !isWorking, wallet != nil, chain != nil else { return false }
        if let wallet, model.needsPassphrase(for: wallet), password.text.isEmpty { return false }
        switch request.kind {
        case .sendTransaction: return estimate != nil
        case .personalSign, .signTypedData: return (try? model.walletConnectDigest(request)) != nil
        }
    }

    private func render() {
        let alias = (try? EVMAddress(request.alias))?.shortened ?? request.alias
        var rows = [
            Form.labeled("Account", content: UI.hbox(spacing: 6, [UI.label(wallet?.alias ?? request.account), UI.label(alias, classes: ["address", "dim-label"])])),
            Form.labeled("Network", value: chain?.name ?? "EVM chain \(request.chain) (Layer 2 off)").row,
        ]
        rows += detailRows()
        rows += password.rows
        details.setChildren([Form.group(rows)])
        updateButtons()
    }

    private func detailRows() -> [Widget] {
        switch request.kind {
        case .sendTransaction:
            guard let call = request.call else {
                return [Form.note("Signet cannot read this transaction.", style: "error-text").row]
            }
            return transactionRows(call)
        case .personalSign:
            let message = UI.label(Self.readable(request.messageBytes ?? Data()), classes: ["address"], wrap: true)
            gtk_label_set_selectable(message.opaque, 1)
            return [Form.row(Self.scrolled(message, maxHeight: 160)),
                    Form.note("A sign-in or message signature. It moves no tez, but a dApp may treat it as your agreement.").row]
        case .signTypedData:
            var rows: [Widget] = []
            if let name = request.domainName { rows.append(Form.labeled("For", value: name).row) }
            if let contract = request.verifyingContract {
                let row = Form.labeled("Contract", value: contract, monospaced: true, wrap: true)
                gtk_label_set_selectable(row.value.opaque, 1)
                rows.append(row.row)
            }
            if let type = request.primaryType { rows.append(Form.labeled("Type", value: type).row) }
            let data = UI.label(Self.pretty(typedData: request.typedData ?? ""), classes: ["address", "caption"], wrap: true)
            gtk_label_set_selectable(data.opaque, 1)
            rows.append(Form.row(Self.scrolled(data, maxHeight: 200)))
            rows.append(Form.note("Typed data can authorise spending (a permit or an order). Read it before signing.", style: "warning-text").row)
            if let reason = digestProblem { rows.append(Form.note(reason, style: "error-text").row) }
            return rows
        }
    }

    private func transactionRows(_ call: EVMCall) -> [Widget] {
        let to = Form.labeled("To", value: (try? EVMAddress(call.to))?.checksummed ?? call.to, monospaced: true, wrap: true)
        gtk_label_set_selectable(to.value.opaque, 1)
        var rows = [to.row, Form.labeled("Amount", value: AssetBalance.format(call.tez, symbol: "tz")).row]
        if let selector = call.selector {
            rows.append(Form.labeled("Function", value: selector, monospaced: true).row)
            let data = UI.label(String(call.data.prefix(4096)) + (call.data.count > 4096 ? "…" : ""), classes: ["address", "caption"], wrap: true)
            gtk_label_set_selectable(data.opaque, 1)
            let expander = Widget(gtk_expander_new("Call data (\(call.data.count / 2) bytes)")!)
            gtk_expander_set_child(expander.opaque, Self.scrolled(data, maxHeight: 160).pointer)
            gtk_expander_set_expanded(expander.opaque, showsData ? 1 : 0)
            Signals.connect(expander, "notify::expanded") { [unowned self] in self.showsData = gtk_expander_get_expanded(expander.opaque) != 0 }
            rows.append(Form.row(expander))
            rows.append(Form.note("Signet cannot read what this call does. Approve it only if you trust the dApp.").row)
        }
        if let estimate {
            rows.append(Form.labeled("Fee", value: AssetBalance.format(estimate.fee, symbol: "tz")).row)
            let total = Form.labeled("Total", value: AssetBalance.format(estimate.total, symbol: "tz"))
            total.value.classes("heading")
            rows.append(total.row)
        } else if let estimateError {
            rows.append(Form.note(estimateError, style: "error-text").row)
        } else {
            rows.append(Form.row(WalletConnectProposalSheet.waiting("Simulating on \(Brand.l2)…")))
        }
        return rows
    }

    private var digestProblem: String? {
        do { _ = try model.walletConnectDigest(request); return nil } catch { return error.localizedDescription }
    }

    private func updateButtons() {
        let onLedger = wallet?.keyKind == .ledger
        setBusy(isWorking ? (onLedger ? "Confirm on your Ledger…" : (request.kind == .sendTransaction ? "Signing and sending…" : "Signing…")) : nil)
        let reject = button("Reject", role: .cancel) { [unowned self] in Task { await self.model.rejectWalletConnect(self.request) } }
        reject.isSensitive = !isWorking
        approveButton.isSensitive = canApprove
        setButtons([reject, approveButton])
    }

    private func approve() {
        let passphrase = password.text.isEmpty ? nil : password.text
        isWorking = true
        setError(nil)
        updateButtons()
        Task {
            defer { isWorking = false; updateButtons() }
            do {
                switch request.kind {
                case .sendTransaction:
                    guard let estimate else { return }
                    _ = try await model.approveWalletConnect(request, estimate: estimate, passphrase: passphrase)
                default:
                    _ = try await model.signWalletConnect(request, passphrase: passphrase)
                }
            } catch WalletConnectError.unknownOutcome(let hash) {
                // Signed and maybe included: never offer to sign it again.
                await model.walletConnect.respondError(request, .internalError(WalletConnectError.unknownOutcome(hash).localizedDescription))
            } catch {
                setError(error.localizedDescription)
            }
        }
    }

    override func closed() {
        estimateTask?.cancel()
        password.clear()
    }

    static func readable(_ message: Data) -> String {
        if let text = String(data: message, encoding: .utf8), !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t" && $0 != "\r" }) {
            return text
        }
        return "0x" + message.hexString
    }

    /// The typed data's message, pretty-printed for reading.
    static func pretty(typedData: String) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: Data(typedData.utf8)) as? [String: Any], let message = object["message"],
              let data = try? JSONSerialization.data(withJSONObject: message, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func scrolled(_ child: Widget, maxHeight: Int32) -> Widget {
        let scroller = Widget(gtk_scrolled_window_new()!)
        gtk_scrolled_window_set_policy(scroller.opaque, GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_propagate_natural_height(scroller.opaque, 1)
        gtk_scrolled_window_set_max_content_height(scroller.opaque, maxHeight)
        gtk_scrolled_window_set_child(scroller.opaque, child.pointer)
        return scroller
    }
}

/// The dApp's icon, the title and the dApp's claimed name and host.
@MainActor
enum WalletConnectHeader {
    static func make(metadata: WalletConnect.Metadata, title: String) -> Widget {
        var line: [Widget] = []
        if let host = metadata.host { line.append(UI.label(host)) }
        line.append(UI.label("Not verified", classes: ["dim-label", "caption"])
            .tooltip("WalletConnect does not prove which site is asking: any dApp can claim any name."))
        let heading = Sheet.title(title)
        gtk_label_set_ellipsize(heading.opaque, PANGO_ELLIPSIZE_END)
        gtk_label_set_wrap(heading.opaque, 0)
        return UI.hbox(spacing: 12, [
            DAppIconView.make(url: metadata.icons.first.flatMap(URL.init(string:)), size: 44),
            UI.vbox(spacing: 2, [heading, UI.hbox(spacing: 6, line)]).align(v: GTK_ALIGN_CENTER),
        ])
    }
}
