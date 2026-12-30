import Foundation
import SwiftSignalKit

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

    private init() {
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

    func update(_ change: WinterSettings.Change) {
        precondition(Thread.isMainThread)
        let reading = self.pendingChanges != nil
        // Even a command equal to the old value can differ from the pending read.
        self.pendingChanges?.append(change)
        guard var value = self.current else { return }
        value.apply(change)
        guard value != self.current else { return }
        self.publish(value, persist: !reading)
    }

    private func publish(_ value: WinterSettings, persist: Bool) {
        self.current = value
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
        self.enqueueDelivery { self.values.set(value) }
    }
}
