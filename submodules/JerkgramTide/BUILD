load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

swift_library(
    name = "JerkgramTide",
    module_name = "JerkgramTide",
    srcs = glob(["Core/*.swift", "UI/*.swift"]),
    deps = [
        "//submodules/AccountContext",
        "//submodules/AudioFeatureExtraction",
        "//submodules/Display",
        "//submodules/MediaPlayer:UniversalMediaPlayer",
        "//submodules/PhotoResources",
        "//submodules/SSignalKit/SwiftSignalKit",
        "//submodules/TelegramCore",
        "//submodules/TelegramUI/Components/MediaManager/PeerMessagesMediaPlaylist",
        "//submodules/TelegramUI/Components/PeerInfo/ProfileMusicAnalysis",
        "//submodules/TelegramUIPreferences",
    ],
    visibility = [
        "//submodules/TelegramUI:__pkg__",
        "//submodules/TelegramUI/Components/MediaPlaybackHeaderPanelComponent:__pkg__",
        "//submodules/ChatListUI:__pkg__",
        "//submodules/TelegramUI/Components/PeerInfo/PeerInfoPanes:__pkg__",
        "//submodules/TelegramUI/Components/PeerInfo/PeerInfoScreen:__pkg__",
        "//submodules/TelegramUI/Components/PeerInfo/ProfileScreen:__pkg__",
    ],
)
