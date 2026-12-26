import MelismaKit
import MelismaStage
import SwiftUI

/// The panel, and the lyrics beside it when they're open.
struct MainWindow: View {
    let model: PrismModel
    @AppStorage("showsLyrics") private var showsLyrics = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// How much of the lyrics shows; nil until the window has appeared.
    @State private var opened: CGFloat?
    /// Light or dark, as the Mac is. Going back to nil instead would leave what's in the window dark.
    @State private var system: ColorScheme?

    private var target: CGFloat {
        showsLyrics && model.nowPlaying.supportsTransport && !model.showsSetup ? LyricsPane.width : 0
    }

    var body: some View {
        let width = opened ?? target, shown = width / LyricsPane.width
        // One panel either way, so opening the lyrics doesn't start it afresh.
        PrismPanel(model: model)
            .background {
                if width > 0 {
                    // Blurred, and dark enough to read the panel on any cover.
                    Rectangle().fill(.ultraThinMaterial).overlay(.black.opacity(0.3)).ignoresSafeArea()
                        .opacity(shown)
                        .environment(\.colorScheme, .dark)
                }
            }
            .padding(.trailing, width)
            // Behind, and as tall as the panel: the cover's colours fill the whole window. Always full width,
            // so the words hold still while the window grows and shrinks over them.
            .background(alignment: .leading) {
                if width > 0 {
                    LyricsPane(model: model)
                        .frame(width: PrismPanel.width + LyricsPane.width)
                        .opacity(shown)
                        .environment(\.colorScheme, .dark)
                }
            }
            // White text on the dark backdrop, from when that's more there than not. The whole window turns dark,
            // not just the panel, or a popover would get the white text and keep its light background.
            .preferredColorScheme(shown > 0.5 ? .dark : system)
            .onReceive(NSApp.publisher(for: \.effectiveAppearance)) {
                system = $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
            }
            .task(id: target) { await slide(to: target) }
    }

    /// A SwiftUI animation moves what's in a window, but the window itself jumps to its final size. So the
    /// width really changes, a frame at a time.
    private func slide(to target: CGFloat) async {
        if let from = opened, from != target, !reduceMotion {
            // Quick to start and slow to settle. No bounce: past its full width the window has nothing to show.
            let spring = Spring(duration: 0.5, bounce: 0), start = Date()
            while !Task.isCancelled {
                let moved = spring.value(target: target - from, time: Date().timeIntervalSince(start))
                guard abs(target - from - moved) > 0.5 else { break }
                opened = from + moved
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        if !Task.isCancelled { opened = target }
    }
}

/// Opens and closes the lyrics, which sit beside the panel in the window. The menu bar panel has no room for them.
struct LyricsButton: View {
    let model: PrismModel
    @AppStorage("showsLyrics") private var showsLyrics = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    private var isOpen: Bool { showsLyrics && model.openWindows.contains("main") }

    var body: some View {
        Button {
            guard !model.openWindows.contains("main") else { return showsLyrics.toggle() }
            showsLyrics = true
            dismiss()   // the menu bar panel, which would stay on top of the window
            openWindow(id: "main")
            NSApp.activate()
        } label: {
            Image(systemName: "quote.bubble")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isOpen ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .frame(width: 28, height: 28)
                .background(isOpen ? Palette.accent : .clear, in: .circle)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(isOpen ? "Hide Lyrics" : "Show Lyrics")
        .accessibilityLabel("Lyrics")
        .accessibilityAddTraits(isOpen ? .isSelected : [])
        .glassEffect(.regular.interactive(), in: .circle)
    }
}

/// The words, moving as they do in Apple Music, in time with what Unsung plays. They keep to the right of the
/// window; the backdrop, made from the cover, goes all the way across behind the panel.
struct LyricsPane: View {
    static let width: CGFloat = 380
    let model: PrismModel
    @State private var size = CGSize.zero
    private var lyrics: Lyrics { model.lyrics }

    private static let style: LyricsConfiguration = {
        var style = LyricsConfiguration()
        style.typography.fontSize = 26
        style.typography.fontWeight = .bold
        // The GPU has the music to split as well.
        style.performance.fpsCap = 60
        return style
    }()

    var body: some View {
        MelismaStage(controller: lyrics.controller, configuration: Self.style,
                     stageConfiguration: MelismaStageConfiguration(isPlaying: lyrics.isPlaying, lyricsFrame: words),
                     artwork: lyrics.artwork)
            .onLineTap { lyrics.play(from: $0.seekTime, in: model) }
            .onUserScroll { _ in lyrics.scrolled() }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .overlay(alignment: .trailing) {
                if lyrics.notFound {
                    Text("No lyrics found").font(.title3.weight(.semibold)).foregroundStyle(.white.opacity(0.6))
                        .frame(width: Self.width)
                }
            }
            .overlay(alignment: .topTrailing) {
                if lyrics.source == .lrclib { LRCLIBNote(fromMusic: model.nowPlaying.bundleID == NowPlaying.music).padding(12) }
            }
            .ignoresSafeArea()
            .task { await lyrics.follow(model) }
    }

    private var words: CGRect { CGRect(x: size.width - Self.width, y: 0, width: Self.width, height: size.height) }
}

private struct LRCLIBNote: View {
    let fromMusic: Bool
    @State private var showsNote = false

    private var note: String {
        let warning = String(localized: "These lyrics are from LRCLIB, a public collection, so the words or their timing may be wrong.")
        return fromMusic ? warning + " " + String(localized: "To get Apple's own, open the lyrics in Music.") : warning
    }

    var body: some View {
        Button { showsNote.toggle() } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.7))
                .frame(width: 28, height: 28)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(note)
        .accessibilityLabel("These lyrics may be wrong")
        .popover(isPresented: $showsNote, arrowEdge: .bottom) {
            Text(note)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 230, alignment: .leading)
                .padding(14)
        }
    }
}
