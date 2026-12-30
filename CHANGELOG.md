[English](CHANGELOG.md) · [Русский](CHANGELOG_RU.md)　/　[All releases](https://github.com/jerkgram/Jerkgram-iOS/releases)

# Jerkgram 2.0.0

**Stable · Build 243 · Telegram for iOS 13.5 · iOS 15+**

Changes since [1.3.1, Build 203](https://github.com/jerkgram/Jerkgram-iOS/releases/tag/v1.3.1). [Release files](https://github.com/jerkgram/Jerkgram-iOS/releases/tag/v2.0.0) · [Source comparison](https://github.com/jerkgram/Jerkgram-iOS/compare/v1.3.1...v2.0.0)

## Start here

**Updating from 1.3.1** · Existing supported preferences and exceptions carry over. Story views and read receipts start with their previous behavior and can now be changed independently.

**Fresh installation** · Turn on the features you want in **Settings → Jerkgram**. The music player, automatic cover lookup, local history, extra profile details, seasonal effects and new chat layout options are off by default. Usage statistics are on by default. You can turn them off in **About Jerkgram**.

## Music

- Open music and audio files in Jerkgram’s optional player from chats, search, shared media and profiles. Voice messages keep the standard player.
- Move between the mini-player, artwork, queue and full screen. Shuffle, reverse the queue or repeat a track.
- Tap a timed lyric to seek. When available, follow individual words, adjust timing in half-second steps and save a preferred match. Online lyrics and cover lookup have separate controls.
- Fast scrubbing now uses the last position you choose. Fixed stale artwork after track changes and lyrics losing sync while the AirPlay picker is open.
- Choose a blurred or animated background. Animation adapts to Low Power Mode and temperature. When the device gets too hot, the player switches to blur until it cools down.

## Chats and messages

- In supported groups and topics, select an author’s messages beyond 10,000 results, mute their notifications or hide their messages. Large selections show progress.
- Hide the stories bar in Chats and Archive, hide the recording button or expand channel posts. Choose separately for each account.
- Disable automatic Markdown to send characters such as `******` exactly as typed. Manual formatting and the optional keyboard toolbar remain available.
- Double-tap an editable message of your own to change it. Fixed keyboard behavior when swiping back and opening message menus.
- Manage local tags in Saved Messages, including custom emoji. Filtering by a tag is available separately from text search.

## Local history and export

> [!WARNING]
> **Delete for the other person** requests deletion of the original conversation **for both people** in Telegram. The local copies stay on this device only. If you accept an incomplete copy, messages with unavailable attachments are skipped in full, including their captions.

- In private cloud chats, check which messages and files can be kept before confirming. Review the counts and cancel during the five-second countdown.
- Export a supported cloud chat from its profile. Choose HTML or JSON, a date range and attachment types. The export is for reading or processing. Use a Jerkgram backup for restoring data.
- Improved attachment verification, interrupted operations and selective cleanup. Local copies remain subject to retention settings and manual cleanup.
- Backups now include more appearance preferences, tab settings and local tag associations.

## Appearance and privacy

- Import TTF, OTF, TTC and OTC fonts from Files. Preview them or return to the system font.
- Choose which bottom tabs to show, preview avatar decorations and adjust the intensity and placement of seasonal effects.
- Fixed disappearing snow under pop-ups, overlapping results in exception lists and inconsistent avatar decorations when switching apps.
- Control anonymous story viewing separately from message read receipts, with exceptions per person. Ask for confirmation before viewing a story or placing a call.
- Choose Ghost Mode on the sign-in screen. Additional Jerkgram tabs for profile history, presence, gift history and personal channels are disabled.

## Recording, files and iOS

- Prefer the built-in microphone with headphones connected, separately for calls, voice chats, voice notes, video and round video messages.
- Start round videos with the rear camera, pause and resume recording, or crop a clip of up to 60 seconds from Photos.
- Save eligible photos and videos purchased with Stars to Photos. **Burn** consumes a one-time view or starts the media timer without opening the content. Confirming sends a view receipt even in Ghost Mode.
- Improved launch and widget compatibility on iOS 15, selection of multiple files, iCloud documents and recovery after cancellation.

[Installation and verification](docs/RELEASES.md) · [Earlier versions](docs/HISTORY.md) · [Report a problem](https://github.com/jerkgram/Jerkgram-iOS/issues/new/choose)
