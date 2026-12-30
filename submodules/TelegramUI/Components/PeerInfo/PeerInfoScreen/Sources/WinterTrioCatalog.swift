// Generated from Winter Trio v1.0 by tools/winter/trio.py.
import Foundation
import SettingsUI

struct TrioClip {
    let name: String
    let frames: Int
    let digest: String
}

struct TrioArt {
    let side: CGFloat
    let anchor: CGPoint
    let hit: CGRect
    let polygon: [CGPoint]
    let motion: CGRect
    let entry: TrioClip
    let idle: TrioClip
    let ambient: [TrioClip]
    let tap: [TrioClip]
    let hide: TrioClip
    let restore: TrioClip

    static func art(_ choice: WinterSettings.Decoration) -> TrioArt {
        switch choice {
        case .cross, .pair: return ExclusiveArt.cross.art
        case .wired: return ExclusiveArt.wired.art
        case .kasumi: return ExclusiveArt.kasumi.art
        case .argent2: return ExclusiveArt.argent2.art
        case .chime:
            return TrioArt(side: 128.0, anchor: CGPoint(x: 416, y: 136),
                hit: CGRect(x: -69.0, y: 21.0, width: 44, height: 44),
                polygon: [],
                motion: CGRect(x: 55, y: 110, width: 379, height: 290),
                entry: TrioClip(name: "JGTrio1-chime-Entry", frames: 54, digest: "675e459ac316b2d9a864dc65570b0d9edea4a75d4bcf3c8cf404a6ad2b3d66d1"),
                idle: TrioClip(name: "JGTrio1-chime-Idle", frames: 1, digest: "343a254e57293642b6797c48c16f0b6af7bad65c9e20255ecd3d9c2a4b1f75f0"),
                ambient: [
                TrioClip(name: "JGTrio1-chime-Ambient-Swing", frames: 78, digest: "7d57ce738ccfe3cce15dbc8ecff3065f808990652ca8f8da034cfda2f37a0e68"),
                TrioClip(name: "JGTrio1-chime-Ambient-Glint", frames: 62, digest: "4798cb24a21b7c0d3b6c46ba3b0b13d846abfa7aa83ceb10852af1aa7d5d0625"),
                TrioClip(name: "JGTrio1-chime-Ambient-Bow", frames: 66, digest: "97b08cba3dedead2688aafa5a2e297a44f8930bb5f9bb71c9e16237e0c1df112")
            ],
                tap: [
                TrioClip(name: "JGTrio1-chime-Tap", frames: 88, digest: "b06ee2da7447031a3ed6e6cc539f1f4f154a173242e0541445a83b9bb1f64190"),
                TrioClip(name: "JGTrio1-chime-Tap-Spring", frames: 82, digest: "b2a96746ef9e8eccf446d4f1802550d7c52225b4548c4b7e736866cce3c7edbc"),
                TrioClip(name: "JGTrio1-chime-Tap-Glide", frames: 104, digest: "987c62f031726e58a99338f12fdba6b61186585bc3e6cf7ce8b26c2d1f81bef8")
            ],
                hide: TrioClip(name: "JGTrio1-chime-Hide", frames: 42, digest: "5f6a09b80d919a89737d5b7d564bc8bec64fadfd4308eeb910b47d2c753054bc"),
                restore: TrioClip(name: "JGTrio1-chime-Restore", frames: 60, digest: "5f5de1c051e87fbb759738a77d7001cf6a9c2fb83d7de8b7086500b59d67e285"))
        case .frost:
            return TrioArt(side: 160.0, anchor: CGPoint(x: 256.0, y: 256.0),
                hit: CGRect(x: -55.0, y: -75.0, width: 110, height: 55),
                polygon: [CGPoint(x: 0.0, y: 0.85), CGPoint(x: 0.08, y: 0.43), CGPoint(x: 0.26, y: 0.12), CGPoint(x: 0.44, y: 0.0), CGPoint(x: 0.62, y: 0.0), CGPoint(x: 0.84, y: 0.2), CGPoint(x: 1.0, y: 0.65), CGPoint(x: 1.0, y: 1.0), CGPoint(x: 0.85, y: 0.78), CGPoint(x: 0.72, y: 0.53), CGPoint(x: 0.51, y: 0.44), CGPoint(x: 0.29, y: 0.55), CGPoint(x: 0.14, y: 0.78), CGPoint(x: 0.0, y: 1.0)],
                motion: CGRect(x: 46, y: 24, width: 440, height: 427),
                entry: TrioClip(name: "JGTrio1-frost-Entry", frames: 63, digest: "5c961a35db6d00b01f2b4816cf9dd1eb4f4cb3a6a2374b26897ea6e978d135bd"),
                idle: TrioClip(name: "JGTrio1-frost-Idle", frames: 1, digest: "3216e3f7f8b6aae1023ea8ab2c6c8df9c9ad7e002d36218181414b31a656cd6a"),
                ambient: [
                TrioClip(name: "JGTrio1-frost-Ambient-Flurry", frames: 110, digest: "d3b56814f6f6cafbefb5b7776066143939c202193684b0741114570d28c5bfa5"),
                TrioClip(name: "JGTrio1-frost-Ambient-Glaze", frames: 80, digest: "0dc7d3d56d0483dc7b747f43044c20c03a6c20a5526621d8562a5122f2d6d77a"),
                TrioClip(name: "JGTrio1-frost-Ambient-Drift", frames: 92, digest: "605ef5ab99e92b71038bd37a487d59ebb99c37db825beb6fdaef3fe7ac7ccfcd")
            ],
                tap: [
                TrioClip(name: "JGTrio1-frost-Tap", frames: 138, digest: "742667a27ee080e5d68b94df9e0949457c625b0491f54129c7ecfd3c65fb33ba"),
                TrioClip(name: "JGTrio1-frost-Tap-Slide", frames: 104, digest: "d84fa5ab5fe413daf442ce91b8c5437aba7bf5d1eedc61b6d82e2934d1770cc6"),
                TrioClip(name: "JGTrio1-frost-Tap-Vortex", frames: 123, digest: "13e9ba0af161c5261b2386c6f582ed1b070e3ef6983b031859b3dcec37a38973")
            ],
                hide: TrioClip(name: "JGTrio1-frost-Hide", frames: 49, digest: "56924c90e06b3a75c98f630860f4d6d24bf96e32093263e178c0f9319dcb0e84"),
                restore: TrioClip(name: "JGTrio1-frost-Restore", frames: 68, digest: "b7f9d090ccd237eeaf9900c40d90230c2a0ed0d9886215417644f4c0ecc05e78"))
        case .pole:
            return TrioArt(side: 128.0, anchor: CGPoint(x: 104.0, y: 148.0),
                hit: CGRect(x: 24.0, y: 17.25, width: 44, height: 44),
                polygon: [],
                motion: CGRect(x: 86, y: 54, width: 359, height: 355),
                entry: TrioClip(name: "JGTrio1-pole-Entry", frames: 57, digest: "78f9e93f91bb9e0551dd3452125385b4b29219d49bb693e9560d48dd59acd430"),
                idle: TrioClip(name: "JGTrio1-pole-Idle", frames: 1, digest: "32b3c7809cd9558a3ebf77365e5103e3e8f0cbfd749fbda6d9a104661b636436"),
                ambient: [
                TrioClip(name: "JGTrio1-pole-Ambient-Light", frames: 75, digest: "2f7faf44a2dd082267f0655e6625a3161a3fea2953eae6ba01b0f721c8b88c48"),
                TrioClip(name: "JGTrio1-pole-Ambient-Bloom", frames: 78, digest: "283ff55f9d7105c433dd78362036675088d8977c99bde0b4d05a5ac5bd588fcb"),
                TrioClip(name: "JGTrio1-pole-Ambient-Stars", frames: 89, digest: "ff610b0652f1524ff8da780595bd8e0cd1a8183feb380ce8e9d2d2f11726d169")
            ],
                tap: [
                TrioClip(name: "JGTrio1-pole-Tap", frames: 97, digest: "cf0da84e63f4b6ae3cc883f9767cb46745e89a102390c1d77cbd20b856e2df28"),
                TrioClip(name: "JGTrio1-pole-Tap-Burst", frames: 103, digest: "c88e8adb183bc369afb0331d9997bb5fac4fce530d5dab2d8ac3f511de70e9fd"),
                TrioClip(name: "JGTrio1-pole-Tap-Orbit", frames: 114, digest: "5a7b4b5d83bcfd9d6354e3fc6b6841cca1ebbf2ef33966d67e0e354eac649fa8")
            ],
                hide: TrioClip(name: "JGTrio1-pole-Hide", frames: 48, digest: "1b86d81a8e8105068e664efc947732a6d644ca75067f7a1ee49278520ad58ecd"),
                restore: TrioClip(name: "JGTrio1-pole-Restore", frames: 61, digest: "af09210da78a9ee14c951efaf174727a5e58c98e1eeae882546e42f35dae2a61"))
        }
    }
}
