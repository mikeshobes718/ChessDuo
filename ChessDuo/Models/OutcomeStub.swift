// Temporary until HistoryStore provides persistent event deduplication.
extension HistoryStore {
    func recordOutcome(_ result: GameResult, me: PieceColor?, mode: GameMode, eventID: String?) {
        recordOutcome(result, me: me, mode: mode)
    }
}
