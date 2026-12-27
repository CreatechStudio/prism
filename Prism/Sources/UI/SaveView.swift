import SwiftUI

/// The footer button that says whether songs are being saved, and opens the choices.
struct SaveButton: View {
    let model: PrismModel
    @State private var showsOptions = false

    private var active: Bool {
        model.source.file == nil ? model.saver.saving != .off && !model.saver.versions.isEmpty : model.saver.fileSaveProgress != nil
    }

    var body: some View {
        Button { showsOptions.toggle() } label: {
            Image(systemName: "square.and.arrow.down")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(active ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.primary))
                .frame(width: 28, height: 28)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Save Songs")
        .accessibilityLabel("Save Songs")
        .accessibilityValue(active ? "On" : "Off")
        .glassEffect(.regular.interactive(), in: .circle)
        .popover(isPresented: $showsOptions, arrowEdge: .bottom) { SaveOptions(model: model) }
    }
}

private struct SaveOptions: View {
    @Bindable var model: PrismModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.source.file == nil ? "Save Songs" : "Save This File As").font(.headline)
            if model.source.file == nil {
                Picker("Save for", selection: Binding(get: { model.saver.saving }, set: { model.saver.save($0) })) {
                    Text("Off").tag(SongRecorder.Scope.off)
                    Text("Every Song").tag(SongRecorder.Scope.every)
                    Text("Just This One").tag(thisOne)
                }
                // A menu, because three segments don't fit this width and some Macs won't squeeze them.
                .pickerStyle(.menu)
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.saver.choices) { version in
                    Toggle(isOn: Binding(get: { model.saver.saveVersions.contains(version.id) }, set: { on in
                        if on { model.saver.saveVersions.insert(version.id) } else { model.saver.saveVersions.remove(version.id) }
                    })) {
                        Label(version.name, systemImage: version.symbol)
                    }
                }
            }
            Toggle(isOn: Bindable(model.saver).savesClicks) { Label("Add the Metronome", systemImage: "metronome.fill") }
                .help("Saves the clicks in the files, and the counting if it's on, as loud as they're set in the panel")
            Text(explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.source.file != nil { fileSave }
            if let status { Text(status).font(.caption).fixedSize(horizontal: false, vertical: true) }
            Divider()
            HStack {
                Button(model.saver.saveFolder.lastPathComponent, systemImage: "folder") { NSWorkspace.shared.open(existingFolder) }
                    .buttonStyle(.plain)
                    .lineLimit(1)
                    .help("Show \(model.saver.saveFolder.path) in Finder")
                Spacer()
                Button("Change…", action: chooseFolder).controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 280)
    }

    /// The song already being saved, or the one that would be.
    private var thisOne: SongRecorder.Scope {
        if case .one = model.saver.saving { model.saver.saving } else { model.saver.thisSong }
    }

    @ViewBuilder private var fileSave: some View {
        if let progress = model.saver.fileSaveProgress {
            HStack {
                ProgressView(value: progress).tint(Palette.accent)
                Button("Cancel") { model.saver.cancelFileSave() }.controlSize(.small)
            }
        } else {
            Button("Save Now") { model.saveFile() }
                .buttonStyle(.borderedProminent)
                .tint(Palette.accent)
                .disabled(!model.canSaveFile)
        }
    }

    private var explanation: String {
        if model.source.file != nil { return String(localized: "The whole file is split at once, faster than it plays.") }
        if case .one(let song) = model.saver.saving {
            if !model.nowPlaying.supportsTransport {
                return String(localized: "Unsung can't be sure where \(model.source.name)'s songs begin and end, so it saves until the sound stops, then turns saving off.")
            }
            guard let song else { return String(localized: "The next song is saved once Unsung has heard it from start to finish. Then saving turns off.") }
            return String(localized: "“\(song.title)” is saved once Unsung has heard it from start to finish. Then saving turns off.")
        }
        if model.nowPlaying.supportsTransport {
            return String(localized: "A song is saved once Unsung has heard it from start to finish. Pausing is fine; skipping around in it isn't.")
        }
        return String(localized: "Unsung can't be sure where \(model.source.name)'s songs begin and end, so it saves each stretch of sound under the time it started.")
    }

    private var status: String? {
        if model.saver.fileSaveProgress != nil { return nil }
        switch model.saver.saveStatus {
        case .waiting:
            guard model.source.file == nil, model.status == .live, model.saver.saving != .off, !model.saver.versions.isEmpty else { return nil }
            if case .one(let song?) = model.saver.saving { return String(localized: "Waiting for “\(song.title)” to start") }
            return model.nowPlaying.supportsTransport ? String(localized: "Waiting for the next song to start") : String(localized: "Waiting for sound")
        case .saving(let title): return String(localized: "Saving “\(title)”…")
        case .alreadySaved(let title): return String(localized: "“\(title)” is already saved")
        case .saved(let title): return String(localized: "Saved “\(title)”")
        case .failed(let message): return String(localized: "Couldn't save: \(message)")
        }
    }

    /// The folder is only made when the first song is saved.
    private var existingFolder: URL {
        try? FileManager.default.createDirectory(at: model.saver.saveFolder, withIntermediateDirectories: true)
        return model.saver.saveFolder
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = model.saver.saveFolder
        panel.prompt = String(localized: "Choose")
        NSApp.activate()
        if panel.runOnTop() == .OK, let url = panel.url { model.saver.saveFolder = url }
    }
}
