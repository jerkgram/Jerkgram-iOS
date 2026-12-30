import Foundation
import UIKit
import SettingsUI

/// One main-application lifetime. No account, scene or user identifiers.
@MainActor final class JerkgramAnalyticsV3Bridge {
    static let shared = JerkgramAnalyticsV3Bridge()
    private let collector = JerkgramAnalyticsV3(preference: .shared, defaults: .standard)
    private var started = false

    func bootstrap(evidence: JerkgramInstallationProbe.Evidence) {
        guard !self.started, UIApplication.shared.isProtectedDataAvailable,
              let domain = Bundle.main.bundleIdentifier else { return }
        self.started = true
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let metadata = JerkgramAnalyticsV3.Metadata(
            appVersion: Bundle.main.object(forInfoDictionaryKey: "JerkgramProductTechnicalVersion") as? String ?? "",
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            osVersion: UIDevice.current.systemVersion,
            osMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        )
        self.collector.start(metadata: metadata, evidence: evidence,
            directory: support?.appendingPathComponent("Jerkgram/Analytics", isDirectory: true), domainName: domain)
    }

    func didBecomeActive() {
        // A locked background launch could not read defaults. Once unlocked,
        // recover a known choice but never reinterpret it as a new install.
        if !self.started { self.bootstrap(evidence: .unknown) }
        if self.started { self.collector.didBecomeActive() }
    }

    func didResignActive() { if self.started { self.collector.didResignActive() } }
    func didEnterBackground() { if self.started { self.collector.didEnterBackground() } }
}
