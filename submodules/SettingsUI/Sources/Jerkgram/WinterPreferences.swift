import Foundation
import SwiftSignalKit
#if canImport(TelegramCore)
import TelegramCore
#endif

/// The only writer of the installation's Winter settings. Commands are ordered on main.
public final class WinterPreferences {
    public static let shared = WinterPreferences()
    var snapshot: WinterSettings { current ?? WinterSettings() }

    private let io = WinterSettings.persistence
    // Confined to io. Each read precedes all writes derived from it, even
    // when restore invalidates the main-queue completion during bootstrap.
    private var originalToArchive: Any?
    private let values = ValuePromise<WinterSettings>(ignoreRepeated: true)
    private var current: WinterSettings?
#if canImport(TelegramCore)
    private var profileObservation: JerkgramSettingsProfile.Observation?

    private static func sharedOwner(in defaults: UserDefaults, prefix: String) -> String? {
        guard let value = defaults.object(forKey: prefix + "winter.owner") as? String,
              WinterSettings.validOwnerValue(value) else { return nil }
        return value
    }
#endif
    private var readGeneration: UInt64 = 0
    // While reading (including bootstrap), the base is unknown. Keep intent, not a stale snapshot.
    private var pendingChanges: [WinterSettings.Change]?

    // ValuePromise synchronously replays on subscription and fans out on set.
    // Order both operations on main. Keep the current item until the entire
    // callback walk returns, so nested operations only append to this FIFO.
    private var deliveries: [() -> Void] = []

    private func enqueueDelivery(_ action: @escaping () -> Void) {
        self.deliveries.append(action)
        guard self.deliveries.count == 1 else { return }
        var index = 0
        while index < self.deliveries.count {
            let next = self.deliveries[index]
            index += 1
            next()
        }
        self.deliveries.removeAll()
    }

    public var ambientChanges: Signal<WinterSettings, NoError> {
        return changes |> map { $0.ambient } |> distinctUntilChanged
    }

    public var changes: Signal<WinterSettings, NoError> {
        return Signal { subscriber in
            let subscription = MetaDisposable()
            Queue.mainQueue().async {
                self.enqueueDelivery {
                    subscription.set(self.values.get().start(next: subscriber.putNext))
                }
            }
            return subscription
        }
    }

    /// The signed preferences id distinguishes test accounts. Their real peer
    /// ids remain unchanged for artwork eligibility and personal exceptions.
    public func changes(profileId: Int64) -> Signal<WinterSettings, NoError> {
        guard profileId <= 0 else { return self.changes }
        return self.changes |> map { settings -> WinterSettings in
            var personal = settings
            personal.sharedOwner = nil
            return personal
        } |> distinctUntilChanged
    }

    private init() {
#if canImport(TelegramCore)
        self.profileObservation = JerkgramSettingsProfile.observe(.winter) { [weak self] in
            guard let self, let current = self.current else { return }
            self.publish(current, persist: false)
        }
#endif
        self.refresh()
    }

    func refresh() {
        precondition(Thread.isMainThread)
        self.readGeneration &+= 1
        let generation = self.readGeneration
        if self.pendingChanges == nil {
            self.pendingChanges = []
        }
        self.io.async {
            let loaded = WinterSettings.load(from: .standard)
            self.originalToArchive = loaded.original
            let base = loaded.value
            DispatchQueue.main.async {
                guard self.readGeneration == generation, let changes = self.pendingChanges else { return }
                self.pendingChanges = nil
                var merged = base
                for change in changes {
                    merged.apply(change)
                }
                self.publish(merged, persist: merged != base)
            }
        }
    }

    func update(_ change: WinterSettings.Change, profileId: Int64? = nil) {
        precondition(Thread.isMainThread)
#if canImport(TelegramCore)
        // Resolve the destination before queuing personal changes. A pending
        // bootstrap or import must never replay a shared edit into a local record.
        if case let .ownerChoice(_, own, choice) = change, own > 0,
           let prefix = JerkgramSettingsProfile.sharedPrefix(accountId: profileId ?? own) {
            if let choice, !WinterSettings.Decoration.catalog(WinterSettings.rawUser(own)).contains(choice) { return }
            let defaults = UserDefaults.standard
            let value = choice?.rawValue ?? "off"
            guard let previous = Self.sharedOwner(in: defaults, prefix: prefix), value != previous else { return }
            defaults.set(value, forKey: prefix + "winter.owner")
            guard JerkgramSettingsProfile.sharedPrefix(accountId: own) == prefix,
                  Self.sharedOwner(in: defaults, prefix: prefix) == value else { return }
            JerkgramSettingsProfile.didChange(defaults: defaults, group: .winter)
            return
        }
#endif
        let reading = self.pendingChanges != nil
        // Even a command equal to the old value can differ from the pending read.
        self.pendingChanges?.append(change)
        guard var value = self.current else { return }
        value.apply(change)
        guard value != self.current else { return }
        self.publish(value, persist: !reading)
    }

    private func publish(_ value: WinterSettings, persist: Bool) {
#if canImport(TelegramCore)
        var snapshot = value
        let defaults = UserDefaults.standard
        snapshot.sharedOwner = JerkgramSettingsProfile.activePrefix(defaults: defaults).map { prefix in
            Self.sharedOwner(in: defaults, prefix: prefix) ?? "off"
        }
#else
        let snapshot = value
#endif
        self.current = snapshot
        if persist {
            // Queue before notification so a reentrant command cannot be persisted out of order.
            self.io.async {
                do {
                    let encoded = try JSONEncoder().encode(value)
                    let defaults = UserDefaults.standard
                    if let original = self.originalToArchive {
                        // Never merge recovery copies into live settings, even after reset.
                        let archive = WinterSettings.key + ".recovery"
                        var records = defaults.array(forKey: archive) ?? defaults.object(forKey: archive).map { [$0] } ?? []
                        if let data = original as? Data {
                            if !records.contains(where: { ($0 as? Data) == data }) { records.append(data) }
                        } else {
                            records.append(original)
                        }
                        defaults.set(records, forKey: archive)
                        self.originalToArchive = nil
                    }
                    defaults.set(encoded, forKey: WinterSettings.key)
                } catch {
                    assertionFailure("Winter settings encoding failed")
                }
            }
        }
        self.enqueueDelivery { [snapshot] in self.values.set(snapshot) }
    }
}
