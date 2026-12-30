import Foundation
#if canImport(TelegramCore)
import TelegramCore
#endif

/// Only byte ranges survive the scan. Reads use offsets in the plaintext
/// MediaBox view. Neither the file nor the cover is exported to a temp path.
struct TideEmbeddedPicture: Equatable {
    let offset: Int
    let size: Int
    let front: Bool

    static let maxBytes = 16 * 1024 * 1024

    // Fill a 384 pt sleeve at 3x. Never request an upscale or a very
    // long decoded edge. Display checks the untrusted header separately.
    static func target(for size: CGSize) -> CGSize? {
        let short = min(size.width, size.height), long = max(size.width, size.height)
        guard size.width.isFinite, size.height.isFinite, short >= 128, long <= short * 2.5 else { return nil }
        let edge = min(1536, long, ceil(1152 * (long / short)))
        return CGSize(width: edge, height: edge)
    }

    func read(bytes: (Int64, Int) -> Data) -> Data? {
        guard offset >= 0, (12...Self.maxBytes).contains(size) else { return nil }
        let data = bytes(Int64(offset), size)
        guard data.count == size else { return nil }
        // Never follow an APIC link or feed a document to ImageIO.
        if data.starts(with: [0xff, 0xd8, 0xff]) ||
            data.starts(with: [0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10]) {
            return data
        }
        return nil
    }
}

/// One bounded directory scan for music tags and the optional cover location.
struct TideEmbeddedTags: Equatable {
    var title: String?
    var artist: String?
    var picture: TideEmbeddedPicture?
    var isrc: String?

    static func canonicalISRC(_ text: String?) -> String? {
        JerkgramMusicMetadata.canonicalISRC(text)
    }

    private static func clean(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard !text.isEmpty, text.utf8.count <= 240, text.contains(where: { $0.isLetter || $0.isNumber }),
              !text.contains("\u{fffd}"), text.rangeOfCharacter(from: .controlCharacters) == nil,
              text.precomposedStringWithCompatibilityMapping.range(of: #"[\\/@#?%=]|https?:|(?:^|\s)(?:www|t)\.|\d{7,}"#,
                    options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        return text
    }

    static func read(size: Int64, findCover: Bool = false, bytes: (Int64, Int) -> Data) -> Self {
        // Offsets span a whole Telegram document. The actual metadata read
        // budget stays fixed even for a four GiB file with a trailing moov.
        guard size >= 10, size <= (Int64(1) << 32), let end = Int(exactly: size) else { return Self() }
        var tags = Self()
        var conflictingCodes = false
        func acceptCode(_ raw: String?) {
            guard !conflictingCodes, let value = canonicalISRC(raw) else { return }
            if let previous = tags.isrc, previous != value {
                conflictingCodes = true
                tags.isrc = nil
            } else {
                tags.isrc = value
            }
        }
        // A later malformed frame or placeholder must not erase a valid
        // earlier tag. Vorbis explicitly allows repeated performer fields.
        func acceptTitle(_ value: String?) {
            guard tags.title == nil, let value = clean(value), TideSearchHints.descriptor(value, artist: false) != nil else { return }
            tags.title = value
        }
        func acceptArtist(_ value: String?, multiple: Bool = false) {
            guard let value = clean(value), TideSearchHints.descriptor(value, artist: true) != nil else { return }
            if let previous = tags.artist {
                guard multiple, previous.utf8.count + value.utf8.count + 3 <= 240,
                      !previous.components(separatedBy: " & ").contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) else { return }
                tags.artist = previous + " & " + value
            } else {
                tags.artist = value
            }
        }
        var operations = 0, budget = 65536
        func read(_ offset: Int, _ count: Int) -> [UInt8]? {
            guard operations < 128, offset >= 0, count > 0, count <= budget, offset <= end - count else { return nil }
            operations += 1
            budget -= count
            let data = bytes(Int64(offset), count)
            guard data.count == count else { return nil }
            return Array(data)
        }
        func be(_ v: ArraySlice<UInt8>, sync: Bool = false) -> Int {
            if sync && v.contains(where: { $0 > 127 }) { return -1 }
            return v.reduce(0) { ($0 << (sync ? 7 : 8)) | Int($1) }
        }
        func picture(_ kind: Int, _ offset: Int, _ count: Int) {
            guard findCover, kind == 3 || (kind == 0 && tags.picture == nil),
                  tags.picture?.front != true, (12...TideEmbeddedPicture.maxBytes).contains(count),
                  offset >= 0, offset <= end - count else { return }
            tags.picture = TideEmbeddedPicture(offset: offset, size: count, front: kind == 3)
        }
        func attachedPicture(_ offset: Int, _ count: Int, short: Bool) {
            // Read only a bounded header, regardless of compressed body size.
            guard tags.picture?.front != true,
                  let h = read(offset, min(count, 512)), h.count >= 6, h[0] <= 3 else { return }
            let role: Int
            if short {
                guard h[1..<4].elementsEqual("JPG".utf8) || h[1..<4].elementsEqual("PNG".utf8) else { return }
                role = 4
            } else {
                guard let zero = h.dropFirst().firstIndex(of: 0), zero + 2 < h.count,
                      !h[1..<zero].elementsEqual("-->".utf8) else { return }
                role = zero + 1
            }
            let step = (h[0] == 1 || h[0] == 2) ? 2 : 1
            var i = role + 1
            while i <= h.count - step {
                if h[i] == 0 && (step == 1 || h[i + 1] == 0) {
                    let prefixSize = i + step
                    picture(Int(h[role]), offset + prefixSize, count - prefixSize)
                    return
                }
                i += step
            }
        }
        func flacPicture(_ offset: Int, _ count: Int) {
            guard tags.picture?.front != true, count >= 32, let h = read(offset, 8) else { return }
            let kind = be(h[0..<4]), mime = be(h[4..<8])
            guard (kind == 0 || kind == 3), mime <= 128, mime <= count - 32,
                  let descriptor = read(offset + 8, mime + 4),
                  !descriptor[0..<mime].elementsEqual("-->".utf8) else { return }
            let length = be(descriptor[mime..<(mime + 4)])
            guard length <= count - 32 - mime else { return }
            let start = 32 + mime + length
            guard let field = read(offset + start - 4, 4), be(field[0..<4]) == count - start else { return }
            picture(kind, offset + start, count - start)
        }
        func readCommentsBlock(_ block: [UInt8]) {
            var i = 0
            let n = block.count
            func length() -> Int? {
                guard i <= n - 4 else { return nil }
                defer { i += 4 }
                return block[i..<(i + 4)].reversed().reduce(0) { ($0 << 8) | Int($1) }
            }
            guard let vendor = length(), vendor <= n - i else { return }
            i += vendor
            guard let count = length(), count <= 128 else { return }
            var fields: [(String, String)] = []
            for _ in 0..<count {
                guard let len = length(), len <= n - i else { return }
                defer { i += len }
                guard len <= 1024, let pair = String(bytes: block[i..<(i + len)], encoding: .utf8),
                      let separator = pair.firstIndex(of: "=") else { continue }
                fields.append((pair[..<separator].uppercased(), String(pair[pair.index(after: separator)...])))
            }
            for (key, value) in fields {
                switch key {
                case "TITLE": acceptTitle(value)
                case "ARTIST": acceptArtist(value, multiple: true)
                case "ISRC": acceptCode(value)
                default: break
                }
            }
        }

        // Read only the first two packets of one logical Ogg stream. Never
        // scan for arbitrary comment strings in the payload. The same 64 KiB
        // / 128 read budget applies across headers, lacing and continuations.
        func readOgg() {
            var offset = 0
            var serial: ArraySlice<UInt8>?
            var expected: [UInt8]?
            var packet: [UInt8] = []
            for sequence in 0..<16 {
                guard let header = read(offset, 27), header.starts(with: "OggS".utf8),
                      header[4] == 0, (header[5] & 2 != 0) == (sequence == 0),
                      (header[5] & 1 != 0) == !packet.isEmpty,
                      serial == nil || serial == header[14..<18],
                      Int(header[18]) == sequence, header[19..<22].allSatisfy({ $0 == 0 }),
                      let lace = read(offset + 27, Int(header[26])) else { return }
                serial = header[14..<18]
                offset += 27 + lace.count
                var span = 0
                for (i, segment) in lace.enumerated() {
                    span += Int(segment)
                    guard segment < 255 || i == lace.count - 1 else { continue }
                    if span > 0 {
                        guard let body = read(offset, span) else { return }
                        packet += body
                        offset += span
                        span = 0
                    }
                    guard segment < 255 else { continue }
                    if let expected {
                        guard packet.starts(with: expected) else { return }
                        readCommentsBlock(Array(packet.dropFirst(expected.count)))
                        return
                    }
                    if packet.starts(with: "OpusHead".utf8), packet.count >= 19 {
                        expected = Array("OpusTags".utf8)
                    } else if packet.starts(with: [1] + Array("vorbis".utf8)), packet.count >= 30 {
                        expected = [3] + Array("vorbis".utf8)
                    } else {
                        return
                    }
                    packet.removeAll(keepingCapacity: true)
                }
                if header[5] & 4 != 0 { return }
            }
        }
        guard let prefix = read(0, 10) else { return tags }
        if prefix.starts(with: "ID3".utf8), (2...4).contains(prefix[3]), prefix[5] & 0xc0 == 0 {
            let version = prefix[3], span = be(prefix[6..<10], sync: true)
            guard span > 0, span <= end - 10 else { return tags }
            let header = version == 2 ? 6 : 10
            var p = 10
            while p <= 10 + span - header, let h = read(p, header), h[0] != 0 {
                let key = String(decoding: h.prefix(version == 2 ? 3 : 4), as: UTF8.self)
                let n = version == 2 ? be(h[3..<6]) : be(h[4..<8], sync: version == 4)
                p += header
                guard n > 0, n <= 10 + span - p else { break }
                defer { p += n }
                guard version == 2 || h[9] == 0 else { continue }
                if findCover && key == (version == 2 ? "PIC" : "APIC") {
                    attachedPicture(p, n, short: version == 2)
                    continue
                }
                // Searching for APIC must not change the resolved audio
                // fields when duplicate or damaged frames follow the pair.
                let code = key == (version == 2 ? "TRC" : "TSRC")
                let custom = key == (version == 2 ? "TXX" : "TXXX")
                guard code || custom || ((tags.title == nil || tags.artist == nil)
                      && ["TIT2", "TPE1", "TT2", "TP1"].contains(key)),
                      n <= (code || custom ? 152 : 1024), let data = read(p, n), data[0] <= 3 else { continue }
                let encoding: [String.Encoding] = [.isoLatin1, .utf16, .utf16BigEndian, .utf8]
                let raw = String(bytes: data.dropFirst(), encoding: encoding[Int(data[0])])
                if code { acceptCode(raw); continue }
                if custom {
                    // FFmpeg and other encoders write ISRC as an explicitly
                    // named user text field. Do not scan arbitrary values.
                    if let raw, let separator = raw.firstIndex(of: "\0"),
                       raw[..<separator].uppercased() == "ISRC" {
                        acceptCode(String(raw[raw.index(after: separator)...].drop(while: { $0 == "\u{feff}" })))
                    }
                    continue
                }
                if key == "TIT2" || key == "TT2" { acceptTitle(raw) }
                else { acceptArtist(raw) }
            }
        } else if prefix[4..<8].elementsEqual("ftyp".utf8) {
            // M4A. Skip mdat even if moov follows the audio.
            func boxes(_ start: Int, _ stop: Int, _ level: Int) {
                var p = start
                while p <= stop - 8, let h = read(p, 8) {
                    var n = be(h[0..<4])
                    let key = be(h[4..<8])
                    if n == 1 {
                        guard p <= stop - 16, let extra = read(p + 8, 8) else { return }
                        let length = extra.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                        guard let extended = Int(exactly: length), extended >= 16, extended <= stop - p else { return }
                        p += 8
                        n = extended - 8
                    } else if n == 0 { n = stop - p }
                    guard n >= 8, n <= stop - p else { return }
                    defer { p += n }
                    switch (level, key) {
                    case (0, 0x6d6f6f76), (1, 0x75647461), (3, 0x696c7374):
                        boxes(p + 8, p + n, level + 1)
                    case (2, 0x6d657461):
                        boxes(p + 12, p + n, 3)
                    case (4, 0x2d2d2d2d): // iTunes ----:com.apple.iTunes:ISRC
                        guard (64...192).contains(n), let atoms = read(p + 8, n - 8) else { continue }
                        var position = 0
                        func child(_ name: String, prefix: Int) -> ArraySlice<UInt8>? {
                            guard position <= atoms.count - prefix else { return nil }
                            let length = be(atoms[position..<(position + 4)])
                            guard length >= prefix, length <= atoms.count - position,
                                  atoms[(position + 4)..<(position + 8)].elementsEqual(name.utf8) else { return nil }
                            defer { position += length }
                            return atoms[(position + prefix)..<(position + length)]
                        }
                        guard child("mean", prefix: 12)?.elementsEqual("com.apple.iTunes".utf8) == true,
                              child("name", prefix: 12)?.elementsEqual("ISRC".utf8) == true,
                              let field = child("data", prefix: 16), position == atoms.count else { continue }
                        acceptCode(String(bytes: field, encoding: .utf8))
                    case (4, 0x636f7672) where findCover && tags.picture == nil: // covr > data
                        guard n > 24, let atom = read(p + 8, 16) else { continue }
                        let size = be(atom[0..<4]), kind = be(atom[8..<12])
                        guard size > 16, size <= n - 8, atom[4..<8].elementsEqual("data".utf8),
                              kind == 13 || kind == 14 else { continue }
                        picture(3, p + 24, size - 16)
                    case (4, 0xa96e616d), (4, 0xa9415254):
                        guard n > 24, n <= 1048, let payload = read(p + 8, n - 8),
                              be(payload[0..<4]) == payload.count,
                              payload[4..<8].elementsEqual("data".utf8), be(payload[8..<12]) == 1 else { continue }
                        let value = String(bytes: payload.dropFirst(16), encoding: .utf8)
                        if key == 0xa96e616d { acceptTitle(value) } else { acceptArtist(value) }
                    default: continue
                    }
                }
            }
            boxes(0, end, 0)
        } else if prefix.starts(with: "OggS".utf8) {
            readOgg()
            return tags
        } else if prefix.starts(with: "fLaC".utf8) {
            var p = 4
            var readComments = false
            while let h = read(p, 4) {
                let n = be(h[1..<4])
                p += 4
                guard n <= end - p else { break }
                if findCover, h[0] & 127 == 6 { flacPicture(p, n) }
                if !readComments, h[0] & 127 == 4, let block = read(p, n) {
                    readComments = true
                    readCommentsBlock(block)
                    if !findCover || tags.picture?.front == true { break }
                }
                if h[0] & 128 != 0 { break }
                p += n
            }
        }
        if tags.title == nil || tags.artist == nil, let tail = read(end - 128, 128), tail.starts(with: "TAG".utf8) {
            if tags.title == nil { acceptTitle(String(bytes: tail[3..<33], encoding: .isoLatin1)) }
            if tags.artist == nil { acceptArtist(String(bytes: tail[33..<63], encoding: .isoLatin1)) }
        }
        return tags
    }
}
