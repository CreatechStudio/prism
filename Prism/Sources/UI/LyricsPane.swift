import MelismaKit
import MelismaStage
import SwiftUI

/// The panel, and the lyrics beside it when they're open. With the controls hidden, the song's cover takes the
/// panel's place. The lyrics can also have the window to themselves: when they're opened from the menu bar, or
/// while it's pinned.
struct MainWindow: View {
    /// How much of each side shows.
    private struct Widths: Equatable { var panel, lyrics: CGFloat }

    let model: PrismModel
    @AppStorage("showsLyrics") private var showsLyrics = false
    @AppStorage("hidesControls") private var hidesControls = false
    @AppStorage("isPinned") private var isPinned = false
    @AppStorage("pinsOnlyLyrics") private var pinsOnlyLyrics = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Nil until the window has appeared.
    @State private var opened: Widths?
    /// How tall the panel last was, so the window stays that tall without it.
    @State private var height: CGFloat = 500
    /// Light or dark, as the Mac is. Going back to nil instead would leave what's in the window dark.
    @State private var system: ColorScheme?

    private var hasLyrics: Bool { (showsLyrics || model.onlyLyrics) && model.nowPlaying.followsSongs && !model.showsSetup }
    private var target: Widths {
        Widths(panel: hasLyrics && (model.onlyLyrics || isPinned && pinsOnlyLyrics) ? 0 : PrismPanel.width, lyrics: hasLyrics ? LyricsPane.width : 0)
    }

    var body: some View {
        let widths = opened ?? target, shown = widths.lyrics / LyricsPane.width
        let showsCover = hasLyrics && hidesControls
        ZStack {
            if widths.panel == 0 {
                Color.clear.frame(width: PrismPanel.width, height: height)
            } else if showsCover {
                CoverView(model: model)
                    .frame(width: PrismPanel.width, height: height)
                    .transition(.opacity)
            } else {
                // One panel with the lyrics or without, so opening them doesn't start it afresh.
                PrismPanel(model: model)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                    .background {
                        if widths.lyrics > 0 {
                            // Blurred, and dark enough to read the panel on any cover.
                            Rectangle().fill(.ultraThinMaterial).overlay(.black.opacity(0.3)).ignoresSafeArea()
                                .opacity(shown)
                                .environment(\.colorScheme, .dark)
                        }
                    }
                    .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.35), value: showsCover)
        .opacity(widths.panel / PrismPanel.width)
        .padding(.trailing, widths.lyrics)
        // Behind, and as tall as the panel: the cover's colours fill the whole window. Always full width,
        // so the words hold still while the window grows and shrinks over them.
        .background(alignment: .leading) {
            if widths.lyrics > 0 {
                LyricsPane(model: model)
                    .frame(width: PrismPanel.width + LyricsPane.width)
                    .opacity(shown)
                    .environment(\.colorScheme, .dark)
            }
        }
        // The panel leaves past the window's left edge.
        .frame(width: widths.panel + widths.lyrics, alignment: .trailing)
        .overlay(alignment: .topTrailing) {
            WindowButtons(model: model, hasControlsButton: hasLyrics && !(isPinned && pinsOnlyLyrics)).ignoresSafeArea()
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
    /// widths really change, a frame at a time.
    private func slide(to target: Widths) async {
        if let from = opened, from != target, !reduceMotion {
            // Quick to start and slow to settle. No bounce: past its full width the window has nothing to show.
            let spring = Spring(duration: 0.5, bounce: 0), start = Date()
            while !Task.isCancelled {
                let done = spring.value(target: 1.0, time: Date().timeIntervalSince(start))
                guard done < 0.998 else { break }
                opened = Widths(panel: from.panel + (target.panel - from.panel) * done,
                                lyrics: from.lyrics + (target.lyrics - from.lyrics) * done)
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        if !Task.isCancelled { opened = target }
    }
}

/// What the window itself can do, in its top corner: there whether the panel is or not.
private struct WindowButtons: View {
    static let width: CGFloat = 92
    let model: PrismModel
    let hasControlsButton: Bool
    @AppStorage("showsLyrics") private var showsLyrics = false
    @AppStorage("hidesControls") private var hidesControls = false
    @AppStorage("isPinned") private var isPinned = false
    @AppStorage("pinsOnlyLyrics") private var pinsOnlyLyrics = false

    private var controlsAreHidden: Bool { hidesControls || model.onlyLyrics }

    var body: some View {
        HStack(spacing: 0) {
            if hasControlsButton {
                Button {
                    hidesControls = !controlsAreHidden
                    if model.onlyLyrics {
                        showsLyrics = true   // they stay, and the panel joins them
                        model.onlyLyrics = false
                    }
                } label: { icon("slider.vertical.3") }
                    .help(controlsAreHidden ? "Show Controls" : "Hide Controls")
                    .accessibilityLabel(controlsAreHidden ? "Show Controls" : "Hide Controls")
            }
            Button {
                isPinned.toggle()
                if isPinned && pinsOnlyLyrics { showsLyrics = true }
            } label: {
                icon(isPinned ? "pin.fill" : "pin").foregroundStyle(isPinned ? AnyShapeStyle(.primary) : AnyShapeStyle(.primary.opacity(0.65)))
            }
            .help(isPinned ? "Stop Keeping Window on Top" : "Keep Window on Top")
            .accessibilityLabel("Keep Window on Top")
            .accessibilityAddTraits(isPinned ? .isSelected : [])
            Menu {
                Toggle("Show Only Lyrics While on Top", isOn: Binding(get: { pinsOnlyLyrics }, set: {
                    pinsOnlyLyrics = $0
                    if $0 && isPinned { showsLyrics = true }
                }))
                .disabled(!model.nowPlaying.followsSongs)
            } label: {
                icon("chevron.down", size: 9, width: 16)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Window Options")
            .accessibilityLabel("Window Options")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary.opacity(0.65))   // readable on any cover
        .padding(.trailing, 8)
        .padding(.top, 3)
    }

    private func icon(_ symbol: String, size: CGFloat = 12, width: CGFloat = 28) -> some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .semibold))
            .frame(width: width, height: 26)
            .contentShape(.rect)
    }
}

/// Opens and closes the lyrics, which sit beside the panel in the window. The menu bar panel has no room for them,
/// so from there they get the window to themselves.
struct LyricsButton: View {
    let model: PrismModel
    @AppStorage("showsLyrics") private var showsLyrics = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isInMenuBar) private var isInMenuBar

    private var isOpen: Bool { (showsLyrics || model.onlyLyrics) && model.openWindows.contains("main") }

    var body: some View {
        Button {
            if isOpen && model.onlyLyrics {
                dismissWindow(id: "main")
            } else if isOpen || !isInMenuBar {
                showsLyrics.toggle()
            } else {
                dismiss()   // the menu bar panel, which would stay on top of the window
                openWindow.main(of: model, onlyLyrics: true)
            }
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
                if lyrics.source == .lrclib {
                    LRCLIBNote(fromMusic: model.nowPlaying.player == NowPlaying.music)
                        .padding(.trailing, WindowButtons.width).padding(.top, 2)
                }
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
