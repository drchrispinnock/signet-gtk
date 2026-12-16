import CAdwaita
import CWebKit
import Foundation

/// What the Mac's About panel shows (`Credits.rtf` and `NSHumanReadableCopyright` upstream),
/// for `signet-gtk --version` and the burger menu's About Signet. `AboutTests` checks the
/// credits against the pinned upstream files.
enum About {
    static let name = "Signet"
    /// Upstream: "A Tezos wallet for the Mac."
    static let summary = "A Tezos wallet."
    static let credits = [
        "Built with Claude and Taquito.",
        "Icon and Audit by ChatGPT.",
        "Thanks to Simon, Fabrice, Thomas, Arthur, Devon, Antony and the Tezos Foundation.",
    ]
    static let copyright = "© Chris Pinnock 2026"
    static let upstreamURL = "https://github.com/drchrispinnock/signet"
    static let portURL = "https://github.com/drchrispinnock/signet-gtk"

    /// The release this program was packaged as: `packaging/stage.sh` writes it into the
    /// resource bundle (`version`, from `packaging/version.sh`). A plain `swift build` has none.
    static let version: String? = {
        guard let url = Bundle.module.url(forResource: "version", withExtension: nil),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let version = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return version.isEmpty ? nil : version
    }()

    /// "Signet 0.9.24", or "Signet (development build)".
    static var title: String { version.map { "\(name) \($0)" } ?? "\(name) (development build)" }

    /// The system and the libraries this process runs on, for bug reports.
    static var platform: String {
        var uts = utsname()
        uname(&uts)
        func field<T>(_ value: T) -> String {
            withUnsafeBytes(of: value) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        }
        return [
            "\(field(uts.sysname)) \(field(uts.release)) \(field(uts.machine))",
            "GTK \(gtk_get_major_version()).\(gtk_get_minor_version()).\(gtk_get_micro_version())",
            "libadwaita \(adw_get_major_version()).\(adw_get_minor_version()).\(adw_get_micro_version())",
            "WebKitGTK \(webkit_get_major_version()).\(webkit_get_minor_version()).\(webkit_get_micro_version())",
        ].joined(separator: " · ")
    }

    /// What `signet-gtk --version` prints.
    static var versionText: String {
        """
        \(title)
        \(summary)

        \(credits.joined(separator: "\n"))

        \(copyright). MIT License.
        \(portURL)
        \(upstreamURL) (the Mac app)

        \(platform)

        """
    }

    /// About Signet: libadwaita's About dialog over `window`.
    @MainActor static func present(on window: Widget) {
        let dialog = Widget(adw_about_dialog_new()!)
        adw_about_dialog_set_application_name(dialog.opaque, name)
        adw_about_dialog_set_application_icon(dialog.opaque, "org.tezos.signet")
        adw_about_dialog_set_version(dialog.opaque, version ?? "development build")
        adw_about_dialog_set_comments(dialog.opaque, ([summary] + credits).joined(separator: "\n\n"))
        adw_about_dialog_set_developer_name(dialog.opaque, "Chris Pinnock")
        adw_about_dialog_set_copyright(dialog.opaque, copyright)
        adw_about_dialog_set_license_type(dialog.opaque, GTK_LICENSE_MIT_X11)
        adw_about_dialog_set_website(dialog.opaque, SignetApp.websiteURL.absoluteString)
        adw_about_dialog_set_issue_url(dialog.opaque, portURL + "/issues")
        adw_about_dialog_add_link(dialog.opaque, "Source code", portURL)
        adw_about_dialog_add_link(dialog.opaque, "Signet for the Mac", upstreamURL)
        adw_about_dialog_set_debug_info(dialog.opaque, "\(title)\n\(platform)\n")
        adw_dialog_present(dialog.as(), window.pointer)
    }
}
