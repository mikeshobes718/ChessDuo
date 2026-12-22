import Foundation
import SwiftUI
import Combine

/// Online room session: talks to the game server, mirrors state into a local ChessGame for rendering,
/// and polls for updates. Legal moves come from the server when available, local engine otherwise.
@MainActor
final class OnlineSession: ObservableObject {
    @Published private(set) var info: OnlineSessionInfo
    @Published private(set) var fen: String = Position.startFEN
    @Published private(set) var position = Position()
    @Published private(set) var status: String = "waiting"
    @Published private(set) var whiteName = "White"
    @Published private(set) var blackName = "Black"
    @Published private(set) var turn: PieceColor = .white
    @Published private(set) var isCheck = false
    @Published private(set) var resultText: String?
    @Published private(set) var version = 0
    @Published private(set) var legalMoves: [Move] = []
    @Published private(set) var lastMove: OnlineLastMove?
    @Published private(set) var moveHistory: [OnlineMoveEntry] = []
    @Published private(set) var coachText: String = L10n.t("coach.start")
    @Published private(set) var coachHistory: [OnlineCoachItem] = []
    @Published private(set) var quiz: OnlineQuiz?
    @Published private(set) var hintsRemaining = 20
    @Published private(set) var drawOfferBy: PieceColor?
    @Published private(set) var undoOfferBy: PieceColor?
    @Published private(set) var isSubmitting = false
    @Published private(set) var isReconnecting = false
    @Published private(set) var nudgeCooldown = 0
    @Published private(set) var nudgeRemaining = 8
    @Published var interaction = BoardInteraction()
    @Published var pendingPromotion: PendingPromotion?
    @Published var toast: Toast?
    @Published var hintText: String?
    @Published var quizFeedback: String?
    @Published var showGameOver = false
    @Published var boardFlipped = false
    @Published var use3D: Bool
    @Published private(set) var localGame = ChessGame()
    @Published private(set) var review: ReviewSummary?
    @Published private(set) var isReviewing = false
    @Published var viewingPly: Int? = nil
    @Published private(set) var ended = false
    @Published private(set) var serverGameOver = false
    @Published private(set) var round = 1
    @Published private(set) var unavailableMessage: String?

    private let api = OnlineAPI()
    private let engine = ChessEngine()
    private let settings = AppSettings.shared
    private var pollTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var pollFailures = 0
    private var lastTurnSeen: PieceColor?
    private var seenNudges: Set<String> = []
    private var closed = false
    private var unavailable: Bool { unavailableMessage != nil }
    private var hasSnapshot = false
    private var optimisticPosition: Position?
    private var answeredQuizVersion: Int?
    private var recordedOutcome = false
    private var startedAt = Date()
    private var hasServerRound = false
    private var roundID: OnlineRoundID {
        OnlineRoundID(room: roomCode, round: hasServerRound ? round : nil, version: version, role: info.role)
    }

    static let sessionKey = "online.session"

    var myColor: PieceColor? { info.role.pieceColor }
    var isSpectator: Bool { info.role == .spectator }
    var roomCode: String { info.roomCode }

    var isFinished: Bool {
        serverGameOver || resultText != nil || ["white_won", "black_won", "draw", "finished", "checkmate", "resigned", "timeout"].contains(status.lowercased())
    }

    var isWaiting: Bool { status.lowercased() == "waiting" }

    var canMove: Bool {
        guard !closed, !unavailable, let me = myColor, !isFinished, !isSubmitting, !isWaiting, viewingPly == nil else { return false }
        return turn == me
    }

    var opponentName: String {
        guard let me = myColor else { return "" }
        return me == .white ? blackName : whiteName
    }

    func name(for color: PieceColor) -> String { color == .white ? whiteName : blackName }

    var turnText: String {
        if isWaiting { return L10n.t("lobby.waiting") }
        if isFinished { return resultText ?? L10n.t("game.gameOver") }
        // The move is on the board but the server hasn't confirmed it: it's no longer our turn.
        if optimisticPosition != nil { return L10n.t("game.waiting", opponentName) }
        if isCheck {
            if turn == myColor { return L10n.t("game.checkYou") }
            return L10n.t("game.checkThem", name(for: turn))
        }
        if turn == myColor { return L10n.t("game.yourTurn") }
        return L10n.t("game.waiting", name(for: turn))
    }

    var effectiveOrientation: PieceColor {
        let base = myColor ?? .white
        return boardFlipped ? base.opposite : base
    }

    var inviteURL: URL { URL(string: "chessduo://room/\(info.roomCode)")! }

    var inviteText: String {
        "\(L10n.t("app.name")) · \(info.roomCode)\n\(inviteURL.absoluteString)"
    }

    init(info: OnlineSessionInfo, initial: OnlineResponse?) {
        self.info = info
        self.use3D = AppSettings.shared.prefers3D
        interaction.orientation = info.role.pieceColor ?? .white
        if let initial { merge(initial) }
        else { Self.save(info) }
        startPolling()
        PushManager.shared.register(session: self.info)
    }

    // Only the current room is synced. Additional seats stay local to their account.
    private static var seatsKey: String { "online.seats." + (AccountStore.shared.userID ?? "guest") }

    static var seats: [OnlineSessionInfo] {
        guard let data = UserDefaults.standard.data(forKey: seatsKey) else { return [] }
        return (try? JSONDecoder().decode([OnlineSessionInfo].self, from: data)) ?? []
    }

    static func seat(for code: String) -> OnlineSessionInfo? {
        seats.first { $0.roomCode.uppercased() == code.uppercased() }
    }

    private static func updateSeat(_ info: OnlineSessionInfo, finished: Bool = false) {
        guard info.role != .spectator || finished else { return }
        var list = seats.filter { $0.roomCode.uppercased() != info.roomCode.uppercased() }
        if !finished { list.insert(info, at: 0) }
        if let data = try? JSONEncoder().encode(Array(list.prefix(10))) {
            UserDefaults.standard.set(data, forKey: seatsKey)
        }
    }

    static func save(_ info: OnlineSessionInfo?) {
        let before = loadSaved()
        store(info)
        if before != info { CloudSync.shared.activeRoomChanged() }
    }

    /// Writes the saved room without marking it as a local change (used when restoring from the backup).
    static func store(_ info: OnlineSessionInfo?) {
        if let info, let data = try? JSONEncoder().encode(info) {
            UserDefaults.standard.set(data, forKey: sessionKey)
            updateSeat(info)
        } else {
            UserDefaults.standard.removeObject(forKey: sessionKey)
        }
    }

    static func loadSaved() -> OnlineSessionInfo? {
        guard let data = UserDefaults.standard.data(forKey: sessionKey) else { return nil }
        return try? JSONDecoder().decode(OnlineSessionInfo.self, from: data)
    }

    // MARK: - Merging server state

    @discardableResult
    func merge(_ r: OnlineResponse) -> Bool {
        guard !closed, !unavailable, r.roomCode == nil || r.roomCode?.uppercased() == roomCode.uppercased(),
              (r.version ?? 0) >= version else { return false }
        if r.changed == false {
            mergeNudge(r)
            return true
        }

        let first = !hasSnapshot
        hasSnapshot = true
        let previousInfo = info
        if !isSpectator, let color = r.color.flatMap(OnlineRole.init(rawValue:)), color != .spectator {
            info.role = color
        }
        let restarted = isFinished && r.status == "active" && (r.moveHistory?.isEmpty ?? (r.moveCount == 0))
        let newRound = (r.round ?? round) > round || restarted
        let mayHaveMissedFinish = first || !ended || (r.round ?? round) > round + 1
        if newRound {
            round = max(round + 1, r.round ?? 0)
            resetRound()
        }
        if r.round != nil { hasServerRound = true }
        if first || previousInfo != info || newRound { Self.save(info) }
        if previousInfo != info { PushManager.shared.correctSession(from: previousInfo, to: info) }

        optimisticPosition = nil
        if let f = r.fen, let p = Position(fen: f) { fen = f; position = p }
        if let t = r.turn { turn = t == "black" ? .black : .white } else { turn = position.sideToMove }
        if let s = r.status { status = s }
        if let w = r.whiteName { whiteName = w }
        if let b = r.blackName { blackName = b }
        if let c = r.isCheck { isCheck = c } else { isCheck = position.isInCheck }
        resultText = r.result
        serverGameOver = r.gameOver ?? false
        if let v = r.version { version = v }
        legalMoves = (r.legalMoves ?? []).compactMap { entry in
            guard let from = Square(name: entry.from), let to = Square(name: entry.to) else { return nil }
            let promo = entry.promotion.flatMap { $0.first }.flatMap { PieceKind(letter: $0) }
            return position.legalMove(from: from, to: to, promotion: promo) ?? Move(from: from, to: to, promotion: promo)
        }
        if legalMoves.isEmpty, canMoveIgnoringLegal { legalMoves = position.legalMoves() }
        lastMove = r.lastMove
        if let mh = r.moveHistory, mh != moveHistory {
            moveHistory = mh
            rebuildLocalGame()
            interaction.pendingConfirm = nil
            pendingPromotion = nil
        }
        coachText = r.coachText.flatMap { $0.isEmpty ? nil : $0 } ?? L10n.t("coach.start")
        coachHistory = r.coachHistory ?? []
        quiz = r.quiz
        if let h = r.hintsRemaining { hintsRemaining = h }
        drawOfferBy = r.drawOfferBy.flatMap { PieceColor(rawValue: $0) }
        undoOfferBy = r.undoOfferBy.flatMap { PieceColor(rawValue: $0) }
        mergeNudge(r)
        interaction.hintMove = nil
        hintText = r.hint
        if let hint = r.suggestedHint, let from = hint.from, let to = hint.to, let f = Square(name: from), let t = Square(name: to) {
            interaction.hintMove = Move(from: f, to: t)
            hintText = L10n.t("game.hint.try", hint.san ?? "\(from)\(to)")
        }
        // Turn change feedback.
        if let me = myColor, !isWaiting, !isFinished {
            if lastTurnSeen != nil, lastTurnSeen != turn, turn == me {
                Feedback.shared.play(isCheck ? .check : .notify)
            }
            lastTurnSeen = turn
        }
        if isFinished && !ended {
            ended = true
            showGameOver = true
            Self.updateSeat(info, finished: true)
            finalizeOutcome(endReason: r.endReason)
        }
        if (first || newRound), mayHaveMissedFinish, let current = r.round, current > 1, !isSpectator {
            recoverEarlierRounds(before: current)
        }
        refreshInteraction()
        return true
    }

    private func resetRound() {
        showGameOver = false
        ended = false
        recordedOutcome = false
        startedAt = Date()
        review = nil
        isReviewing = false
        viewingPly = nil
        interaction = BoardInteraction()
        pendingPromotion = nil
        isSubmitting = false
        hintText = nil
        hintsRemaining = 20
        answeredQuizVersion = nil
        quizFeedback = nil
        toastTask?.cancel()
        toast = nil
        lastTurnSeen = nil
        moveHistory = []
        localGame = ChessGame()
        seenNudges.removeAll()
        nudgeCooldown = 0
        nudgeRemaining = 8
    }

    private func mergeNudge(_ r: OnlineResponse) {
        if let n = r.nudgeCooldownRemaining { nudgeCooldown = n }
        if let n = r.nudgeRemaining { nudgeRemaining = n }
        guard let me = myColor, let nudge = r.nudge, nudge.by != me.rawValue,
              let id = nudge.id ?? nudge.at, seenNudges.insert(id).inserted else { return }
        Feedback.shared.play(.notify)
        presentToast(nudge.message ?? L10n.t("game.nudge.received", opponentName), style: .warning)
    }

    private var canMoveIgnoringLegal: Bool {
        guard let me = myColor, !isFinished, !isWaiting else { return false }
        return turn == me
    }

    private func rebuildLocalGame() {
        var g = ChessGame()
        for entry in moveHistory {
            guard let san = entry.san else { break }
            guard let move = g.position.move(fromSAN: san) else { break }
            g.play(move, assisted: entry.assisted ?? false)
        }
        localGame = g
    }

    private func finalizeOutcome(endReason: String?) {
        guard !recordedOutcome else { return }
        recordedOutcome = true
        let replayMatches = localGame.history.count == moveHistory.count && localGame.position.board == position.board
            && localGame.sideToMove == position.sideToMove
        let replay = replayMatches ? localGame.result : nil
        let result = GameResult.online(status: status, endReason: endReason, replay: replay)
        localGame.setResult(result)
        let id = roundID
        let record = GameRecord(id: id.uuid, mode: .online, whiteName: whiteName, blackName: blackName, startFEN: Position.startFEN, moves: localGame.history, result: result, startedAt: startedAt, endedAt: Date(), timeControl: .none, humanColor: myColor, roomCode: roomCode)
        saveOutcome(record, eventID: id.eventID)
        if let me = myColor { Feedback.shared.play(result.winner == me ? .win : (result.winner == nil ? .draw : .lose)) }
        review = HistoryStore.shared.record(id: record.id)?.review
        runReview()
    }

    private func saveOutcome(_ record: GameRecord, eventID: String) {
        let store = HistoryStore.shared
        guard let result = record.result, store.record(id: record.id) == nil, store.tombstones[record.id] == nil else { return }
        if let me = record.humanColor {
            store.recordOutcome(result, me: me, mode: .online, eventID: eventID)
        }
        store.upsert(record)
    }

    // A rematch can start before this phone observes the finish. Old archives can
    // contain duplicates and have no round number, so never infer it from row order.
    private func recoverEarlierRounds(before current: Int) {
        let seat = info
        Task { [weak self] in
            guard let self, let rows = try? await api.listArchives(playerToken: seat.playerToken),
                  !closed, seat == info else { return }
            for row in rows.sorted(by: { $0.endedAt < $1.endedAt }) {
                guard row.roomCode == seat.roomCode, let number = row.round, number > 0, number < current,
                      row.moveCount == row.sans.count, ["white_won", "black_won", "draw"].contains(row.status) else { continue }
                let id = OnlineRoundID(room: row.roomCode, round: number, version: 0, role: seat.role)
                guard HistoryStore.shared.record(id: id.uuid) == nil, HistoryStore.shared.tombstones[id.uuid] == nil else { continue }
                var game = ChessGame()
                for san in row.sans { if game.play(san: san) == nil { break } }
                guard game.history.count == row.moveCount else { continue }
                let result = GameResult.online(status: row.status, endReason: row.endReason, replay: game.result)
                let record = GameRecord(id: id.uuid, mode: .online, whiteName: row.whiteName, blackName: row.blackName, startFEN: Position.startFEN, moves: game.history, result: result, startedAt: row.endedAt, endedAt: row.endedAt, timeControl: .none, humanColor: seat.role.pieceColor, roomCode: row.roomCode)
                saveOutcome(record, eventID: id.eventID)
            }
        }
    }

    func runReview() {
        guard review == nil, !isReviewing, let record = HistoryStore.shared.record(id: roundID.uuid),
              !record.moves.isEmpty else { return }
        isReviewing = true
        Task { [weak self] in
            guard let self else { return }
            let summary = await Reviewer.review(record: record, engine: engine)
            if var saved = HistoryStore.shared.record(id: record.id), saved.review == nil {
                saved.review = summary
                HistoryStore.shared.upsert(saved)
            }
            guard roundID.uuid == record.id else { return }
            review = summary
            isReviewing = false
        }
    }

    // MARK: - Polling

    private func startPolling() {
        guard !closed, !unavailable else { return }
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.poll()
                let interval: UInt64 = await MainActor.run {
                    if self.isFinished { return 6_000_000_000 }
                    if self.isWaiting { return 2_500_000_000 }
                    return self.canMove ? 4_000_000_000 : 1_800_000_000
                }
                try? await Task.sleep(nanoseconds: interval)
            }
        }
    }

    func poll() async {
        guard !closed, !unavailable else { return }
        do {
            let response = isSpectator
                ? try await api.spectate(roomCode: roomCode)
                : try await api.state(info, sinceVersion: version > 0 ? version : nil)
            guard !Task.isCancelled, !closed, !unavailable else { return }
            pollFailures = 0
            if isReconnecting { isReconnecting = false; presentToast(L10n.t("game.reconnected"), style: .success) }
            merge(response)
            PushManager.shared.retryIfNeeded(for: info)
        } catch {
            guard !Task.isCancelled, !closed else { return }
            if case OnlineError.unavailableRoom(let message) = error {
                unavailableMessage = message
                isReconnecting = false
                pauseUpdates()
                if !isSpectator { Self.updateSeat(info, finished: true) }
                if Self.loadSaved() == info { Self.save(nil) }
                PushManager.shared.detach(session: info)
                refreshInteraction()
                return
            }
            pollFailures += 1
            if pollFailures >= 3 { isReconnecting = true }
        }
    }

    func refreshNow() { Task { await poll() } }

    // MARK: - Interaction

    var displayedPosition: Position {
        if let viewingPly { return localGame.position(atPly: viewingPly) }
        return optimisticPosition ?? position
    }

    func tap(_ square: Square) {
        if viewingPly != nil { viewingPly = nil; refreshInteraction(); return }
        guard canMove else {
            if !isSpectator && !isFinished && !isWaiting { presentToast(turn == myColor ? L10n.t("game.pickPiece") : L10n.t("game.notYourTurn")) }
            return
        }
        if let pending = interaction.pendingConfirm {
            interaction.pendingConfirm = nil
            if pending.to == square { submit(pending); return }
        }
        if let selected = interaction.selected {
            if selected == square { interaction.selected = nil; refreshInteraction(); return }
            let candidates = legalMoves.filter { $0.from == selected && $0.to == square }
            if !candidates.isEmpty {
                if candidates.contains(where: { $0.promotion != nil }) {
                    if settings.autoQueen { attempt(Move(from: selected, to: square, promotion: .queen)) }
                    else { pendingPromotion = PendingPromotion(from: selected, to: square, color: turn) }
                } else {
                    attempt(candidates[0])
                }
                return
            }
        }
        if let piece = position[square], piece.color == myColor {
            interaction.selected = square
            Feedback.shared.play(.select)
        } else {
            interaction.selected = nil
        }
        refreshInteraction()
    }

    func drop(from: Square, to: Square) {
        guard canMove else { return }
        let candidates = legalMoves.filter { $0.from == from && $0.to == to }
        guard !candidates.isEmpty else { refreshInteraction(); return }
        if candidates.contains(where: { $0.promotion != nil }) {
            if settings.autoQueen { attempt(Move(from: from, to: to, promotion: .queen)) }
            else { pendingPromotion = PendingPromotion(from: from, to: to, color: turn) }
        } else {
            attempt(candidates[0])
        }
    }

    func completePromotion(_ kind: PieceKind) {
        guard let p = pendingPromotion else { return }
        pendingPromotion = nil
        submit(Move(from: p.from, to: p.to, promotion: kind))
    }

    private func attempt(_ move: Move) {
        if settings.confirmMoves {
            interaction.pendingConfirm = move
            presentToast(L10n.t("game.tapToConfirm"))
            return
        }
        submit(move)
    }

    private func submit(_ move: Move, assisted: Bool = false) {
        guard canMove, let actual = position.legalMove(from: move.from, to: move.to, promotion: move.promotion) else { return }
        let submittedVersion = version, submittedRound = round, ply = moveHistory.count
        let before = position
        isSubmitting = true
        interaction.selected = nil
        interaction.hintMove = nil
        hintText = nil
        // Only preview the move. The confirmed position, history and version stay together.
        optimisticPosition = before.making(actual)
        if optimisticPosition?.isInCheck == true { Feedback.shared.play(.check) }
        else if actual.promotion != nil { Feedback.shared.play(.promote) }
        else if actual.isCastle { Feedback.shared.play(.castle) }
        else if before.isCapture(actual) { Feedback.shared.play(.capture) }
        else { Feedback.shared.play(.move) }
        refreshInteraction()
        Task { [weak self] in
            guard let self, !closed, round == submittedRound else { return }
            defer {
                if round == submittedRound {
                    isSubmitting = false
                    optimisticPosition = nil
                    refreshInteraction()
                }
            }
            do {
                let response = try await api.move(info, from: actual.from.name, to: actual.to.name, promotion: actual.promotion?.letter.lowercased(), version: submittedVersion, assisted: assisted, level: settings.assistLevel)
                merge(response)
            } catch {
                guard !closed, round == submittedRound else { return }
                let snapshot = try? await api.state(info)
                if let snapshot { merge(snapshot) }
                guard !closed, round == submittedRound else { return }
                // The opponent may already have replied. Check the submitted ply, not just lastMove.
                if moveHistory.indices.contains(ply) {
                    let entry = moveHistory[ply]
                    if entry.san == before.san(for: actual) ||
                        (entry.from == actual.from.name && entry.to == actual.to.name && actual.promotion == nil) { return }
                }
                let uncertain = snapshot == nil && version == submittedVersion
                presentToast(uncertain ? L10n.t("online.moveUnconfirmed") : error.localizedDescription, style: .error)
                Feedback.shared.play(.error)
            }
        }
    }

    func refreshInteraction() {
        var next = interaction
        next.orientation = effectiveOrientation
        next.interactive = canMove
        if let selected = interaction.selected, canMove {
            let mine = legalMoves.filter { $0.from == selected }
            next.legalTargets = Set(mine.map(\.to))
            next.captureTargets = settings.showLegalMoves ? Set(mine.filter { position.isCapture($0) }.map(\.to)) : []
        } else {
            next.selected = nil
            next.legalTargets = []
            next.captureTargets = []
        }
        if let viewingPly, viewingPly > 0, viewingPly <= localGame.history.count {
            let m = localGame.history[viewingPly - 1].move
            next.lastMove = (m.from, m.to)
        } else if let lm = lastMove, let f = lm.from, let t = lm.to, let from = Square(name: f), let to = Square(name: t), settings.highlightLastMove {
            next.lastMove = (from, to)
        } else {
            next.lastMove = nil
        }
        let shown = displayedPosition
        next.checkSquare = shown.isInCheck ? shown.king(of: shown.sideToMove) : nil
        if (settings.highlightThreats || settings.moveGuide), canMove, let me = myColor {
            next.threatSquares = Set(position.hangingPieces(of: me))
        } else {
            next.threatSquares = []
        }
        if settings.moveGuide, canMove, let me = myColor {
            let advice = Coach.advise(position: position, lastMove: localGame.lastMove, mover: me)
            next.coachSquares = Set(advice.highlight)
        } else {
            next.coachSquares = []
        }
        interaction = next
    }

    // MARK: - Actions

    func requestHint() {
        guard canMove, settings.hintsEnabled else { return }
        let requestedVersion = version, board = position
        Task { [weak self] in
            guard let self, !closed else { return }
            do {
                let response = try await api.hint(info, version: requestedVersion)
                guard merge(response) else { return }
                if let h = response.hintsRemaining { presentToast(L10n.t("game.hint.left", h)) }
            } catch {
                guard version == requestedVersion, canMove else { return }
                let result = await engine.analyze(board, depth: 5, time: 1.0)
                guard let best = result.bestMove, version == requestedVersion, canMove else { return }
                interaction.hintMove = best
                hintText = L10n.t("game.hint.try", board.san(for: best))
            }
        }
    }

    func playForMe() {
        guard canMove else { return }
        let board = position, requestedRound = round, requestedVersion = version
        isSubmitting = true
        Task { [weak self] in
            guard let self else { return }
            let move = await engine.chooseMove(for: board, level: settings.assistLevel)
            guard round == requestedRound else { return }
            isSubmitting = false
            guard let move, version == requestedVersion else { refreshInteraction(); return }
            submit(move, assisted: true)
        }
    }

    func answerQuiz(_ option: OnlineQuizOption) {
        guard let quiz else { return }
        let quizVersion = version
        answeredQuizVersion = quizVersion
        if option.square.lowercased() == quiz.answerSquare?.lowercased() {
            quizFeedback = L10n.t("puzzle.correct")
            Feedback.shared.play(.puzzleSolved)
        } else {
            quizFeedback = L10n.t("puzzle.wrong")
            Feedback.shared.play(.error)
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if self?.answeredQuizVersion == quizVersion { self?.quizFeedback = nil }
        }
    }

    var quizAnswered: Bool { answeredQuizVersion == version }

    private func perform(_ work: @escaping () async throws -> OnlineResponse, success: String? = nil) {
        let requestedVersion = version, requestedRound = round
        Task { [weak self] in
            guard let self, !closed, !unavailable, !isSpectator, version == requestedVersion else { return }
            do {
                let response = try await work()
                guard merge(response) else { return }
                if let success { presentToast(success, style: .success) }
            } catch {
                // Usually the other player acted first (both tapped Rematch, say). Catch up right
                // away, and stay quiet if that already gave us the new round.
                if !closed, let snapshot = try? await api.state(info) { merge(snapshot) }
                guard !closed, round == requestedRound else { return }
                presentToast(error.localizedDescription, style: .error)
                Feedback.shared.play(.error)
            }
        }
    }

    func resign() { perform { try await self.api.resign(self.info, version: self.version) } }
    func offerDraw() { perform({ try await self.api.offerDraw(self.info, version: self.version) }, success: L10n.t("game.draw")) }
    func respondDraw(accept: Bool) { perform { try await self.api.respondDraw(self.info, accept: accept, version: self.version) } }
    func offerUndo() { perform({ try await self.api.offerUndo(self.info, version: self.version) }, success: L10n.t("game.undo.request")) }
    func respondUndo(accept: Bool) { perform { try await self.api.respondUndo(self.info, accept: accept, version: self.version) } }
    func rematch() {
        guard isFinished else { return }
        perform { try await self.api.rematch(self.info, version: self.version) }
    }
    var canNudge: Bool {
        !isSpectator && !isFinished && !isSubmitting && turn != myColor && nudgeCooldown == 0 && nudgeRemaining > 0
    }

    func nudge() {
        guard canNudge else { return }
        perform({ try await self.api.nudge(self.info) }, success: L10n.t("game.nudge.sent"))
    }

    func flip() { boardFlipped.toggle(); refreshInteraction() }

    func step(_ delta: Int) {
        let count = localGame.history.count
        let current = viewingPly ?? count
        let next = max(0, min(count, current + delta))
        viewingPly = next == count ? nil : next
        Feedback.shared.selectionChanged()
        refreshInteraction()
    }

    func jump(toPly ply: Int) {
        viewingPly = ply >= localGame.history.count ? nil : max(0, ply)
        refreshInteraction()
    }

    func pgn() -> String { localGame.pgn(white: whiteName, black: blackName, event: "Chess Duo Online · \(info.roomCode)", date: startedAt) }

    func presentToast(_ text: String, style: Toast.Style = .info) {
        toastTask?.cancel()
        toast = Toast(text: text, style: style)
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.toast = nil }
        }
    }

    /// A new lobby session has already installed its current room and push registration.
    func replaced() {
        closed = true
        pauseUpdates()
    }

    func leave() {
        replaced()
        PushManager.shared.detach(session: info)
        if Self.loadSaved() == info { Self.save(nil) }
    }

    func pauseUpdates() { pollTask?.cancel(); pollTask = nil }
    func resumeUpdates() { if pollTask == nil { startPolling() } }

    deinit {
        pollTask?.cancel()
    }
}
