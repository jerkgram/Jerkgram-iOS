import Foundation
import TelegramCore
import TelegramPresentationData
import TelegramStringFormatting

private enum JerkgramProfileMetadataPolicy {
    // Production DC locations: https://docs.pyrogram.org/faq/what-are-the-ip-addresses-of-telegram-data-centers
    // This identifies avatar storage, never the person's location or phone country.
    static func avatarDataCenterText(_ id: Int, isRussian: Bool) -> String {
        let country: String
        switch id {
        case 1, 3:
            country = isRussian ? "США" : "USA"
        case 2, 4:
            country = isRussian ? "Нидерланды" : "Netherlands"
        case 5:
            country = isRussian ? "Сингапур" : "Singapore"
        default:
            return String(id)
        }
        return "\(id) · \(country)"
    }

    static func showMutualContact(isMutual: Bool, isSelf: Bool, isBot: Bool) -> Bool {
        return isMutual && !isSelf && !isBot
    }

    static func registrationMonth(_ value: String, currentYear: Int) -> (month: Int, year: Int)? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let month = Int(parts[0]), let year = Int(parts[1]),
              (1 ... 12).contains(month), (2013 ... max(2013, currentYear)).contains(year) else {
            return nil
        }
        return (month, year)
    }

    // Offline observations from lastochkin-group/telegram-account-age-estimator/ages.json.
    // These are empirical samples, not Telegram guarantees. Do not extrapolate.
    private static let anchors: [(id: Int64, year: Int)] = [
        (2_768_409, 2013), (7_679_610, 2013), (11_538_514, 2014),
        (15_835_244, 2014), (23_646_077, 2014), (38_015_510, 2014),
        (44_634_663, 2014), (46_145_305, 2014), (54_845_238, 2014),
        (63_263_518, 2014), (101_260_938, 2015), (101_323_197, 2015),
        (103_151_531, 2015), (103_258_382, 2015), (109_393_468, 2015),
        (111_220_210, 2015), (112_594_714, 2015), (116_812_045, 2015),
        (122_600_695, 2015), (124_872_445, 2015), (125_828_524, 2015),
        (130_029_930, 2015), (133_909_606, 2015), (143_445_125, 2015),
        (148_670_295, 2016), (152_079_341, 2016), (157_242_073, 2015),
        (171_295_414, 2016), (181_783_990, 2016), (222_021_233, 2016),
        (225_034_354, 2016), (278_941_742, 2016), (285_253_072, 2016),
        (294_851_037, 2016), (297_621_225, 2016), (328_594_461, 2016),
        (337_808_429, 2017), (341_546_272, 2017), (352_940_995, 2017),
        (369_669_043, 2017), (400_169_472, 2017), (805_158_066, 2019),
        (1_974_255_900, 2021), (5_520_018_289, 2024)
    ]

    static func estimatedYears(userId: Int64) -> ClosedRange<Int>? {
        guard let first = self.anchors.first, let last = self.anchors.last,
              userId >= first.id, userId <= last.id else {
            return nil
        }
        // Report years rather than inventing a precise month. Non-monotonic
        // observations deliberately produce a range instead of a negative slope.
        if let exact = self.anchors.first(where: { $0.id == userId }) {
            return exact.year ... exact.year
        }
        for index in 1 ..< self.anchors.count where userId < self.anchors[index].id {
            let a = self.anchors[index - 1].year
            let b = self.anchors[index].year
            return min(a, b) ... max(a, b)
        }
        return nil
    }
}

public struct JerkgramProfileMetric {
    public let id: String
    public let label: String
    public let value: String
    public let copyable: Bool
}

public func jerkgramProfileMetrics(options: Set<JerkgramOption>, peer: EnginePeer, cachedData: EngineCachedPeerData?, accountPeerId: EnginePeer.Id, strings: PresentationStrings) -> [JerkgramProfileMetric] {
    guard options.contains(.profileEnabled) else { return [] }
    let localized = strings.jerkgram
    var result: [JerkgramProfileMetric] = []
    if case let .user(user) = peer, JerkgramProfileMetadataPolicy.showMutualContact(isMutual: user.flags.contains(.mutualContact), isSelf: user.id == accountPeerId, isBot: user.botInfo != nil) {
        result.append(JerkgramProfileMetric(id: "contact", label: localized.profileContact, value: localized.mutualContact, copyable: false))
    }
    if options.contains(.showIds) {
        let peerId = peer.id.id._internalGetInt64Value()
        let idText: String
        if case .channel = peer {
            idText = "-100" + String(peerId)
        } else {
            idText = String(peerId)
        }
        result.append(JerkgramProfileMetric(id: "id", label: "Telegram ID", value: idText, copyable: true))
    }
    if options.contains(.showDCs), let resource = peer.smallProfileImage?.resource as? CloudPeerPhotoSizeMediaResource {
        let value = JerkgramProfileMetadataPolicy.avatarDataCenterText(resource.datacenterId, isRussian: localized.languageCode == "ru")
        result.append(JerkgramProfileMetric(id: "dc", label: "DC", value: value, copyable: true))
    }
    if options.contains(.showRegistration), case let .user(user) = peer, user.botInfo == nil, !user.isDeleted {
        let currentYear = Calendar(identifier: .gregorian).component(.year, from: Date())
        let reportedValue = (cachedData as? CachedUserData)?.peerStatusSettings?.registrationDate
        if let reported = reportedValue.flatMap({ JerkgramProfileMetadataPolicy.registrationMonth($0, currentYear: currentYear) }) {
            let value = stringForMonth(strings: strings, month: Int32(reported.month - 1), ofYear: Int32(reported.year - 1900))
            result.append(JerkgramProfileMetric(id: "registration", label: localized.registrationDate, value: value, copyable: true))
        } else if let range = JerkgramProfileMetadataPolicy.estimatedYears(userId: user.id.id._internalGetInt64Value()) {
            let value = range.lowerBound == range.upperBound ? "≈ \(range.lowerBound)" : "≈ \(range.lowerBound)–\(range.upperBound)"
            result.append(JerkgramProfileMetric(id: "registration", label: localized.registrationEstimate, value: value, copyable: true))
        }
    }
    return result
}
