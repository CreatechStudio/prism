import AppKit
import MelismaFormats
import MelismaKit
import SwiftUI
import Testing

@MainActor struct LyricsTests {
    /// The words in a window, with the pointer over them for good.
    private func scroll(_ controller: LyricsController, onScroll: @escaping () -> Void) throws -> NSWindow {
        _ = NSApplication.shared
        let lines = (0..<40).map { "<p begin=\"\($0 * 5)s\" end=\"\($0 * 5 + 4)s\">Line \($0)</p>" }.joined()
        let ttml = "<tt xmlns=\"http://www.w3.org/ns/ttml\"><body><div>\(lines)</div></body></tt>"
        controller.install(document: try TTMLDecoder().decode(Data(ttml.utf8)), time: 60, playing: true)
        // In the corner of the screen, so that a place on the screen is the same place in the window.
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 400), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LyricsPlayer(controller: controller).onUserScroll { _ in onScroll() })
        window.contentView?.layoutSubtreeIfNeeded()
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -120, wheel2: 0, wheel3: 0))
        wheel.location = CGPoint(x: 150, y: (NSScreen.screens.first?.frame.height ?? 0) - 200)
        let event = try #require(NSEvent(cgEvent: wheel))
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let words = try #require(views(window.contentView!).first { $0 is LyricsView })
        words.scrollWheel(with: event)
        return window
    }

    @Test func goesBackAfterScrolling() async throws {
        let lyrics = Lyrics()
        let window = try scroll(lyrics.controller) { lyrics.scrolled() }
        defer { window.close() }
        #expect(!lyrics.controller.isFollowing)
        try await Task.sleep(for: .seconds(3))
        #expect(!lyrics.controller.isFollowing)
        try await Task.sleep(for: .seconds(1.5))
        #expect(lyrics.controller.isFollowing)
    }
}
