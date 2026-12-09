import Foundation

public enum JerkgramImportEventDisposition: Equatable {
    case new
    case duplicate
    case conflict
}

public struct JerkgramImportAccountPreview: Equatable {
    public let accountPeerId: Int64
    public let newCount: Int
    public let duplicateCount: Int
    public let conflictCount: Int
    public let uncompressedBytes: Int64
}

public struct JerkgramImportPreview: Equatable {
    public let accounts: [JerkgramImportAccountPreview]
    public let settingsWillChange: Bool
}

public protocol JerkgramSettingsSnapshotStore: AnyObject {
    func snapshot(accountPeerId: Int64) throws -> JerkgramSettingsSnapshot
    func replace(_ snapshot: JerkgramSettingsSnapshot) throws
}

public protocol JerkgramRetentionConfigurationStore: AnyObject {
    func configuration(accountPeerId: Int64) throws -> JerkgramRetentionConfiguration
    func replace(_ configuration: JerkgramRetentionConfiguration) throws
}

public enum JerkgramArchiveTransactionError: Error {
    case rollbackIncomplete
}

public enum JerkgramArchiveTransaction {
    public static func classify(
        incoming: JerkgramCanonicalEvent,
        existingById: [JerkgramEventId: JerkgramCanonicalEvent]
    ) -> JerkgramImportEventDisposition {
        guard let existing = existingById[incoming.eventId] else { return .new }
        return existing == incoming ? .duplicate : .conflict
    }

    // Native canonical replacement may normalize sequence/event-id order.
    // Compare actual identities, not incidental enumeration order, before
    // deciding a rollback belongs to this transaction. Duplicate identities
    // are not equivalent to any well-formed archive.
    private static func sameEvents(_ lhs: [JerkgramCanonicalEvent], _ rhs: [JerkgramCanonicalEvent]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var expected: [JerkgramEventId: JerkgramCanonicalEvent] = [:]
        for event in lhs {
            guard expected.updateValue(event, forKey: event.eventId) == nil else { return false }
        }
        for event in rhs {
            guard expected.removeValue(forKey: event.eventId) == event else { return false }
        }
        return expected.isEmpty
    }

    public static func apply(
        selectedAccountPeerIds: Set<Int64>,
        availableAccountPeerIds: Set<Int64>,
        incomingEvents: [Int64: [JerkgramCanonicalEvent]],
        incomingSettings: [Int64: JerkgramSettingsSnapshot],
        confirmSettingsChanges: Bool,
        eventStore: JerkgramEventStore,
        settingsStore: JerkgramSettingsSnapshotStore,
        incomingRetention: [Int64: JerkgramRetentionConfiguration] = [:],
        retentionStore: JerkgramRetentionConfigurationStore? = nil
    ) throws {
        let operation = {
            try self.applyUnlocked(
                selectedAccountPeerIds: selectedAccountPeerIds,
                availableAccountPeerIds: availableAccountPeerIds,
                incomingEvents: incomingEvents,
                incomingSettings: incomingSettings,
                confirmSettingsChanges: confirmSettingsChanges,
                eventStore: eventStore,
                settingsStore: settingsStore,
                incomingRetention: incomingRetention,
                retentionStore: retentionStore
            )
        }
        if let store = eventStore as? JerkgramJSONLEventStore {
            try store.withExclusiveAccess(operation)
        } else {
            try operation()
        }
    }

    private static func applyUnlocked(
        selectedAccountPeerIds: Set<Int64>,
        availableAccountPeerIds: Set<Int64>,
        incomingEvents: [Int64: [JerkgramCanonicalEvent]],
        incomingSettings: [Int64: JerkgramSettingsSnapshot],
        confirmSettingsChanges: Bool,
        eventStore: JerkgramEventStore,
        settingsStore: JerkgramSettingsSnapshotStore,
        incomingRetention: [Int64: JerkgramRetentionConfiguration] = [:],
        retentionStore: JerkgramRetentionConfigurationStore? = nil
    ) throws {
        guard selectedAccountPeerIds.isSubset(of: availableAccountPeerIds) else {
            let missing = selectedAccountPeerIds.subtracting(availableAccountPeerIds).sorted().first!
            throw JerkgramArchiveValidationError.unavailableAccount(missing)
        }
        if !incomingSettings.keys.filter(selectedAccountPeerIds.contains).isEmpty && !confirmSettingsChanges {
            throw JerkgramArchiveValidationError.settingsConfirmationRequired
        }

        struct Prepared {
            let account: Int64
            let originalEvents: [JerkgramCanonicalEvent]
            let mergedEvents: [JerkgramCanonicalEvent]
            let originalSettings: JerkgramSettingsSnapshot?
            let settings: JerkgramSettingsSnapshot?
            let originalRetention: JerkgramRetentionConfiguration?
            let retention: JerkgramRetentionConfiguration?
        }
        var prepared: [Prepared] = []
        // Preflight every selected owner and duplicate before any store mutation.
        // Never trap on a duplicate identity in an older/corrupt local archive.
        for accountPeerId in selectedAccountPeerIds.sorted() {
            let original = try eventStore.events(accountPeerId: accountPeerId, chatPeerId: nil)
            var byId: [JerkgramEventId: JerkgramCanonicalEvent] = [:]
            for event in original {
                guard event.accountPeerId == accountPeerId else {
                    throw JerkgramArchiveValidationError.unavailableAccount(event.accountPeerId)
                }
                guard byId.updateValue(event, forKey: event.eventId) == nil else {
                    throw JerkgramArchiveValidationError.conflictsPresent(1)
                }
            }
            var merged = original
            var conflicts = 0
            for event in incomingEvents[accountPeerId] ?? [] {
                guard event.accountPeerId == accountPeerId else {
                    throw JerkgramArchiveValidationError.unavailableAccount(event.accountPeerId)
                }
                switch classify(incoming: event, existingById: byId) {
                case .new:
                    merged.append(event)
                    byId[event.eventId] = event
                case .duplicate:
                    break
                case .conflict:
                    conflicts += 1
                }
            }
            guard conflicts == 0 else { throw JerkgramArchiveValidationError.conflictsPresent(conflicts) }
            // Local chat folders have their own authorized Postbox phase in
            // the archive flow, not this UserDefaults snapshot transaction.
            var settings = incomingSettings[accountPeerId]
            settings?.localChatFolders = nil
            settings?.localAppearance = nil
            settings?.localSavedTags = nil
            if let settings, settings.accountPeerId != accountPeerId {
                throw JerkgramArchiveValidationError.unavailableAccount(settings.accountPeerId)
            }
            let retention = incomingRetention[accountPeerId]
            if let retention, retention.accountPeerId != accountPeerId {
                throw JerkgramArchiveValidationError.unavailableAccount(retention.accountPeerId)
            }
            if retention != nil && retentionStore == nil {
                throw JerkgramArchiveValidationError.missingPayload("retention-store")
            }
            let originalSettings = try settings.map { _ in try settingsStore.snapshot(accountPeerId: accountPeerId) }
            let mergedSettings: JerkgramSettingsSnapshot?
            if let originalSettings, let settings {
                mergedSettings = try originalSettings.mergingPortableValues(from: settings)
            } else { mergedSettings = nil }
            prepared.append(Prepared(account: accountPeerId, originalEvents: original, mergedEvents: merged,
                originalSettings: originalSettings, settings: mergedSettings,
                originalRetention: try retention.flatMap { _ in try retentionStore?.configuration(accountPeerId: accountPeerId) }, retention: retention))
        }

        // Record attempted owners independently. A failed preflight never
        // rewrites existing history. A commit error is only rolled back where
        // the current value can still be attributed to our attempted change.
        var eventsAttempted = Set<Int64>()
        var settingsAttempted = Set<Int64>()
        var retentionAttempted = Set<Int64>()
        do {
            for entry in prepared {
                if !sameEvents(entry.mergedEvents, entry.originalEvents) {
                    eventsAttempted.insert(entry.account)
                    try eventStore.replaceAtomically(accountPeerId: entry.account, events: entry.mergedEvents)
                }
                if let settings = entry.settings, settings != entry.originalSettings {
                    settingsAttempted.insert(entry.account)
                    try settingsStore.replace(settings)
                }
                if let retention = entry.retention, let retentionStore, retention != entry.originalRetention {
                    retentionAttempted.insert(entry.account)
                    try retentionStore.replace(retention)
                }
            }
        } catch {
            var rollbackFailed = false
            for entry in prepared.reversed() {
                if retentionAttempted.contains(entry.account), let original = entry.originalRetention, let retentionStore {
                    do {
                        let current = try retentionStore.configuration(accountPeerId: entry.account)
                        if current != original {
                            if current == entry.retention { try retentionStore.replace(original) }
                            else { rollbackFailed = true }
                        }
                    } catch { rollbackFailed = true }
                }
                if settingsAttempted.contains(entry.account), let original = entry.originalSettings {
                    do {
                        let current = try settingsStore.snapshot(accountPeerId: entry.account)
                        if current != original {
                            if current == entry.settings { try settingsStore.replace(original) }
                            else { rollbackFailed = true }
                        }
                    } catch { rollbackFailed = true }
                }
                if eventsAttempted.contains(entry.account) {
                    do {
                        let current = try eventStore.events(accountPeerId: entry.account, chatPeerId: nil)
                        if !sameEvents(current, entry.originalEvents) {
                            if sameEvents(current, entry.mergedEvents) { try eventStore.replaceAtomically(accountPeerId: entry.account, events: entry.originalEvents) }
                            else { rollbackFailed = true }
                        }
                    } catch { rollbackFailed = true }
                }
            }
            if rollbackFailed { throw JerkgramArchiveTransactionError.rollbackIncomplete }
            throw error
        }
    }
}
