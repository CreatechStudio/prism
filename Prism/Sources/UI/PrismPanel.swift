import SwiftUI
import UniformTypeIdentifiers

enum Palette {
    /// Unsung's one accent: Createch's blue, lighter in dark mode so it stands out there and white text still reads on it.
    static let accent = Color("BrandBlue")
}

struct PrismPanel: View {
    static let width: CGFloat = 360
    let model: PrismModel
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 14) {
            if model.showsSetup {
                SetupView(model: model)
                    .transition(.opacity)
            } else {
                NowPlayingHeader(model: model)
                if model.source.file != nil { FileScrubber(model: model) }
                if case .failed(let message) = model.status {
                    Notice(symbol: "exclamationmark.triangle.fill", tint: .orange, text: message)
                } else if model.permissionProblem {
                    PermissionNotice()
                } else if model.nowPlaying.automationDenied {
                    AutomationNotice(app: model.source.name)
                } else if let tool = model.audioTool {
                    AudioToolNotice(model: model, tool: tool)
                }
                if model.microphone.isNew || model.microphone.isDenied { MicrophoneNotice(microphone: model.microphone) }
                if model.source.file == nil {
                    if model.saver.asksToSave {
                        SavePrompt(model: model)
                    } else if model.saver.needsStartOver, model.status == .live, case .one(let song?) = model.saver.saving {
                        StartOverNotice(model: model, title: song.title)
                    }
                }
                PresetStrip(model: model)
                CustomPresets(model: model)
                VStack(spacing: 6) {
                    ForEach(Bindable(model.mixer).stems) { $stem in
                        StemRow(model: model, stem: $stem)
                    }
                    MetronomeRow(model: model, metronome: model.metronome)
                }
            }
            Footer(model: model)
        }
        .animation(.smooth(duration: 0.45), value: model.showsSetup)
        .padding(16)
        .frame(width: Self.width)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Palette.accent, lineWidth: 3)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let song = urls.first(where: \.isAudioFile) else { return false }
            model.open(song)
            return true
        } isTargeted: { dropTargeted = $0 }
        .onAppear {
            MeterHub.shared.engine = model.engine
            model.refreshSources()
            LoginItem.shared.refresh()
        }
        // It may have been changed in System Settings meanwhile.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            LoginItem.shared.refresh()
        }
        .onChange(of: model.engine === nil) { MeterHub.shared.engine = model.engine }
    }
}

// MARK: - Header

private struct NowPlayingHeader: View {
    let model: PrismModel
    @State private var coverClicks = 0

    var body: some View {
        HStack(spacing: 12) {
            Artwork(url: model.nowPlaying.track?.artwork, hasTrack: model.nowPlaying.track != nil, fallback: model.source.icon)
                .onTapGesture {
                    coverClicks += 1
                    if coverClicks == 10 {
                        coverClicks = 0
                        model.saver.offersOriginal.toggle()
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                SourceMenu(model: model)
            }
            Spacer(minLength: 8)
            if model.nowPlaying.followsSongs { LyricsButton(model: model) }
            // A failed start shows as off, so turning it on is the retry.
            Toggle("Unsung", isOn: Binding(get: { model.isOn && !model.isFailed }, set: { model.setOn($0) }))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(Palette.accent)
                .help(model.isOn ? "Turn off and hand the audio back" : "Split \(model.source.name) live")
        }
    }

    private var title: String {
        if let track = model.nowPlaying.track, !track.title.isEmpty { return track.title }
        return model.source.name
    }

    private var subtitle: String {
        if let track = model.nowPlaying.track, !track.artist.isEmpty { return track.artist }
        if model.source.file != nil { return String(localized: "Audio file") }
        if model.source.target == .system { return String(localized: "Everything this Mac plays") }
        // Other apps may never say, so this doesn't claim that nothing is playing.
        return model.nowPlaying.supportsTransport ? String(localized: "Nothing playing") : String(localized: "Everything \(model.source.name) plays")
    }
}

private struct Artwork: View {
    let url: URL?
    /// False once the source changes: then the old cover goes, instead of waiting for a new one.
    let hasTrack: Bool
    let fallback: NSImage?
    @State private var image: NSImage?

    private static let height: CGFloat = 52
    /// A video's cover is shown whole, and the title moves over for it. Nothing gets wider than 16:9.
    private var width: CGFloat {
        guard let size = image?.size, size.height > 0 else { return Self.height }
        return Self.height * min(max(size.width / size.height, 1), 16 / 9)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary)
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                placeholder.transition(.opacity)
            }
        }
        .frame(width: width, height: Self.height)
        .animation(.easeInOut(duration: 0.25), value: image)
        // The last cover stays up until the next one has loaded, then cross-fades: no flash of the app
        // icon on every track change.
        .task(id: "\(url?.absoluteString ?? "")|\(hasTrack)") {
            guard let url else {
                if !hasTrack { image = nil }
                return
            }
            guard let (data, _) = try? await URLSession.shared.data(from: url), let loaded = NSImage(data: data) else { return }
            image = loaded
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.08)))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
    }

    @ViewBuilder private var placeholder: some View {
        if let fallback {
            Image(nsImage: fallback).resizable().padding(8)
        } else {
            Image(systemName: "hifispeaker.2").font(.title2).foregroundStyle(.secondary)
        }
    }
}

private struct SourceMenu: View {
    let model: PrismModel

    var body: some View {
        Menu {
            // Toggles, so the menu ticks the source Unsung is listening to.
            ForEach(model.sources) { source in
                Toggle(isOn: Binding(get: { model.source == source }, set: { _ in model.select(source) })) {
                    if let icon = source.icon {
                        Label { Text(source.name) } icon: { Image(nsImage: icon.resized(to: 16)) }
                    } else {
                        Text(source.name)
                    }
                }
            }
            Divider()
            Toggle(isOn: Binding(get: { model.source == .system }, set: { _ in model.select(.system) })) {
                Label("All Mac Audio", systemImage: "macbook")
            }
            Button("Choose App…", systemImage: "app.dashed") { model.chooseApp() }
            Divider()
            Button("Open Audio File…", systemImage: "folder") { model.chooseFile() }
        } label: {
            HStack(spacing: 3) {
                Text("from \(model.source.name)")
                Image(systemName: "chevron.up.chevron.down").imageScale(.small)
            }
            .font(.caption)
            .foregroundStyle(.tertiary)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
        .promoAnchor("source")
    }
}

/// Where a local file has got to; drag to move.
private struct FileScrubber: View {
    let model: PrismModel
    /// Follows the drag, and seeks when it's let go.
    @State private var dragged: Double?

    var body: some View {
        let position = dragged ?? model.filePosition
        HStack(spacing: 8) {
            Text(time(position))
            Slider(value: Binding(get: { min(position, model.fileDuration) }, set: { dragged = $0 }),
                   in: 0...max(model.fileDuration, 1)) { editing in
                if !editing, let target = dragged {
                    model.seekFile(to: target)
                    dragged = nil
                }
            }
            .controlSize(.mini)
            .tint(Palette.accent)
            .accessibilityLabel("Position")
            Text(time(model.fileDuration))
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }

    private func time(_ seconds: Double) -> String { Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond)) }
}

// MARK: - Presets

private struct PresetStrip: View {
    let model: PrismModel

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 6) {
                ForEach(Preset.builtIn) { preset in
                    let selected = model.mixer.activePreset == preset
                    Button {
                        model.mixer.apply(preset)
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: preset.symbol)
                                .font(.system(size: 15, weight: .medium))
                                .frame(height: 18)
                            Text(preset.name)
                                .font(.system(size: 9, weight: .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .foregroundStyle(selected ? .white : .primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        // A solid fill: a tinted glass loses its colour when the window isn't in front.
                        .background(selected ? Palette.accent : .clear, in: .rect(cornerRadius: 12))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .glassEffect(selected ? .regular.tint(Palette.accent).interactive() : .regular.interactive(),
                                 in: .rect(cornerRadius: 12))
                    .promoAnchor("preset.\(preset.id)")
                }
            }
        }
    }
}

/// The user's own mixes, and the way to save the current one.
private struct CustomPresets: View {
    let model: PrismModel
    @State private var naming = false

    var body: some View {
        HStack(spacing: 6) {
            if !model.mixer.customPresets.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(model.mixer.customPresets) { chip($0) }
                    }
                }
                .scrollIndicators(.hidden)
                .clipShape(Capsule())
            }
            Button { naming = true } label: {
                Label(model.mixer.customPresets.isEmpty ? "Save Mix as Preset" : "Save Mix", systemImage: "plus")
                    .font(.system(size: 11, weight: .medium))
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            // Always here, so nothing moves under the pointer while a fader is dragged.
            .disabled(model.mixer.activePreset != nil)
            .opacity(model.mixer.activePreset == nil ? 1 : 0.5)
            .help("Move the faders, then keep the mix as a preset for listening and saving")
            .popover(isPresented: $naming, arrowEdge: .bottom) { PresetNaming(model: model) }
            Spacer(minLength: 0)
        }
    }

    private func chip(_ preset: Preset) -> some View {
        let selected = model.mixer.activePreset == preset
        return Button { model.mixer.apply(preset) } label: {
            Text(preset.name)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(selected ? .white : .primary)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(selected ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.quaternary.opacity(0.6)), in: .capsule)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("Control-click to delete")
        .contextMenu {
            Button("Delete “\(preset.name)”", systemImage: "trash", role: .destructive) { model.deletePreset(preset) }
        }
    }
}

private struct PresetNaming: View {
    let model: PrismModel
    @State private var name = ""
    @Environment(\.dismiss) private var dismiss

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }
    private var existing: Preset? { trimmed.isEmpty ? nil : model.mixer.preset(named: trimmed) }
    private var isBuiltIn: Bool { existing.map(Preset.builtIn.contains) ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Save Mix as Preset").font(.headline)
            TextField("Name", text: $name).onSubmit(save)
            if isBuiltIn {
                Text("Unsung already has a preset with that name.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button(existing == nil || isBuiltIn ? "Save" : "Replace", action: save)
                    .buttonStyle(.borderedProminent)
                    .tint(Palette.accent)
                    .disabled(trimmed.isEmpty || isBuiltIn)
            }
        }
        .padding(16)
        .frame(width: 240)
    }

    private func save() {
        guard !trimmed.isEmpty, !isBuiltIn else { return }
        model.mixer.savePreset(named: trimmed)
        dismiss()
    }
}

// MARK: - Stems

private struct StemRow: View {
    let model: PrismModel
    @Binding var stem: Stem
    @State private var dragStart: Double?
    /// Set once a drag has really moved, so returning to the start point doesn't count as a click.
    @State private var dragged = false

    private var slot: Int { model.engine?.stemNames.firstIndex(of: stem.id) ?? Stem.catalogue.firstIndex { $0.id == stem.id } ?? 0 }
    private var audible: Bool { model.mixer.isAudible(stem) }

    var body: some View {
        HStack(spacing: 8) {
            fader
            RowButton(symbol: stem.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", active: stem.muted,
                      tint: .secondary, help: stem.muted ? "Unmute \(stem.title)" : "Mute \(stem.title)") { model.mixer.toggleMute(stem.id) }
                .promoAnchor("mute.\(stem.id)")
            RowButton(symbol: "headphones", active: stem.soloed, tint: Palette.accent,
                      help: stem.soloed ? "Stop Soloing \(stem.title)" : "Solo \(stem.title)") { model.mixer.toggleSolo(stem.id) }
                .promoAnchor("solo.\(stem.id)")
        }
    }

    private var fader: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary.opacity(0.5))
                // Fader position: neutral, so colour only ever means sound.
                Capsule()
                    .fill(.primary.opacity(audible ? 0.07 : 0.035))
                    .frame(width: max(geometry.size.height, geometry.size.width * stem.level))
                    .opacity(stem.level > 0 ? 1 : 0)
                // Live level.
                StemMeter(slot: slot, color: stem.color, gain: stem.level, audible: audible)
                    .allowsHitTesting(false)
                HStack(spacing: 8) {
                    Image(systemName: stem.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(audible ? stem.color : .secondary)
                        .frame(width: 18)
                    Text(stem.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(audible ? .primary : .secondary)
                    Spacer()
                    Text(valueLabel)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                .padding(.horizontal, 12)
            }
            .clipShape(Capsule())
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let start = dragStart ?? stem.level
                        dragStart = start
                        if abs(value.translation.width) > 2 { dragged = true }
                        guard dragged else { return }
                        stem.level = min(1, max(0, start + value.translation.width / geometry.size.width))
                    }
                    .onEnded { _ in
                        if !dragged { model.mixer.toggleMute(stem.id) }
                        dragStart = nil
                        dragged = false
                    }
            )
            .help("Drag to set the \(stem.title.lowercased()) level, click to mute")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(stem.title)
            .accessibilityValue(valueLabel)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: stem.level = min(1, stem.level + 0.05)
                case .decrement: stem.level = max(0, stem.level - 0.05)
                @unknown default: break
                }
            }
            .accessibilityAction(named: stem.muted ? "Unmute" : "Mute") { model.mixer.toggleMute(stem.id) }
        }
        .frame(height: 32)
        .promoAnchor("fader.\(stem.id)")
    }

    private var valueLabel: String {
        if stem.soloed { return String(localized: "Solo") }
        // While dragging a muted stem, show the level it will come back at.
        if !audible && dragStart == nil { return stem.muted ? String(localized: "Muted") : String(localized: "Off") }
        let gain = stem.level * stem.level
        if gain >= 0.999 { return "0 dB" }
        if gain < 0.001 { return "−∞" }
        let db = Int((20 * log10(gain)).rounded())
        return db == 0 ? "0 dB" : "−\(-db) dB"
    }
}

struct RowButton: View {
    let symbol: String
    let active: Bool
    let tint: Color
    let help: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 28, height: 28)
                .foregroundStyle(active ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .background(Circle().fill(active ? AnyShapeStyle(tint) : AnyShapeStyle(.quaternary.opacity(0.6))))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(active ? .isSelected : [])
        .animation(.snappy(duration: 0.15), value: active)
    }
}

// MARK: - Footer

private struct Footer: View {
    @Bindable var model: PrismModel
    @AppStorage("showsMenuBarIcon") private var showsMenuBarIcon = true
    @AppStorage("hidesDockIcon") private var hidesDockIcon = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isInMenuBar) private var isInMenuBar

    var body: some View {
        HStack(spacing: 10) {
            if model.nowPlaying.canControl && !model.showsSetup {
                PlayerTransport(model: model)
            }
            if model.source.file != nil && !model.showsSetup {
                HStack(spacing: 2) {
                    TransportButton(symbol: "backward.fill", label: "Back to Start") { model.seekFile(to: 0) }
                    TransportButton(symbol: model.filePlaying ? "pause.fill" : "play.fill",
                                    label: model.filePlaying ? "Pause" : "Play", large: true) { model.toggleFilePlaying() }
                        .keyboardShortcut(.space, modifiers: [])
                }
            }
            Spacer()
            if !model.showsSetup {   // the setup page says it all
                StatusLabel(model: model)
                SaveButton(model: model)
            }
            Menu {
                Picker("Latency", selection: $model.mode) {
                    ForEach(LatencyMode.allCases) { mode in
                        Text(verbatim: "\(mode.title) — \(mode.detail)").tag(mode)
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Toggle("Keep Music's Original Out of Screen Sharing", isOn: $model.hidesOriginal)
                    .disabled(!model.canHideOriginal)
                Toggle("Offer a Microphone for Meetings", isOn: Binding(get: { model.microphone.isOn }, set: { model.microphone.set($0) }))
                if model.microphone.isOn { VoicePicker(microphone: model.microphone) }
                Divider()
                // Without a Dock icon, this is the way back to it.
                if !model.openWindows.contains("main") || (isInMenuBar && model.onlyLyrics) {
                    Button("Open Main Window") {
                        dismiss()   // the menu bar panel, which would stay on top of the window
                        openWindow.main(of: model)
                    }
                }
                Button("Performance…") {
                    openWindow(id: "performance")
                    NSApp.activate()
                }
                CheckForUpdatesButton()
                ReportProblemButton()
                Divider()
                Toggle("Open at Login", isOn: Binding(get: { LoginItem.shared.isEnabled }, set: { LoginItem.shared.set($0) }))
                Toggle("Show in Menu Bar", isOn: $showsMenuBarIcon)
                Toggle("Hide Dock Icon When Window Is Closed", isOn: $hidesDockIcon)
                    .disabled(!showsMenuBarIcon)
                Divider()
                Button("Quit Unsung") { NSApp.terminate(nil) }.keyboardShortcut("q")
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .help("More")
            .accessibilityLabel("More")
            .glassEffect(.regular.interactive(), in: .circle)
            .fixedSize()
        }
    }
}

/// Which of the Mac's microphones goes into the one for meetings.
private struct VoicePicker: View {
    @Bindable var microphone: MeetingMicrophone

    var body: some View {
        Picker("Your Microphone", selection: $microphone.voice) {
            Text("Same as in System Settings").tag(VoiceChoice?.none)
            Text("None").tag(Optional(VoiceChoice.nobody))
            Divider()
            ForEach(microphone.voices, id: \.self) { Text(verbatim: $0.name).tag(Optional($0)) }
            if let voice = microphone.voice, voice != .nobody, !microphone.voices.contains(voice) {
                Text("\(voice.name) (Not Connected)").tag(Optional(voice))
            }
        }
    }
}

/// Previous, play and next.
struct PlayerTransport: View {
    let model: PrismModel

    var body: some View {
        HStack(spacing: 2) {
            TransportButton(symbol: "backward.fill", label: "Previous Track") { model.nowPlaying.send("previous track") }
            TransportButton(symbol: model.nowPlaying.isPlaying ? "pause.fill" : "play.fill",
                            label: model.nowPlaying.isPlaying ? "Pause" : "Play", large: true) {
                model.nowPlaying.send("playpause")
            }
            .keyboardShortcut(.space, modifiers: [])
            TransportButton(symbol: "forward.fill", label: "Next Track") { model.nowPlaying.send("next track") }
        }
    }
}

private struct TransportButton: View {
    let symbol: String
    let label: LocalizedStringKey
    var large = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: large ? 15 : 12, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: large ? 34 : 28, height: 28)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

private struct StatusLabel: View {
    let model: PrismModel

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
        }
        .help(helpText)
        // Animate mode changes only: the delay ticks down 0.1 s at a time when the music stops, and
        // animating every tick drew text on the CPU at up to a third of a core.
        .animation(.default, value: model.mode)
    }

    private var dotColor: Color {
        switch model.status {
        case .live: model.stats?.playing == true ? .green : .secondary
        case .installing, .loading, .waiting: .orange
        case .failed: .red
        case .off: .secondary.opacity(0.5)
        }
    }

    private var text: String {
        switch model.status {
        case .off: return String(localized: "Off")
        case .installing(let install):
            switch install.step {
            case .downloading: return String(localized: "Downloading \(Int(install.fraction * 100))%")
            case .checking: return String(localized: "Checking…")
            case .preparing: return String(localized: "Preparing…")
            }
        case .loading: return String(localized: "Loading model…")
        case .waiting(let message): return message
        case .failed: return String(localized: "Couldn't start")
        case .live:
            if model.source.file != nil {
                return !model.filePlaying ? String(localized: "Paused") : model.stats?.playing == true ? String(localized: "Playing") : String(localized: "Separating…")
            }
            guard let stats = model.stats else { return String(localized: "Listening") }
            if model.nowPlaying.supportsTransport && !model.nowPlaying.isPlaying { return String(localized: "Paused · \(model.mode.title)") }
            if !stats.playing { return stats.receivingAudio ? String(localized: "Separating…") : String(localized: "Listening") }
            return String(localized: "\(stats.latency, specifier: "%.1f") s behind · \(model.mode.title)")
        }
    }

    private var helpText: String {
        guard let stats = model.stats else { return "" }
        let step = Double(stats.plan.step) / 44_100, load = Int((stats.load * 100).rounded())
        let speakers = model.engine?.outputDeviceName ?? String(localized: "the speakers")
        return String(localized: "Each \(step, specifier: "%.1f") s step takes \(stats.chunkMilliseconds) ms to split (\(load)% of real time). Playing through \(speakers). Dropouts: \(stats.underruns).")
    }
}

// MARK: - Notices

private struct Notice: View {
    let symbol: String
    let tint: Color
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
    }
}

private struct PermissionNotice: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Notice(symbol: "lock.fill", tint: .orange,
                   text: String(localized: "Unsung can't hear anything yet. If something is playing, allow Unsung under Screen & System Audio Recording, then turn it off and on."))
            Button("Open Privacy Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
            }
            .buttonStyle(.glass)
            .controlSize(.small)
        }
    }
}

private struct AutomationNotice: View {
    let app: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Notice(symbol: "hand.raised.fill", tint: .orange,
                   text: String(localized: "Unsung isn't allowed to control \(app), so play, pause and skip won't work. Allow it under Automation."))
            Button("Open Automation Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
            }
            .buttonStyle(.glass)
            .controlSize(.small)
        }
    }
}

private struct MicrophoneNotice: View {
    let microphone: MeetingMicrophone

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if microphone.isDenied {
                Notice(symbol: "mic.slash.fill", tint: .orange,
                       text: String(localized: "Unsung isn't allowed to use your microphone, so it can't offer one for meetings. Allow it under Microphone, then turn this on again."))
                Button("Open Privacy Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                }
            } else {
                Notice(symbol: "mic.fill", tint: Palette.accent,
                       text: String(localized: "In the meeting, choose Unsung Microphone. It carries your voice and Unsung's mix, so share your screen without its sound. Unsung takes the music out of your voice when it plays on speakers, but headphones work better."))
                Button("Got It") { microphone.explained() }
            }
        }
        .buttonStyle(.glass)
        .controlSize(.small)
    }
}

private struct AudioToolNotice: View {
    let model: PrismModel
    let tool: AudioTool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Notice(symbol: "speaker.badge.exclamationmark.fill", tint: .orange, text: text)
            HStack {
                Button("Quit \(tool.name)") { tool.quit() }
                Button("Don't Show Again") { model.ignore(tool) }
            }
            .buttonStyle(.glass)
            .controlSize(.small)
        }
    }

    private var text: String {
        model.source == .system
            ? String(localized: "\(tool.name) may play the original over Unsung's mix. Quit it while Unsung is on.")
            : String(localized: "\(tool.name) may play the original over Unsung's mix. Quit it, or exclude both Unsung and \(model.source.name) in its settings.")
    }
}

/// Asked at every launch: nothing is saved until the user says so.
private struct SavePrompt: View {
    let model: PrismModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Notice(symbol: "square.and.arrow.down", tint: Palette.accent, text: question)
            HStack {
                Button("Every Song") { model.saver.save(.every) }
                Button("Just This One") { model.saver.save(model.saver.thisSong) }
                Button("Don't Save") { model.saver.save(.off) }
            }
            .buttonStyle(.glass)
            .controlSize(.small)
        }
    }

    private var question: String {
        let versions = model.saver.versions.map(\.name)
        return versions.isEmpty ? String(localized: "Save songs as they play? Choose the versions with the save button below.")
            : String(localized: "Save songs as they play? You'll get \(versions.formatted(.list(type: .and))); change that with the save button below.")
    }
}

private struct StartOverNotice: View {
    let model: PrismModel
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Notice(symbol: "arrow.counterclockwise", tint: Palette.accent,
                   text: String(localized: "To save “\(title)”, Unsung has to hear it from the start."))
            Button("Start Over") { model.saver.startOver() }
                .buttonStyle(.glass)
                .controlSize(.small)
        }
    }
}

#if !PROMO
extension View {
    @inline(__always) func promoAnchor(_ id: String) -> some View { self }
}
#endif

private extension URL {
    var isAudioFile: Bool {
        isFileURL && (try? resourceValues(forKeys: [.contentTypeKey]))?.contentType?.conforms(to: .audio) == true
    }
}

extension NSOpenPanel {
    /// A pinned window would cover the panel while waiting for it, so it comes down meanwhile. Raising the panel
    /// instead doesn't work: `runModal` sets its level again.
    func runOnTop() -> NSApplication.ModalResponse {
        let pinned = NSApp.windows.filter { $0.styleMask.contains(.titled) && $0.level > .normal }.map { ($0, $0.level) }
        for (window, _) in pinned { window.level = .normal }
        defer { for (window, level) in pinned { window.level = level } }
        return runModal()
    }
}

extension NSImage {
    func resized(to side: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        image.unlockFocus()
        return image
    }
}
