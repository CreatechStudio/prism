import Foundation
import MelismaFormats
import SQLite3

/// Lyrics with times, and where they came from.
nonisolated struct FoundLyrics: Sendable {
    enum Source { case apple, lrclib }
    let document: LyricsDocument
    let source: Source
    /// How much later everything is sung in the Dolby Atmos mix, seconds. The times are for the stereo one.
    var atmosDelay = 0.0

    /// Where the singing begins, and begins again after at least eight seconds without any.
    var singing: [Double] {
        var starts: [Double] = [], end = -Double.infinity
        for line in document.groups.map(\.main).filter(\.range.isValid).sorted(by: { $0.range.start < $1.range.start }) {
            if line.range.start - end >= 8 { starts.append(line.range.start) }
            end = max(end, line.range.end ?? line.range.start)
        }
        return starts
    }
}

/// Apple's own lyrics, timed to the word. No API offers them, but Music keeps the ones it has fetched in its
/// cache, in the clear. That isn't documented, so anything unexpected in there counts as not found.
nonisolated enum AppleLyrics {
    private static let folder = URL.libraryDirectory.appending(path: "Caches/com.apple.Music", directoryHint: .isDirectory)
    private static let database = folder.appending(path: "Cache.db")

    /// Music opens its cache as it starts. When a cleaning app deletes it after that, Music goes on writing to the
    /// deleted files, which nobody else can open, until it's quit and opened again.
    static var isCacheGone: Bool { !FileManager.default.fileExists(atPath: database.path) }

    @concurrent static func find(_ song: Song) async -> FoundLyrics? {
        for response in responses() {
            guard let ttml = ttml(in: response, for: song),
                  let document = try? TTMLDecoder().decode(ttml), (document.lastKnownLyricTime ?? 0) > 0 else { continue }
            return FoundLyrics(document: document, source: .apple, atmosDelay: atmosDelay(in: ttml))
        }
        return nil
    }

    /// From `<audio lyricOffset="0.935" role="spatial"/>`, which only songs whose mixes differ have.
    private static func atmosDelay(in ttml: String) -> Double {
        guard let tag = ttml.firstMatch(of: /<audio [^>]*role="spatial"[^>]*>/)?.output,
              let offset = tag.firstMatch(of: /lyricOffset="([^"]+)"/)?.1 else { return 0 }
        return Double(offset) ?? 0
    }

    /// The lyrics Music has fetched, newest first.
    private static func responses() -> [Data] {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(Self.database.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        sqlite3_busy_timeout(database, 200)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let query = """
            SELECT isDataOnFS, receiver_data FROM cfurl_cache_response JOIN cfurl_cache_receiver_data USING (entry_ID)
            WHERE request_key LIKE '%lyrics%' ORDER BY time_stamp DESC LIMIT 30
            """
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else { return [] }
        var found: [Data] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let bytes = sqlite3_column_blob(statement, 1) else { continue }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
            if sqlite3_column_int(statement, 0) == 0 {
                found.append(data)
            } else if let name = String(data: data, encoding: .utf8),   // a big response is in a file of its own
                      let file = try? Data(contentsOf: folder.appending(path: "fsCachedData/\(name)")) {
                found.append(file)
            }
        }
        return found
    }

    private struct Response: Decodable {
        struct Song: Decodable {
            struct Attributes: Decodable { let name: String, artistName: String, durationInMillis: Double? }
            let attributes: Attributes?
            let relationships: [String: Lyrics]?
        }
        /// Any relationship; only the ones with lyrics have these attributes.
        struct Lyrics: Decodable {
            struct Item: Decodable { let attributes: Attributes? }
            struct Attributes: Decodable { let ttml: String?, ttmlLocalizations: String? }
            let data: [Item]?
        }
        let data: [Song]
    }

    private static func ttml(in response: Data, for song: Song) -> String? {
        guard let songs = try? JSONDecoder().decode(Response.self, from: response).data else { return nil }
        for match in songs {
            guard let about = match.attributes,
                  song.matches(title: about.name, artist: about.artistName, duration: about.durationInMillis.map { $0 / 1000 }) else { continue }
            for name in ["syllable-lyrics", "lyrics"] {
                if let lyrics = match.relationships?[name]?.data?.first?.attributes,
                   let ttml = lyrics.ttmlLocalizations ?? lyrics.ttml { return ttml }
            }
        }
        return nil
    }
}

/// lrclib.net, a public collection of lyrics people have sent in: timed to the line, and not always right.
nonisolated enum LRCLIB {
    private struct Entry: Decodable {
        let trackName: String, artistName: String
        let duration: Double?
        let syncedLyrics: String?
    }

    @concurrent static func find(_ song: Song, album: String) async -> FoundLyrics? {
        let details = ["track_name": song.title, "artist_name": song.artist]
        var entry: Entry?
        if let duration = song.duration, !album.isEmpty {
            entry = await ask("get", details.merging(["album_name": album, "duration": String(Int(duration.rounded()))]) { $1 })
        }
        if entry?.syncedLyrics == nil {
            // The same recording is often listed under another album.
            let others: [Entry]? = await ask("search", details)
            entry = others?.filter {
                $0.syncedLyrics != nil && song.matches(title: $0.trackName, artist: $0.artistName, duration: $0.duration)
            }.min { off($0, song) < off($1, song) }
        }
        guard let text = entry?.syncedLyrics, let document = try? LyricsPipeline(.playback).process(text).document,
              !document.isEmpty else { return nil }
        return FoundLyrics(document: document, source: .lrclib)
    }

    /// Looks for a song whose name may be a video's: with the artist in the title, "Official Video", or in two languages.
    @concurrent static func find(video song: Song) async -> FoundLyrics? {
        // Not a song, so LRCLIB needn't know about it.
        guard (song.duration ?? 0) < 1200 else { return nil }
        let video = VideoTitle(song)
        var best: Entry?
        for query in video.queries {
            guard !Task.isCancelled else { return nil }
            let entries: [Entry] = await ask("search", ["q": query]) ?? []
            // A video can be a little longer than the song.
            let fitting = entries.filter { $0.syncedLyrics != nil && off($0, song) < 10 && video.names($0.trackName, by: $0.artistName) }
            best = ([best].compactMap(\.self) + fitting).min { off($0, song) < off($1, song) }
            if let best, off(best, song) < 3 { break }
        }
        guard let text = best?.syncedLyrics, let document = try? LyricsPipeline(.playback).process(text).document,
              !document.isEmpty else { return nil }
        return FoundLyrics(document: document, source: .lrclib)
    }

    private static func off(_ entry: Entry, _ song: Song) -> Double {
        guard let theirs = entry.duration, let ours = song.duration else { return 0 }
        return abs(theirs - ours)
    }

    private static func ask<Answer: Decodable>(_ method: String, _ details: [String: String]) async -> Answer? {
        let url = URL(string: "https://lrclib.net/api/\(method)")!.appending(queryItems: details.map { URLQueryItem(name: $0, value: $1) })
        var request = URLRequest(url: url)
        // Unsung is registered there, so it may ask more often. The ID is public, not a secret.
        request.setValue("Y44R1neBJI64cYSGLuE1QauKufIlnnSE_Jvgz8yV1RI", forHTTPHeaderField: "Lrclib-App-Id")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(Answer.self, from: data)
    }
}

/// The song in a video's title, such as "周杰倫 Jay Chou【晴天 Sunny Day】-Official Music Video".
nonisolated struct VideoTitle {
    /// What to search for, best first. LRCLIB needs every word to match, and takes the two ways of writing Chinese for
    /// different words.
    let queries: [String]
    /// All that's known, to check answers against.
    private let words: String

    init(_ song: Song) {
        let title = Self.withoutNoise(song.title)
        let artist = song.artist.replacing(/(?i)( - topic|vevo|official|官方频道|官方頻道)\s*$/, with: "")
        words = Self.words(title + " " + artist)
        let ours = title.split(separator: " ").map(String.init)
        let all = ours + artist.split(separator: " ").map(String.init).filter { part in !ours.contains { $0.caseInsensitiveCompare(part) == .orderedSame } }
        func isChinese(_ word: String) -> Bool { word.unicodeScalars.contains(where: Self.standsAlone) }
        let chinese = all.filter(isChinese), other = all.filter { !isChinese($0) }
        var queries: [String] = []
        for words in [all, ours] + (chinese.isEmpty || other.isEmpty ? [] : [chinese, other]) {
            let query = words.joined(separator: " ")
            for query in [query, Self.simplified(query)] where !query.isEmpty && !queries.contains(query) { queries.append(query) }
        }
        self.queries = queries
    }

    /// Whether the title and the artist, or one of several, are both there.
    func names(_ title: String, by artist: String) -> Bool {
        func has(_ name: some StringProtocol) -> Bool {
            let name = Self.words(String(name))
            return !name.allSatisfy(\.isWhitespace) && words.contains(name)
        }
        return has(Self.withoutNoise(title)) && (has(artist) || artist.split(separator: /[,&\/、;]|(?i)\bfeat\b/).contains { has($0) })
    }

    /// Without what's about the video, or punctuation.
    private static func withoutNoise(_ title: String) -> String {
        let noise = /(?i)\b(official|music video|lyrics?|lyric video|video|audio|visuali[sz]er|m\/?v|hd|hq|4k|1080p)\b|官方|完整版|高清|高音质|高音質|无损|無損|动态歌词|動態歌詞|歌词版|歌詞版|歌词|歌詞|字幕/
        return String(title.prefix { !"|｜".contains($0) })
            .replacing(/[(\[（［【]([^)\]）］】]*)[)\]）］】]/) { $0.1.contains(noise) ? " " : " \($0.1) " }
            .replacing(noise, with: " ")
            .map { $0.isLetter || $0.isNumber || "'’".contains($0) ? String($0) : " " }.joined()
            .split(separator: " ").joined(separator: " ")
    }

    /// Plain words with a space on both sides of each, so that "one" isn't found in "someone". A Chinese or Japanese
    /// character counts as a word.
    private static func words(_ text: String) -> String {
        var words = " "
        for scalar in simplified(text).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).unicodeScalars {
            if standsAlone(scalar) { words += " \(scalar) " } else { words += CharacterSet.alphanumerics.contains(scalar) ? String(scalar) : "'’".unicodeScalars.contains(scalar) ? "" : " " }
        }
        return " " + words.split(separator: " ").joined(separator: " ") + " "
    }

    private static func standsAlone(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isIdeographic || (0x3040...0x30FF).contains(scalar.value) || (0xAC00...0xD7AF).contains(scalar.value)
    }

    private static func simplified(_ text: String) -> String { text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text }
}

nonisolated private extension Song {
    /// The same recording: the length has to agree as well, or a live version or a remix would pass.
    func matches(title: String, artist: String, duration: Double?) -> Bool {
        func plain(_ text: String) -> String { text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil) }
        let ours = plain(self.artist), theirs = plain(artist)
        guard plain(self.title) == plain(title), ours.contains(theirs) || theirs.contains(ours) else { return false }
        guard let mine = self.duration, let duration else { return true }
        return abs(mine - duration) < 3
    }
}
