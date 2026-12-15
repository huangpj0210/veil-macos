import Foundation
import Observation
import VeilClientRuntime

/// Keep the UI responsive while searching live PTY output. At most one scan
/// runs at a time and output arriving during a scan requests just one refresh.
@MainActor @Observable
public final class TerminalFindModel {
    /// Stable grid row IDs so a hit stays on the same line when scrollback rolls.
    public private(set) var matches: [TerminalSearchMatch] = []
    public private(set) var currentIndex = -1
    public private(set) var scrollToken = 0
    public private(set) var isSearching = false

    private let scanner = Scanner()
    @ObservationIgnored private weak var session: TerminalSession?
    @ObservationIgnored private var query = ""
    @ObservationIgnored private var refreshPending = false
    @ObservationIgnored private var scanTask: Task<Void, Never>?

    public init() {}

    public func update(session: TerminalSession?, query: String) {
        guard let session, !query.isEmpty else { reset(); return }
        let changed = self.session !== session || self.query != query
        if changed {
            reset()
            self.session = session
            self.query = query
            isSearching = true
        } else if scanTask != nil {
            refreshPending = true
            return
        }
        scanTask = Task { [weak self, scanner] in
            var jump = changed
            repeat {
                // Refresh streaming output in batches. Never restart the delay
                // for incoming bytes, or a busy terminal could starve Find.
                do { try await Task.sleep(for: .milliseconds(jump ? 35 : 200)) } catch { return }
                guard self != nil else { return }
                self?.refreshPending = false
                let hits = await scanner.scan(session, query: query)
                guard !Task.isCancelled, let self else { return }
                let anchor = self.matches.indices.contains(self.currentIndex) ? self.matches[self.currentIndex] : nil
                if self.matches != hits {
                    self.matches = hits
                    self.currentIndex = anchor.flatMap { hits.firstIndex(of: $0) } ?? (hits.count - 1)
                    if jump && !hits.isEmpty { self.scrollToken &+= 1 }
                }
                self.isSearching = false
                jump = false
                if !self.refreshPending {
                    self.scanTask = nil
                    return
                }
            } while !Task.isCancelled
        }
    }

    public func step(_ delta: Int) {
        guard !matches.isEmpty else { return }
        let count = matches.count
        currentIndex = ((currentIndex + delta) % count + count) % count
        scrollToken &+= 1
    }

    public func reset() {
        scanTask?.cancel()
        scanTask = nil
        refreshPending = false
        session = nil
        query = ""
        if !matches.isEmpty { matches = [] }
        currentIndex = -1
        isSearching = false
    }

    private actor Scanner {
        func scan(_ session: TerminalSession, query: String) -> [TerminalSearchMatch] {
            guard !Task.isCancelled else { return [] }
            let grid = session.withEmulator { $0.activeGrid }
            var matches = grid.search(query)
            if grid.firstRowID != 0 {
                for i in matches.indices { matches[i].row += grid.firstRowID }
            }
            return matches
        }
    }
}
