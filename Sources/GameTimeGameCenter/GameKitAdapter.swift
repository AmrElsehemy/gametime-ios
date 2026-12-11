#if os(iOS)
@preconcurrency import GameKit
import Observation
import UIKit

/// The real `GameCenterBackend`, backed by the local player.
public struct GameKitBackend: GameCenterBackend {
    public init() {}

    public var isAuthenticated: Bool {
        get async { GKLocalPlayer.local.isAuthenticated }
    }

    public func submitScore(_ value: Int, context: Int, leaderboardID: String) async throws {
        let player = GKLocalPlayer.local
        guard player.isAuthenticated else { throw GameCenterError.notAuthenticated }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            GKLeaderboard.submitScore(value, context: context, player: player, leaderboardIDs: [leaderboardID]) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    public func reportCompleted(achievementIDs: [String]) async throws {
        let achievements = achievementIDs.map { id in
            let achievement = GKAchievement(identifier: id)
            achievement.percentComplete = 100
            achievement.showsCompletionBanner = true
            return achievement
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            GKAchievement.report(achievements) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    public func loadCompletedAchievementIDs() async throws -> Set<String> {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Set<String>, any Error>) in
            GKAchievement.loadAchievements { achievements, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    let completed = (achievements ?? []).filter { $0.percentComplete >= 100 }.map(\.identifier)
                    continuation.resume(returning: Set(completed))
                }
            }
        }
    }
}

/// Game Center sign-in and Game Center's own screens. Sending scores and achievements is
/// `GameCenterCoordinator`'s job: set `onAuthenticated` to call its `playerDidAuthenticate()`.
@MainActor
@Observable
public final class GameCenterSession {
    public private(set) var isAuthenticated = false
    /// Called each time a player signs in.
    @ObservationIgnored public var onAuthenticated: (() -> Void)?
    /// Called when sign-in fails or is declined, with a reason for diagnostics.
    @ObservationIgnored public var onAuthenticationFailed: ((String) -> Void)?
    /// Where Game Center's access point sits while signed in; nil hides it.
    @ObservationIgnored public var accessPointLocation: GKAccessPoint.Location?

    @ObservationIgnored private var started = false
    @ObservationIgnored private let dismissDelegate = DismissDelegate()

    public init(accessPointLocation: GKAccessPoint.Location? = nil) {
        self.accessPointLocation = accessPointLocation
    }

    /// Starts sign-in. Safe to call more than once. Game Center shows its own sign-in screen when it needs to.
    public func start() {
        guard !started else { return }
        started = true
        GKLocalPlayer.local.authenticateHandler = { [weak self] viewController, error in
            let reason = error.map { String(describing: $0) }
            Task { @MainActor in
                guard let self else { return }
                if let viewController {
                    if let top = Self.topViewController() {
                        top.present(viewController, animated: true)
                    } else {
                        self.onAuthenticationFailed?("no_presenter")
                    }
                    return
                }
                let signedIn = GKLocalPlayer.local.isAuthenticated
                self.isAuthenticated = signedIn
                if let location = self.accessPointLocation {
                    GKAccessPoint.shared.location = location
                    GKAccessPoint.shared.isActive = signedIn
                }
                if signedIn {
                    self.onAuthenticated?()
                } else {
                    self.onAuthenticationFailed?(reason ?? "declined_or_unavailable")
                }
            }
        }
    }

    public func showLeaderboard(_ leaderboardID: String, timeScope: GKLeaderboard.TimeScope = .allTime) {
        present(GKGameCenterViewController(leaderboardID: leaderboardID, playerScope: .global, timeScope: timeScope))
    }

    public func showAchievements() {
        present(GKGameCenterViewController(state: .achievements))
    }

    private func present(_ controller: GKGameCenterViewController) {
        guard isAuthenticated, let top = Self.topViewController() else { return }
        controller.gameCenterDelegate = dismissDelegate
        top.present(controller, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

/// GameKit calls this on the main thread, but its protocol isn't main-actor isolated, so the method is
/// `nonisolated` and hops to the main actor to dismiss the screen.
private final class DismissDelegate: NSObject, GKGameCenterControllerDelegate {
    nonisolated func gameCenterViewControllerDidFinish(_ gameCenterViewController: GKGameCenterViewController) {
        Task { @MainActor in
            gameCenterViewController.dismiss(animated: true)
        }
    }
}
#endif
