import Foundation

public protocol OverlayAudioPlayerController: AnyObject {
    /// Set before loading the view. A generic player can also display saved music.
    var presentsProfilePlaylist: Bool { get set }
}
