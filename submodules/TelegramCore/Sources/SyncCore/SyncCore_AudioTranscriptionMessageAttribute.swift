import Foundation
import Postbox

public class AudioTranscriptionMessageAttribute: MessageAttribute, Equatable {
    public enum TranscriptionError: Int32, Error {
        case generic = 0
        case tooLong = 1
    }
    
    public let id: Int64
    public let text: String
    public let isPending: Bool
    public let didRate: Bool
    public let error: TranscriptionError?

    // Most messages never replace a job. A bounded, message-local list
    // disambiguates late pushes without ordering opaque server identifiers.
    private static let historyLimit = 16
    private var superseded: [Int64] = []

    // A local sequence, never compared across devices or server jobs. Even
    // if a correction returns to the same words, an older RPC has lost ownership.
    private var revision: Int64 = 0

    // A server remake may never finish. Keep presenting the complete
    // device result (including its timing and origin) until a usable final.
    // Only the replacement job's identity is needed across restarts.
    private var pendingServerId: Int64?

    private var isDeviceFinal: Bool {
        return self.id == 0 && !self.isPending && self.error == nil && !self.text.isEmpty
    }

    // A rejected push can only be reconsidered by a live retry that
    // started on this exact device result. Never revive a retired job.
    var hasWaitingRemake: Bool { self.isDeviceFinal && self.pendingServerId != nil }

    func acceptsCandidate(_ incoming: AudioTranscriptionMessageAttribute, original: AudioTranscriptionMessageAttribute) -> Bool {
        return self.hasWaitingRemake && incoming.id != 0 && incoming.id != self.pendingServerId &&
            !self.superseded.contains(incoming.id) && !incoming.isPending && incoming.error == nil &&
            incoming.text.contains(where: { !$0.isWhitespace }) && Self.sameSnapshot(self, original)
    }

    private func retaining(_ ids: [Int64], revision: Int64, pendingServerId: Int64? = nil) -> AudioTranscriptionMessageAttribute {
        guard ids != self.superseded || revision != self.revision || pendingServerId != self.pendingServerId else { return self }
        let result = AudioTranscriptionMessageAttribute(id: self.id, text: self.text, isPending: self.isPending, didRate: self.didRate, error: self.error)
        result.superseded = ids
        result.revision = revision
        result.pendingServerId = pendingServerId
        return result
    }

    private func history(replacingWith id: Int64) -> [Int64] {
        let active = self.pendingServerId ?? self.id
        guard active != id else { return self.superseded }
        var ids = self.superseded
        ids.removeAll(where: { $0 == id })
        if active != 0 {
            ids.insert(active, at: 0)
            if ids.count > Self.historyLimit { ids.removeLast() }
        }
        return ids
    }

    private func awaiting(_ id: Int64) -> AudioTranscriptionMessageAttribute {
        return self.retaining(self.history(replacingWith: id), revision: self.revision &+ 1, pendingServerId: id)
    }

    private func following(_ previous: AudioTranscriptionMessageAttribute, metadataChanged: Bool = false) -> AudioTranscriptionMessageAttribute {
        if self.id == previous.id, !metadataChanged, self.text == previous.text, self.isPending == previous.isPending, self.error == previous.error {
            return self.retaining(previous.superseded, revision: previous.revision, pendingServerId: previous.pendingServerId)
        }
        // A server → device → explicitly retried server round trip can
        // restore both the original id and the entire predecessor list.
        return self.retaining(previous.history(replacingWith: self.id), revision: previous.revision &+ 1)
    }

    public var associatedPeerIds: [PeerId] {
        return []
    }
    
    public init(id: Int64, text: String, isPending: Bool, didRate: Bool, error: TranscriptionError?) {
        self.id = id
        self.text = text
        self.isPending = isPending
        self.didRate = didRate
        self.error = error
    }
    
    required public init(decoder: PostboxDecoder) {
        self.id = decoder.decodeInt64ForKey("id", orElse: 0)
        self.text = decoder.decodeStringForKey("text", orElse: "")
        self.isPending = decoder.decodeBoolForKey("isPending", orElse: false)
        self.didRate = decoder.decodeBoolForKey("didRate", orElse: false)
        if let errorValue = decoder.decodeOptionalInt32ForKey("error") {
            self.error = TranscriptionError(rawValue: errorValue)
        } else {
            self.error = nil
        }
        self.revision = decoder.decodeInt64ForKey("localRevision", orElse: 0)
        if self.isDeviceFinal, let pending = decoder.decodeOptionalInt64ForKey("pendingServerId"), pending != 0 {
            self.pendingServerId = pending
        }
        if let latest = decoder.decodeOptionalInt64ForKey("prevId"), latest != 0, latest != self.id, latest != self.pendingServerId {
            self.superseded = [latest]
            for id in decoder.decodeInt64ArrayForKey("olderIds").prefix(Self.historyLimit - 1) {
                if id != 0, id != self.id, id != self.pendingServerId, !self.superseded.contains(id) { self.superseded.append(id) }
            }
        }
    }
    
    public func encode(_ encoder: PostboxEncoder) {
        if let pendingServerId { encoder.encodeInt64(pendingServerId, forKey: "pendingServerId") }
        if self.revision != 0 { encoder.encodeInt64(self.revision, forKey: "localRevision") }
        if let latest = self.superseded.first {
            encoder.encodeInt64(latest, forKey: "prevId")
            if self.superseded.count > 1 {
                encoder.encodeInt64Array(Array(self.superseded.dropFirst()), forKey: "olderIds")
            }
        }
        encoder.encodeInt64(self.id, forKey: "id")
        encoder.encodeString(self.text, forKey: "text")
        encoder.encodeBool(self.isPending, forKey: "isPending")
        encoder.encodeBool(self.didRate, forKey: "didRate")
        if let error = self.error {
            encoder.encodeInt32(error.rawValue, forKey: "error")
        } else {
            encoder.encodeNil(forKey: "error")
        }
    }
    
    public static func ==(lhs: AudioTranscriptionMessageAttribute, rhs: AudioTranscriptionMessageAttribute) -> Bool {
        if lhs.id != rhs.id {
            return false
        }
        if lhs.text != rhs.text {
            return false
        }
        if lhs.isPending != rhs.isPending {
            return false
        }
        if lhs.didRate != rhs.didRate {
            return false
        }
        if lhs.error != rhs.error {
            return false
        }
        return true
    }
    
    func merge(withPrevious other: AudioTranscriptionMessageAttribute) -> AudioTranscriptionMessageAttribute {
        guard self.id == other.id else { return self }
        // Postbox runs this second merge even for the write that has just
        // advanced a revision for changed timings or a new replacement job.
        let advanced = self.revision == other.revision &+ 1 && self.superseded == other.history(replacingWith: self.pendingServerId ?? self.id)
        let current = advanced ? self : self.following(other)
        return other.didRate && !current.didRate ? current.withDidRate() : current
    }

    private static func sameSnapshot(_ lhs: AudioTranscriptionMessageAttribute?, _ rhs: AudioTranscriptionMessageAttribute?) -> Bool {
        return lhs === rhs || (lhs?.revision == rhs?.revision && lhs?.pendingServerId == rhs?.pendingServerId && lhs?.superseded == rhs?.superseded && lhs == rhs)
    }

    // Only the native server reply and pushed updates use this resolver.
    // They carry snapshots without offsets. Concatenating on a text mismatch
    // would repeat an utterance when a recognizer corrects a word in place.
    func resolvingServerSnapshot(after previous: AudioTranscriptionMessageAttribute) -> AudioTranscriptionMessageAttribute {
        if self.error == .generic, previous.id != 0, previous.error == nil, !previous.text.isEmpty {
            // Keep the readable text. The request itself still reports failure.
            guard previous.isPending else { return previous }
            return AudioTranscriptionMessageAttribute(id: previous.id, text: previous.text, isPending: false, didRate: previous.didRate, error: nil)
        }
        guard self.error == nil, self.id != 0, self.id == previous.id, previous.error == nil else {
            return self
        }
        if self.isPending && !previous.isPending && !previous.text.isEmpty {
            return previous
        }
        if self.text.isEmpty && !previous.text.isEmpty {
            return AudioTranscriptionMessageAttribute(id: self.id, text: previous.text, isPending: self.isPending, didRate: self.didRate || previous.didRate, error: nil)
        }
        return previous.didRate && !self.didRate ? self.withDidRate() : self
    }

    // A request owns the value it saw at launch. A pushed final or a
    // correction received during that request has priority over a late reply.
    // IDs are opaque and do not provide chronological ordering.
    func applyServerReply(to attributes: inout [MessageAttribute], replacing original: AudioTranscriptionMessageAttribute?) -> Bool {
        let stored = attributes.first(where: { $0 is AudioTranscriptionMessageAttribute }) as? AudioTranscriptionMessageAttribute
        if !Self.sameSnapshot(stored, original) {
            // A different pending job cannot advance an existing wait by
            // push alone. Any change since a second request is authoritative.
            if original?.hasWaitingRemake == true { return false }
            // A push may announce this very job before its RPC final.
            // Do not cross a second revision (retry, edit or ABA).
            guard let stored, self.error == nil, !self.isPending, self.id != 0 else { return false }
            if stored.pendingServerId == self.id {
                guard let original, original.isDeviceFinal, original.pendingServerId != self.id,
                      Self.sameSnapshot(stored, original.awaiting(self.id)) else { return false }
            } else {
                guard stored.id == self.id, stored.error == nil, stored.isPending else { return false }
                if let original, stored.id == original.id,
                   stored.superseded != original.superseded || (stored.revision != original.revision && stored.text == original.text) {
                    return false
                }
            }
        }
        if let stored, stored.id == 0, stored.error == nil, self.error != nil, stored.isPending || !stored.text.isEmpty {
            return false
        }
        // An explicit retry from unchanged local text may legitimately
        // receive a cached server result. Unsolicited pushes never may.
        let retry = stored?.id == 0 && self.error == nil && (!self.isPending || stored?.isDeviceFinal == true)
        return self.applyServerSnapshot(to: &attributes, explicitRetry: retry)
    }

    func applyServerSnapshot(to attributes: inout [MessageAttribute]) -> Bool {
        return self.applyServerSnapshot(to: &attributes, explicitRetry: false)
    }

    private func applyServerSnapshot(to attributes: inout [MessageAttribute], explicitRetry: Bool) -> Bool {
        let index = attributes.firstIndex { $0 is AudioTranscriptionMessageAttribute }
        let previous = index.flatMap { attributes[$0] as? AudioTranscriptionMessageAttribute }
        if let previous, self.id != 0, !explicitRetry, previous.superseded.contains(self.id) {
            return false
        }
        // A separate server job has no authority to discard a readable
        // final until its own nonempty final arrives. Never give it the
        // previous text or the rating of the previous id.
        if let previous, previous.id != 0, previous.error == nil, !previous.isPending, !previous.text.isEmpty {
            guard self.error == nil, self.id != 0, !self.isPending, self.text.contains(where: { !$0.isWhitespace }) else { return false }
        }
        if let previous, let index, previous.isDeviceFinal {
            guard self.error == nil, self.id != 0 else { return false }
            if let active = previous.pendingServerId, active != self.id, !explicitRetry { return false }
            if self.isPending {
                // Never publish or append fragments from a different owner.
                guard previous.pendingServerId != self.id else { return false }
                attributes[index] = previous.awaiting(self.id)
                return true
            }
            guard self.text.contains(where: { !$0.isWhitespace }) else { return false }
        }
        var resolved = previous.map { self.resolvingServerSnapshot(after: $0) } ?? self
        if let previous { resolved = resolved.following(previous) }
        guard resolved != previous else { return false }
        if let index {
            attributes[index] = resolved
        } else {
            attributes.append(resolved)
        }
        // Clear all device metadata together with the actual replacement.
        // Cancellation and an unanswered request must leave it intact.
        _ = LocalAudioTranscriptionMetadata.replace(in: &attributes, with: nil)
        return true
    }

    func applyLocalSnapshot(to attributes: inout [MessageAttribute], metadata: LocalAudioTranscriptionMetadata?, replacing expected: AudioTranscriptionMessageAttribute?) -> Bool {
        let index = attributes.firstIndex { $0 is AudioTranscriptionMessageAttribute }
        let previous = index.flatMap { attributes[$0] as? AudioTranscriptionMessageAttribute }
        guard Self.sameSnapshot(previous, expected) else { return false }
        if let previous, previous.error == nil, previous.id != 0 {
            // Preserve a server result during a remake until we have text.
            guard !self.isPending, self.error == nil, !self.text.isEmpty else { return false }
        }
        // Never present an interrupted fragment from an older version as a
        // completed result when a retry fails. Keep its original state.
        if let previous, previous.error == nil, !previous.text.isEmpty, self.error != nil || !self.text.contains(where: { !$0.isWhitespace }) {
            return false
        }
        if let previous, let index {
            // A timing-only correction owns a new revision too. Keep the
            // metadata slot in place so the text index stays valid.
            let metadataChanged = LocalAudioTranscriptionMetadata.replace(in: &attributes, with: metadata, forDevice: true)
            guard metadataChanged || self != previous else { return false }
            attributes[index] = self.following(previous, metadataChanged: metadataChanged)
        } else {
            attributes.append(self)
            _ = LocalAudioTranscriptionMetadata.replace(in: &attributes, with: metadata, forDevice: true)
        }
        return true
    }

    func withDidRate() -> AudioTranscriptionMessageAttribute {
        return AudioTranscriptionMessageAttribute(id: self.id, text: self.text, isPending: self.isPending, didRate: true, error: self.error).retaining(self.superseded, revision: self.revision, pendingServerId: self.pendingServerId)
    }
}

/// Keep the native on-device reader's encoding. Postbox commits these keys
/// with the corresponding text and leaves other derived values intact.
public struct LocalAudioTranscriptionMetadata {
    // A transaction-local instruction consumed by the native attribute
    // merger before encoding. Omission alone means "retain previous data".
    final class Removal: DerivedDataMessageAttribute {}

    public static let markKey = "tinyasr.local"
    public static let wordTimingsKey = "tinyasr.wordTimings"
    public static let failureKey = "tinyasr.failure"

    // The same wire key and Codable field as LocalTranscriptionMark. Both
    // recognizers run on device, including Apple Speech without timings.
    public struct LocalTranscriptionMark: Codable, Equatable {
        public var onDevice: Bool

        public init(onDevice: Bool = true) {
            self.onDevice = onDevice
        }
    }

    static let deviceMark = CodableEntry(LocalTranscriptionMark())

    // Before the device mark, two typed entries identified tinyasr. The
    // adapted decoder ignores the root type hash and trusts the declared
    // length. For deletion, accept only the two complete historical layouts
    // matching the current result. Never decode unknown bytes speculatively.
    private struct LegacyEntry {
        // Postbox hashes the unqualified Swift name. Obtain the actual
        // encoded root key, object tag and hash from the native encoder.
        private struct LocalTranscriptionFailure: Encodable { let k: Int32 = 0 }
        private struct TranscriptionWordTimings: Encodable { let words: [String] = [] }
        static let failure = CodableEntry(LocalTranscriptionFailure())?.data.prefix(7)
        static let timings = CodableEntry(TranscriptionWordTimings())?.data.prefix(7)

        private var bytes: Data

        init?(_ value: CodableEntry, header: Data?) {
            guard let header, value.data.starts(with: header) else { return nil }
            self.bytes = value.data.dropFirst(header.count)
            guard let length = self.number(), length == self.bytes.count else { return nil }
        }

        private mutating func number() -> Int? {
            guard self.bytes.count >= 4 else { return nil }
            let value = self.bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
            self.bytes = self.bytes.dropFirst(4)
            return value < 0 ? nil : Int(value)
        }

        private mutating func field(_ name: String, _ type: UInt8) -> Bool {
            let count = name.utf8.count
            guard self.bytes.first == UInt8(count), self.bytes.dropFirst().starts(with: name.utf8) else { return false }
            self.bytes = self.bytes.dropFirst(count + 1)
            guard self.bytes.first == type else { return false }
            self.bytes = self.bytes.dropFirst()
            return true
        }

        mutating func matchesFailure(_ error: AudioTranscriptionMessageAttribute.TranscriptionError) -> Bool {
            // Postbox ValueType.Int32 and .String
            guard self.field("k", 0), let kind = self.number() else { return false }
            switch kind {
            case 0, 3: return error == .generic && self.bytes.isEmpty
            case 1:
                guard error == .generic, self.field("l", 4), let size = self.number(), size > 0 else { return false }
                return size == self.bytes.count && String(data: self.bytes, encoding: .utf8) != nil
            case 2: return error == .tooLong && self.bytes.isEmpty
            default: return false
            }
        }

        mutating func matchesTimings(_ text: String) -> Bool {
            // Postbox ValueType.StringArray and .Int32Array. Adjacent words
            // may be joined without a space. Verify the whole stored text.
            guard self.field("words", 12), let count = self.number(), count > 0 else { return false }
            var remaining = text.utf8[...]
            for i in 0 ..< count {
                guard let length = self.number(), length > 0, length <= self.bytes.count else { return false }
                let word = self.bytes.prefix(length)
                // No token may begin halfway through a UTF-8 scalar.
                guard let first = word.first, first & 0xc0 != 0x80 else { return false }
                if i != 0 && remaining.first == 32 && first != 32 { remaining = remaining.dropFirst() }
                guard remaining.starts(with: word) else { return false }
                remaining = remaining.dropFirst(length)
                self.bytes = self.bytes.dropFirst(length)
            }
            guard remaining.isEmpty, self.field("startMilliseconds", 6),
                  self.number() == count, count <= self.bytes.count / 4 else { return false }
            var starts = self
            self.bytes = self.bytes.dropFirst(count * 4)
            guard self.field("endMilliseconds", 6), self.number() == count, self.bytes.count == count * 4 else { return false }
            for _ in 0 ..< count {
                guard let start = starts.number(), let end = self.number(), end >= start else { return false }
            }
            return true
        }
    }

    // Ambiguous attributes cannot establish ownership. Compare the original
    // single-field wire encoding directly, including its Postbox type hash.
    private static func deviceData(_ attributes: [MessageAttribute]) -> DerivedDataMessageAttribute? {
        var local: AudioTranscriptionMessageAttribute?
        var derived: DerivedDataMessageAttribute?
        for attribute in attributes {
            if let result = attribute as? AudioTranscriptionMessageAttribute {
                guard local == nil, result.id == 0 else { return nil }
                local = result
            } else if let data = attribute as? DerivedDataMessageAttribute {
                guard derived == nil else { return nil }
                derived = data
            }
        }
        guard let local, let derived else { return nil }
        if let mark = derived.data[markKey] {
            return mark == deviceMark ? derived : nil
        }
        guard !local.isPending else { return nil }
        switch (derived.data[wordTimingsKey], derived.data[failureKey], local.error) {
        case let (times?, nil, nil):
            guard var entry = LegacyEntry(times, header: LegacyEntry.timings), entry.matchesTimings(local.text) else { return nil }
        case let (nil, failure?, error?):
            guard local.text.isEmpty, var entry = LegacyEntry(failure, header: LegacyEntry.failure), entry.matchesFailure(error) else { return nil }
        default: return nil
        }
        return derived
    }

    public static func isMadeOnDevice(_ attributes: [MessageAttribute]) -> Bool {
        return deviceData(attributes) != nil
    }

    static func removeFromDevice(_ attributes: inout [MessageAttribute]) -> Bool {
        guard let derived = deviceData(attributes) else { return false }
        var data = derived.data
        data[markKey] = nil
        data[wordTimingsKey] = nil
        data[failureKey] = nil
        attributes.removeAll { attribute in
            if let result = attribute as? AudioTranscriptionMessageAttribute { return result.id == 0 }
            return attribute is DerivedDataMessageAttribute
        }
        attributes.append(Removal(data: data))
        return true
    }

    private let mark: CodableEntry?
    private let wordTimings: CodableEntry?
    private let failure: CodableEntry?

    public init(mark: CodableEntry?, wordTimings: CodableEntry?, failure: CodableEntry?) {
        self.mark = mark
        self.wordTimings = wordTimings
        self.failure = failure
    }

    // Called only when the Postbox merge would copy a whole previous
    // DerivedData attribute into a message with no derived fields left.
    static func retainedAfterMerge(_ attribute: DerivedDataMessageAttribute, replacement: AudioTranscriptionMessageAttribute?) -> DerivedDataMessageAttribute? {
        guard let replacement, replacement.id != 0 else { return attribute }
        var data = attribute.data
        guard data[markKey] != nil || data[wordTimingsKey] != nil || data[failureKey] != nil else { return attribute }
        data.removeValue(forKey: markKey)
        data.removeValue(forKey: wordTimingsKey)
        data.removeValue(forKey: failureKey)
        return data.isEmpty ? nil : DerivedDataMessageAttribute(data: data)
    }

    fileprivate static func replace(in attributes: inout [MessageAttribute], with metadata: Self?, forDevice: Bool = false) -> Bool {
        let index = attributes.firstIndex { $0 is DerivedDataMessageAttribute }
        let old = index.flatMap { attributes[$0] as? DerivedDataMessageAttribute }?.data
        guard old?[markKey] != metadata?.mark || old?[wordTimingsKey] != metadata?.wordTimings || old?[failureKey] != metadata?.failure else {
            return false
        }
        var data = old ?? [:]
        data[markKey] = metadata?.mark
        data[wordTimingsKey] = metadata?.wordTimings
        data[failureKey] = metadata?.failure
        if let index {
            // A device rewrite without timings must explicitly write
            // empty derived data. Omission would resurrect old timings in
            // the seed merger, where both device providers have id zero.
            if data.isEmpty && !forDevice {
                attributes.remove(at: index)
            } else {
                attributes[index] = DerivedDataMessageAttribute(data: data)
            }
        } else if !data.isEmpty {
            attributes.append(DerivedDataMessageAttribute(data: data))
        }
        return true
    }
}
