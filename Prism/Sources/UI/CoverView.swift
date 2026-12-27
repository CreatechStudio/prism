import SwiftUI

/// The song's cover beside its lyrics, as in Apple Music, in the panel's place. It's the song being heard, which
/// for a few seconds isn't the one the player is on.
struct CoverView: View {
    private static let size: CGFloat = 264
    let model: PrismModel

    var body: some View {
        VStack(spacing: 18) {
            cover
                .frame(width: Self.size, height: Self.size)
                .clipShape(.rect(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
                .accessibilityHidden(true)
            VStack(spacing: 3) {
                Text(model.lyrics.track?.title ?? model.source.name).font(.title3.weight(.semibold))
                Text(model.lyrics.track?.artist ?? String(localized: "Nothing playing")).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .frame(width: Self.size)
            PlayerTransport(model: model).disabled(!model.nowPlaying.canControl)
        }
        .foregroundStyle(.white)
    }

    @ViewBuilder private var cover: some View {
        ZStack {
            Rectangle().fill(.white.opacity(0.12))
            if let artwork = model.lyrics.artwork {
                Image(decorative: artwork, scale: 1).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "music.note").font(.system(size: 72)).foregroundStyle(.white.opacity(0.4))
            }
        }
    }
}
