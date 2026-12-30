import CoreText
import Foundation
import UIKit

fileprivate struct JerkgramTypeface {
    typealias Face = JerkgramFontIndex.Face
    let descriptor: CTFontDescriptor
    let info: Face
    let weightAxis: ClosedRange<CGFloat>?

    static func decode(_ data: Data) throws -> [Self] {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor],
              !descriptors.isEmpty, descriptors.count <= JerkgramFontIndex.maxFaces else { throw JerkgramFontError.invalid }
        return try descriptors.map { descriptor in
            let font = CTFontCreateWithFontDescriptor(descriptor, 17, nil)
            let family = CTFontCopyFamilyName(font) as String
            let name = CTFontCopyPostScriptName(font) as String
            let traits = CTFontGetSymbolicTraits(font)
            let weight = ((CTFontCopyTraits(font) as NSDictionary)[kCTFontWeightTrait] as? NSNumber)?.doubleValue ?? 0
            let letters = CTFontCopyCharacterSet(font) as CharacterSet
            guard Face.valid(family), Face.valid(name), weight.isFinite,
                  CTFontGetGlyphCount(font) > 0, !traits.contains(.traitColorGlyphs),
                  !letters.intersection(.letters).isEmpty,
                  usable(font as UIFont) else { throw JerkgramFontError.invalid }
            let axes = CTFontCopyVariationAxes(font) as? [NSDictionary] ?? []
            var range: ClosedRange<CGFloat>?
            for axis in axes {
                if (axis[kCTFontVariationAxisIdentifierKey] as? NSNumber)?.uint32Value == 0x77676874,
                   let lower = (axis[kCTFontVariationAxisMinimumValueKey] as? NSNumber)?.doubleValue,
                   let upper = (axis[kCTFontVariationAxisMaximumValueKey] as? NSNumber)?.doubleValue,
                   lower.isFinite, upper.isFinite, lower < upper {
                    range = CGFloat(lower) ... CGFloat(upper)
                }
            }
            return Self(descriptor: descriptor, info: Face(family: family, postScript: name, weight: weight,
                italic: traits.contains(.traitItalic), variable: range != nil), weightAxis: range)
        }
    }

    private static func metrics(_ font: UIFont) -> JerkgramFontMetrics {
        JerkgramFontMetrics(size: font.pointSize, height: font.lineHeight, ascent: font.ascender,
                            descent: -font.descender, leading: font.leading, cap: font.capHeight, x: font.xHeight)
    }

    static func usable(_ font: UIFont) -> Bool {
        metrics(font).usable
    }

    static func fitted(_ raw: UIFont, size: CGFloat, weight: UIFont.Weight) -> UIFont? {
        let system = metrics(UIFont.systemFont(ofSize: size, weight: weight))
        guard let adjusted = metrics(raw).fittedSize(relativeTo: system) else { return nil }
        let face = adjusted == raw.pointSize ? raw : raw.withSize(adjusted)
        guard face.fontName == raw.fontName, metrics(face).fits(system) else { return nil }
        return face
    }

    private static func variation(_ weight: UIFont.Weight) -> CGFloat {
        switch weight {
        case .ultraLight: return 100
        case .thin: return 200
        case .light: return 300
        case .regular: return 400
        case .medium: return 500
        case .semibold: return 600
        case .bold: return 700
        case .heavy: return 800
        case .black: return 900
        default: return 400 + weight.rawValue * 750
        }
    }

    func resolve(size: CGFloat, weight: UIFont.Weight) -> UIFont? {
        var face = descriptor
        if let range = weightAxis {
            let value = min(range.upperBound, max(range.lowerBound, Self.variation(weight)))
            face = CTFontDescriptorCreateCopyWithVariation(face, NSNumber(value: 0x77676874), value)
        }
        let font = CTFontCreateWithFontDescriptor(face, size, nil) as UIFont
        return Self.fitted(font, size: size, weight: weight)
    }
}

/// A snapshot owns its own bounded cache. In-flight background layouts can finish using the old
/// snapshot, but can never publish their UIFont into a newer selection.
private final class JerkgramFontSnapshot {
    private struct Key: Hashable {
        let size: CGFloat
        let weight: CGFloat
        let italic: Bool
        let tabular: Bool
        let alternateDollar: Bool
    }

    let choice: JerkgramFontChoice
    let faces: [JerkgramTypeface]
    private let lock = NSLock()
    // A validated key with no matching face or unsafe metrics is a hit
    // too. Keep it in the same bounded ring as a successful resolution.
    private struct Entry { let font: UIFont? }
    private var cache: [Key: Entry] = [:]
    private var slots: [Key] = []
    private var nextSlot = 0

    init(choice: JerkgramFontChoice, faces: [JerkgramTypeface]) {
        self.choice = choice
        self.faces = faces
    }

    func font(_ size: CGFloat, _ weight: UIFont.Weight, _ italic: Bool, tabular: Bool = false, alternateDollar: Bool = false) -> UIFont? {
        guard size.isFinite, size > 0, weight.rawValue.isFinite else { return nil }
        let key = Key(size: size, weight: weight.rawValue, italic: italic, tabular: tabular, alternateDollar: alternateDollar)
        lock.lock()
        let hit = cache[key]
        lock.unlock()
        if let hit { return hit.font }
        // CoreText can perform I/O. A concurrent layout may look up the
        // same key outside the lock, but both must use the first result.
        let font = resolve(size, weight, italic, tabular: tabular, alternateDollar: alternateDollar)
        lock.lock()
        defer { lock.unlock() }
        if let hit = cache[key] { return hit.font }
        if slots.count == 192 {
            cache.removeValue(forKey: slots[nextSlot])
            slots[nextSlot] = key
            nextSlot = (nextSlot + 1) % slots.count
        } else {
            slots.append(key)
        }
        cache[key] = Entry(font: font)
        return font
    }

    private func resolve(_ size: CGFloat, _ weight: UIFont.Weight, _ italic: Bool, tabular: Bool, alternateDollar: Bool) -> UIFont? {
        var font: UIFont
        switch choice {
        case .system: return nil
        case .rounded, .serif:
            let base = UIFont.systemFont(ofSize: size, weight: weight).fontDescriptor
            guard var descriptor = base.withDesign(choice == .rounded ? .rounded : .serif) else { return nil }
            if italic {
                guard let slanted = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.traitItalic)) else { return nil }
                descriptor = slanted
            }
            font = UIFont(descriptor: descriptor, size: size)
        case .imported:
            func score(_ face: JerkgramTypeface) -> Double {
                JerkgramFontIndex.distance(face.info, weight: Double(weight.rawValue), italic: italic)
            }
            guard let best = faces.min(by: { score($0) < score($1) }),
                  !italic || best.info.italic,
                  let resolved = best.resolve(size: size, weight: weight) else { return nil }
            font = resolved
        }
        if tabular || alternateDollar {
            font = Font.jerkgramNumberFeatures(font, tabular: tabular, alternateDollar: alternateDollar)
        }
        return font
    }
}

/// One authority for all accounts. No installation in the system or name-based process registration.
public enum JerkgramFonts {
    public struct Catalog {
        public let generation: UUID
        public let selection: JerkgramFontChoice
        public let families: [String]
        fileprivate let session: Session
        fileprivate let previews: [JerkgramFontChoice: UIFont]

        public func sample(_ choice: JerkgramFontChoice, size: CGFloat) -> UIFont? {
            guard size.isFinite, size > 0, let raw = previews[choice]?.withSize(size) else { return nil }
            return choice.isImport ? JerkgramTypeface.fitted(raw, size: size, weight: .regular) : raw
        }
    }

    public enum Request {
        case list
        case add([URL])
        case select(JerkgramFontChoice)
        case remove(String)
    }

    public static let catalogChanged = Notification.Name("JerkgramFonts.catalogChanged")
    private static let queue = DispatchQueue(label: "Jerkgram.Fonts", qos: .userInitiated)
    private static weak var session: Session?
    private static var loaded: JerkgramFontIndex?
    private static let lock = NSLock()
    private static var active: JerkgramFontSnapshot?
    private static var revision = 0

    fileprivate static func current() -> JerkgramFontSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    fileprivate static var currentRevision: Int {
        lock.lock()
        defer { lock.unlock() }
        return revision
    }

    private static func install(_ next: JerkgramFontSnapshot?) {
        lock.lock()
        active = next
        revision &+= 1
        lock.unlock()
    }

    private static func storage() throws -> JerkgramFontDisk {
        guard let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw JerkgramFontError.library
        }
        return JerkgramFontDisk(folder: root.appendingPathComponent("JerkgramFonts", isDirectory: true))
    }

    fileprivate typealias Faces = [String: [JerkgramTypeface]]

    // A settings screen keeps the decoded samples alive. Closing the last screen
    // releases the catalogue, leaving only the active family in memory.
    fileprivate final class Session {
        let generation: UUID
        let faces: Faces
        init(_ generation: UUID, faces: Faces) {
            self.generation = generation
            self.faces = faces
        }
    }

    private static func read(_ files: [JerkgramFontIndex.File], disk: JerkgramFontDisk) -> Faces {
        var result: Faces = [:]
        for file in files {
            guard let decoded = try? JerkgramTypeface.decode(disk.data(file)) else { continue }
            for face in file.faces {
                if let resolved = decoded.first(where: { $0.info.postScript == face.postScript }) {
                    result[face.family, default: []].append(resolved)
                }
            }
        }
        return result
    }

    private static func snapshot(_ choice: JerkgramFontChoice, faces: Faces) -> JerkgramFontSnapshot? {
        switch choice {
        case .system: return nil
        case .rounded, .serif: return JerkgramFontSnapshot(choice: choice, faces: [])
        case let .imported(family):
            guard let group = faces[family], !group.isEmpty else { return nil }
            return JerkgramFontSnapshot(choice: choice, faces: group)
        }
    }

    /// Called on Telegram's presentation load queue, before it creates the first chat or list.
    public static func restore() {
        queue.sync {
            guard loaded == nil, let disk = try? storage(), let index = try? disk.load() else { return }
            loaded = index
            if !index.files.isEmpty { disk.clean(index) }
            if let restored = snapshot(index.choice, faces: read(index.activeFiles(), disk: disk)) {
                install(restored)
                DispatchQueue.main.async { NotificationCenter.default.post(name: Font.jerkgramDidChange, object: nil) }
            }
        }
    }

    /// All mutations compare the catalogue shown to the user, including after Files or an alert.
    public static func perform(_ request: Request, generation: UUID?,
                               completion: @escaping (Result<Catalog, JerkgramFontError>) -> Void) {
        queue.async {
            do {
                let disk = try storage()
                let previous = try loaded ?? disk.load()
                loaded = previous
                var next = previous
                var additions: [UUID: Data] = [:]
                switch request {
                case .list: break
                default: guard generation == previous.generation else { throw JerkgramFontError.stale }
                }
                var groups: Faces
                if let session, session.generation == previous.generation {
                    groups = session.faces
                } else {
                    groups = read(previous.files, disk: disk)
                }
                switch request {
                case .list: break
                case let .select(choice):
                    next.choice = choice
                case let .remove(family):
                    next.remove(family)
                    groups.removeValue(forKey: family)
                case let .add(urls):
                    guard !urls.isEmpty, urls.count <= JerkgramFontIndex.maxFaces else { throw JerkgramFontError.limit }
                    for url in urls {
                        let data = try JerkgramFontDisk.source(url)
                        let faces = try JerkgramTypeface.decode(data)
                        let file = JerkgramFontIndex.File(id: UUID(), bytes: data.count, faces: faces.map(\.info))
                        let added = try next.add(file, identical: { stored in
                            try disk.data(stored) == data
                        })
                        for face in faces where added.contains(face.info) {
                            groups[face.info.family, default: []].append(face)
                        }
                        if added.count == faces.count { additions[file.id] = data }
                    }
                }
                let selected = snapshot(next.choice, faces: groups)
                if case .select = request, next.choice.isImport, selected == nil { throw JerkgramFontError.unavailable }
                let changed = next != previous
                if changed {
                    next.generation = UUID()
                    try disk.commit(next, additions: additions)
                    loaded = next
                }
                let appearance = next.choice != previous.choice || next.activeFiles() != previous.activeFiles()
                    || (selected?.choice != current()?.choice)
                if appearance { install(selected) }
                var previews: [JerkgramFontChoice: UIFont] = [.system: UIFont.systemFont(ofSize: 17)]
                for choice in [JerkgramFontChoice.rounded, .serif] + next.families.map(JerkgramFontChoice.imported) {
                    previews[choice] = snapshot(choice, faces: groups)?.font(17, .regular, false)
                }
                let samples = Session(next.generation, faces: groups)
                session = samples
                let catalog = Catalog(generation: next.generation, selection: selected?.choice ?? .system,
                                      families: next.families, session: samples, previews: previews)
                DispatchQueue.main.async {
                    if appearance { NotificationCenter.default.post(name: Font.jerkgramDidChange, object: nil) }
                    if changed { NotificationCenter.default.post(name: catalogChanged, object: catalog.generation) }
                    completion(.success(catalog))
                }
            } catch {
                let issue = error as? JerkgramFontError ?? .unavailable
                DispatchQueue.main.async { completion(.failure(issue)) }
            }
        }
    }
}

public extension Font {
    static let jerkgramDidChange = Notification.Name("JerkgramFonts.didChange")
    static var jerkgramRevision: Int { JerkgramFonts.currentRevision }

    /// Direct UIKit routes (including the music player) use exactly the same resolution as Display.
    static func jerkgram(ofSize size: CGFloat, weight: UIFont.Weight = .regular, italic: Bool = false) -> UIFont {
        if let font = jerkgramReplacement(size, weight: weight, italic: italic) { return font }
        let system = UIFont.systemFont(ofSize: size, weight: weight)
        if italic, let descriptor = system.fontDescriptor.withSymbolicTraits(system.fontDescriptor.symbolicTraits.union(.traitItalic)) {
            return UIFont(descriptor: descriptor, size: size)
        }
        return system
    }

    static func jerkgramBoldItalic(_ size: CGFloat) -> UIFont {
        if let font = jerkgramEmphasis(size, weight: .bold, italic: true) { return font }
        if let descriptor = UIFont.systemFont(ofSize: size).fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]) {
            return UIFont(descriptor: descriptor, size: size)
        }
        return UIFont.italicSystemFont(ofSize: size)
    }

    /// Rich text needs a distinct emphasis face. A regular-only import must never erase a bold span.
    static func jerkgramEmphasis(_ size: CGFloat, weight: UIFont.Weight, italic: Bool = false) -> UIFont? {
        guard let active = JerkgramFonts.current() else { return nil }
        guard let candidate = active.font(size, weight, italic),
              candidate.fontDescriptor.symbolicTraits.contains(.traitItalic) == italic else { return nil }
        if active.choice.isImport {
            let base = active.font(size, .regular, italic)
            guard candidate != base, candidate.fontDescriptor.symbolicTraits.contains(.traitBold) ||
                (((CTFontCopyTraits(candidate as CTFont) as NSDictionary)[kCTFontWeightTrait] as? NSNumber)?.doubleValue ?? 0) >= 0.27 else {
                return nil
            }
        }
        return candidate
    }

    /// The editor reads italic from the rendered face on the way back to its document model.
    /// A file containing only italic or bold styles cannot stand in for unformatted editor text.
    static func jerkgramEditorFont(_ size: CGFloat, weight: UIFont.Weight = .regular, italic: Bool = false) -> UIFont? {
        guard let font = jerkgramReplacement(size, weight: weight, italic: italic) else { return nil }
        let traits = font.fontDescriptor.symbolicTraits
        guard traits.contains(.traitItalic) == italic else { return nil }
        if weight == .regular && traits.contains(.traitBold) { return nil }
        return font
    }

    static func jerkgramReplacement(_ size: CGFloat, weight: UIFont.Weight = .regular, italic: Bool = false,
                                    tabular: Bool = false, alternateDollar: Bool = false) -> UIFont? {
        JerkgramFonts.current()?.font(size, weight, italic, tabular: tabular, alternateDollar: alternateDollar)
    }
}
