import Foundation

/// A chart section, its tooltip and both VoiceOver and visual legends must agree.
/// Round down to tenths, preserving the native less-than indication for tiny shares.
enum StorageUsagePresentation {
    // A corrupt counter must not make a category negative or trap while the UI sums it.
    static func addBytes(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = max(0, lhs).addingReportingOverflow(max(0, rhs))
        return overflow ? .max : sum
    }

    // Rendering filters hidden messages and limits each category to its top 1000.
    // Selecting every visible row must not widen a clear to unlisted resources.
    static func coversCategory<ID: Hashable>(visible: Set<ID>, selected: Set<ID>, sizes: [ID: Int64], total: Int64) -> Bool {
        guard total > 0, visible.count == sizes.count, visible.isSubset(of: selected) else { return false }
        var remaining = total
        for id in visible {
            guard let size = sizes[id], size > 0, size <= remaining else { return false }
            remaining -= size
        }
        return remaining == 0
    }

    static func percentage(_ share: Double, decimalSeparator: String) -> String {
        let value = percentageNumber(share, decimalSeparator: decimalSeparator)
        return value.isEmpty ? "" : value + "%"
    }

    // The native usage description already supplies its own percent sign.
    static func percentageNumber(_ share: Double, decimalSeparator: String) -> String {
        guard share.isFinite, share > 0 else { return "" }
        let tenths = Int(min(1.0, share) * 1000.0)
        if tenths == 0 { return "<0\(decimalSeparator)1" }
        if tenths % 10 == 0 { return "\(tenths / 10)" }
        return "\(tenths / 10)\(decimalSeparator)\(tenths % 10)"
    }

    enum LegendLayout: Equatable {
        case inline
        case detailsBelow
        case separateLines
    }

    static func legendLayout(width: CGFloat, fraction: CGFloat, size: CGFloat) -> LegendLayout {
        let detailWidth = fraction + (fraction > 0 ? 4.0 : 0.0) + size
        if detailWidth > width { return .separateLines }
        return width - detailWidth - 4.0 < 96.0 ? .detailsBelow : .inline
    }

    /// A data chart without particles only needs a display link during a transition.
    /// A visible particle chart also observes power and motion while animation is paused.
    enum ChartActivity {
        case idle
        case paused
        case animating
    }

    static func chartActivity(visible: Bool, allowsAnimation: Bool, hasParticles: Bool, transitioning: Bool) -> ChartActivity {
        guard visible else { return .idle }
        guard allowsAnimation else { return hasParticles ? .paused : .idle }
        return hasParticles || transitioning ? .animating : .idle
    }

    static func progress(_ value: Float) -> Float {
        return value.isFinite ? min(1.0, max(0.0, value)) : 0.0
    }
}

/// Category, transport and overall totals preserve the same direction.
struct StorageTrafficBytes: Equatable {
    private(set) var incoming: Int64
    private(set) var outgoing: Int64

    init(incoming: Int64 = 0, outgoing: Int64 = 0) {
        self.incoming = max(0, incoming)
        self.outgoing = max(0, outgoing)
    }

    mutating func add(_ other: StorageTrafficBytes) {
        self.incoming = StorageUsagePresentation.addBytes(self.incoming, other.incoming)
        self.outgoing = StorageUsagePresentation.addBytes(self.outgoing, other.outgoing)
    }

    var total: Int64 {
        return StorageUsagePresentation.addBytes(self.incoming, self.outgoing)
    }
}

/// The engine applies individual message exceptions on top of category selection.
/// Keep the same accounting for the action, legend and pie, even when every
/// category is unchecked and the user explicitly selects a single file.
struct StorageSelectionBytes<Key: Hashable> {
    private var sizes: [Key: Int64] = [:]

    mutating func include(_ key: Key, bytes: Int64) {
        guard bytes > 0 else { return }
        self.sizes[key] = StorageUsagePresentation.addBytes(self.sizes[key, default: 0], bytes)
    }

    mutating func reset(_ key: Key) {
        self.sizes[key] = nil
    }

    mutating func exclude(_ key: Key, bytes: Int64) {
        guard bytes > 0, let available = self.sizes[key] else { return }
        self.sizes[key] = max(0, available - bytes)
    }

    var total: Int64 {
        return self.sizes.values.reduce(0, StorageUsagePresentation.addBytes)
    }

    subscript(key: Key) -> Int64 {
        return self.sizes[key, default: 0]
    }
}

/// Immutable UI snapshots share one ID-to-slot map for a loaded result.
/// Toggling one of 4,000 rows copies at most 63 words. Separate reloads
/// intentionally invalidate the grid's accessibility cache.
struct StorageMessageSelection<ID: Hashable>: Hashable {
    private final class Slots {
        let offsets: [ID: Int]
        init<IDs: Collection>(_ ids: IDs) where IDs.Element == ID {
            var offsets: [ID: Int] = [:]
            offsets.reserveCapacity(ids.count)
            for id in ids where offsets[id] == nil { offsets[id] = offsets.count }
            self.offsets = offsets
        }
    }

    private let slots: Slots
    private var words: [UInt64]
    private var count = 0

    init<IDs: Collection>(_ ids: IDs) where IDs.Element == ID {
        self.slots = Slots(ids)
        self.words = Array(repeating: 0, count: (self.slots.offsets.count + 63) / 64)
    }

    var isEmpty: Bool { self.count == 0 }

    func contains(_ id: ID) -> Bool {
        guard let slot = self.slots.offsets[id] else { return false }
        return self.words[slot / 64] & (UInt64(1) << (slot % 64)) != 0
    }

    mutating func set(_ id: ID, selected: Bool) {
        guard let slot = self.slots.offsets[id] else { return }
        let bit = UInt64(1) << (slot % 64)
        if (self.words[slot / 64] & bit != 0) != selected {
            self.words[slot / 64] ^= bit
            self.count += selected ? 1 : -1
        }
    }

    mutating func clear() {
        self.words = Array(repeating: 0, count: self.words.count)
        self.count = 0
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        return lhs.slots === rhs.slots && lhs.words == rhs.words
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self.slots))
        hasher.combine(self.words)
    }
}

/// A full checkmark is presentation. Only an explicit category command
/// may authorize a sweep of resources that arrive after the stats snapshot.
struct StorageCategorySelection<Key: Hashable, ID: Hashable> {
    let rows: [Key: [ID: Int64]]
    private let totals: [Key: Int64]
    private let complete: Set<Key>
    private var inconsistent = Set<Key>()
    private var counts: [Key: Int] = [:]
    private(set) var authorized: Set<Key>
    private(set) var checked: Set<Key>
    private(set) var bytes = StorageSelectionBytes<Key>()

    init(totals: [Key: Int64], rows: [Key: [ID: Int64]], complete: Set<Key>) {
        self.rows = rows
        self.totals = totals
        self.complete = complete
        self.authorized = Set(totals.keys)
        self.checked = self.authorized
        for (key, size) in totals {
            self.bytes.include(key, bytes: size)
        }
        for (key, sizes) in rows {
            self.counts[key] = sizes.count
            var remaining = totals[key, default: 0]
            for size in sizes.values {
                guard size > 0, size <= remaining else {
                    self.inconsistent.insert(key)
                    break
                }
                remaining -= size
            }
        }
    }

    mutating func toggle(_ categories: Set<Key>, selected: inout StorageMessageSelection<ID>) {
        let selecting = !categories.isSubset(of: self.checked)
        for key in categories {
            if selecting {
                self.authorized.insert(key)
            } else {
                self.authorized.remove(key)
            }
            if let ids = self.rows[key]?.keys {
                for id in ids { selected.set(id, selected: selecting) }
            }
        }
        // A message can appear on several panels. Reconcile the other
        // panels too when a category command changes multiple IDs.
        self.checked = self.authorized
        self.bytes = StorageSelectionBytes()
        for (key, total) in self.totals {
            if let sizes = self.rows[key] {
                self.recount(key, sizes: sizes, selected: selected)
            } else if self.authorized.contains(key) {
                self.bytes.include(key, bytes: total)
            }
        }
    }

    private mutating func recount(_ key: Key, sizes: [ID: Int64], selected: StorageMessageSelection<ID>) {
        let sweeping = self.authorized.contains(key)
        self.bytes.reset(key)
        if sweeping { self.bytes.include(key, bytes: self.totals[key, default: 0]) }
        var count = 0
        for (id, size) in sizes {
            if selected.contains(id) {
                count += 1
                if !sweeping { self.bytes.include(key, bytes: size) }
            } else if sweeping {
                self.bytes.exclude(key, bytes: size)
            }
        }
        self.counts[key] = count
        self.updateCheck(key, count: count, visible: sizes.count)
    }

    private mutating func updateCheck(_ key: Key, count: Int, visible: Int) {
        if count == 0 && visible != 0 {
            self.authorized.remove(key)
            self.bytes.reset(key)
        }
        if self.authorized.contains(key) || (count == visible && self.complete.contains(key)) {
            self.checked.insert(key)
        } else {
            self.checked.remove(key)
        }
    }

    // The caller has just toggled exactly this ID in the immutable UI snapshot.
    mutating func changed(_ id: ID, selected: StorageMessageSelection<ID>) {
        let adding = selected.contains(id)
        for (key, sizes) in self.rows {
            guard let size = sizes[id] else { continue }
            if self.inconsistent.contains(key) {
                self.recount(key, sizes: sizes, selected: selected)
                continue
            }
            self.counts[key, default: 0] += adding ? 1 : -1
            if adding {
                self.bytes.include(key, bytes: size)
            } else {
                self.bytes.exclude(key, bytes: size)
            }
            self.updateCheck(key, count: self.counts[key, default: 0], visible: sizes.count)
        }
    }

    func exceptions(selected: StorageMessageSelection<ID>) -> (include: Set<ID>, exclude: Set<ID>) {
        var include = Set<ID>()
        var exclude = Set<ID>()
        for (key, sizes) in self.rows {
            if self.authorized.contains(key) {
                for id in sizes.keys where !selected.contains(id) { exclude.insert(id) }
            } else {
                for id in sizes.keys where selected.contains(id) { include.insert(id) }
            }
        }
        return (include, exclude)
    }
}

/// "Other" is a presentation group, never another storage category. Sum
/// the selected bytes before dividing, so the legend and the tooltip use
/// the same numerator even for partial selection. Unselected rows still
/// show their available size. An empty selection uses Telegram's overview.
struct StorageCategoryGroup {
    private(set) var available: Int64 = 0
    private(set) var selected: Int64 = 0

    mutating func add(bytes: Int64, selected: Bool) {
        self.add(bytes: bytes, selectedBytes: selected ? bytes : 0)
    }

    mutating func add(bytes: Int64, selectedBytes: Int64) {
        self.available = StorageUsagePresentation.addBytes(self.available, bytes)
        self.selected = StorageUsagePresentation.addBytes(self.selected, selectedBytes)
    }

    func display(overview: Bool, chartBytes: Int64) -> (bytes: Int64, fraction: Double) {
        let contribution = overview ? self.available : self.selected
        let fraction = chartBytes > 0 ? min(1.0, Double(contribution) / Double(chartBytes)) : 0.0
        return (contribution > 0 ? contribution : self.available, fraction)
    }
}

/// Main-queue lifetime of one confirmed action, including its stats refresh.
/// Engine progress may restart between stages. Only publish visible advances.
final class StorageClearProgress {
    private(set) var percent = 0
    private var refreshing = false

    static func visiblePercent(_ value: Float) -> Int {
        return min(99, Int(StorageUsagePresentation.progress(value) * 100))
    }

    func receive(_ value: Float) -> Bool {
        return self.advance(to: Self.visiblePercent(value))
    }

    func advance(to next: Int) -> Bool {
        guard !self.refreshing, next < 100 else { return false }
        guard next > self.percent else { return false }
        self.percent = next
        return true
    }

    func finishEngineWork() -> Bool {
        guard !self.refreshing else { return false }
        self.refreshing = true
        self.percent = 100
        return true
    }

    // The engine reports completion, not a byte receipt. New downloads and
    // evictions can move aggregate stats in either direction during the clear.
    static func notice(russian: Bool, statsUpdated: Bool) -> String {
        if statsUpdated {
            return russian ? "Обработка запроса очистки завершена. Статистика обновлена." : "Clear request finished. Storage statistics updated."
        }
        return russian ? "Обработка запроса очистки завершена. Не удалось обновить статистику." : "Clear request finished. Storage statistics unavailable."
    }
}
