import Foundation

#if canImport(ActivityKit)
import ActivityKit
#endif

@MainActor
final class HearLiveActivityController {
    static let shared = HearLiveActivityController()

#if canImport(ActivityKit)
    private var current: Activity<HearLiveActivityAttributes>?
    private var pendingTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var latestState: HearLiveActivityAttributes.ContentState?
    private var latestAutoExpand = false
    private var lastSentAt = Date.distantPast
    private var lastAlertItemID = ""
    private var lastAlertAt = Date.distantPast

    private init() {
        dismissAll()
    }

    /// Clear activity tokens still owned by iOS, including those from a previous process.
    func dismissAll() {
        pendingTask?.cancel()
        pendingTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        latestState = nil
        latestAutoExpand = false
        lastAlertItemID = ""
        current = nil
        let activities = Activity<HearLiveActivityAttributes>.activities
        guard !activities.isEmpty else { return }
        Task.detached {
            for activity in activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    /// Best-effort synchronous cleanup called from `UIApplication.willTerminateNotification`
    /// so swipe-killing the app while recording immediately removes Dynamic Island.
    func dismissAllSynchronously(timeout: TimeInterval = 1.5) {
        pendingTask?.cancel()
        pendingTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        latestState = nil
        latestAutoExpand = false
        lastAlertItemID = ""
        current = nil
        let activities = Activity<HearLiveActivityAttributes>.activities
        guard !activities.isEmpty else { return }
        let sem = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            for activity in activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeout)
    }

    func start(_ state: HearLiveActivityAttributes.ContentState) {
        end(nil)
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        do {
            current = try Activity.request(
                attributes: HearLiveActivityAttributes(conversationTitle: "听见实时翻译"),
                content: content(state), pushType: nil)
            latestState = state
            lastSentAt = Date()
            lastAlertItemID = ""
            startHeartbeat()
        } catch {
            hearLog("灵动岛启动失败：\(error)", .warning)
        }
    }

    func update(_ state: HearLiveActivityAttributes.ContentState, autoExpand: Bool = false) {
        guard let activity = current, activity.activityState != .ended,
              activity.activityState != .dismissed else { return }
        latestState = state
        latestAutoExpand = autoExpand
        let hasRevision = !(state.translationBaseline ?? "").isEmpty
        if hasRevision {
            // 译文修订定稿立即推送，避免 1 秒节流吞掉差异高亮
            pendingTask?.cancel()
            pendingTask = nil
            lastSentAt = Date()
            let alert = makeAlertIfNeeded(for: state, autoExpand: autoExpand)
            Task { [weak self] in
                guard let self, self.current?.id == activity.id else { return }
                await activity.update(self.content(state), alertConfiguration: alert)
            }
            return
        }
        guard pendingTask == nil else { return }
        let delay = max(0, 1 - Date().timeIntervalSince(lastSentAt))
        pendingTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard let self, !Task.isCancelled, self.current?.id == activity.id,
                  let latest = self.latestState else { return }
            self.pendingTask = nil
            self.lastSentAt = Date()
            let alert = self.makeAlertIfNeeded(for: latest, autoExpand: self.latestAutoExpand)
            await activity.update(self.content(latest), alertConfiguration: alert)
        }
    }

    private func makeAlertIfNeeded(for state: HearLiveActivityAttributes.ContentState,
                                   autoExpand: Bool) -> AlertConfiguration? {
        guard autoExpand else { return nil }
        let bodyText = state.translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceText = state.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = bodyText.isEmpty ? sourceText : bodyText
        guard !effective.isEmpty, effective != "…" else { return nil }
        // 仅在「全新的一句话」出现时弹开灵动岛；同一句流式更新或译文修订时静默原地刷新，避免整岛反复抖动重弹
        let sentenceKey = state.itemID ?? "live"
        guard sentenceKey != lastAlertItemID else { return nil }
        guard Date().timeIntervalSince(lastAlertAt) >= 2.5 else { return nil }
        lastAlertItemID = sentenceKey
        lastAlertAt = Date()
        let title = state.speaker ?? "\(state.sourceLanguage) → \(state.targetLanguage)"
        return AlertConfiguration(
            title: LocalizedStringResource(stringLiteral: title),
            body: LocalizedStringResource(stringLiteral: effective),
            sound: .named("hear_silent.wav")
        )
    }

    func end(_ state: HearLiveActivityAttributes.ContentState?) {
        pendingTask?.cancel()
        pendingTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        latestState = nil
        guard let activity = current else { return }
        current = nil
        Task {
            if let state {
                await activity.end(ActivityContent(state: state, staleDate: nil),
                                   dismissalPolicy: .after(Date().addingTimeInterval(5)))
            } else {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    /// 静默保活心跳：每隔 25 秒向灵动岛续期 staleDate（不触发弹窗/震动），
    /// 这样即使 App 被系统静默杀掉未触发 willTerminate，灵动岛也会在 45 秒内自动切为「翻译暂停中」。
    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard let self, !Task.isCancelled,
                      let activity = self.current,
                      activity.activityState != .ended,
                      activity.activityState != .dismissed,
                      let latest = self.latestState,
                      latest.isLive else { return }
                // 若最近 20 秒内刚推送过新内容，则无需重复推送
                guard Date().timeIntervalSince(self.lastSentAt) >= 20 else { continue }
                self.lastSentAt = Date()
                await activity.update(self.content(latest), alertConfiguration: nil)
            }
        }
    }

    private func content(_ state: HearLiveActivityAttributes.ContentState)
        -> ActivityContent<HearLiveActivityAttributes.ContentState> {
        // 45 秒保活窗口（由 25 秒静默心跳续期）；进程意外终止时可快速感知失效
        ActivityContent(state: state, staleDate: Date().addingTimeInterval(45))
    }
#else
    func start(_ state: HearLiveActivityAttributes.ContentState) {}
    func update(_ state: HearLiveActivityAttributes.ContentState, autoExpand: Bool = false) {}
    func end(_ state: HearLiveActivityAttributes.ContentState?) {}
    func dismissAll() {}
    func dismissAllSynchronously(timeout: TimeInterval = 1.5) {}
#endif
}
