import Combine
import Foundation
import PigeonTranscript

/// The transcripts paired phones are looking at, each followed by one
/// TranscriptFile for as long as some phone watches a tab whose session
/// has it — never the transcripts nobody looks at. The latest timeline of
/// each is kept here (main actor) for MobileAgentFeed to diff against
/// what each phone has.
@MainActor
final class MobileTranscripts {
    static let shared = MobileTranscripts()

    /// Fires when a followed transcript's timeline changes.
    let changes = PassthroughSubject<Void, Never>()

    private struct Followed {
        let file: TranscriptFile
        let token: UUID
        /// nil until the file has been read once.
        var window: TranscriptWindow?
    }

    private var followed: [URL: Followed] = [:]

    private init() {}

    /// The transcript's timeline as last read; starts following it (and
    /// answers nil until the first read is in).
    func window(for url: URL) -> TranscriptWindow? {
        if let entry = followed[url] { return entry.window }
        let token = UUID()
        let file = TranscriptFile(url: url, reader: { ClaudeTranscript() }) { [weak self] window in
            // The main queue keeps the reports in order.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.update(url, token: token, window) } }
        }
        followed[url] = Followed(file: file, token: token)
        file.start()
        return nil
    }

    /// Stops following every transcript not in `urls`.
    func keep(only urls: Set<URL>) {
        for (url, entry) in followed where !urls.contains(url) {
            entry.file.cancel()
            followed.removeValue(forKey: url)
        }
    }

    private func update(_ url: URL, token: UUID, _ window: TranscriptWindow) {
        // A report from a file already let go of (perhaps followed again
        // since) is dropped.
        guard followed[url]?.token == token else { return }
        followed[url]?.window = window
        changes.send()
    }
}
