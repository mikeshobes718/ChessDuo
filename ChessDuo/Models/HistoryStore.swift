import Foundation
import Combine

/// Keep the 2.2 totals as a common starting point. Only outcomes recorded since then are additive.
struct OutcomeLedger: Codable, Equatable {
    struct Event: Codable, Equatable {
        enum Kind: String, Codable { case game, win, draw, loss }
        var id: String
        var at: TimeInterval
        var kind: Kind
        var level: Int?

        func apply(to stats: inout PlayerStats) {
            stats.games += 1
            switch kind {
            case .game: break
            case .win:
                stats.wins += 1
                stats.currentStreak += 1
                stats.bestStreak = max(stats.bestStreak, stats.currentStreak)
                if let level { stats.computerWinsByLevel[level, default: 0] += 1 }
            case .draw: stats.draws += 1
            case .loss:
                stats.losses += 1
                stats.currentStreak = 0
            }
        }
    }

    var base = PlayerStats()
    var events: [Event] = []
    var resetAt: TimeInterval = 0
    var puzzleAt: TimeInterval = 0
    var linked = false
    private(set) var foldedThrough: TimeInterval = 0

    var totals: PlayerStats {
        var result = base
        for event in events where event.at > resetAt { event.apply(to: &result) }
        if let last = events.last, last.at > resetAt {
            result.updatedAt = max(result.updatedAt ?? .distantPast, Date(timeIntervalSince1970: last.at))
        }
        return result
    }

    mutating func append(_ event: Event) {
        var event = event
        // Keep insertion order if two outcomes share a clock tick or the clock moves back.
        let last = max(resetAt, events.last?.at ?? foldedThrough)
        event.at = max(last.nextUp, event.at)
        events.append(event)
        compact()
    }

    /// A reset clears totals, but keeps the IDs of already-counted rounds.
    mutating func reset() {
        resetAt = max(Date().timeIntervalSince1970, events.last?.at ?? 0)
        puzzleAt = resetAt
        base = PlayerStats()
        base.updatedAt = .syncNow
    }

    private mutating func compact() {
        guard events.count > 2000 else { return }
        let count = events.count - 2000
        for event in events.prefix(count) where event.at > resetAt { event.apply(to: &base) }
        foldedThrough = events[count - 1].at
        events.removeFirst(count)
    }

    /// A 2.2 device may have read our summary and written it back without the log.
    /// Only lift the baseline by the shortfall, never add those same outcomes twice.
    private func includingLegacy(_ legacy: PlayerStats) -> PlayerStats {
        let current = totals
        var result = SyncMerge.firstLink(local: base, remote: legacy)
        result.games = base.games + max(0, legacy.games - current.games)
        result.wins = base.wins + max(0, legacy.wins - current.wins)
        result.losses = base.losses + max(0, legacy.losses - current.losses)
        result.draws = base.draws + max(0, legacy.draws - current.draws)
        result.currentStreak = base.currentStreak + max(0, legacy.currentStreak - current.currentStreak)
        for (level, count) in legacy.computerWinsByLevel {
            result.computerWinsByLevel[level] = base.computerWinsByLevel[level, default: 0]
                + max(0, count - current.computerWinsByLevel[level, default: 0])
        }
        return result
    }

    func merging(_ other: OutcomeLedger) -> OutcomeLedger {
        var merged = resetAt >= other.resetAt ? self : other
        if resetAt == other.resetAt {
            if linked != other.linked {
                merged.base = linked ? includingLegacy(other.base) : other.includingLegacy(base)
            } else {
                merged.base = SyncMerge.firstLink(local: base, remote: other.base)
            }
            // Puzzle rating and streak can go down. Only a known attempt overrides legacy maxima.
            if puzzleAt != other.puzzleAt {
                let latest = puzzleAt > other.puzzleAt ? base : other.base
                merged.base.puzzleRating = latest.puzzleRating
                merged.base.puzzleStreak = latest.puzzleStreak
            }
            merged.puzzleAt = max(puzzleAt, other.puzzleAt)
            merged.base.updatedAt = [base.updatedAt, other.base.updatedAt].compactMap { $0 }.max()
        }
        merged.linked = linked || other.linked
        merged.foldedThrough = max(foldedThrough, other.foldedThrough)
        // Stable order matters for streaks. Use subsecond timestamps, including after a JSON round trip.
        let ordered = (events + other.events).sorted { ($0.at, $0.id) < ($1.at, $1.id) }
        var seen = Set<String>()
        let cutoff = merged.foldedThrough
        merged.events = ordered.filter { $0.at > cutoff && seen.insert($0.id).inserted }
        merged.compact()
        return merged
    }
}

/// Persists games and stats as JSON in Application Support. Main-actor bound; writes are debounced.
@MainActor
final class HistoryStore: ObservableObject {
    static let shared = HistoryStore()

    @Published private(set) var records: [GameRecord] = []
    @Published private(set) var stats = PlayerStats()
    private(set) var tombstones: [UUID: Date] = [:]

    /// Ownership survives sign-out and deletion of a record. It never travels inside a game backup.
    private struct Index: Codable {
        var owners: [UUID: String] = [:]
        var ledgers: [String: OutcomeLedger] = [:]
    }

    /// Keep the original top-level PlayerStats fields alongside the local-only index.
    private struct Snapshot: Encodable {
        let stats: PlayerStats
        let index: Index

        func encode(to encoder: Encoder) throws {
            try stats.encode(to: encoder)
            try index.encode(to: encoder)
        }
    }

    private var index = Index()
    private var owner = ""  // Guest games can be linked once.
    var ledger: OutcomeLedger { index.ledgers[owner] ?? OutcomeLedger() }
    func owns(_ id: UUID) -> Bool { index.owners[id] == owner }
    func canImport(_ id: UUID) -> Bool { index.owners[id] == nil || owns(id) }

    private let folder: URL
    private let writes = DispatchQueue(label: "ChessDuo.history", qos: .utility)
    private var saveTask: Task<Void, Never>?
    private var canSaveRecords = true

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        folder = base.appendingPathComponent("ChessDuo", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        load()
    }

    private var recordsURL: URL { folder.appendingPathComponent("games.json") }
    private var statsURL: URL { folder.appendingPathComponent("stats.json") }
    private var tombstonesURL: URL { folder.appendingPathComponent("tombstones.json") }

    private func load() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if FileManager.default.fileExists(atPath: recordsURL.path) {
            do {
                let data = try Data(contentsOf: recordsURL)
                if let decoded = try? decoder.decode([GameRecord].self, from: data) {
                    records = decoded
                } else {
                    records = Self.recover(data, decoder: decoder)
                    let backup = folder.appendingPathComponent("games.corrupt.json")
                    if FileManager.default.fileExists(atPath: backup.path) {
                        try FileManager.default.moveItem(at: backup, to: folder.appendingPathComponent("games.corrupt.\(UUID()).json"))
                    }
                    try data.write(to: backup, options: .atomic)
                }
                records.sort { $0.startedAt > $1.startedAt }
            } catch {
                // A transient read error or failed backup must never turn into an overwrite.
                canSaveRecords = false
            }
        }
        if let data = try? Data(contentsOf: tombstonesURL), let decoded = try? decoder.decode([UUID: Date].self, from: data) {
            tombstones = decoded
        }
        owner = AccountStore.shared.userID ?? ""
        let data = try? Data(contentsOf: statsURL)
        if let data, let decoded = try? decoder.decode(Index.self, from: data) {
            index = decoded
        } else {
            let legacy = data.flatMap { try? decoder.decode(PlayerStats.self, from: $0) } ?? PlayerStats()
            index.ledgers[owner] = OutcomeLedger(base: legacy)
            // Signed-out 2.2 files can include a former account's history. Keep those rows
            // local until an authenticated pull identifies them.
            if !owner.isEmpty {
                for record in records { index.owners[record.id] = owner }
                for id in tombstones.keys { index.owners[id] = owner }
            }
        }
        stats = ledger.totals
    }

    /// Decode complete objects independently, even if the array was truncated during a write.
    private static func recover(_ data: Data, decoder: JSONDecoder) -> [GameRecord] {
        var result: [GameRecord] = []
        var depth = 0, start = 0
        var quoted = false, escaped = false
        for (i, byte) in data.enumerated() {
            if escaped { escaped = false; continue }
            if quoted && byte == 92 { escaped = true; continue } // backslash
            if byte == 34 { quoted.toggle(); continue }
            if quoted { continue }
            if byte == 123 { // {
                if depth == 0 { start = i }
                depth += 1
            } else if byte == 125 && depth > 0 { // }
                depth -= 1
                if depth == 0, let record = try? decoder.decode(GameRecord.self, from: data[start...i]) {
                    result.append(record)
                }
            }
        }
        return result
    }

    private func scheduleSave(sync: Bool = true) {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            enqueueSave()
        }
        if sync { CloudSync.shared.localChange() }
    }

    private func enqueueSave() {
        saveTask = nil
        let recordsURL = recordsURL, statsURL = statsURL, tombstonesURL = tombstonesURL
        let snapshot = Snapshot(stats: stats, index: index)
        writes.async { [records, tombstones, canSaveRecords] in
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(snapshot) { try? data.write(to: statsURL, options: .atomic) }
            if canSaveRecords, let data = try? encoder.encode(records) { try? data.write(to: recordsURL, options: .atomic) }
            if let data = try? encoder.encode(tombstones) { try? data.write(to: tombstonesURL, options: .atomic) }
        }
    }

    func flush() {
        if let saveTask {
            saveTask.cancel()
            enqueueSave()
        }
        writes.sync {} // Wait for any earlier write as well as the latest snapshot.
    }

    func switchOwner(to userID: String?) {
        let next = userID ?? ""
        guard next != owner else { return }
        if !next.isEmpty {
            for (id, user) in index.owners where user.isEmpty { index.owners[id] = next }
            if let guest = index.ledgers.removeValue(forKey: "") {
                index.ledgers[next] = index.ledgers[next]?.merging(guest) ?? guest
            }
        }
        owner = next
        stats = ledger.totals
        scheduleSave(sync: false)
        flush()
    }

    // MARK: - Records

    func upsert(_ record: GameRecord) {
        var record = record
        record.updatedAt = Date()
        record.deletedAt = nil
        if let idx = records.firstIndex(where: { $0.id == record.id }) {
            records[idx] = record
        } else {
            if index.owners[record.id] == nil, tombstones[record.id] == nil {
                index.owners[record.id] = owner
            }
            records.insert(record, at: 0)
        }
        tombstones[record.id] = nil
        records.sort { $0.startedAt > $1.startedAt }
        scheduleSave()
    }

    func delete(_ record: GameRecord) {
        records.removeAll { $0.id == record.id }
        tombstones[record.id] = Date()
        scheduleSave()
    }

    func deleteAll() {
        let now = Date()
        for r in records { tombstones[r.id] = now }
        records.removeAll()
        scheduleSave()
    }

    func record(id: UUID) -> GameRecord? { records.first { $0.id == id } }

    /// The most recent unfinished local or computer game, for "Resume".
    var resumable: GameRecord? {
        records.first { !$0.isFinished && ($0.mode == .local || $0.mode == .computer) && !$0.moves.isEmpty }
    }

    var unfinishedLocalGames: [GameRecord] {
        records.filter { !$0.isFinished && ($0.mode == .local || $0.mode == .computer) }
    }

    // MARK: - Stats

    func recordOutcome(_ result: GameResult, me: PieceColor?, mode: GameMode, level: EngineLevel? = nil) {
        recordOutcome(result, me: me, mode: mode, level: level, eventID: nil)
    }

    func recordOutcome(_ result: GameResult, me: PieceColor?, mode: GameMode, eventID: String?) {
        recordOutcome(result, me: me, mode: mode, level: nil, eventID: eventID)
    }

    private func recordOutcome(_ result: GameResult, me: PieceColor?, mode: GameMode, level: EngineLevel?, eventID: String?) {
        var log = ledger
        let id = eventID.map { "round:" + $0 } ?? UUID().uuidString
        guard !log.events.contains(where: { $0.id == id }) else { return }
        let kind: OutcomeLedger.Event.Kind
        if let me {
            kind = result.winner == me ? .win : (result.winner == nil ? .draw : .loss)
        } else {
            kind = .game
        }
        let now = Date().timeIntervalSince1970
        log.append(.init(id: id, at: now, kind: kind, level: level?.rawValue))
        index.ledgers[owner] = log
        stats = log.totals
        scheduleSave()
    }

    func recordPuzzle(_ puzzle: Puzzle, solved: Bool, firstTry: Bool) {
        var stats = ledger.base
        if solved {
            if !stats.solvedPuzzleIDs.contains(puzzle.id) {
                stats.puzzlesSolved += 1
                stats.solvedPuzzleIDs.insert(puzzle.id)
            }
            if firstTry {
                stats.puzzleStreak += 1
                stats.puzzleRating += max(4, (puzzle.rating - stats.puzzleRating) / 12 + 12)
            } else {
                stats.puzzleStreak = 0
            }
        } else {
            stats.puzzleStreak = 0
            stats.puzzleRating = max(400, stats.puzzleRating - 10)
        }
        stats.updatedAt = .syncNow
        index.ledgers[owner, default: OutcomeLedger()].base = stats
        index.ledgers[owner]?.puzzleAt = Date().timeIntervalSince1970
        self.stats = ledger.totals
        scheduleSave()
    }

    func resetStats() {
        index.ledgers[owner, default: OutcomeLedger()].reset()
        stats = ledger.totals
        scheduleSave()
    }

    // MARK: - Sync

    func applySynced(records merged: [GameRecord], tombstones mergedTombstones: [UUID: Date], ledger: OutcomeLedger) {
        for record in merged { index.owners[record.id] = owner }
        for id in mergedTombstones.keys { index.owners[id] = owner }
        let otherRecords = records.filter { !owns($0.id) }
        records = (otherRecords + merged).sorted { $0.startedAt > $1.startedAt }
        tombstones = tombstones.filter { !owns($0.key) }.merging(mergedTombstones, uniquingKeysWith: max)
        index.ledgers[owner] = ledger
        stats = ledger.totals
        scheduleSave(sync: false)
    }
}
