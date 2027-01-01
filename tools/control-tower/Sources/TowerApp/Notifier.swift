import Foundation
import TowerCore
import UserNotifications

/// Sessions that were on the previous board with my_turn false and are my_turn now.
/// The first snapshot (`prev == nil`) yields nothing, and a session that appears
/// already waiting is new rather than a transition.
func newlyMyTurn(prev: Board?, next: Board) -> [Session] {
    guard let prev else { return [] }
    let was = Dictionary(sessions(prev).map { ($0.handle, $0.myTurn) }, uniquingKeysWith: { a, _ in a })
    return sessions(next).filter { $0.myTurn && was[$0.handle] == false }
}

/// What a clicked notification asks for, from the `userInfo` it was posted with.
enum NotificationClick: Equatable {
    case session(String)
    case decision(team: String, id: String)
    case failure(Failure)
    case bot(String, BotPage)
}

func notificationClick(_ info: [AnyHashable: Any]) -> NotificationClick? {
    if let team = info["team"] as? String, let id = info["decision"] as? String { return .decision(team: team, id: id) }
    if let title = info["failureTitle"] as? String, let reason = info["failureReason"] as? String {
        return .failure(Failure(title: title, reason: reason))
    }
    if let bot = info["bot"] as? String {
        return (info["report"] as? String).map { .bot(bot, .report($0)) } ?? (info["reason"] as? String).map { .bot(bot, .failure($0)) }
    }
    return (info["handle"] as? String).map(NotificationClick.session)
}

func failureInfo(_ f: Failure) -> [AnyHashable: Any] { ["failureTitle": f.title, "failureReason": f.reason] }

func botInfo(_ id: String, _ notice: BotNotice) -> [AnyHashable: Any] {
    switch notice {
    case .report(let name): ["bot": id, "report": name]
    case .failed(let reason), .stopped(let reason): ["bot": id, "reason": reason]
    }
}

/// `reportTitle`: the report's first line.
func botNotification(_ name: String, _ notice: BotNotice, reportTitle: String?) -> (title: String, body: String) {
    switch notice {
    case .report: ("\(name) · 보고서", reportTitle ?? "")
    case .failed(let reason): ("\(name) · 실행 실패", reason)
    case .stopped(let reason): ("\(name) · 정기 실행 멈춤", "\(botFailureLimit)번 이어서 실패했습니다. \(reason)")
    }
}

/// Posts one notification per my_turn transition; clicking one shows that session (`Tower.show`).
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private let onClick: (String) -> Void
    /// A decision notification's click: its team and decision id (T147).
    private let onDecision: (String, String) -> Void
    /// A failure notification's click: the failure, for the board to show (T164 U35).
    private let onFailure: (Failure) -> Void
    private let onBot: (String, BotPage) -> Void
    /// Under `TOWER_DRY_RUN` a notification is a line in that file (T96).
    private let dryRun: String?
    /// UNUserNotificationCenter throws outside an app bundle (`swift run`), so it stays nil there, and under a dry run.
    let center: UNUserNotificationCenter?

    init(onClick: @escaping (String) -> Void, onDecision: @escaping (String, String) -> Void = { _, _ in },
         onFailure: @escaping (Failure) -> Void = { _ in }, onBot: @escaping (String, BotPage) -> Void = { _, _ in }, dryRun: String? = towerDryRun) {
        self.onClick = onClick
        self.onDecision = onDecision
        self.onFailure = onFailure
        self.onBot = onBot
        self.dryRun = dryRun
        center = dryRun != nil || Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()
        super.init()
        center?.delegate = self
        center?.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func post(_ session: Session, title: String) {
        if let dryRun { return recordDryRun("notify \(title): \(session.lastAssistant)", to: dryRun) }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = session.lastAssistant
        content.sound = .default
        content.userInfo = ["handle": session.handle]
        center?.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// A decision now waiting for the user (T147); clicking it opens the team's task board on it.
    func post(_ w: WaitingDecision) {
        let title = "\(w.team) · 사용자 결정"
        let body = decisionQuestion(w.decision)
        if let dryRun { return recordDryRun("notify \(title): \(body) [\(w.decision.id)]", to: dryRun) }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["team": w.team, "decision": w.decision.id]
        center?.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// A failure with no board window to show it; a click opens the board on it, whole (the banner cuts it).
    func post(_ failure: Failure) {
        if let dryRun { return recordDryRun("notify \(failure.title): \(failure.reason)", to: dryRun) }
        let content = UNMutableNotificationContent()
        content.title = failure.title
        content.body = failure.reason
        content.userInfo = failureInfo(failure)
        center?.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// A click opens the bot's report, or why it failed.
    func post(_ id: String, name: String, _ notice: BotNotice, reportTitle: String?) {
        let (title, body) = botNotification(name, notice, reportTitle: reportTitle)
        if let dryRun { return recordDryRun("notify \(title): \(body)", to: dryRun) }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = botInfo(id, notice)
        center?.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let click = notificationClick(response.notification.request.content.userInfo) else { return }
        await MainActor.run {
            switch click {
            case .session(let handle): onClick(handle)
            case .decision(let team, let id): onDecision(team, id)
            case .failure(let f): onFailure(f)
            case .bot(let id, let page): onBot(id, page)
            }
        }
    }

    /// Show the banner even while the board window is frontmost.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions { [.banner, .sound] }
}
