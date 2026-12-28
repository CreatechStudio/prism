import MelismaKit
import MelismaStage
import SwiftUI

/// The panel, and the lyrics beside it when they're open. With the controls hidden, the song's cover takes the
/// panel's place. The lyrics can also have the window to themselves: when they're opened from the menu bar, or
/// while it's pinned. While they're open the window can be resized, and they get all the room the panel doesn't need.
struct MainWindow: View {
    /// How much of each side shows, and how tall the window is with the lyrics. Without them it's as tall as the panel.
    private struct Layout: Equatable { var panel, lyrics, height: CGFloat }
    private static let leastLyrics = CGSize(width: 340, height: 300)

    let model: PrismModel
    @AppStorage("showsLyrics") private var showsLyrics = false
    @AppStorage("hidesControls") private var hidesControls = false
    @AppStorage("isPinned") private var isPinned = false
    @AppStorage("pinsOnlyLyrics") private var pinsOnlyLyrics = false
    /// The size the window was last dragged to. No height means as tall as the panel.
    @AppStorage("lyricsWidth") private var lyricsWidth = Double(LyricsPane.width)
    @AppStorage("lyricsHeight") private var lyricsHeight = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Nil until the window has appeared.
    @State private var opened: Layout?
    /// The window can't be resized meanwhile, because it has to follow `opened`.
    @State private var isSliding = true
    /// How wide the lyrics are drawn while they slide.
    @State private var slidingWidth: CGFloat?
    /// What the window really is, which after a drag or a zoom isn't what `opened` says.
    @State private var size = CGSize.zero
    /// How tall the panel last was, so the window stays that tall without it.
    @State private var height: CGFloat = 500
    /// Light or dark, as the Mac is. Going back to nil instead would leave what's in the window dark.
    @State private var system: ColorScheme?

    private var hasLyrics: Bool { (showsLyrics || model.onlyLyrics) && model.nowPlaying.followsSongs && !model.showsSetup }
    private var target: Layout {
        guard hasLyrics else { return Layout(panel: PrismPanel.width, lyrics: 0, height: height) }
        let onlyLyrics = model.onlyLyrics || isPinned && pinsOnlyLyrics
        let least = onlyLyrics ? Self.leastLyrics.height : height
        return Layout(panel: onlyLyrics ? 0 : PrismPanel.width, lyrics: max(lyricsWidth, Self.leastLyrics.width),
                      height: lyricsHeight == 0 ? height : max(lyricsHeight, least))
    }

    var body: some View {
        let layout = opened ?? target, showsLyrics = layout.lyrics > 0, resizes = showsLyrics && !isSliding
        let fullWidth = slidingWidth ?? layout.lyrics, shown = showsLyrics ? min(1, layout.lyrics / fullWidth) : 0
        let showsCover = hasLyrics && hidesControls
        ZStack(alignment: .top) {
            if layout.panel == 0 {
                Color.clear.frame(width: PrismPanel.width)
            } else if showsCover {
                CoverView(model: model)
                    .frame(width: PrismPanel.width)
                    .frame(minHeight: height, maxHeight: .infinity)
                    .transition(.opacity)
            } else {
                // One panel with the lyrics or without, so opening them doesn't start it afresh.
                PrismPanel(model: model)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                    .frame(maxHeight: showsLyrics ? .infinity : nil, alignment: .top)
                    .background {
                        if showsLyrics {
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
        .opacity(layout.panel / PrismPanel.width)
        .frame(minWidth: PrismPanel.width + (resizes ? Self.leastLyrics.width : layout.lyrics),
               idealWidth: PrismPanel.width + layout.lyrics,
               maxWidth: resizes ? .infinity : PrismPanel.width + layout.lyrics,
               minHeight: resizes ? (layout.panel == 0 ? Self.leastLyrics.height : nil) : showsLyrics ? layout.height : nil,
               idealHeight: showsLyrics ? layout.height : nil,
               maxHeight: resizes ? .infinity : showsLyrics ? layout.height : nil,
               alignment: .topLeading)
        // Behind, and as tall as the window, which the cover's colours fill. Always full width while it slides,
        // so the words hold still while the window grows and shrinks over them.
        .background(alignment: .leading) {
            if showsLyrics {
                LyricsPane(model: model)
                    .frame(width: resizes ? nil : PrismPanel.width + fullWidth)
                    .opacity(shown)
                    .environment(\.colorScheme, .dark)
            }
        }
        // The panel leaves past the window's left edge.
        .padding(.leading, layout.panel - PrismPanel.width)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) {
            guard resizes, let window = $0.object as? NSWindow, window.identifier?.rawValue.hasPrefix("main") == true else { return }
            lyricsWidth = size.width - layout.panel
            lyricsHeight = abs(size.height - height) < 1 ? 0 : size.height
        }
        // Without the lyrics there's nothing to fill a whole screen with.
        .windowFullScreenBehavior(.disabled)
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
    /// sizes really change, a frame at a time.
    private func slide(to target: Layout) async {
        var from = opened ?? target, target = target
        if !isSliding, from.lyrics > 0 {
            let now = Layout(panel: from.panel, lyrics: size.width - from.panel, height: size.height)
            // Dragged, zoomed or tiled since: the lyrics keep that size for as long as they're open.
            if target.lyrics > 0, abs(now.lyrics - from.lyrics) > 1 || abs(now.height - from.height) > 1 {
                target.lyrics = now.lyrics
                target.height = target.panel == 0 ? now.height : max(now.height, height)
            }
            from = now
        }
        if from.lyrics > 0 || target.lyrics > 0 {
            slidingWidth = max(from.lyrics, target.lyrics)
            if from != target {
                if from.lyrics == 0 { from.height = height }
                opened = from
                isSliding = true
            }
        }
        if from != target, from.lyrics > 0 || target.lyrics > 0, !reduceMotion {
            // Quick to start and slow to settle. No bounce: past its full width the window has nothing to show.
            let spring = Spring(duration: 0.5, bounce: 0), start = Date()
            while !Task.isCancelled {
                let done = spring.value(target: 1.0, time: Date().timeIntervalSince(start))
                guard done < 0.998 else { break }
                opened = Layout(panel: from.panel + (target.panel - from.panel) * done,
                                lyrics: from.lyrics + (target.lyrics - from.lyrics) * done,
                                height: from.height + (target.height - from.height) * done)
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        guard !Task.isCancelled else { return }
        opened = target
        // The window takes on the last size before it's let go, or it would keep the one before.
        try? await Task.sleep(for: .milliseconds(50))
        guard !Task.isCancelled else { return }
        isSliding = false
        slidingWidth = nil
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
/// panel; the backdrop, made from the cover, goes all the way across behind the panel.
struct LyricsPane: View {
    /// How wide the words are until the window is resized.
    static let width: CGFloat = 380
    private static let titleBar: CGFloat = 32
    let model: PrismModel
    private var lyrics: Lyrics { model.lyrics }

    private static let style: LyricsConfiguration = {
        var style = LyricsConfiguration()
        style.typography.fontSize = 26
        style.typography.fontWeight = .bold
        // Left to itself this grows once the words are wider than 500, and lines that just fitted would break.
        style.layout.horizontalPadding = 20
        // The GPU has the music to split as well.
        style.performance.fpsCap = 60
        return style
    }()

    var body: some View {
        // The stage has to know where the words go from the start. If it's told a moment later, SwiftUI may have
        // asked for its smallest size in between, and then it never gets smaller than it was, however small the window.
        GeometryReader { stage(words: Self.words(in: $0.size)) }
            .ignoresSafeArea()
            .task { await lyrics.follow(model) }
    }

    private func stage(words: CGRect) -> some View {
        MelismaStage(controller: lyrics.controller, configuration: Self.style,
                     stageConfiguration: MelismaStageConfiguration(isPlaying: lyrics.isPlaying, lyricsFrame: words),
                     artwork: lyrics.artwork)
            .onLineTap { lyrics.play(from: $0.seekTime, in: model) }
            .onUserScroll { _ in lyrics.scrolled() }
            .overlay(alignment: .trailing) {
                if lyrics.notFound {
                    VStack(spacing: 8) {
                        Text("No lyrics found").font(.title3.weight(.semibold))
                        if lyrics.isMusicCacheGone { Text(LRCLIBNote.reopenMusic).font(.callout).multilineTextAlignment(.center) }
                    }
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.horizontal, 24)
                    .frame(width: words.width)
                }
            }
            .overlay(alignment: .topTrailing) {
                if lyrics.source == .lrclib {
                    LRCLIBNote(fromMusic: model.nowPlaying.player == NowPlaying.music, isMusicCacheGone: lyrics.isMusicCacheGone)
                        .padding(.trailing, WindowButtons.width).padding(.top, 2)
                }
            }
    }

    /// Below the title bar, or moving the window by it would click a line and jump there.
    private static func words(in size: CGSize) -> CGRect {
        CGRect(x: PrismPanel.width, y: titleBar,
               width: max(0, size.width - PrismPanel.width), height: max(0, size.height - titleBar))
    }
}

private struct LRCLIBNote: View {
    static var reopenMusic: String {
        String(localized: "Music's cache was deleted while Music was open. To get Apple's lyrics, quit Music and open it again.")
    }

    let fromMusic: Bool
    let isMusicCacheGone: Bool
    @State private var showsNote = false

    private var note: String {
        let warning = String(localized: "These lyrics are from LRCLIB, a public collection, so the words or their timing may be wrong.")
        guard fromMusic else { return warning }
        return warning + " " + (isMusicCacheGone ? Self.reopenMusic : String(localized: "To get Apple's own, open the lyrics in Music."))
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
