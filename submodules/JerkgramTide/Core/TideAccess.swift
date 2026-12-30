/// A pending decision permits local transport only. No disk lyrics, manual
/// results or automatic lookup until the selected message and peer are known.
enum TideAccess: Equatable {
    case unknown, blocked, allowed

    static func user(peerProtected: Bool?, myProtection: Bool?) -> Self {
        if peerProtected == true || myProtection == true { return .blocked }
        guard peerProtected == false, myProtection == false else { return .unknown }
        return .allowed
    }
}
