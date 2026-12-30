import Foundation

enum JerkgramNativeHistoryExpiry {
    case unchanged
    case removeRetainedRow
    case replaceAttribute(JerkgramMessageAttribute?)
}

/// Called with a verified finite policy; undated and mixed legacy edit
/// arrays are preserved. The live message body is never an expiry target.
func jerkgramNativeHistoryExpiry(_ attribute: JerkgramMessageAttribute,
                                duration: JerkgramHistoryDuration, nowMs: Int64, currentText: String? = nil,
                                currentEntities: [MessageTextEntity]? = nil) -> JerkgramNativeHistoryExpiry {
    // A verified, user-requested local conversation is not a passive
    // deletion observation. Only explicit local removal can erase it.
    if attribute.isDeleted && attribute.isLocalHistoryCopy { return .unchanged }
    guard duration != .disabled, let milliseconds = duration.durationMs, nowMs > milliseconds else { return .unchanged }
    let cutoff = nowMs - milliseconds
    let count = attribute.editHistoryTexts.count
    if attribute.isDeleted, let observed = attribute.deletedObservedAtMs, observed > 0, observed < cutoff {
        // A retained row can also own older edit observations. Deleting the
        // row would erase independent unknown or still-live versions.
        let aligned = attribute.editObservedAtMs.count == count
            && attribute.editHistoryDates.count == count && attribute.editHistoryEntities.count == count
            && attribute.editHistorySnapshots.count == count
        let editsExpired = aligned && attribute.editObservedAtMs.allSatisfy { $0 > 0 && $0 < cutoff }
        let originalIsDeletionSnapshot = count == 0 && attribute.originalText == currentText
            && currentEntities.map { $0 == attribute.originalEntities } == true
        let originalExpired = attribute.originalText == nil || originalIsDeletionSnapshot
            || (attribute.originalObservedAtMs.map { $0 > 0 && $0 < cutoff } ?? false)
        if editsExpired && originalExpired { return .removeRetainedRow }
        return .unchanged
    }
    // A legacy entity/snapshot alignment or unknown timestamp must not be
    // guessed. Future capture into a fresh attr carries aligned arrays.
    guard count > 0, attribute.editObservedAtMs.count == count,
          attribute.editHistoryDates.count == count, attribute.editHistoryEntities.count == count,
          attribute.editHistorySnapshots.count == count,
          attribute.editObservedAtMs.allSatisfy({ $0 > 0 }),
          attribute.originalText == nil || (attribute.originalObservedAtMs ?? 0) > 0 else { return .unchanged }
    let kept = (0..<count).filter { attribute.editObservedAtMs[$0] >= cutoff }
    let originalExpired = attribute.originalObservedAtMs.map { $0 > 0 && $0 < cutoff } ?? false
    guard kept.count != count || originalExpired else { return .unchanged }
    if kept.isEmpty && !attribute.isDeleted { return .replaceAttribute(nil) }
    let replacementOriginal = originalExpired ? kept.first.map { attribute.editHistoryTexts[$0] } : attribute.originalText
    let replacementEntities = originalExpired ? (kept.first.map { attribute.editHistorySnapshots[$0].entities } ?? []) : attribute.originalEntities
    let replacementObservation = originalExpired ? kept.first.map { attribute.editObservedAtMs[$0] } : attribute.originalObservedAtMs
    return .replaceAttribute(JerkgramMessageAttribute(
        originalText: replacementOriginal,
        editHistoryTexts: kept.map { attribute.editHistoryTexts[$0] },
        editHistoryDates: kept.map { attribute.editHistoryDates[$0] },
        isDeleted: attribute.isDeleted, deletedAt: attribute.deletedAt,
        originalEntities: replacementEntities,
        editHistoryEntities: kept.map { attribute.editHistoryEntities[$0] },
        editHistorySnapshots: kept.map { attribute.editHistorySnapshots[$0] },
        historyGeneration: attribute.historyGeneration, deletedObservedAtMs: attribute.deletedObservedAtMs,
        originalObservedAtMs: replacementObservation, editObservedAtMs: kept.map { attribute.editObservedAtMs[$0] },
        isLocalHistoryCopy: attribute.isLocalHistoryCopy, localHistoryMedia: attribute.localHistoryMedia,
        localHistoryDigests: attribute.localHistoryDigests, localHistoryOrigin: attribute.localHistoryOrigin,
        localHistoryMediaIntact: attribute.localHistoryMediaIntact
    ))
}
