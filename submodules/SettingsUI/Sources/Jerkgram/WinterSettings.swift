import Foundation

/// Installation-local. An account switch ends a rendering session, not this preference.
public struct WinterSettings: Codable, Equatable {
    public enum Intensity: String, Codable, CaseIterable {
        case low, normal, high

        public var multiplier: Float {
            switch self {
            case .low: return 0.5
            case .normal: return 1
            case .high: return 1.5
            }
        }
    }

    var snow = false
    var flight = false
    // Independent of the legacy own-avatar switch and per-peer assignments.
    public private(set) var decorationsEnabled = true
    var profileDecoration = false
    // A missing choice in the pre-Trio v1 domain remains off.
    public enum Decoration: String, Codable, CaseIterable {
        case chime, frost, pole, cross, wired, kasumi, argent2, pair

        // This is the ordinary catalog, including the pool for "Others / Random".
        public static let allCases: [Decoration] = [.chime, .frost, .pole]
        private static let pixi: Int64 = 550974466
        static func exceptionCatalog(own: Int64, peer: Int64) -> [Decoration] {
            guard WinterSettings.validUser(peer), peer != own else { return [] }
            if WinterSettings.rawUser(own) == pixi { return catalog(pixi) }
            // The recipient's automatic art is not a grant. All other viewers
            // may use the ordinary three or explicitly opt out.
            return allCases
        }
        public static func automatic(_ user: Int64) -> [Decoration] {
            switch user {
            case pixi: return [.cross, .wired]
            case 509394369: return [.kasumi]
            case 8709195199: return [.argent2]
            default: return []
            }
        }
        static func catalog(_ user: Int64) -> [Decoration] {
            let visit = automatic(user)
            return allCases + (visit.count == 2 ? [.cross, .wired, .kasumi, .argent2, .pair] : visit)
        }
        public var resourcePrefix: String {
            if Self.allCases.contains(self) { return "JGTrio1-" + rawValue + "-" }
            return "JGEx1-" + (self == .pair ? "cross" : rawValue) + "-"
        }
    }
    public private(set) var decoration: Decoration? = nil
    private var ownerChoices: [String: String] = [:]
    // A render snapshot can carry an installation-wide choice. The v1 document
    // and personal transfers must never contain it.
    var sharedOwner: String?
    private enum CodingKeys: String, CodingKey {
        case snow, flight, decorationsEnabled, profileDecoration, decoration, ownerChoices
        case intensity, flightIntensity, areas, others, explicitMine, overrides
    }

    static func validOwnerValue(_ value: String) -> Bool {
        value == "off" || value == "auto" || Decoration(rawValue: value) != nil
    }

    func personalOwnerValue(record: Int64) -> String {
        ownerChoices[String(record)] ?? decoration?.rawValue ?? "auto"
    }

    // AccountRecordId owns persistence. The packed CloudUser id owns entitlement.
    static func rawUser(_ id: Int64) -> Int64 {
        guard validUser(id) else { return 0 }
        return (id & 0xffffffff) | ((id >> 35) << 32)
    }

    public func ownerChoice(account: Int64, own: Int64) -> Decoration? {
        let user = Self.rawUser(own)
        let options = Decoration.automatic(user)
        let shared = own > 0 ? sharedOwner : nil
        let value = shared ?? ownerChoices[String(account)]
        if let value {
            if value == "off" { return nil }
            if let art = Decoration(rawValue: value), Decoration.catalog(user).contains(art) { return art }
        }
        if shared == nil, value != "auto", let legacy = decoration, Decoration.allCases.contains(legacy) {
            return legacy
        }
        if options.count == 2 { return .pair }
        return options.first
    }

    var intensity: Intensity = .normal
    var flightIntensity: Intensity = .normal

    public enum Area: String, Codable, CaseIterable {
        case lists, chats, own, others, communities, settings, main
    }
    public enum Mode: String, Codable, CaseIterable {
        case off, snow, flight, combined
    }
    public enum Assignment: String, Codable, CaseIterable {
        case none, mine, random, chime, frost, pole
        case cross, wired, kasumi, argent2, pair

        // The global default is shared by accounts. Special artwork may only
        // travel in a per-account choice or a permitted personal exception.
        static let defaults: [Assignment] = [.none, .mine, .random, .chime, .frost, .pole]
    }
    var areas: Set<Area> = [.chats]
    var others: Assignment = .random
    // Only the marked value was a deliberate choice on older installations.
    private var explicitMine: Bool?
    private(set) var overrides: [String: Assignment] = [:]
    public var mode: Mode {
        snow ? (flight ? .combined : .snow) : (flight ? .flight : .off)
    }
    public func effect(in area: Area) -> Mode { areas.contains(area) ? mode : .off }
    // Combined splits the single-field budget (5/10/15 births per second)
    // 72:28. Each slider scales only its own share.
    public func flightRate(in area: Area) -> Float {
        switch effect(in: area) {
        case .flight: return 10 * flightIntensity.multiplier
        case .combined: return 2.8 * flightIntensity.multiplier
        default: return 0
        }
    }

    public func snowRate(in area: Area) -> Float {
        switch effect(in: area) {
        case .snow: return intensity.multiplier
        case .combined: return intensity.multiplier * 0.72
        default: return 0
        }
    }

    static func key(account: Int64, peer: Int64) -> String { "\(account)/\(peer)" }
    // AccountRecordId spans all Int64 values. PeerId packs the CloudUser namespace
    // (zero) in bits 32...34 and the high 24 bits of the user id in bits 35...58.
    static func validUser(_ peer: Int64) -> Bool {
        peer > 0 && peer >> 59 == 0 && (peer >> 32) & 7 == 0
    }

    private static func validOverrideKey(_ key: String) -> Bool {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let account = Int64(parts[0]), let peer = Int64(parts[1]),
              validUser(peer) else { return false }
        return key == Self.key(account: account, peer: peer)
    }

    // An unkeyed container advances once per wrapper, even for null, an object
    // or an unknown enum case. The owning collection records any rejected item.
    private struct Recovered<Element: Decodable>: Decodable {
        let value: Element?

        init(from decoder: Decoder) throws {
            value = try? Element(from: decoder)
        }
    }

    private struct FieldName: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
        init?(stringValue: String) { self.stringValue = stringValue }
    }

    func assignment(account: Int64, peer: Int64) -> Assignment? {
        overrides[Self.key(account: account, peer: peer)]
    }
    // A group setting never confers a personal entitlement. A nil peer is
    // the neutral settings sample, not a synthetic CloudUser or an exception.
    func defaultChoice(account: Int64, own: Int64, peer: Int64?) -> Decoration? {
        guard Assignment.defaults.contains(others) else { return nil }
        if let peer {
            let automatic = Decoration.automatic(Self.rawUser(peer))
            if automatic.count == 2 { return .pair }
            if let art = automatic.first { return art }
        }
        if others == .mine {
            return ownerChoice(account: account, own: own).flatMap { Decoration.allCases.contains($0) ? $0 : nil }
        }
        if others == .random && peer == nil { return Decoration.allCases.first }
        return resolve(others, peer: peer)
    }

    private static func canApply(_ rule: Assignment, own: Int64, peer: Int64) -> Bool {
        let available = Decoration.exceptionCatalog(own: own, peer: peer)
        if rule == .none { return !available.isEmpty }
        guard let art = Decoration(rawValue: rule.rawValue) else { return false }
        return available.contains(art)
    }

    public func resolve(account: Int64, own: Int64, peer: Int64) -> Decoration? {
        if own == peer { return ownerChoice(account: account, own: own) }
        // Revalidate the acting account after restore. A portable value is never an entitlement.
        if let rule = assignment(account: account, peer: peer), Self.canApply(rule, own: own, peer: peer) {
            return resolve(rule, peer: peer)
        }
        return defaultChoice(account: account, own: own, peer: peer)
    }

    private func resolve(_ value: Assignment, peer: Int64?) -> Decoration? {
        switch value {
        case .mine, .none: return nil
        case .random:
            guard let peer, Self.validUser(peer) else { return nil }
            // Stable SplitMix64 finalizer. Swift Hasher is seeded per process.
            var x = UInt64(bitPattern: peer) &+ 0x9e3779b97f4a7c15
            x = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9
            x = (x ^ (x >> 27)) &* 0x94d049bb133111eb
            let choices = Decoration.allCases
            return choices[Int((x ^ (x >> 31)) % UInt64(choices.count))]
        default: return Decoration(rawValue: value.rawValue)
        }
    }

    // Read-only projections for renderers. Never pass a projection to restore().
    var ambient: WinterSettings {
        var result = WinterSettings()
        result.apply(.mode(mode))
        result.areas = areas
        if snow { result.intensity = intensity }
        if flight { result.flightIntensity = flightIntensity }
        return result
    }

    func exceptionPeer(_ key: String, account: Int64, own: Int64) -> Int64? {
        let prefix = "\(account)/"
        guard key.hasPrefix(prefix), let peer = Int64(key.dropFirst(prefix.count)), peer != own else { return nil }
        return peer
    }

    func profileState(account: Int64, own: Int64, peer: Int64? = nil) -> WinterSettings {
        var result = WinterSettings()
        result.apply(.decoration(ownerChoice(account: account, own: own)))
        if own > 0, sharedOwner != nil {
            result.sharedOwner = result.decoration?.rawValue ?? "off"
        } else {
            result.ownerChoices[String(account)] = self.ownerChoices[String(account)]
        }
        result.decorationsEnabled = decorationsEnabled
        result.others = others
        result.explicitMine = explicitMine
        if let peer {
            if peer != own {
                let key = Self.key(account: account, peer: peer)
                result.overrides[key] = overrides[key]
            }
        } else {
            result.overrides = overrides.filter { exceptionPeer($0.key, account: account, own: own) != nil }
        }
        return result
    }

    public var snowMultiplier: Float {
        return snow ? intensity.multiplier : 0
    }

    enum Change {
        case mode(Mode)
        case area(Area, Bool)
        case global(Bool)
        case others(Assignment)
        case inheritOthers
        case override(Int64, Int64, Assignment?, own: Int64? = nil)
        case snow(Bool)
        case flight(Bool)
        case decorationsEnabled(Bool)
        case profileDecoration(Bool)
        case decoration(Decoration?)
        case ownerChoice(Int64, Int64, Decoration?)
        case intensity(Intensity)
        case flightIntensity(Intensity)
        case importAccount(Int64, WinterSettings)
    }

    mutating func apply(_ change: Change) {
        switch change {
        case let .mode(value):
            snow = value == .snow || value == .combined
            flight = value == .flight || value == .combined
        case let .area(area, enabled):
            if enabled { areas.insert(area) } else { areas.remove(area) }
        case let .global(enabled): areas = enabled ? Set(Area.allCases) : []
        case .inheritOthers:
            others = .random
            explicitMine = nil
        case let .others(value):
            if Assignment.defaults.contains(value) {
                others = value
                explicitMine = value == .mine ? true : nil
            }
        case let .override(account, peer, value, own):
            guard Self.validUser(peer) else { return }
            if let value {
                if let own {
                    guard Self.canApply(value, own: own, peer: peer) else { return }
                } else {
                    guard Assignment.defaults.contains(value), value != .mine && value != .random else { return }
                }
            }
            overrides[Self.key(account: account, peer: peer)] = value
        case let .snow(value): self.snow = value
        case let .flight(value): self.flight = value
        case let .decorationsEnabled(value): self.decorationsEnabled = value
        case let .profileDecoration(value):
            self.profileDecoration = value
            if !value { self.decoration = nil }
        case let .ownerChoice(account, own, choice):
            let user = Self.rawUser(own)
            if let choice, !Decoration.catalog(user).contains(choice) { return }
            ownerChoices[String(account)] = choice?.rawValue ?? "off"
        case let .decoration(value):
            self.decoration = value
            self.profileDecoration = value != nil
        case let .intensity(value): self.intensity = value
        case let .flightIntensity(value): self.flightIntensity = value
        case let .importAccount(account, incoming):
            let prefix = "\(account)/"
            let foreign = overrides.filter { !$0.key.hasPrefix(prefix) }
            var locals = ownerChoices
            // The unscoped v1 choice is a fallback for existing local profiles.
            // Rebase a legacy backup onto the importing account only. The
            // device-wide effects, master and "Others" rule still travel.
            let localFallback = decoration
            let localProfileEnabled = profileDecoration
            // An empty backup means automatic on the restored account, even
            // when older accounts on this installation share an unscoped art.
            let restored = incoming.ownerChoices["0"] ?? incoming.decoration?.rawValue
            locals[String(account)] = restored ?? (localFallback == nil ? nil : "auto")
            self = incoming
            decoration = localFallback
            profileDecoration = localProfileEnabled
            ownerChoices = locals
            overrides = foreign
            for (key, value) in incoming.overrides {
                if key.hasPrefix("0/"), let id = Int64(key.dropFirst(2)) {
                    overrides[Self.key(account: account, peer: id)] = value
                }
            }
        }
    }

    // Schema is part of the key. Never interpret another version as v1.
    static let key = "jerkgram.seasonalEffects.v1"

    /// Runs once before WinterPreferences can start a read. The master stays off until enabled.
    @discardableResult
    public static func initializeNewInstallation(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: key) == nil else { return true }
        var initial = Self()
        initial.apply(.decorationsEnabled(false))
        initial.apply(.global(false))
        guard let encoded = try? JSONEncoder().encode(initial) else { return false }
        defaults.set(encoded, forKey: key)
        return defaults.object(forKey: key) as? Data == encoded
    }

    // Only the local store can retain the original. Ordinary Decodable imports
    // must throw if the dictionary itself could not be decoded.
    private final class Recovery {
        var damaged = false
        var skipOverrides = false
        var unreadableOwners = false
    }
    private static let recoveryKey = CodingUserInfoKey(rawValue: key + ".localRead")!

    struct LocalRead {
        let value: WinterSettings
        let original: Any? // Non-nil only for a damaged property-list value.
    }

    // Archive identity is the validated Telegram account, not the local
    // AccountRecordId. Only the current account travels, under namespace 0.
    func portable(account: Int64) -> Self {
        var value = self
        value.sharedOwner = nil
        value.ownerChoices = [:]
        if ownerChoices[String(account)] == "auto" {
            // Export automatic as the original v1 absence. The marker is local.
            value.apply(.decoration(nil))
        } else {
            value.ownerChoices["0"] = ownerChoices[String(account)]
        }
        value.overrides = [:]
        let prefix = "\(account)/"
        for (key, choice) in overrides where key.hasPrefix(prefix) {
            value.overrides["0/" + String(key.dropFirst(prefix.count))] = choice
        }
        return value
    }

    static func decodePortable(_ bytes: Data) throws -> Self {
        let decoder = JSONDecoder()
        let check = Recovery()
        decoder.userInfo[recoveryKey] = check
        let value = try decoder.decode(Self.self, from: bytes)
        guard !check.damaged, value.ownerChoices["0"] != "auto",
              value.ownerChoices.keys.allSatisfy({ $0 == "0" }), value.overrides.keys.allSatisfy({ $0.hasPrefix("0/") }) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return value
    }

    static func load(from defaults: UserDefaults) -> LocalRead {
        guard let original = defaults.object(forKey: key) else {
            return LocalRead(value: Self(), original: nil)
        }
        let recovery = Recovery()
        let decoder = JSONDecoder()
        decoder.userInfo[recoveryKey] = recovery
        if let data = original as? Data {
            if let value = try? decoder.decode(Self.self, from: data) {
                if recovery.unreadableOwners, let repaired = isolatingInvalidStrings(data),
                   let restored = try? decoder.decode(Self.self, from: repaired) {
                    return LocalRead(value: restored, original: original)
                }
                return LocalRead(value: value, original: recovery.damaged ? original : nil)
            }
            let repaired = isolatingInvalidStrings(data)
            if let repaired, let value = try? decoder.decode(Self.self, from: repaired) {
                return LocalRead(value: value, original: original)
            }
            // An unreadable dictionary must not reset unrelated v1 fields.
            recovery.skipOverrides = true
            if let value = try? decoder.decode(Self.self, from: repaired ?? data) {
                return LocalRead(value: value, original: original)
            }
        }
        // Only a missing store or a readable legacy v1 implies default chats.
        var closed = Self()
        closed.areas = []
        closed.others = .none
        closed.decorationsEnabled = false
        return LocalRead(value: closed, original: original)
    }

    static func read(from defaults: UserDefaults) -> Self {
        return load(from: defaults).value
    }

    // Only after a failed decode. Locate whole UTF-8 JSON string tokens, skipping
    // escaped quotes/backslashes. Never splice a damaged ID into a different ID.
    // Foundation must still validate the entire structure and all typed fields.
    private static func isolatingInvalidStrings(_ data: Data) -> Data? {
        let bytes = Array(data)
        let decoder = JSONDecoder()
        var output = Data()
        var start = 0
        var i = 0
        while i < bytes.count {
            guard bytes[i] == 34 else { i += 1; continue }
            let quote = i
            i += 1
            while i < bytes.count && bytes[i] != 34 {
                i += bytes[i] == 92 ? 2 : 1
            }
            guard i < bytes.count else { return nil }
            i += 1
            let token = Data([91]) + Data(bytes[quote..<i]) + Data([93]) // [string], no top-level fragment
            if String(data: token, encoding: .utf8) == nil || (try? decoder.decode([String].self, from: token)) == nil {
                output.append(contentsOf: bytes[start..<quote])
                output.append(contentsOf: "\"!invalid-\(quote)\"".utf8)
                start = i
            }
        }
        guard start != 0 else { return nil }
        output.append(contentsOf: bytes[start...])
        return output
    }
}

extension WinterSettings {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let recovery = decoder.userInfo[Self.recoveryKey] as? Recovery
        // A repaired key and a readable extension are both unrecognized.
        // Never infer which field they represented. Only a local read needs
        // to distinguish ambiguous omissions from a known legacy schema.
        let unknownName: Bool
        if let recovery {
            let fields = try decoder.container(keyedBy: FieldName.self)
            unknownName = fields.allKeys.contains { CodingKeys(stringValue: $0.stringValue) == nil }
            if unknownName { recovery.damaged = true }
        } else {
            unknownName = false
        }

        // Required fields remain strict for external decoding. For local reads,
        // register every failed conversion before substituting a value.
        func field<T: Decodable>(_ type: T.Type, _ key: CodingKeys, required: Bool = false) throws -> T? {
            guard required || c.contains(key) else { return nil }
            do { return try c.decode(type, forKey: key) }
            catch {
                if required && recovery == nil { throw error }
                recovery?.damaged = true
                return nil
            }
        }
        snow = try field(Bool.self, .snow, required: true) ?? false
        flight = try field(Bool.self, .flight, required: true) ?? false
        intensity = try field(Intensity.self, .intensity, required: true) ?? .normal
        flightIntensity = try field(Intensity.self, .flightIntensity) ?? .normal
        var general = try field(Assignment.self, .others)
        if let rule = general, !Assignment.defaults.contains(rule) {
            general = Assignment.none
            recovery?.damaged = true
        }
        // Missing personal opt-outs must not expose the general decoration.
        // Keep explicit peer rules when readable, even without a general rule.
        let explicit = try field(Bool.self, .explicitMine)
        if recovery?.skipOverrides == true || (unknownName && (general == nil || !c.contains(.overrides))) || (c.contains(.others) && general == nil) {
            others = .none
        } else if general == .mine && explicit != true {
            others = .random
        } else {
            others = general ?? .random
        }
        explicitMine = others == .mine && explicit == true ? true : nil

        if c.contains(.areas) || unknownName {
            // Only a recognized legacy omission inherits the default chats.
            areas = []
            let entries = try field([Recovered<Area>].self, .areas) ?? []
            for entry in entries {
                guard let area = entry.value, areas.insert(area).inserted else {
                    recovery?.damaged = true
                    continue
                }
            }
        }
        if c.contains(.overrides), recovery?.skipOverrides != true {
            // Propagate key/container errors to load() for string repair before
            // considering a local fallback. Imports must reject this case.
            let raw = try c.decode([String: Recovered<Assignment>].self, forKey: .overrides)
            for (key, entry) in raw {
                guard Self.validOverrideKey(key), let value = entry.value, value != .mine, value != .random else {
                    recovery?.damaged = true
                    continue
                }
                overrides[key] = value
            }
        }

        // The switch wins. Missing and explicit null both mean no artwork.
        // Validate even when disabled so a discarded choice is recoverable.
        if c.contains(.ownerChoices) {
            let saved = try field([String: Recovered<String>].self, .ownerChoices)
            if saved == nil { recovery?.unreadableOwners = true }
            for (key, entry) in saved ?? [:] {
                guard let value = entry.value, let id = Int64(key), String(id) == key,
                      Self.validOwnerValue(value) else {
                    recovery?.damaged = true
                    continue
                }
                ownerChoices[key] = value
            }
        }
        decorationsEnabled = try field(Bool.self, .decorationsEnabled) ?? true
        profileDecoration = try field(Bool.self, .profileDecoration) ?? false
        if c.contains(.decoration), try !c.decodeNil(forKey: .decoration) {
            let choice = try field(Decoration.self, .decoration)
            if profileDecoration, let choice, Decoration.allCases.contains(choice) {
                decoration = choice
            } else {
                recovery?.damaged = true
            }
        }
    }
}
