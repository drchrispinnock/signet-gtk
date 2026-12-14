import CAdwaita
import Foundation

/// The single window: a header bar (the window's title and controls, which the Mac draws for
/// itself) above `WalletHomeView`. Holds the window actions the menus and shortcuts use.
@MainActor
enum MainWindow {
    static func make(app: Widget, model: WalletViewModel) -> Widget {
        let window = Widget(adw_application_window_new(app.as())!)
        gtk_window_set_title(window.as(), "Signet")
        gtk_window_set_default_size(window.as(), 560, 780)
        // `.frame(minWidth: 480, minHeight: 720)` upstream.
        window.size(width: 480, height: 720)

        let actions = Actions(window: window)
        let home = WalletHomeView(model: model, actions: actions)
        Operations.install(on: actions, app: app, model: model)
        Operations.installShortcuts(app: app)

        let header = Widget(adw_header_bar_new()!)
        let toolbar = Widget(adw_toolbar_view_new()!)
        adw_toolbar_view_add_top_bar(toolbar.opaque, header.pointer)
        adw_toolbar_view_set_content(toolbar.opaque, home.root.pointer)
        adw_application_window_set_content(window.as(), toolbar.pointer)
        window.retain(home)
        return window
    }
}

/// The default screen from spec/EXAMPLE.png: header, action row, asset list, NFT grid. With no
/// wallets yet it shows a prompt to create the first address instead. The GTK counterpart of
/// upstream's `Views/WalletHomeView.swift`.
@MainActor
final class WalletHomeView {
    let model: WalletViewModel
    let root: Widget
    private let toasts: Widget
    private let content = UI.vbox(spacing: 24)
    private let errorLabel = UI.label(classes: ["error-message"], wrap: true, xalign: 0.5)
    private var trackers: [Tracker] = []
    /// Which kind of screen `content` holds, so it is rebuilt only when that changes.
    private var shownWallet: Wallet.ID?? = .none
    /// The experimental settings the dashboard was drawn with: a change draws it again, as
    /// upstream's `.id(branding)` does (layer marks and consolidated balances redraw their own
    /// views there; here the dashboard is drawn again for those too).
    private var shownExperimental: (branding: Layer2Branding, marks: LayerMarks, consolidates: Bool)?
    private var dashboard: DashboardView?
    private var welcome: NoWalletsView?

    init(model: WalletViewModel, actions: Actions) {
        self.model = model
        content.margins(24).expand(h: true, v: true).align(v: GTK_ALIGN_FILL)
        let scroller = Widget(gtk_scrolled_window_new()!)
        gtk_scrolled_window_set_policy(scroller.opaque, GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_child(scroller.opaque, content.pointer)
        scroller.expand(h: true, v: true)

        errorLabel.margins(top: 8, bottom: 8, start: 8, end: 8)
        let status = NodeStatusBar(monitor: model.nodeMonitor, layer2: model.l2Monitor)
        let column = UI.vbox(spacing: 0, [scroller, errorLabel, UI.separator(), status.root])
        column.retain(status, key: "signet-status")

        toasts = Widget(adw_toast_overlay_new()!)
        adw_toast_overlay_set_child(toasts.opaque, column.pointer)
        root = toasts

        self.actions = actions
        Operations.unported = { [weak self] in self?.showToast($0) }
        Operations.presentSettings = { [weak self] in self?.presentSettings() }
        trackers.append(Tracker { [unowned self] in self.updateContent() })
        trackers.append(Tracker { [unowned self] in
            let message = self.model.errorMessage
            UI.setText(self.errorLabel, message ?? "")
            self.errorLabel.isVisible = message != nil
        })
        trackers.append(Tracker { [unowned self] in self.presentSheets() })
        trackers.append(Tracker { [unowned self] in self.presentDAppRequest() })
        trackers.append(Tracker { [unowned self] in self.presentWalletConnect() })
        trackers.append(Tracker { [unowned self] in self.presentNFTSheets() })
        trackers.append(Tracker { [unowned self] in self.presentAirGapImport() })

        // `.task` upstream: start watching the nodes and load the account.
        model.nodeMonitor.start()
        model.l2Monitor.start()
        Task { await model.refresh() }
    }

    private let actions: Actions

    /// The account dashboard or, with no accounts, the welcome screen.
    private func updateContent() {
        let wallet = model.selectedWallet
        let experimental = Experimental.shared
        let settings = (branding: experimental.branding, marks: experimental.marks, consolidates: experimental.consolidates)
        let brandingChanged = shownExperimental.map { $0.branding != settings.branding } ?? false
        guard shownWallet != .some(wallet?.id) || shownExperimental.map({ $0 != settings }) ?? true else { return }
        shownWallet = .some(wallet?.id)
        shownExperimental = settings
        // `.onChange(of: branding) { Task { await model.refresh() } }`: the rows' names follow.
        if brandingChanged { Task { await model.refresh() } }
        if let wallet {
            let dashboard = DashboardView(model: model, wallet: wallet)
            self.dashboard = dashboard
            welcome = nil
            content.setChildren(dashboard.children)
        } else {
            let welcome = NoWalletsView(model: model)
            self.welcome = welcome
            dashboard = nil
            content.setChildren([welcome.root])
        }
    }

    /// The sheets on screen, by their action name.
    private var presented: [String: Sheet] = [:]

    /// Upstream presents a sheet for each `isPresenting…` flag: the same here, and a sheet not
    /// ported yet says so and lowers its flag, so the menu item can be used again. A sheet whose
    /// flag the model lowers is closed; one the user closes lowers its flag.
    private func presentSheets() {
        for sheet in Operations.sheets {
            let wanted = model[keyPath: sheet.flag]
            if let shown = presented[sheet.action] {
                if !wanted { shown.dismiss() }
                continue
            }
            guard wanted else { continue }
            guard let view = makeSheet(sheet.action) else {
                model[keyPath: sheet.flag] = false
                showToast("\(sheet.title) is not available on Linux yet.")
                continue
            }
            presented[sheet.action] = view
            view.onClosed = { [weak self, model] in
                self?.presented[sheet.action] = nil
                if model[keyPath: sheet.flag] { model[keyPath: sheet.flag] = false }
                switch sheet.action {
                // `onDismiss:` upstream: what the scan found opens the next sheet.
                case "scan-qr": model.routePendingScan()
                case "send": model.sendPrefill = nil
                default: break
                }
            }
            view.present(over: root)
        }
    }

    private var dappRequest: DAppRequestSheet?

    /// `.sheet(item: model.dapps.current)`: the request at the front of the queue, replaced when
    /// the queue moves on.
    private func presentDAppRequest() {
        let current = model.dapps.current
        if let shown = dappRequest, shown.request.id == current?.id { return }
        dappRequest?.dismiss()
        dappRequest = nil
        guard let current else { return }
        let view = DAppRequestSheet(model: model, request: current)
        dappRequest = view
        view.onClosed = { [weak self, weak view] in if self?.dappRequest === view { self?.dappRequest = nil } }
        view.present(over: root)
    }

    private var walletConnectItem: (id: String, sheet: Sheet)?

    /// `.sheet(item: model.walletConnect.current)`: a WalletConnect proposal or request, proposals
    /// first, replaced when the queue moves on.
    private func presentWalletConnect() {
        let current = model.walletConnect.current
        if let shown = walletConnectItem, shown.id == current?.id { return }
        let old = walletConnectItem
        walletConnectItem = nil
        old?.sheet.dismiss()
        guard let current else { return }
        let view: Sheet = switch current {
        case .proposal(let proposal): WalletConnectProposalSheet(model: model, proposal: proposal)
        case .request(let request): WalletConnectRequestSheet(model: model, request: request)
        }
        walletConnectItem = (current.id, view)
        view.onClosed = { [weak self, weak view] in if self?.walletConnectItem?.sheet === view { self?.walletConnectItem = nil } }
        view.present(over: root)
    }

    private var nftOperation: TransferNFTSheet?
    private var nftDownload: DownloadNFTsSheet?
    private var tokenOperation: TransferTokenSheet?
    private var domainOperation: TransferDomainSheet?

    /// `.sheet(item:)` for `nftOperation`, `tokenOperation`, `domainOperation` and `nftDownload`: each shown
    /// while its item is set, the item cleared when the sheet closes.
    private func presentNFTSheets() {
        let operation = model.nftOperation
        if nftOperation?.operation != operation {
            // Forgotten before it is closed, so its closing leaves the new item alone.
            let old = nftOperation
            nftOperation = nil
            old?.dismiss()
            if let operation {
                let view = TransferNFTSheet(model: model, operation: operation)
                nftOperation = view
                view.onClosed = { [weak self, weak view, model] in
                    guard let self, self.nftOperation === view else { return }
                    self.nftOperation = nil
                    model.nftOperation = nil
                }
                view.present(over: root)
            }
        }
        let token = model.tokenOperation
        if tokenOperation?.token != token {
            let old = tokenOperation
            tokenOperation = nil
            old?.dismiss()
            if let token {
                let view = TransferTokenSheet(model: model, token: token)
                tokenOperation = view
                view.onClosed = { [weak self, weak view, model] in
                    guard let self, self.tokenOperation === view else { return }
                    self.tokenOperation = nil
                    model.tokenOperation = nil
                }
                view.present(over: root)
            }
        }
        let domain = model.domainOperation
        if domainOperation?.domain != domain {
            let old = domainOperation
            domainOperation = nil
            old?.dismiss()
            if let domain {
                let view = TransferDomainSheet(model: model, domain: domain)
                domainOperation = view
                view.onClosed = { [weak self, weak view, model] in
                    guard let self, self.domainOperation === view else { return }
                    self.domainOperation = nil
                    model.domainOperation = nil
                }
                view.present(over: root)
            }
        }
        let download = model.nftDownload
        if nftDownload?.download != download {
            // Forgotten before it is closed, so its closing leaves the new item alone.
            let old = nftDownload
            nftDownload = nil
            old?.dismiss()
            if let download {
                let view = DownloadNFTsSheet(model: model, downloader: model.nftDownloader, download: download)
                nftDownload = view
                view.onClosed = { [weak self, weak view, model] in
                    guard let self, self.nftDownload === view else { return }
                    self.nftDownload = nil
                    model.nftDownload = nil
                }
                view.present(over: root)
            }
        }
    }

    private var airGapImport: AddAirGapAccountSheet?

    /// `.sheet(isPresented: model.airGapImport != nil)`: the accounts a Vault shared, until the
    /// sheet closes.
    private func presentAirGapImport() {
        let accounts = model.airGapImport
        if airGapImport?.accounts == accounts { return }
        let old = airGapImport
        airGapImport = nil
        old?.dismiss()
        guard let accounts else { return }
        let view = AddAirGapAccountSheet(model: model, accounts: accounts)
        airGapImport = view
        view.onClosed = { [weak self, weak view, model] in
            guard let self, self.airGapImport === view else { return }
            self.airGapImport = nil
            model.airGapImport = nil
        }
        view.present(over: root)
    }

    private func presentSettings() {
        guard presented["settings"] == nil else { return }
        let view = SettingsView(model: model)
        presented["settings"] = view
        view.onClosed = { [weak self] in self?.presented["settings"] = nil }
        view.present(over: root)
    }

    private func makeSheet(_ action: String) -> Sheet? {
        switch action {
        case "create-account": CreateWalletSheet(model: model)
        case "rename-account": RenameWalletSheet(model: model)
        case "add-address": AddAddressSheet(model: model)
        case "forget-account": ForgetAccountSheet(model: model)
        case "export-key": ExportKeySheet(model: model)
        case "remember-key": RememberKeySheet(model: model)
        case "prove-possession": ProofOfPossessionSheet(model: model)
        case "import-account": ImportAccountSheet(model: model)
        case "faucet": FaucetSheet(model: model)
        case "buy": BuySheet(model: model)
        case "dapps": DAppsSheet(model: model)
        case "sign-multisig": SignMultisigSheet(model: model)
        case "submit-multisig": SubmitMultisigSheet(model: model)
        case "create-multisig": CreateMultisigSheet(model: model)
        case "add-multisig": AddMultisigSheet(model: model)
        case "governance": GovernanceSheet(model: model)
        case "baking": BakingSheet(model: model)
        case "connect-ledger": ConnectLedgerSheet(model: model)
        case "connect-remote-signer": ConnectRemoteSignerSheet(model: model)
        case "scan-qr": ScanQRSheet(model: model)
        case "networks": NetworksSheet(model: model)
        case "bridge": BridgeSheet(model: model)
        case "move-assets": MoveAssetsSheet(model: model)
        case "shield": ShieldSheet(model: model)
        case "unshield": UnshieldSheet(model: model)
        case "send-shielded": SendShieldedSheet(model: model)
        case "shielded-address": ShieldedAddressSheet(model: model)
        case "shield-settings": ShieldSettingsSheet(model: model)
        case "staking": StakingSheet(model: model)
        case "send": model.selectedWallet.map { SendSheet(model: model, sender: $0) }
        case "receive": model.selectedWallet.map { ReceiveSheet(model: model, wallet: $0, domains: model.domains, showsEtherlink: EtherlinkAlias.isOffered && model.network.hasL2 && $0.address.isUsableOnEtherlink) }
        default: nil
        }
    }

    func showToast(_ text: String) {
        let toast = adw_toast_new(text)!
        adw_toast_overlay_add_toast(toasts.opaque, toast)
    }
}

/// The dashboard for one account: header, action row, then the balances and delegate (or why
/// the account has none), then the activity.
@MainActor
final class DashboardView {
    let model: WalletViewModel
    let wallet: Wallet
    let children: [Widget]
    private let identity: WalletIdentityView
    private let badge: NetworkBadgeMenu
    private let menu: AppMenuButton
    private let actions: ActionButtonsView
    private let activity: ActivityTabsView
    private let connecting: DAppConnectingNotice
    private let expiring: ExpiringDomainsNotice
    private let balances = UI.vbox(spacing: 24)
    private var assets: AssetListView?
    private var delegate: DelegateRowView?
    private var notOnChain: AccountNotOnChainView?
    private var tracker: Tracker?

    init(model: WalletViewModel, wallet: Wallet) {
        self.model = model
        self.wallet = wallet
        identity = WalletIdentityView(model: model, wallet: wallet)
        badge = NetworkBadgeMenu(model: model)
        menu = AppMenuButton(model: model)
        actions = ActionButtonsView(model: model)
        let header = UI.hbox(spacing: 8, [identity.root.expand(h: true), badge.root.align(v: GTK_ALIGN_START), menu.root.align(v: GTK_ALIGN_START)])
        activity = ActivityTabsView(model: model)
        connecting = DAppConnectingNotice(model: model)
        expiring = ExpiringDomainsNotice(model: model)
        children = [header, connecting.root, expiring.root, actions.root, balances, UI.separator(), activity.root]
        tracker = Tracker { [unowned self] in self.updateBalances() }
    }

    /// `if model.accountNotOnChain { AccountNotOnChainView } else { AssetListView; DelegateRowView }`
    private func updateBalances() {
        if model.accountNotOnChain {
            guard notOnChain == nil else { return }
            let view = AccountNotOnChainView(model: model, wallet: wallet)
            notOnChain = view
            assets = nil
            delegate = nil
            balances.setChildren([view.root])
        } else {
            guard assets == nil else { return }
            let list = AssetListView(model: model)
            let row = DelegateRowView(model: model)
            assets = list
            delegate = row
            notOnChain = nil
            balances.setChildren([list.root, row.root])
        }
    }
}

/// Shown when there is nothing to display yet.
@MainActor
final class NoWalletsView {
    let model: WalletViewModel
    let root: Widget
    private let importError = UI.label(classes: ["error-message"], wrap: true, xalign: 0.5)
    private let options = UI.vbox(spacing: 10)
    private var tracker: Tracker?

    init(model: WalletViewModel) {
        self.model = model
        let icon = UI.resourceImage("signet-256", "png", pixelSize: 96) ?? UI.image(icon: "avatar-default-symbolic", pixelSize: 96)
        // Upstream: "…a Tezos Wallet for the Mac."
        let title = UI.label("Welcome to Signet, a Tezos Wallet.", classes: ["welcome-title"], wrap: true, xalign: 0.5)
        let prompt = UI.label("How would you like to start?", classes: ["dim-label"], xalign: 0.5)
        options.size(width: 440).align(h: GTK_ALIGN_CENTER)
        gtk_widget_set_hexpand(options.pointer, 0)
        importError.isVisible = false
        root = UI.vbox(spacing: 20, [UI.spacer(), icon, title, prompt, options, importError, UI.spacer()]).expand(h: true, v: true)
        tracker = Tracker { [unowned self] in self.updateOptions() }
    }

    private var hasOctezWallet: Bool { model.importableWalletCount > 0 }

    private func updateOptions() {
        var rows = [
            // Upstream: "Generate a fresh key on this Mac, …"
            StartOption.make(title: "Create a new account", detail: "Generate a fresh key on this computer, protected with a password.",
                             symbol: "list-add-symbolic", prominent: true) { [model] in model.isPresentingCreateWallet = true },
            StartOption.make(title: "Import an existing account", detail: "From a secret key or a recovery phrase of 12 to 24 words.",
                             symbol: "dialog-password-symbolic") { [model] in model.isPresentingImportAccount = true },
            StartOption.make(title: "Connect a Ledger", detail: "Use a key that stays on your hardware wallet.",
                             symbol: "media-removable-symbolic") { [model] in model.isPresentingConnectLedger = true },
            StartOption.make(title: "Connect a remote signer", detail: "Use a key held by a remote signer such as octez-signer or Signatory.",
                             symbol: "network-server-symbolic") { [model] in model.isPresentingConnectRemoteSigner = true },
        ]
        if model.hasCamera {
            rows.append(StartOption.make(title: "Import from QR code", detail: "Scan a secret key or a recovery phrase with the camera.",
                                         symbol: "camera-photo-symbolic") { [model] in model.isPresentingScanQR = true })
        }
        if hasOctezWallet {
            let count = model.importableWalletCount
            rows.append(StartOption.make(
                title: "Import your octez-client wallet",
                detail: "Found \(count) \(count == 1 ? "account" : "accounts") in ~/.tezos-client. Copies the files into ~/.signet; octez-client keeps working.",
                symbol: "folder-download-symbolic"
            ) { [weak self] in self?.importWallets() })
        }
        options.setChildren(rows)
    }

    private func importWallets() {
        importError.isVisible = false
        do {
            try model.importFromOctezClient()
        } catch {
            UI.setText(importError, error.localizedDescription)
            importError.isVisible = true
        }
    }
}

/// One of the ways to start on a cold boot: an icon, a title, a line of detail and a chevron.
@MainActor
enum StartOption {
    static func make(title: String, detail: String, symbol: String, prominent: Bool = false, action: @escaping @MainActor () -> Void) -> Widget {
        let icon = UI.image(icon: symbol, pixelSize: 24).classes("symbol").size(width: 32)
        let text = UI.vbox(spacing: 2, [
            UI.label(title, classes: ["heading"]),
            UI.label(detail, classes: ["dim-label"], wrap: true),
        ]).expand(h: true)
        let chevron = UI.image(icon: "go-next-symbolic", pixelSize: 12).classes("dim-label")
        let row = UI.hbox(spacing: 14, [icon, text, chevron])
        let button = UI.button(content: row, classes: ["start-option"] + (prominent ? ["prominent"] : []), action: action)
        button.accessibleLabel("\(title). \(detail)")
        return button
    }
}

/// A dApp being connected from a browser link, a scan or the dApps sheet: the wait for its first
/// request, or why it did not come. Its request's own sheet replaces it. Shown while
/// `model.dappConnecting` is set. Upstream's `DAppConnectingNotice`.
@MainActor
final class DAppConnectingNotice {
    let model: WalletViewModel
    let root: Widget
    private let icon = UI.hbox(spacing: 0)
    private let text = UI.label(wrap: true)
    private var tracker: Tracker?

    init(model: WalletViewModel) {
        self.model = model
        let close = UI.iconButton("window-close-symbolic", tooltip: "Hide") { [model] in model.dappConnecting = nil }
        close.align(v: GTK_ALIGN_CENTER)
        root = UI.hbox(spacing: 10, [icon.align(v: GTK_ALIGN_CENTER), text.expand(h: true), close]).classes("dapp-connecting")
        tracker = Tracker { [unowned self] in self.update() }
    }

    private func update() {
        guard let connecting = model.dappConnecting else {
            root.isVisible = false
            return
        }
        root.isVisible = true
        UI.setText(text, connecting.text)
        switch connecting.phase {
        case .waiting:
            let spinner = Widget(gtk_spinner_new()!)
            gtk_spinner_start(spinner.opaque)
            icon.setChildren([spinner])
            root.setClass("failed", false)
        case .failed:
            icon.setChildren([UI.image(icon: "dialog-warning-symbolic", pixelSize: 16).classes("warning-text")])
            root.setClass("failed", true)
        }
    }
}

/// The user's Tezos Domains names that expire within two months, on the dashboard, soonest
/// first, each with a Renew link to Tezos Domains; dismissable for the session. Shown while
/// `model.expiringDomains` has any and it was not dismissed. Upstream's `ExpiringDomainsNotice`.
@MainActor
final class ExpiringDomainsNotice {
    let model: WalletViewModel
    let root: Widget
    private let lines = UI.vbox(spacing: 4)
    private var tracker: Tracker?

    init(model: WalletViewModel) {
        self.model = model
        let icon = UI.image(icon: "x-office-calendar-symbolic", pixelSize: 20).classes("warning-text").align(v: GTK_ALIGN_START)
        let close = UI.iconButton("window-close-symbolic", tooltip: "Hide until Signet starts again") { [model] in model.expiringDomainsDismissed = true }
        close.align(v: GTK_ALIGN_START)
        root = UI.hbox(spacing: 10, [icon, lines.expand(h: true), close]).classes("expiring-domains")
        tracker = Tracker { [unowned self] in self.update() }
    }

    private func update() {
        let names = model.expiringDomains
        root.isVisible = !names.isEmpty && !model.expiringDomainsDismissed
        guard root.isVisible else { return }
        let now = Date()
        var rows: [Widget] = names.prefix(3).map { name in
            var line = [UI.label("\(name.name) expires \(DomainReminders.phrase(until: name.expires, now: now))", classes: ["heading"]),
                        UI.label("· \(name.owner)", classes: ["dim-label"])]
            if let url = URL(string: "https://app.tezos.domains/domain/\(name.name)") {
                line.append(Widget(gtk_link_button_new_with_label(url.absoluteString, "Renew")!).classes("flat"))
            }
            return UI.hbox(spacing: 6, line)
        }
        if names.count > 3 {
            rows.append(UI.label("and \(names.count - 3) more", classes: ["dim-label", "caption"]))
        }
        lines.setChildren(rows)
    }
}
