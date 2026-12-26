import SwiftUI

/// The metronome's channel strip, under the stems: how loud it is, whether it's on, and what to correct.
struct MetronomeRow: View {
    let model: PrismModel
    @Bindable var metronome: Metronome
    @State private var dragStart: Double?
    /// Set once a drag has really moved, so returning to the start point doesn't count as a click.
    @State private var dragged = false
    @State private var showsOptions = false

    var body: some View {
        HStack(spacing: 8) {
            fader
            RowButton(symbol: metronome.isOn ? "speaker.wave.2.fill" : "speaker.slash.fill", active: metronome.isOn, tint: Palette.accent,
                      help: metronome.isOn ? "Turn Off the Metronome" : "Turn On the Metronome") { metronome.isOn.toggle() }
                .promoAnchor("metronome")
            RowButton(symbol: "slider.horizontal.3", active: showsOptions, tint: .secondary,
                      help: "Metronome Options") { showsOptions.toggle() }
                .popover(isPresented: $showsOptions, arrowEdge: .trailing) { MetronomeOptions(model: model, metronome: metronome) }
        }
    }

    private var fader: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary.opacity(0.5))
                Capsule()
                    .fill(.primary.opacity(metronome.isOn ? 0.07 : 0.035))
                    .frame(width: max(geometry.size.height, geometry.size.width * metronome.level))
                    .opacity(metronome.level > 0 ? 1 : 0)
                HStack(spacing: 8) {
                    Image(systemName: "metronome.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(metronome.isOn ? Palette.accent : .secondary)
                        .frame(width: 18)
                    Text("Metronome")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(metronome.isOn ? .primary : .secondary)
                    Spacer()
                    value
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
            }
            .clipShape(Capsule())
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let start = dragStart ?? metronome.level
                        dragStart = start
                        if abs(value.translation.width) > 2 { dragged = true }
                        guard dragged else { return }
                        metronome.level = min(1, max(0, start + value.translation.width / geometry.size.width))
                    }
                    .onEnded { _ in
                        if !dragged { metronome.isOn.toggle() }
                        dragStart = nil
                        dragged = false
                    }
            )
            .help("Drag to set how loud the metronome is, click to turn it on or off")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Metronome")
            .accessibilityValue(metronome.isOn ? loudness : String(localized: "Off"))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: metronome.level = min(1, metronome.level + 0.05)
                case .decrement: metronome.level = max(0, metronome.level - 0.05)
                @unknown default: break
                }
            }
            .accessibilityAction(named: metronome.isOn ? "Turn Off" : "Turn On") { metronome.isOn.toggle() }
        }
        .frame(height: 32)
    }

    @ViewBuilder private var value: some View {
        if dragged {
            Text(loudness)
        } else if !metronome.isOn {
            Text("Off")
        } else {
            HeardClick(model: model) { heard in
                if let heard {
                    Text(verbatim: heard.count > 1 ? "\(signature(heard.count)) · \(heard.bpm)" : "\(heard.bpm)")
                } else {
                    Text("Finding the Beat")
                }
            }
        }
    }

    private var loudness: String {
        guard metronome.gain >= 0.001 else { return "−∞" }
        let db = Int((20 * log10(metronome.gain)).rounded())
        return db == 0 ? "0 dB" : db > 0 ? "+\(db) dB" : "−\(-db) dB"
    }
}

/// How a bar of `count` is usually written. Only the count is heard; the note it's counted in is a convention.
private func signature(_ count: Int) -> String { count < 6 ? "\(count)/4" : "\(count)/8" }

/// Follows what's being clicked. The audio thread can't tell the views, so they look.
private struct HeardClick<Content: View>: View {
    let model: PrismModel
    @ViewBuilder let content: (Clicker.Heard?) -> Content

    var body: some View {
        #if PROMO
        content(PromoLayout.heard)   // no engine runs in a take
        #else
        TimelineView(.periodic(from: .now, by: 0.05)) { _ in content(model.engine?.clicker.heard) }
        #endif
    }
}

private struct MetronomeOptions: View {
    let model: PrismModel
    @Bindable var metronome: Metronome

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Metronome").font(.headline)
                Spacer()
                if metronome.isOn { HeardClick(model: model) { BeatDots(heard: $0) } }
            }
            Picker("Time Signature", selection: $metronome.meter) {
                Text("Automatic").tag(Int?.none)
                Divider()
                ForEach(2..<8, id: \.self) { Text(verbatim: signature($0)).tag(Int?.some($0)) }
            }
            Picker("Tempo", selection: $metronome.pace) {
                Text("Half").tag(ClickSettings.Pace.half)
                Text("Normal").tag(ClickSettings.Pace.normal)
                Text("Double").tag(ClickSettings.Pace.double)
            }
            HStack {
                Text("First Beat")
                Spacer()
                Button("Earlier", systemImage: "chevron.left") { metronome.moveFirstBeat(earlier: true) }
                    .help("The bar begins one beat earlier")
                Button("Later", systemImage: "chevron.right") { metronome.moveFirstBeat(earlier: false) }
                    .help("The bar begins one beat later")
            }
            .labelStyle(.iconOnly)
            .disabled(!metronome.isOn)
            Stepper(value: Binding(get: { Int((metronome.offset * 1_000).rounded()) }, set: { metronome.offset = Double($0) / 1_000 }),
                    in: -100...100, step: 5) {
                HStack {
                    Text("Click Timing")
                    Spacer()
                    Text("\(Int((metronome.offset * 1_000).rounded())) ms").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .help("Below zero, the clicks come before the beat")
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Count In the Singing", isOn: $metronome.countsIn)
                    .help("A voice counts the last bar before the singing starts, or starts again after a break")
                    .disabled(!metronome.countsIn && model.lyrics.singing.isEmpty)
                if model.lyrics.singing.isEmpty {
                    Text("This needs the song's timed lyrics, and Unsung has none yet.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .task { await model.lyrics.follow(model) }
            Text("Unsung finds the beat by itself and follows it as it changes. The time signature, tempo and first beat you set here last until the next song.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 280)
    }
}

/// The bar, with the beat that's being heard lit.
private struct BeatDots: View {
    let heard: Clicker.Heard?

    var body: some View {
        if let heard {
            HStack(spacing: 4) {
                ForEach(0..<heard.count, id: \.self) { place in
                    Circle()
                        .fill(place == heard.place ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.quaternary))
                        .frame(width: place == 0 ? 9 : 6, height: place == 0 ? 9 : 6)
                }
            }
            .accessibilityHidden(true)
        }
    }
}
