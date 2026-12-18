import CAdwaita
import CWebKit
import Foundation

/// The GTK counterpart of upstream's `SignetApp.swift`: builds the model, owns the application
/// and its single window. libadwaita's `AdwApplication` is unique per user session through
/// D-Bus, so a second launch hands over to the running one, as `LSMultipleInstancesProhibited`
/// does on the Mac.
@MainActor
enum SignetApp {
    /// True when this process is the host for `SignetTests`. SwiftPM runs the tests in a runner
    /// of their own that never starts the app, so this is only kept for upstream's callers.
    /// The Getting Started chapter of the Signet book online, for when the bundled copy is missing.
    static let gettingStartedURL = URL(string: "https://leanpub.com/read/tezossignet/ID110-starting_1_Getting")!
    /// Signet's website, opened from the burger menu.
    static let websiteURL = URL(string: "https://signetwallet.org")!
    nonisolated static var isTestHost: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }

    /// The app's model, as upstream builds it. Under a test host it is built on in-memory stores
    /// only (S24).
    static func makeModel(isTestHost: Bool = isTestHost) -> WalletViewModel {
        if isTestHost {
            return WalletViewModel(wallets: [], chain: MockChainService(), multisig: MockMultisigService(), walletStore: InMemoryWalletStore(), nodeProbe: { _ in throw URLError(.notConnectedToInternet) })
        }
        TaquitoBridge.shared.configureLog(at: TaquitoBridge.logFileURL)
        TaquitoBridge.shared.operationJournal = OperationJournal(directory: TezosClientStore.defaultDirectory)
        return WalletViewModel(
            chainFactory: { network in TaquitoChainService(network: network) },
            keyGenerator: KeyGenerator(),
            ledger: BridgeLedgerService(),
            keyImporter: BridgeKeyImporter(),
            multisig: BridgeMultisigService(),
            importSource: TezosClientStore.octezClientDirectory,
            directorySettings: WalletDirectorySettings(),
            storeFactory: { directory in
                (wallets: TezosClientStore(directory: directory), state: FileAppStateStore(directory: directory))
            },
            backupSettings: BackupSettings(),
            dappStorageFactory: { directory in OctezConnectStorage(directory: directory) },
            dappDiagnostics: DeveloperSettings.dappDiagnostics,
            startDApps: true,
            shieldedStoreFactory: { directory, chain -> any ShieldedWalletStore in
                guard let directory else { return InMemoryShieldedWalletStore() }
                return FileShieldedWalletStore(directory: directory, chain: chain)
            },
            walletConnectFactory: { directory in
                WalletConnectManager(storage: WalletConnectStorage(directory: directory), projectID: WalletConnect.projectID,
                                     webSocketFactory: WalletConnectSocketPolicy.factory)
            }
        )
    }

    private static var model: WalletViewModel?
    private static var window: Widget?
    private static var cameraWatcher: CameraWatcher?

    /// The model and its window once the app is up, for what upstream presents from outside a
    /// view (AirGap Vault's signing panel).
    static var current: (model: WalletViewModel, window: Widget)? {
        guard let model, let window else { return nil }
        return (model, window)
    }

    static func run() -> Int32 {
        // Session-only keys live in memory (`SessionKeyStore`); a core dump would write that
        // memory to disk, so no core file is ever produced.
        var none = rlimit(rlim_cur: 0, rlim_max: 0)
        #if os(Linux)
        setrlimit(__rlimit_resource_t(RLIMIT_CORE.rawValue), &none)
        #else
        setrlimit(RLIMIT_CORE, &none)
        #endif
        #if os(FreeBSD)
        // Foundation on FreeBSD makes a missing ~/.config with a file's mode (rw-rw-rw-), which
        // nothing can then enter, so preferences are never saved; make it properly first.
        mkdir(g_get_user_config_dir(), 0o700)
        #endif

        MainLoop.attachMainQueue()
        // G_APPLICATION_HANDLES_OPEN: a raw value, since GLib 2.90 imports the flags as an option
        // set. The app opens signet:// links (`open` below); a link given to a second launch is
        // passed to the running one, as on the Mac.
        let app = Widget(adw_application_new("org.tezos.signet", GApplicationFlags(rawValue: 1 << 2))!)
        // Registered with the session manager, so GTK reports the screensaver and lock
        // (`screensaver-active`), when remembered passwords are forgotten. G_TYPE_BOOLEAN by value:
        // the macro is not imported.
        var registers = GValue()
        g_value_init(&registers, GType(5 << 2))
        g_value_set_boolean(&registers, 1)
        g_object_set_property(app.as(), "register-session", &registers)
        g_value_unset(&registers)
        Signals.connect(app, "startup") {
            // WebKit takes the thread it is first set up on for the main thread, and the Buy
            // sheet's web view needs that to be GTK's. The bridge, made after startup, uses
            // JavaScriptCore (WebKit's engine) on a thread of its own, so WebKit is set up here
            // first, by making its default context (no web view: making and dropping one here
            // crashed FreeBSD's WebKitGTK at launch about one time in four).
            _ = webkit_web_context_get_default()
            Style.install()
            // The icon the package installs under the application id.
            gtk_window_set_default_icon_name("org.tezos.signet")
        }
        Signals.connect(app, "activate") { activate(app) }
        let open: @convention(c) (gpointer?, UnsafeMutablePointer<OpaquePointer?>?, gint, UnsafePointer<gchar>?, gpointer?) -> Void = { app, files, count, _, _ in
            var urls: [URL] = []
            for index in 0..<Int(max(count, 0)) {
                guard let file = files?[index], let uri = g_file_get_uri(file) else { continue }
                if let url = URL(string: String(cString: uri)) { urls.append(url) }
                g_free(uri)
            }
            MainActor.assumeIsolated { SignetApp.openURLs(urls, app: Widget(app!)) }
        }
        g_signal_connect_data(app.raw, "open", unsafeBitCast(open, to: GCallback.self), nil, nil, GConnectFlags(rawValue: 0))
        // `signet-gtk --version`: handled in the launching process, before it looks for a running
        // Signet or opens a display, so it works anywhere and with Signet already open.
        g_application_add_main_option(app.as(), "version", 0, GOptionFlags(rawValue: 0), G_OPTION_ARG_NONE,
                                      "Show the version and credits, then exit", nil)
        let localOptions: @convention(c) (gpointer?, UnsafeMutablePointer<GVariantDict>?, gpointer?) -> gint = { _, options, _ in
            guard let options, g_variant_dict_contains(options, "version") != 0 else { return -1 }
            print(About.versionText, terminator: "")
            return 0
        }
        g_signal_connect_data(app.raw, "handle-local-options", unsafeBitCast(localOptions, to: GCallback.self), nil, nil, GConnectFlags(rawValue: 0))
        return g_application_run(app.as(), CommandLine.argc, CommandLine.unsafeArgv)
    }

    /// `.onOpenURL`: signet://?type=tzip10&data=<pairing code>, what a dApp's wallet list opens
    /// for desktop wallets. The window comes up first if this launch was only to open the link.
    private static func openURLs(_ urls: [URL], app: Widget) {
        activate(app)
        for url in urls { model?.handleIncomingURL(url) }
    }

    /// Remembered passwords go when the computer sleeps, its screen locks or the screensaver
    /// starts, as they do on the Mac when it sleeps or locks: logind's `PrepareForSleep` on the
    /// system bus, and GTK's `screensaver-active` (which needs the app registered with the
    /// session manager).
    private static func forgetPasswordsOnSleepOrLock(app: Widget, model: WalletViewModel) {
        Signals.connect(app, "notify::screensaver-active") { [model] in
            var active = GValue()
            g_value_init(&active, GType(5 << 2))   // G_TYPE_BOOLEAN
            g_object_get_property(app.as(), "screensaver-active", &active)
            if g_value_get_boolean(&active) != 0 { model.forgetRememberedPassphrases() }
            g_value_unset(&active)
        }
        guard let bus = g_bus_get_sync(G_BUS_TYPE_SYSTEM, nil, nil) else { return }
        let onSignal: GDBusSignalCallback = { _, _, _, _, _, _, _ in
            MainActor.assumeIsolated { SignetApp.current?.model.forgetRememberedPassphrases() }
        }
        g_dbus_connection_signal_subscribe(bus, "org.freedesktop.login1", "org.freedesktop.login1.Manager", "PrepareForSleep",
                                           "/org/freedesktop/login1", nil, GDBusSignalFlags(rawValue: 0), onSignal, nil, nil)
    }

    private static func activate(_ app: Widget) {
        if let window {
            gtk_window_present(window.as())
            return
        }
        let model = makeModel()
        self.model = model
        Appearance.stored.apply()
        let window = MainWindow.make(app: app, model: model)
        self.window = window
        // Shows the Scan QR code items while a camera is attached.
        cameraWatcher = CameraWatcher { [model] hasCamera in model.hasCamera = hasCamera }
        gtk_window_present(window.as())
        Disclaimer.presentIfWanted(over: window, app: app)
        // Tezos Domains expiry reminders: at launch, then once a day.
        DomainReminderSchedule.start(model: model)
        forgetPasswordsOnSleepOrLock(app: app, model: model)
    }
}
