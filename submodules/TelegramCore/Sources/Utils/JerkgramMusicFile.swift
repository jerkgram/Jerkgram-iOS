import Foundation

public extension TelegramMediaFile {
    var jerkgramMusicMetadata: JerkgramMusicMetadata {
        for attribute in self.attributes {
            if case let .Audio(false, _, title, performer, _) = attribute {
                return .clean(title: title, artist: performer, filename: self.fileName)
            }
        }
        return .clean(title: nil, artist: nil, filename: self.fileName)
    }
}

/// A profile can be laid out at display frequency. Keep one normalized
/// result on the owning view, never in the file, account or search index.
public final class JerkgramMusicLabel {
    private weak var file: TelegramMediaFile?
    private var fields: JerkgramMusicMetadata?

    public init() {}

    public func metadata(for file: TelegramMediaFile) -> JerkgramMusicMetadata {
        if self.file === file, let fields = self.fields { return fields }
        let fields = file.jerkgramMusicMetadata
        self.file = file
        self.fields = fields
        return fields
    }
}
