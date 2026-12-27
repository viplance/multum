import Foundation
import OSLog
import CoreGraphics

final class VisibleReactionTracker {
    var messageIDs: Set<UUID> = []

    func update(visible: Bool, ids: Set<UUID>) {
        if visible {
            messageIDs.formUnion(ids)
        } else {
            messageIDs.subtract(ids)
        }
    }

    func removeAll() {
        messageIDs.removeAll()
    }
}

final class ScrollPerfTracer {
    static let logger = Logger(subsystem: "enotix.MultumChat", category: "ScrollTrace")
    static let signposter = OSSignposter(logger: logger)
    var scrollStartTime: CFAbsoluteTime = 0
    var activeSignpost: OSSignpostIntervalState?
    var bodyEvalCount = 0
    var rowEvalCount = 0
    var visibleIDChanges = 0
    var visibilityChanges = 0
    var nearBottomChanges = 0
    var nearTopChanges = 0
    var heightChanges = 0
    var maxHeightDelta: CGFloat = 0
    var lastHeightLogTime: CFAbsoluteTime = 0
    var isScrolling = false
    var visibleMessageGroupID: UUID?
    var isRestoringOlderHistoryAnchor = false
    var pendingPrependAnchorID: UUID?
    var pendingPrependOldHeight: CGFloat = 0
    var lastKnownContentHeight: CGFloat = 0
    var cachedMessageCount = 0
    var hasPendingRebuild = false
    private var hitchTimer: Timer?
    private var lastTickTime: CFAbsoluteTime = 0
    var hitchCount = 0
    var maxHitchMs: Double = 0

    func beginScroll(phase: String, groupCount: Int) {
        guard !isScrolling else { return }
        isScrolling = true
        scrollStartTime = CFAbsoluteTimeGetCurrent()
        lastTickTime = scrollStartTime
        resetCounters()
        activeSignpost = Self.signposter.beginInterval("ChatScroll")
        Self.logger.warning("scrollStart phase=\(phase, privacy: .public) groups=\(groupCount)")
        hitchTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self, self.isScrolling else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let gapMs = (now - self.lastTickTime) * 1000.0
            self.lastTickTime = now
            if gapMs > 28.0 {
                self.hitchCount += 1
                if gapMs > self.maxHitchMs { self.maxHitchMs = gapMs }
                Self.logger.warning("hitch gapMs=\(String(format: "%.1f", gapMs), privacy: .public) rows=\(self.rowEvalCount) vis=\(self.visibilityChanges) pendingRebuild=\(self.hasPendingRebuild)")
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hitchTimer = timer
    }

    func endScroll() {
        guard isScrolling else { return }
        hitchTimer?.invalidate()
        hitchTimer = nil
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - scrollStartTime) * 1000
        if let state = activeSignpost {
            Self.signposter.endInterval("ChatScroll", state)
            activeSignpost = nil
        }
        Self.logger.warning(
            "scrollEnd ms=\(Int(elapsedMs)) bodyEvals=\(self.bodyEvalCount) rowEvals=\(self.rowEvalCount) visibleIDChanges=\(self.visibleIDChanges) visibilityChanges=\(self.visibilityChanges) heightChanges=\(self.heightChanges) maxHeightDelta=\(Int(self.maxHeightDelta)) hitches=\(self.hitchCount) maxHitchMs=\(String(format: "%.1f", self.maxHitchMs), privacy: .public) nearBottomChg=\(self.nearBottomChanges) nearTopChg=\(self.nearTopChanges)"
        )
        isScrolling = false
        resetCounters()
    }

    func resetCounters() {
        bodyEvalCount = 0
        rowEvalCount = 0
        visibleIDChanges = 0
        visibilityChanges = 0
        nearBottomChanges = 0
        nearTopChanges = 0
        heightChanges = 0
        maxHeightDelta = 0
        hitchCount = 0
        maxHitchMs = 0
    }
}
