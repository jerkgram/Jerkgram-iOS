import Foundation
import Postbox

public class ConsumableContentMessageAttribute: MessageAttribute {
    public let consumed: Bool
    let playbackAcknowledged: Bool
    
    public init(consumed: Bool, playbackAcknowledged: Bool = false) {
        self.consumed = consumed
        self.playbackAcknowledged = consumed && playbackAcknowledged
    }
    
    required public init(decoder: PostboxDecoder) {
        self.consumed = decoder.decodeInt32ForKey("c", orElse: 0) != 0
        self.playbackAcknowledged = self.consumed && decoder.decodeInt32ForKey("jpa", orElse: 0) == 1
    }
    
    public func encode(_ encoder: PostboxEncoder) {
        encoder.encodeInt32(self.consumed ? 1 : 0, forKey: "c")
        if self.playbackAcknowledged { encoder.encodeInt32(1, forKey: "jpa") }
    }
}
