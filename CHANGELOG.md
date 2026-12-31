[English](CHANGELOG.md) · [Русский](CHANGELOG_RU.md)　/　[All releases](https://github.com/jerkgram/Jerkgram-iOS/releases)

# Jerkgram 2.0.1

**Stable · Build 248 · Telegram for iOS 13.5 · iOS 15+**

Changes since [2.0.0, Build 243](https://github.com/jerkgram/Jerkgram-iOS/releases/tag/v2.0.0). [Release files](https://github.com/jerkgram/Jerkgram-iOS/releases/tag/v2.0.1) · [Source comparison](https://github.com/jerkgram/Jerkgram-iOS/compare/v2.0.0...v2.0.1)

## Launch and settings

**Startup after updating** · Fixed a launch issue when installing over Build 243. Jerkgram checks the existing account storage before opening it and keeps the app passcode check in place.

**Settings backgrounds** · Video avatars can keep playing behind nested settings pages. Returning to the main page reuses the same player when available. Leaving settings releases it. Low Power Mode and Reduce Motion still use a still image.

**Appearance** · The app switcher uses a blurred preview that preserves the background’s proportions. Snowfall resumes when the settings screen becomes active again.

**Shared settings** · Turn on “Shared settings for all accounts” at the bottom of Jerkgram settings to share supported preferences, including tabs, appearance, Ghost Mode and retention periods. It starts off. Turning it off restores each account’s previous choices. Chat exceptions, history and files stay separate.

## Chats and local data

**Forum topics** · Selecting an author’s messages checks the current topic, including General. In large topics, Jerkgram narrows the search by date when results disagree, avoiding a full scan where possible.

**Undo deletion** · When you leave a topic, the undo bar can stay visible for eligible local copies. Tapping Undo near the end of the countdown cancels the pending deletion. Dismissing a bar twice no longer applies the action twice.

**Reactions** · Fixed a case where a delayed update could mark reactions unread again after “Read all”.

**Local storage** · Cleanup can continue with verified files when a history entry is missing. Unverified data is left untouched.

## Music and sharing

**Music** · Playback controls follow the account that started the track. “Go to message” opens the original chat or topic when the source is available. Track titles and artist names handle hidden separators more reliably.

**Share sheet** · A single video can open the chat list without waiting for a history import check. Sharing a link preserves accompanying attachments. A single contact opens the field picker. If the contact cannot be read, the full card is not sent.

**Sharing limitation** · Direct chat selection requires the app and its extension to have access to the same App Group. If signing does not provide that access, the extension explains why chats are unavailable.

On a fresh install, turn on the music player and local history in Jerkgram settings if you want them. **Sign the IPA before installing.** Jerkgram has no push notifications. You can keep the official Telegram app installed alongside it for alerts.

[2.0.0 · Build 243](https://github.com/jerkgram/Jerkgram-iOS/blob/v2.0.0/CHANGELOG.md)
