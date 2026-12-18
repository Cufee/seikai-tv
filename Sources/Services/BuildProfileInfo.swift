import Foundation

/// Reads `embedded.mobileprovision` on sideloaded free Personal Team builds to show the 7-day expiry date.
public struct BuildProfileInfo: Sendable {
    public let expirationDate: Date?
    public let teamName: String?
    public let bundleId: String

    public var daysRemaining: Int? {
        guard let exp = expirationDate else { return nil }
        return max(0, Int(ceil(exp.timeIntervalSinceNow / 86_400)))
    }

    public var hoursRemaining: Int? {
        guard let exp = expirationDate else { return nil }
        return max(0, Int(ceil(exp.timeIntervalSinceNow / 3_600)))
    }

    public var isExpiringSoon: Bool {
        guard let hrs = hoursRemaining else { return false }
        return hrs <= 48
    }

    public static func loadCurrent() -> BuildProfileInfo {
        let bundleId = Bundle.main.bundleIdentifier ?? "org.example.seikai"
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let xmlStart = data.range(of: Data("<?xml".utf8))?.lowerBound,
              let xmlEnd = data.range(of: Data("</plist>".utf8))?.upperBound,
              let plist = try? PropertyListSerialization.propertyList(
                from: data[xmlStart..<xmlEnd],
                format: nil
              ) as? [String: Any] else {
            return BuildProfileInfo(expirationDate: nil, teamName: nil, bundleId: bundleId)
        }
        return BuildProfileInfo(
            expirationDate: plist["ExpirationDate"] as? Date,
            teamName: plist["TeamName"] as? String,
            bundleId: bundleId
        )
    }
}
