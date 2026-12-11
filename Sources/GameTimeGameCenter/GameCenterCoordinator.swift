import Foundation
import GameTimeCore
import GameTimePersistence

/// What the coordinator needs from Game Center. `GameKitBackend` is the real one (iOS only); tests use a fake.
public protocol GameCenterBackend: Sendable {
    var isAuthenticated: Bool { get async }
    func submitScore(_ value: Int, context: Int, leaderboardID: String) async throws
    func reportCompleted(achievementIDs: [String]) async throws
    func loadCompletedAchievementIDs() async throws -> Set<String>
}

public enum GameCenterError: Error, Equatable, Sendable {
    /// No player is signed in to Game Center right now.
    case notAuthenticated
}

/// A score for one leaderboard.
public struct LeaderboardScore: Codable, Equatable, Sendable {
    public enum Board: Codable, Equatable, Sendable {
        /// A classic leaderboard. A queued score is delivered whenever Game Center is next available.
        case allTime
        /// A recurring daily leaderboard. A score lands on the board that is running when it is submitted, so a
        /// queued score is delivered only on the day it was earned and dropped afterwards. Only the first score
        /// for a day is recorded: later attempts at the same daily puzzle don't count.
        case daily(DailyDay)
    }

    public let leaderboardID: String
    public let value: Int
    public let context: Int
    public let board: Board

    public init(leaderboardID: String, value: Int, context: Int = 0, board: Board) {
        self.leaderboardID = leaderboardID
        self.value = value
        self.context = context
        self.board = board
    }
}

/// What happened to a score or achievement handed to the coordinator.
public enum GameCenterDelivery: Equatable, Sendable {
    /// It reached Game Center.
    case delivered
    /// It is saved and will be sent when Game Center is available (signed out, offline, or the send failed), or a
    /// send already in progress will pick it up.
    case queued
    /// Nothing to send: an achievement already unlocked, a second score for a daily board, or a day that has ended.
    case skipped
}

/// Something worth logging or tracking. Carries ids and outcomes only, never player data.
public enum GameCenterEvent: Equatable, Sendable {
    case scoreDelivered(leaderboardID: String)
    case scoreFailed(leaderboardID: String, reason: String)
    case scoreExpired(leaderboardID: String)
    case achievementsReported([String])
    case achievementsFailed([String], reason: String)
    case achievementsLoadFailed(reason: String)
}

/// Everything waiting to reach Game Center, saved so nothing is lost to a closed app or a dead network.
public struct GameCenterQueue: Codable, Equatable, Sendable {
    public internal(set) var scores: [LeaderboardScore] = []
    /// Achievements unlocked in play but not yet confirmed by Game Center, in unlock order.
    public internal(set) var achievements: [String] = []
    /// The last day a score reached each daily leaderboard, so a second score for that day is never queued.
    public internal(set) var lastDailyDelivery: [String: DailyDay] = [:]

    public init() {}

    /// The most scores kept while Game Center is unreachable; the oldest are dropped beyond this.
    public static let maxQueuedScores = 50

    private enum CodingKeys: String, CodingKey { case scores, achievements, lastDailyDelivery }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scores = try container.decodeIfPresent([LeaderboardScore].self, forKey: .scores) ?? []
        achievements = try container.decodeIfPresent([String].self, forKey: .achievements) ?? []
        lastDailyDelivery = try container.decodeIfPresent([String: DailyDay].self, forKey: .lastDailyDelivery) ?? [:]
    }
}

/// Sends scores and achievements to Game Center reliably: each one is saved first, then sent, and anything that
/// could not be sent is retried when the player signs in or the game calls `flush()` (on launch and foreground).
///
/// Achievements are reported once: the coordinator remembers which ones Game Center already has (loaded when the
/// player signs in) and which it reported this session. That memory is not saved, because a different player can
/// sign in on the same device.
public actor GameCenterCoordinator {
    private let backend: any GameCenterBackend
    private let store: SaveStore<GameCenterQueue>
    private let calendar: DailyCalendar
    private let clock: any GameTimeClock
    private let onEvent: @Sendable (GameCenterEvent) -> Void

    private var queue: GameCenterQueue
    private var completedAchievements: Set<String> = []
    private var isFlushing = false
    private var flushRequested = false

    /// The save that could not be read at launch, if any (it was backed up and the queue started empty).
    public nonisolated let lastRecovery: SaveRecovery?

    /// - Parameters:
    ///   - storageKey: the `UserDefaults` key for the queue, for example "flagquiz.gamecenter.v1".
    ///   - suiteName: a `UserDefaults` suite for the queue; nil for the standard defaults.
    ///   - calendar: decides which day a daily score belongs to. Use the calendar the daily puzzle uses.
    public init(
        backend: any GameCenterBackend,
        storageKey: String,
        suiteName: String? = nil,
        calendar: DailyCalendar = .utc,
        clock: any GameTimeClock = SystemGameTimeClock(),
        onEvent: @escaping @Sendable (GameCenterEvent) -> Void = { _ in }
    ) {
        self.backend = backend
        self.calendar = calendar
        self.clock = clock
        self.onEvent = onEvent
        let defaults = suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        store = SaveStore(key: storageKey, codec: .json, defaults: defaults, clock: clock) { GameCenterQueue() }
        switch store.load() {
        case let .fresh(value), let .loaded(value):
            queue = value
            lastRecovery = nil
        case let .recovered(value, recovery):
            queue = value
            lastRecovery = recovery
        }
    }

    public var pending: GameCenterQueue { queue }

    // MARK: Recording

    /// Saves the score and tries to send it straight away.
    @discardableResult
    public func submit(_ score: LeaderboardScore) async -> GameCenterDelivery {
        if case let .daily(day) = score.board {
            guard day == today else { return .skipped }
            let alreadyQueued = queue.scores.contains { $0.leaderboardID == score.leaderboardID && $0.board == score.board }
            guard queue.lastDailyDelivery[score.leaderboardID] != day, !alreadyQueued else { return .skipped }
        }
        queue.scores.append(score)
        if queue.scores.count > GameCenterQueue.maxQueuedScores {
            queue.scores.removeFirst(queue.scores.count - GameCenterQueue.maxQueuedScores)
        }
        save()
        let waiting = queue.scores.filter { $0 == score }.count
        await flush()
        return queue.scores.filter { $0 == score }.count < waiting ? .delivered : .queued
    }

    /// Saves the unlock and tries to report it straight away. Unlocking the same achievement again is skipped.
    @discardableResult
    public func unlock(_ achievementID: String) async -> GameCenterDelivery {
        guard !completedAchievements.contains(achievementID), !queue.achievements.contains(achievementID) else {
            return .skipped
        }
        queue.achievements.append(achievementID)
        save()
        await flush()
        return queue.achievements.contains(achievementID) ? .queued : .delivered
    }

    // MARK: Delivery

    /// Call when a player signs in: learns which achievements Game Center already has, then sends what is waiting.
    public func playerDidAuthenticate() async {
        do {
            let completed = try await backend.loadCompletedAchievementIDs()
            completedAchievements.formUnion(completed)
            let before = queue.achievements
            queue.achievements.removeAll { completed.contains($0) }
            if queue.achievements != before { save() }
        } catch {
            onEvent(.achievementsLoadFailed(reason: String(describing: error)))
        }
        await flush()
    }

    /// Sends everything waiting. Safe to call at any time; a call made while a send is running is folded into it.
    public func flush() async {
        if isFlushing {
            flushRequested = true
            return
        }
        isFlushing = true
        defer { isFlushing = false }
        repeat {
            flushRequested = false
            await flushOnce()
        } while flushRequested
    }

    private func flushOnce() async {
        dropExpiredScores()
        guard !queue.scores.isEmpty || !queue.achievements.isEmpty, await backend.isAuthenticated else { return }

        for score in queue.scores {
            do {
                try await backend.submitScore(score.value, context: score.context, leaderboardID: score.leaderboardID)
                if let index = queue.scores.firstIndex(of: score) { queue.scores.remove(at: index) }
                if case let .daily(day) = score.board { queue.lastDailyDelivery[score.leaderboardID] = day }
                save()
                onEvent(.scoreDelivered(leaderboardID: score.leaderboardID))
            } catch {
                onEvent(.scoreFailed(leaderboardID: score.leaderboardID, reason: String(describing: error)))
            }
        }

        let achievements = queue.achievements
        guard !achievements.isEmpty else { return }
        do {
            try await backend.reportCompleted(achievementIDs: achievements)
            completedAchievements.formUnion(achievements)
            queue.achievements.removeAll { achievements.contains($0) }
            save()
            onEvent(.achievementsReported(achievements))
        } catch {
            onEvent(.achievementsFailed(achievements, reason: String(describing: error)))
        }
    }

    private func dropExpiredScores() {
        let today = today
        let expired = queue.scores.filter {
            if case let .daily(day) = $0.board { return day != today }
            return false
        }
        guard !expired.isEmpty else { return }
        queue.scores.removeAll { expired.contains($0) }
        save()
        for score in expired { onEvent(.scoreExpired(leaderboardID: score.leaderboardID)) }
    }

    private var today: DailyDay { calendar.day(for: clock.now) }

    private func save() { store.save(queue) }
}

/// Score conversions shared by games.
public enum GameCenterScore {
    /// A time as whole centiseconds, the unit of an "elapsed time" leaderboard. Never below 1 (Game Center
    /// ignores 0) and capped at `maximum` (24 hours by default).
    public static func centiseconds(seconds: TimeInterval, maximum: Int = 8_640_000) -> Int {
        guard seconds.isFinite else { return maximum }
        return min(maximum, max(1, Int((max(0, seconds) * 100).rounded())))
    }
}
