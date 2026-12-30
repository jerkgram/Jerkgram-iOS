import Foundation
import TelegramCore

/// Keep the lease through the last picker / encoder callback, even on cancellation.
final class JGMediaWorkspace {
    let directory: URL
    private let lease: EngineTempBox.Directory

    init?() {
        guard let lease = EngineTempBox.shared.protectedTempDirectory() else { return nil }
        self.lease = lease
        self.directory = URL(fileURLWithPath: lease.path, isDirectory: true)
        do {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: lease.path)
        } catch {
            return nil
        }
    }

    deinit {
        EngineTempBox.shared.dispose(self.lease)
    }
}
