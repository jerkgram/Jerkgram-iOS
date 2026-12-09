import Foundation
import UIKit
import TelegramPresentationData

// MARK: Jerkgram ANALYTICS_V3_BRIDGE
// Snapshot installation evidence before migration and account writes, but wait
// until migration completes before initializing the sole telemetry collector.
final class JerkgramAnalyticsV3Bridge {
    static let shared = JerkgramAnalyticsV3Bridge()
    private var bootstrapped = false
    private var initialized = false
    private var installationEvidence: JerkgramAnalyticsV3.InstallationEvidence = .unknown
    private var preferenceObserver: NSObjectProtocol?
    private var preferenceWillDisableObserver: NSObjectProtocol?
    private static let enabledKey = "jerkgram.telemetry.anonymous.enabled"
    private static let legacyKeys = [
        "jerkgram.telemetry.secret.v1", "jerkgram.telemetry.firstDate.v1",
        "jerkgram.telemetry.installReceipt.v1", "jerkgram.telemetry.installReported.v1",
        "jerkgram.telemetry.lastSuccess.v1", "jerkgram.telemetry.lastAttempt.v2",
        "jerkgram.telemetry.opens.day", "jerkgram.telemetry.opens.count",
        "jerkgram.telemetry.anonymous.enabled", "jerkgram.runtime.namespaceMigration.v1"
    ]

    private static var enabled: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: Self.enabledKey) == nil ? true : defaults.bool(forKey: Self.enabledKey)
    }

    func bootstrap(appGroupURL: URL?) {
        guard !self.bootstrapped else { return }
        self.bootstrapped = true
        let defaults = UserDefaults.standard
        let userDirectories = [FileManager.SearchPathDirectory.documentDirectory, .applicationSupportDirectory].compactMap {
            FileManager.default.urls(for: $0, in: .userDomainMask).first
        }
        self.installationEvidence = JerkgramAnalyticsV3InstallationProbe.classify(
            bundleIdentityAvailable: Bundle.main.bundleIdentifier != nil,
            legacyEvidence: Self.legacyKeys.contains { defaults.object(forKey: $0) != nil },
            appGroupURL: appGroupURL,
            userDirectories: userDirectories
        )
        // Device model and region were optional fields in the existing v3
        // envelope; do not collect or submit them from the app.
        JerkgramAnalyticsV3.shared.configure(metadata: JerkgramAnalyticsV3.Metadata(
            appVersion: JerkgramReleaseIdentity.technicalVersion,
            build: JerkgramReleaseIdentity.build,
            osVersion: UIDevice.current.systemVersion,
            osMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        ))
    }

    // Called after the legacy defaults namespace migration, before lifecycle
    // events. No initialization or persistent collector writes before consent
    // migration (an old OFF must not transiently become ON).
    func synchronizeConsent() {
        if !self.initialized {
            self.initialized = true
            JerkgramAnalyticsV3.shared.initialize(enabled: Self.enabled, evidence: self.installationEvidence)
            self.preferenceWillDisableObserver = NotificationCenter.default.addObserver(
                forName: Notification.Name("JerkgramTelemetryPreferenceWillDisable"), object: nil, queue: nil
            ) { _ in
                JerkgramAnalyticsV3.shared.stopSendingImmediately()
            }
            self.preferenceObserver = NotificationCenter.default.addObserver(
                forName: Notification.Name("JerkgramTelemetryPreferenceChanged"), object: nil, queue: nil
            ) { _ in
                JerkgramAnalyticsV3.shared.setEnabled(Self.enabled)
            }
        } else {
            JerkgramAnalyticsV3.shared.setEnabled(Self.enabled)
        }
    }

    func didBecomeActive() { JerkgramAnalyticsV3.shared.didBecomeActive() }
    func didResignActive() { JerkgramAnalyticsV3.shared.didResignActive() }
    func didEnterBackground() { JerkgramAnalyticsV3.shared.didEnterBackground() }
}
