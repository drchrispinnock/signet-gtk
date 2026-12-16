import Foundation
import Testing
@testable import Signet

/// `signet-gtk --version` and About Signet say what the Mac's About panel says: the credits in
/// upstream's `Credits.rtf` and the copyright in its `Info.plist`, less "for the Mac".
struct AboutTests {
    static let upstream = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("upstream/Signet")

    @Test func theCreditsAreUpstreams() throws {
        let rtf = try String(contentsOf: Self.upstream.appendingPathComponent("Resources/Credits.rtf"), encoding: .utf8)
        #expect(rtf.contains("A Tezos wallet for the Mac."), "upstream's summary changed: update About.summary")
        for line in About.credits {
            #expect(rtf.contains(line), "\(line)")
        }
        #expect(rtf.contains(About.upstreamURL.replacingOccurrences(of: "https://", with: "")))
    }

    @Test func theCopyrightIsUpstreams() throws {
        let plist = try String(contentsOf: Self.upstream.appendingPathComponent("Info.plist"), encoding: .utf8)
        #expect(plist.contains("<string>\(About.copyright)</string>"))
    }

    @Test func theVersionTextLeadsWithTheTitle() {
        let text = About.versionText
        #expect(text.hasPrefix(About.title + "\n" + About.summary + "\n"))
        #expect(About.title.hasPrefix("Signet "))
        #expect(text.contains("GTK 4."))
    }
}
