import Foundation
import GameTimeCore
import Testing
@testable import GameTimeGameCenter

private struct Offline: Error {}

private final class FakeBackend: GameCenterBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var signedIn: Bool
    private var failing = false
    private var serverAchievements: Set<String>
    private var scoreLog: [String] = []
    private var reportLog: [[String]] = []

    init(signedIn: Bool = true, serverAchievements: Set<String> = []) {
        self.signedIn = signedIn
        self.serverAchievements = serverAchievements
    }

    func setSignedIn(_ value: Bool) { lock.withLock { signedIn = value } }
    func setFailing(_ value: Bool) { lock.withLock { failing = value } }
    var scores: [String] { lock.withLock { scoreLog } }
    var reports: [[String]] { lock.withLock { reportLog } }

    var isAuthenticated: Bool { get async { lock.withLock { signedIn } } }

    func submitScore(_ value: Int, context: Int, leaderboardID: String) async throws {
        try lock.withLock {
            if failing { throw Offline() }
            scoreLog.append("\(leaderboardID)=\(value)")
        }
    }

    func reportCompleted(achievementIDs: [String]) async throws {
        try lock.withLock {
            if failing { throw Offline() }
            reportLog.append(achievementIDs)
            serverAchievements.formUnion(achievementIDs)
        }
    }

    func loadCompletedAchievementIDs() async throws -> Set<String> {
        try lock.withLock {
            if failing { throw Offline() }
            return serverAchievements
        }
    }
}

private final class MutableClock: GameTimeClock, @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15 08:00 UTC
    var now: Date { lock.withLock { date } }
    func advance(days: Double) { lock.withLock { date = date.addingTimeInterval(days * 86_400) } }
}

private final class Fixture {
    let suite = "gametime.gamecenter.tests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let clock = MutableClock()
    let backend: FakeBackend

    init(backend: FakeBackend = FakeBackend()) {
        self.backend = backend
        defaults = UserDefaults(suiteName: suite)!
    }

    deinit { defaults.removePersistentDomain(forName: suite) }

    func coordinator() -> GameCenterCoordinator {
        GameCenterCoordinator(backend: backend, storageKey: "game.gamecenter.v1", suiteName: suite, clock: clock)
    }

    var today: DailyDay { DailyCalendar.utc.day(for: clock.now) }
}

@Test func aScoreIsDeliveredStraightAwayWhenSignedIn() async {
    let f = Fixture()
    let coordinator = f.coordinator()
    let result = await coordinator.submit(LeaderboardScore(leaderboardID: "best", value: 42, board: .allTime))
    #expect(result == .delivered)
    #expect(f.backend.scores == ["best=42"])
    #expect(await coordinator.pending.scores.isEmpty)
}

@Test func scoresWaitWhileSignedOutSurviveARelaunchAndGoOutOnSignIn() async {
    let f = Fixture(backend: FakeBackend(signedIn: false))
    let first = f.coordinator()
    #expect(await first.submit(LeaderboardScore(leaderboardID: "best", value: 7, board: .allTime)) == .queued)
    #expect(f.backend.scores.isEmpty)

    let relaunched = f.coordinator()
    #expect(await relaunched.pending.scores.count == 1, "The queue is saved")
    f.backend.setSignedIn(true)
    await relaunched.playerDidAuthenticate()
    #expect(f.backend.scores == ["best=7"])
    #expect(await relaunched.pending.scores.isEmpty)
}

@Test func aFailedSendIsRetriedOnTheNextFlush() async {
    let f = Fixture()
    let coordinator = f.coordinator()
    f.backend.setFailing(true)
    #expect(await coordinator.submit(LeaderboardScore(leaderboardID: "best", value: 3, board: .allTime)) == .queued)
    f.backend.setFailing(false)
    await coordinator.flush()
    #expect(f.backend.scores == ["best=3"])
}

@Test func onlyTheFirstDailyScoreCountsAndOnlyOnItsOwnDay() async {
    let f = Fixture(backend: FakeBackend(signedIn: false))
    let coordinator = f.coordinator()
    let today = f.today
    #expect(await coordinator.submit(LeaderboardScore(leaderboardID: "daily", value: 10, board: .daily(today))) == .queued)
    #expect(await coordinator.submit(LeaderboardScore(leaderboardID: "daily", value: 5, board: .daily(today))) == .skipped,
            "A second attempt at the same day doesn't count")
    #expect(await coordinator.submit(LeaderboardScore(leaderboardID: "daily", value: 5, board: .daily(today.adding(days: -1)))) == .skipped,
            "A finished day's board can't be reached")

    // The day ends before the player signs in: yesterday's score must not land on today's board.
    f.clock.advance(days: 1)
    f.backend.setSignedIn(true)
    await coordinator.flush()
    #expect(f.backend.scores.isEmpty)
    #expect(await coordinator.pending.scores.isEmpty)
}

@Test func aDeliveredDailyScoreBlocksASecondOneEvenAfterARelaunch() async {
    let f = Fixture()
    let today = f.today
    #expect(await f.coordinator().submit(LeaderboardScore(leaderboardID: "daily", value: 10, board: .daily(today))) == .delivered)
    let relaunched = f.coordinator()
    #expect(await relaunched.submit(LeaderboardScore(leaderboardID: "daily", value: 4, board: .daily(today))) == .skipped)
    f.clock.advance(days: 1)
    #expect(await relaunched.submit(LeaderboardScore(leaderboardID: "daily", value: 4, board: .daily(f.today))) == .delivered)
    #expect(f.backend.scores == ["daily=10", "daily=4"])
}

@Test func achievementsAreReportedOnceAndQueuedWhileSignedOut() async {
    let f = Fixture(backend: FakeBackend(signedIn: false))
    let coordinator = f.coordinator()
    #expect(await coordinator.unlock("first_solve") == .queued)
    #expect(await coordinator.unlock("first_solve") == .skipped, "Already waiting")
    #expect(await coordinator.unlock("streak_7") == .queued)

    f.backend.setSignedIn(true)
    await coordinator.playerDidAuthenticate()
    #expect(f.backend.reports == [["first_solve", "streak_7"]], "Sent together, in unlock order")
    #expect(await coordinator.unlock("first_solve") == .skipped, "Already reported this session")
    #expect(f.backend.reports.count == 1)
}

@Test func achievementsGameCenterAlreadyHasAreNotReportedAgain() async {
    let f = Fixture(backend: FakeBackend(signedIn: false, serverAchievements: ["first_solve"]))
    let coordinator = f.coordinator()
    _ = await coordinator.unlock("first_solve")
    _ = await coordinator.unlock("first_daily")
    f.backend.setSignedIn(true)
    await coordinator.playerDidAuthenticate()
    #expect(f.backend.reports == [["first_daily"]])
    #expect(await coordinator.unlock("first_solve") == .skipped)
}

@Test func aFailedAchievementReportStaysQueued() async {
    let f = Fixture()
    let coordinator = f.coordinator()
    f.backend.setFailing(true)
    #expect(await coordinator.unlock("first_solve") == .queued)
    #expect(await f.coordinator().pending.achievements == ["first_solve"], "Saved for the next launch")
    f.backend.setFailing(false)
    await coordinator.flush()
    #expect(f.backend.reports == [["first_solve"]])
}

@Test func theQueueIsCappedAtTheNewestScores() async {
    let f = Fixture(backend: FakeBackend(signedIn: false))
    let coordinator = f.coordinator()
    for value in 0..<(GameCenterQueue.maxQueuedScores + 5) {
        await coordinator.submit(LeaderboardScore(leaderboardID: "best", value: value, board: .allTime))
    }
    let kept = await coordinator.pending.scores
    #expect(kept.count == GameCenterQueue.maxQueuedScores)
    #expect(kept.first?.value == 5)
}

@Test func anUnreadableQueueIsBackedUpNotLost() async {
    let f = Fixture()
    f.defaults.set(Data("not json".utf8), forKey: "game.gamecenter.v1")
    let coordinator = f.coordinator()
    #expect(coordinator.lastRecovery != nil)
    #expect(await coordinator.pending == GameCenterQueue())
}

@Test func timesBecomeCentisecondsWithinGameCenterLimits() {
    #expect(GameCenterScore.centiseconds(seconds: 12.345) == 1235)
    #expect(GameCenterScore.centiseconds(seconds: 0) == 1)
    #expect(GameCenterScore.centiseconds(seconds: -3) == 1)
    #expect(GameCenterScore.centiseconds(seconds: .infinity) == 8_640_000)
    #expect(GameCenterScore.centiseconds(seconds: 100_000) == 8_640_000)
}
