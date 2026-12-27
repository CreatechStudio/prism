import Foundation

/// What any app says it's playing, as in Control Center, and its play, skip and seek.
///
/// Since macOS 15.4 only the Mac's own programs are told, so this runs one of them, perl, with a little library of
/// ours in it (`NowPlayingHelper`). None of that is documented: if a macOS update ends it, nothing is reported, and
/// other apps are back to being just sound.
final class SystemPlayer {
    nonisolated struct Report: Decodable, Sendable {
        /// Safari's sound comes from a helper, and then `parent` is Safari.
        var app: String?
        var parent: String?
        var title: String?
        var artist: String?
        var album: String?
        var duration: Double?
        /// Where it was at `timestamp`, in seconds since 1970.
        var elapsedtime: Double?
        var timestamp: Double
        var playing: Bool
        /// Only said when it changes.
        var artwork: Data?

        /// Browsers' web apps have IDs that begin with the browser's.
        func isFrom(_ bundleID: String) -> Bool {
            [app, parent].compactMap(\.self).contains { $0 == bundleID || $0.hasPrefix(bundleID + ".") }
        }
    }

    var onReport: ((Report) -> Void)?
    private var process: Process?
    private var input: FileHandle?

    func start() {
        guard process == nil, let library = Bundle.main.privateFrameworksURL?.appending(path: "libNowPlayingHelper.dylib"),
              FileManager.default.fileExists(atPath: library.path) else { return }
        let process = Process(), commands = Pipe(), reports = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/perl")
        process.arguments = ["-MDynaLoader", "-e", """
            my $library = DynaLoader::dl_load_file($ARGV[0], 0) or die DynaLoader::dl_error();
            my $symbol = DynaLoader::dl_find_symbol($library, "unsung_now_playing") or die;
            DynaLoader::dl_install_xsub("main::watch", $symbol);
            main::watch();
            """, library.path]
        process.environment = [:]
        process.standardInput = commands
        process.standardOutput = reports
        process.standardError = FileHandle.nullDevice
        // Writing to a helper that's gone would otherwise end Unsung as well.
        _ = fcntl(commands.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        guard (try? process.run()) != nil else { return }
        self.process = process
        input = commands.fileHandleForWriting
        Task { [weak self] in
            for await report in Self.reports(from: reports.fileHandleForReading) {
                guard let self, self.process === process else { return }
                onReport?(report)
            }
        }
    }

    func stop() {
        try? input?.close()   // which ends it
        input = nil
        process = nil
    }

    /// Asks `app` for something, if it's still the one playing.
    func send(_ command: String, to app: String) {
        try? input?.write(contentsOf: Data("\(app) \(command)\n".utf8))
    }

    nonisolated private static func reports(from output: FileHandle) -> AsyncStream<Report> {
        AsyncStream { continuation in
            nonisolated(unsafe) var rest = Data()   // the handler is never called twice at once
            output.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    return continuation.finish()
                }
                rest += data
                while let end = rest.firstIndex(of: 10) {
                    if let report = try? JSONDecoder().decode(Report.self, from: rest[..<end]) { continuation.yield(report) }
                    rest = Data(rest[(end + 1)...])
                }
            }
        }
    }
}
