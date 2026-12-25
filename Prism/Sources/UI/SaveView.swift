import SwiftUI

/// The footer button that says whether songs are being saved, and opens the choices.
struct SaveButton: View {
    let model: PrismModel
    @State private var showsOptions = false

    private var active: Bool { !model.saveVersions.isEmpty }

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
            Text(model.source.file == nil ? "Save Every Song As" : "Save This File As").font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Preset.allCases) { version in
                    Toggle(isOn: Binding(get: { model.saveVersions.contains(version) }, set: { on in
                        if on { model.saveVersions.insert(version) } else { model.saveVersions.remove(version) }
                    })) {
                        Label(version.title, systemImage: version.symbol)
                    }
                }
            }
            Text(explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.source.file != nil { fileSave }
            if let status { Text(status).font(.caption).fixedSize(horizontal: false, vertical: true) }
            Divider()
            HStack {
                Button(model.saveFolder.lastPathComponent, systemImage: "folder") { NSWorkspace.shared.open(existingFolder) }
                    .buttonStyle(.plain)
                    .lineLimit(1)
                    .help("Show \(model.saveFolder.path) in Finder")
                Spacer()
                Button("Change…", action: chooseFolder).controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 260)
    }

    @ViewBuilder private var fileSave: some View {
        if let progress = model.fileSaveProgress {
            HStack {
                ProgressView(value: progress).tint(Palette.accent)
                Button("Cancel") { model.cancelFileSave() }.controlSize(.small)
            }
        } else {
            Button("Save Now") { model.saveFile() }
                .buttonStyle(.borderedProminent)
                .tint(Palette.accent)
                .disabled(!model.canSaveFile)
        }
    }

    private var explanation: String {
        if model.source.file != nil { return "The whole file is split at once, faster than it plays." }
        if model.nowPlaying.supportsTransport {
            return "A song is saved once Prism has heard it from start to finish. Pausing is fine; skipping around in it isn't."
        }
        return "Prism can't tell which song \(model.source.name) is playing, so it saves each stretch of sound under the time it started."
    }

    private var status: String? {
        if model.fileSaveProgress != nil { return nil }
        switch model.saveStatus {
        case .waiting:
            guard model.source.file == nil, model.status == .live, !model.saveVersions.isEmpty else { return nil }
            return model.nowPlaying.supportsTransport ? "Waiting for the next song to start" : "Waiting for sound"
        case .saving(let title): return "Saving “\(title)”…"
        case .alreadySaved(let title): return "“\(title)” is already saved"
        case .saved(let title): return "Saved “\(title)”"
        case .failed(let message): return "Couldn't save: \(message)"
        }
    }

    /// The folder is only made when the first song is saved.
    private var existingFolder: URL {
        try? FileManager.default.createDirectory(at: model.saveFolder, withIntermediateDirectories: true)
        return model.saveFolder
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = model.saveFolder
        panel.prompt = "Choose"
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url { model.saveFolder = url }
    }
}
