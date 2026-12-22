// swift-tools-version:6.0
import Foundation
import PackageDescription

/// The bridge bundle. Upstream moved the bridge into its own repository, signet-bridge, which it
/// carries as the submodule `TaquitoBridge` (December 2026, after 0.9.26): the bundle is then
/// `upstream/TaquitoBridge/dist/taquito-bridge.js`, checked out by `git submodule update --init
/// --recursive`. An earlier pin has it in `upstream/Signet/Resources`. Either builds.
let bridgeBundle = FileManager.default.fileExists(atPath: "\(Context.packageDirectory)/upstream/TaquitoBridge/dist/taquito-bridge.js")
    ? "upstream/TaquitoBridge/dist/taquito-bridge.js"
    : "upstream/Signet/Resources/taquito-bridge.js"

/// Upstream files that need macOS frameworks (JavaScriptCore's Objective-C API, AppKit, Core Image,
/// Sparkle). Sources/SignetGTK/Platform has a replacement for each one the rest of the module
/// needs; the others are left out until a view needs them.
let macOnly = [
    "Services/TaquitoBridge.swift",
    "Services/QRCode.swift",
    "Services/QRScanner.swift",
    "Services/ImageLoader.swift",
    "Services/ArtworkCache.swift",
    "Services/Appearance.swift",
    "Services/UpdaterService.swift",
    "Services/tzel_blake2s.c",
    "Services/tzel_blake2s.h",
    "Resources/Assets.xcassets",
    "Resources/Credits.rtf",
].map { "upstream/Signet/\($0)" }

let macOnlyTests = [
    "QRCodeTests.swift",
    "TestHostIsolationTests.swift",
    "UpdaterTests.swift",
]

/// hidapi's pkg-config name: Linux ships one library per backend (hidraw is the kernel's own,
/// needing no libusb); FreeBSD has a single libhidapi on top of usbhid.
#if os(Linux)
let hidapi = "hidapi-hidraw"
#else
let hidapi = "hidapi"
#endif

/// With `--static-swift-stdlib` the Swift runtime's `backtrace()` must be linked explicitly on
/// FreeBSD, where it lives in libexecinfo rather than libc.
#if os(FreeBSD)
let platformLibraries: [LinkerSetting] = [.linkedLibrary("execinfo")]
#else
let platformLibraries: [LinkerSetting] = []
#endif

let package = Package(
    name: "signet-gtk",
    products: [.executable(name: "signet-gtk", targets: ["Signet"])],
    dependencies: [
        // CryptoKit's API on Linux and the BSDs.
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
    ],
    targets: [
        .target(name: "CTzel", path: "Sources/CTzel", cSettings: [.unsafeFlags(["-O3"])]),
        .systemLibrary(name: "CJavaScriptCore", path: "Sources/CJavaScriptCore", pkgConfig: "javascriptcoregtk-6.0",
                       providers: [.apt(["libjavascriptcoregtk-6.0-dev"])]),
        .systemLibrary(name: "CHidapi", path: "Sources/CHidapi", pkgConfig: hidapi,
                       providers: [.apt(["libhidapi-dev"])]),
        // WebP, which gdk-pixbuf reads only with a loader most systems lack: TzKT's avatars are WebP.
        .systemLibrary(name: "CWebP", path: "Sources/CWebP", pkgConfig: "libwebp",
                       providers: [.apt(["libwebp-dev"])]),
        // WebKitGTK, for the on-ramp's widget inside the Buy sheet (`BuyWebView`).
        .systemLibrary(name: "CWebKit", path: "Sources/CWebKit", pkgConfig: "webkitgtk-6.0",
                       providers: [.apt(["libwebkitgtk-6.0-dev"])]),
        // zlib, for AirGap Vault's gzipped codes (Compression on the Mac). In the base system on
        // FreeBSD, so linked by name rather than found with pkg-config.
        .systemLibrary(name: "CZlib", path: "Sources/CZlib", providers: [.apt(["zlib1g-dev"])]),
        .systemLibrary(name: "CAdwaita", path: "Sources/CAdwaita", pkgConfig: "libadwaita-1",
                       providers: [.apt(["libadwaita-1-dev"])]),
        // Upstream's Models, Services and ViewModels compiled as they are, plus the GTK app and
        // the replacements for the Mac-only files: one module named Signet holding everything,
        // as on the Mac, so upstream's `@testable import Signet` tests run here unchanged.
        .executableTarget(
            name: "Signet",
            dependencies: ["CTzel", "CJavaScriptCore", "CHidapi", "CWebP", "CZlib", "CAdwaita", "CWebKit", .product(name: "Crypto", package: "swift-crypto")],
            path: ".",
            exclude: macOnly,
            sources: ["upstream/Signet/Models", "upstream/Signet/Services", "upstream/Signet/ViewModels", "Sources/SignetGTK"],
            resources: [
                .copy(bridgeBundle),
                .copy("upstream/Signet/Resources/tzel-shadownet-producer.json"),
                .copy("upstream/docs/images/signet-256.png"),
                // Help > Getting Started: upstream's copy of the book's chapter and the
                // screenshots it shows (110/, plus 120/networks.png).
                .copy("upstream/Signet/Resources/GettingStarted/110-starting.md"),
                .copy("upstream/Signet/Resources/GettingStarted/110"),
                .copy("upstream/Signet/Resources/GettingStarted/120"),
                // The images AssetListView draws, out of the asset catalogue Xcode compiles.
                .copy("upstream/Signet/Resources/Assets.xcassets/TezosToken.imageset/tezos-token-round.svg"),
                .copy("upstream/Signet/Resources/Assets.xcassets/EtherlinkLogo.imageset/etherlink-avatar.svg"),
                .copy("upstream/Signet/Resources/Assets.xcassets/TezosXLogo.imageset/tezos-x-round.svg"),
                .copy("upstream/Signet/Resources/Assets.xcassets/TezosXMini.imageset/tezos-x-mini.svg"),
                .copy("upstream/Signet/Resources/Assets.xcassets/ShieldLogo.imageset/shield.png"),
            ],
            swiftSettings: [
                // Upstream reaches the C hashing through Xcode's bridging header; do the same.
                .unsafeFlags(["-import-objc-header", "\(Context.packageDirectory)/Sources/CTzel/include/tzel_blake2s.h"]),
            ],
            linkerSettings: platformLibraries
        ),
        // Upstream's tests, unchanged, less those that exercise Mac-only code (views, AppKit
        // images, WebKit). Each left out here waits on the GTK version of what it tests.
        .testTarget(name: "SignetTests", dependencies: ["Signet", .product(name: "Crypto", package: "swift-crypto")], path: "upstream/SignetTests", exclude: macOnlyTests),
        // The port's own tests: its copies of upstream policy checked against the pinned upstream.
        .testTarget(name: "SignetGTKTests", dependencies: ["Signet"], path: "Tests/SignetGTKTests"),
    ]
)
