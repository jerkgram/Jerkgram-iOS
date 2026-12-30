import Foundation
import Postbox
internal import TelegramApi

struct JerkgramOutgoingReply {
    let first: EnqueueMessage
    var rest: [EnqueueMessage] = []
}

// Reuse the transaction which authorizes and enqueues the user's outgoing
// message. A saved local copy must never grant access to restricted content.
func portableDeletedReply(_ outgoing: EnqueueMessage, options: JerkgramOptions, peerId: PeerId,
                          transaction: Transaction, mediaBox: MediaBox, language: String) -> JerkgramOutgoingReply {
    guard case let .message(text, attributes, _, userMedia, _, reply, _, _, _, _) = outgoing, let reply,
          let account = transaction.getState() as? AuthorizedAccountState, ownsHistory(transaction, options),
          reply.messageId.peerId == peerId, peerId.namespace != Namespaces.Peer.SecretChat,
          !attributes.contains(where: { $0 is AutoremoveTimeoutMessageAttribute || $0 is AutoclearTimeoutMessageAttribute }),
          let source = transaction.getMessage(reply.messageId),
          source.attributes.contains(where: { ($0 as? JerkgramMessageAttribute)?.isDeleted == true }) else {
        return JerkgramOutgoingReply(first: outgoing)
    }
    // A prior capture is not continuing permission to transfer a quote.
    // Strip existing local quote data too, preserving the user's own message.
    guard jerkgramPermitsConversationCopy(transaction: transaction, peer: peerId, owner: account.peerId),
          source.permitsDeletedHistoryTransfer else {
        return JerkgramOutgoingReply(first: outgoing.withUpdatedReplyToMessageId(nil))
    }
    let choices = options.current
    guard choices.contains(.saveDeleted) && choices.contains(.deletedPortableReplies) else { return JerkgramOutgoingReply(first: outgoing) }
    let config = transaction.getPreferencesEntry(key: PreferencesKeys.appConfiguration)?.get(AppConfiguration.self) ?? .defaultValue
    let premium = (transaction.getPeer(account.peerId) as? TelegramUser)?.flags.contains(.isPremium) ?? false
    let limits = UserLimitsConfiguration(appConfiguration: config, isPremium: premium)
    var recovered: [AnyMediaReference] = []
    if choices.contains(.preserveDeletedMedia), source.media.count == 1,
       let peer = transaction.getPeer(peerId), canSendMessagesToPeer(EnginePeer(peer)),
       JerkgramDeletedReplyText.permitsAttachment(text: text, limit: Int(limits.maxCaptionLength),
           hasMedia: userMedia != nil, scheduled: attributes.contains(where: { $0 is OutgoingScheduleInfoMessageAttribute })),
       (peer as? TelegramGroup)?.hasBannedPermission(.banSendMedia) != true,
       (peer as? TelegramChannel)?.hasBannedPermission(.banSendMedia) == nil {
        let items: [Message]
        if source.groupingKey != nil, permitsRecoveredAlbum(peer, outgoing: outgoing, attributes: attributes) {
            items = transaction.getMessageGroup(source.id) ?? [source]
        } else {
            items = [source]
        }
        for item in items {
            guard item.id.peerId == peerId, item.threadId == source.threadId, item.groupingKey == source.groupingKey,
                  item.permitsDeletedHistoryTransfer, item.media.count == 1,
                  (item.media[0] as? TelegramMediaFile)?.isSticker != true else { continue }
            if let media = jerkgramStaticDeletedMedia(media: item.media[0])
                ?? jerkgramRetainedAttachment(transaction: transaction, mediaBox: mediaBox, options: options, source: item, peer: peer) {
                recovered.append(media)
            }
        }
    }
    let author = source.author.flatMap { transaction.getPeer($0.id) ?? $0 }
    let title = author.flatMap { jerkgramStoredPublicPeerName(peerId: $0.id) }
        ?? author.map { EnginePeer($0).debugDisplayTitle }
        ?? ""
    let username = author?.addressName?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "@")))
    let name = username?.isEmpty == false ? username : nil
    var mention: PeerId?
    if name == nil, let author, author.id.namespace == Namespaces.Peer.CloudUser, apiInputUser(author) != nil {
        mention = author.id
    }
    let first = jerkgramBuildPortableDeletedReply(outgoing: outgoing, source: source,
        authorName: title.isEmpty ? "User" : title, authorUsername: name, mentionPeerId: mention,
        languageCode: language, limits: limits, recoveredMedia: recovered.first)
    guard recovered.count > 1 else { return JerkgramOutgoingReply(first: first) }
    let key = Int64.random(in: Int64.min ... Int64.max)
    return JerkgramOutgoingReply(first: first.withUpdatedGroupingKey { _ in key }, rest: recovered.dropFirst().map {
        jerkgramBuildRecoveredAlbumTail(outgoing: outgoing, recoveredMedia: $0, localGroupingKey: key)
    })
}

/// A single accepted send must never become multiple paid messages, a
/// scheduled album, or a way around a chat's slow mode.
private func permitsRecoveredAlbum(_ peer: Peer, outgoing: EnqueueMessage, attributes: [MessageAttribute]) -> Bool {
    guard !attributes.contains(where: { $0 is PaidStarsMessageAttribute || $0 is OutgoingScheduleInfoMessageAttribute }),
          case let .message(_, _, _, _, _, _, story, group, _, _) = outgoing, story == nil, group == nil else { return false }
    if let user = peer as? TelegramUser { return !user.flags.contains(.requireStars) }
    if let channel = peer as? TelegramChannel {
        if channel.sendPaidMessageStars != nil { return false }
        if case let .group(info) = channel.info, info.flags.contains(.slowModeEnabled) { return false }
    }
    return true
}

private func jerkgramBuildRecoveredAlbumTail(
    outgoing: EnqueueMessage,
    recoveredMedia: AnyMediaReference,
    localGroupingKey: Int64
) -> EnqueueMessage {
    guard case let .message(
        _,
        requestedAttributes,
        _,
        userMediaReference,
        threadId,
        _,
        replyToStoryId,
        _,
        _,
        _
    ) = outgoing,
    userMediaReference == nil else {
        return outgoing
    }

    var attributes: [MessageAttribute] = []

    for attribute in requestedAttributes {
        if attribute is ReplyMessageAttribute
            || attribute is TextEntitiesMessageAttribute {
            continue
        }

        attributes.append(attribute)
    }

    return .message(
        text: "",
        attributes: attributes,
        inlineStickers: [:],
        mediaReference: recoveredMedia,
        threadId: threadId,
        replyToMessageId: nil,
        replyToStoryId: replyToStoryId,
        localGroupingKey: localGroupingKey,
        correlationId: nil,
        bubbleUpEmojiOrStickersets: []
    )
}

// Shared by the protected-forward transport as well as deleted-message replies.
// Keep this internal so both paths use the same portable media snapshots.
func jerkgramStaticDeletedMedia(media: Media) -> AnyMediaReference? {
    if let contact = media as? TelegramMediaContact {
        return .standalone(media: TelegramMediaContact(firstName: contact.firstName, lastName: contact.lastName,
            phoneNumber: contact.phoneNumber, peerId: contact.peerId, vCardData: contact.vCardData))
    }
    if let map = media as? TelegramMediaMap {
        return .standalone(media: TelegramMediaMap(latitude: map.latitude, longitude: map.longitude,
            heading: map.heading, accuracyRadius: map.accuracyRadius, venue: map.venue, address: map.address,
            liveBroadcastingTimeout: nil, liveProximityNotificationRadius: nil))
    }
    return nil
}

struct JerkgramDeletedQuoteBody {
    let text: String
    let originalTextOffset: Int?
    let entities: [MessageTextEntity]
}

private func jerkgramDeletedMediaLabel(_ message: Message, languageCode: String) -> String? {
    func label(_ key: JerkgramDeletedReplyLabel) -> String {
        return key.text(languageCode: languageCode)
    }
    if message.groupingKey != nil && !message.media.isEmpty {
        return label(.album)
    }

    guard let media = message.media.first else {
        return nil
    }
    if media is TelegramMediaPoll {
        return label(.poll)
    }
    if media is TelegramMediaMap {
        return label(.location)
    }
    if media is TelegramMediaContact {
        return label(.contact)
    }
    if media is TelegramMediaDice {
        return label(.dice)
    }
    if media is TelegramMediaTodo {
        return label(.todo)
    }
    if media is TelegramMediaImage {
        return label(.photo)
    }
    if let file = media as? TelegramMediaFile {
        if file.isSticker {
            return label(.sticker)
        } else if file.isVoice {
            return label(.voice)
        } else if file.isInstantVideo {
            return label(.videoMessage)
        } else if file.isAnimated {
            return label(.gif)
        } else if file.isVideo {
            return label(.video)
        } else if file.isMusic {
            return label(.audio)
        } else {
            return label(.file)
        }
    }
    return label(.attachment)
}

func jerkgramQuoteBody(
    source: Message,
    recoveredMedia: Bool,
    languageCode: String
) -> JerkgramDeletedQuoteBody {
    let sourceText = source.text
    if let file = source.media.first as? TelegramMediaFile, file.isSticker {
        var association = ""
        for attribute in file.attributes {
            if case let .Sticker(displayText, _, _) = attribute {
                association = displayText.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
                break
            }
        }
        let emoji = JerkgramDeletedReplyLabel.sticker.text(languageCode: languageCode) + (association.isEmpty ? "" : " " + association)
        return JerkgramDeletedQuoteBody(text: emoji + (sourceText.isEmpty ? "" : "\n" + sourceText), originalTextOffset: sourceText.isEmpty ? nil : (emoji as NSString).length + 1, entities: [])
    }
    let interactiveSnapshot = source.media.first is TelegramMediaPoll || source.media.first is TelegramMediaTodo
    // Native attachment already conveys its type, filename, contact and map data.
    if recoveredMedia && !interactiveSnapshot || source.media.isEmpty {
        return JerkgramDeletedQuoteBody(text: sourceText, originalTextOffset: sourceText.isEmpty ? nil : 0, entities: [])
    }

    var body = JerkgramDeletedReplyText()
    var entities: [MessageTextEntity] = []
    func append(_ text: String, _ sourceEntities: [MessageTextEntity] = [], prefix: String = "") {
        guard let offset = body.append(text, prefix: prefix) else { return }
        // Preserve rich text, excluding a nested quote inside the outer quote.
        let validEntities = messageTextEntitiesInRange(entities: sourceEntities, range: NSRange(location: 0, length: (text as NSString).length), onlyQuoteable: false).filter {
            if case .BlockQuote = $0.type { return false }
            return true
        }
        entities.append(contentsOf: jerkgramShiftEntities(validEntities, by: offset))
    }
    func label(_ key: JerkgramDeletedReplyLabel) {
        append(key.text(languageCode: languageCode))
    }

    if let poll = source.media.first as? TelegramMediaPoll {
        label(recoveredMedia ? .freshPollSnapshot : .poll)
        append(poll.text, poll.textEntities)
        if recoveredMedia {
            label(poll.isClosed ? .pollClosed : .pollOpen)
            if let total = poll.results.totalVoters {
                append("\(JerkgramDeletedReplyLabel.votes.text(languageCode: languageCode)): \(total)")
            }
        }
        for option in poll.options {
            append(option.text, option.entities, prefix: "• ")
            if recoveredMedia, let voter = poll.results.voters?.first(where: { $0.opaqueIdentifier == option.opaqueIdentifier }) {
                if let count = voter.count {
                    append("\(JerkgramDeletedReplyLabel.votes.text(languageCode: languageCode)): \(count)")
                }
                if voter.selected { label(.selected) }
            }
        }
        if let solution = poll.results.solution {
            append(solution.text, solution.entities)
        }
    } else if let todo = source.media.first as? TelegramMediaTodo {
        label(recoveredMedia ? .freshTodoSnapshot : .todo)
        append(todo.text, todo.textEntities)
        let completed = Set(todo.completions.map { $0.id })
        for item in todo.items {
            append(item.text, item.entities, prefix: completed.contains(item.id) ? "☑ " : "- ")
        }
    } else if let action = source.media.first as? TelegramMediaAction {
        let reply = source.attributes.first(where: { $0 is ReplyMessageAttribute }) as? ReplyMessageAttribute
        let originalInteractive = reply.flatMap { source.associatedMessages[$0.messageId] }
        if let originalPoll = originalInteractive?.media.first as? TelegramMediaPoll {
            label(.poll)
            append(originalPoll.text, originalPoll.textEntities)
        } else if let originalTodo = originalInteractive?.media.first as? TelegramMediaTodo {
            label(.todo)
            append(originalTodo.text, originalTodo.textEntities)
        }
        switch action.action {
        case let .todoAppendTasks(items):
            label(.tasksAdded)
            for item in items { append(item.text, item.entities, prefix: "+ ") }
        case let .pollOptionAppended(option):
            label(.pollOptionAdded)
            append(option.text, option.entities, prefix: "• ")
        case let .pollOptionDeleted(option):
            label(.pollOptionDeleted)
            append(option.text, option.entities, prefix: "• ")
        case let .todoCompletions(completed, incompleted):
            let reply = source.attributes.first(where: { $0 is ReplyMessageAttribute }) as? ReplyMessageAttribute
            let originalTodo = reply.flatMap { source.associatedMessages[$0.messageId]?.media.first as? TelegramMediaTodo }
            for (ids, key, prefix) in [(completed, JerkgramDeletedReplyLabel.tasksCompleted, "☑ "), (incompleted, .tasksIncomplete, "- ")] where !ids.isEmpty {
                if let originalTodo {
                    label(key)
                    for id in ids {
                        if let item = originalTodo.items.first(where: { $0.id == id }) {
                            append(item.text, item.entities, prefix: prefix)
                        } else {
                            append("\(JerkgramDeletedReplyLabel.task.text(languageCode: languageCode)) #\(id)", prefix: prefix)
                        }
                    }
                } else {
                    // The service action stores IDs only. Never invent missing task names.
                    append("\(key.text(languageCode: languageCode)): \(ids.count)")
                }
            }
            if completed.isEmpty && incompleted.isEmpty { label(.todo) }
        default:
            append(jerkgramDeletedMediaLabel(source, languageCode: languageCode) ?? JerkgramDeletedReplyLabel.deletedMessage.text(languageCode: languageCode))
        }
    } else if let contact = source.media.first as? TelegramMediaContact {
        label(.contact)
        append([contact.firstName, contact.lastName].filter { !$0.isEmpty }.joined(separator: " "))
        append(contact.phoneNumber)
    } else if let map = source.media.first as? TelegramMediaMap {
        label(.location)
        if let venue = map.venue {
            append(venue.title)
            append(venue.address ?? "")
        }
        append("\(map.latitude), \(map.longitude)")
    } else if let dice = source.media.first as? TelegramMediaDice {
        append(dice.emoji)
        if let value = dice.value {
            append("\(JerkgramDeletedReplyLabel.dice.text(languageCode: languageCode)): \(value)")
        }
    } else if let invoice = source.media.first as? TelegramMediaInvoice {
        label(.invoice)
        append(invoice.title)
        append(invoice.description)
    } else {
        append(jerkgramDeletedMediaLabel(source, languageCode: languageCode) ?? JerkgramDeletedReplyLabel.deletedMessage.text(languageCode: languageCode))
        if let file = source.media.first as? TelegramMediaFile {
            append(file.fileName ?? "")
        }
    }
    let originalTextOffset = body.append(sourceText)
    if body.text.isEmpty {
        _ = body.append(JerkgramDeletedReplyLabel.deletedMessage.text(languageCode: languageCode))
    }
    return JerkgramDeletedQuoteBody(text: body.text, originalTextOffset: originalTextOffset, entities: entities)
}

func jerkgramShiftEntities(
    _ entities: [MessageTextEntity],
    by offset: Int
) -> [MessageTextEntity] {
    guard offset != 0 else {
        return entities
    }
    return entities.compactMap { entity in
        guard entity.range.lowerBound >= 0, entity.range.upperBound <= Int.max - offset else { return nil }
        return MessageTextEntity(
            range: (entity.range.lowerBound + offset)
                ..< (entity.range.upperBound + offset),
            type: entity.type
        )
    }
}

func jerkgramOriginalPortableEntities(
    source: Message,
    allowBlockQuotes: Bool = false
) -> [MessageTextEntity] {
    guard !source.text.isEmpty else {
        return []
    }

    let liveEntities = (
        source.attributes.first(where: { $0 is TextEntitiesMessageAttribute })
        as? TextEntitiesMessageAttribute
    )?.entities ?? []
    let storedEntities = (
        source.attributes.first(where: { $0 is JerkgramMessageAttribute })
        as? JerkgramMessageAttribute
    )?.originalEntities ?? []
    let sourceEntities = liveEntities.isEmpty ? storedEntities : liveEntities

    let length = (source.text as NSString).length
    guard length > 0, !sourceEntities.isEmpty else {
        return []
    }

    // Telegram's `onlyQuoteable` filter deliberately drops Url/TextUrl and
    // TextMention. A portable deleted reply must reproduce the source text,
    // not Telegram's reduced quote-format subset, so preserve every entity
    // whose range belongs to the source text. The outer recovered quote owns
    // its BlockQuote entity; nesting a source BlockQuote is the sole exclusion.
    return messageTextEntitiesInRange(
        entities: sourceEntities,
        range: NSRange(location: 0, length: length),
        onlyQuoteable: false
    ).filter { entity in
        if !allowBlockQuotes, case .BlockQuote = entity.type {
            return false
        }
        return true
    }
}

private func jerkgramBuildPortableDeletedReply(
    outgoing: EnqueueMessage,
    source: Message,
    authorName: String,
    authorUsername: String?,
    mentionPeerId: PeerId?,
    languageCode: String,
    limits: UserLimitsConfiguration,
    recoveredMedia: AnyMediaReference?
) -> EnqueueMessage {
    guard case let .message(
        userText,
        requestedAttributes,
        inlineStickers,
        userMediaReference,
        threadId,
        _,
        replyToStoryId,
        localGroupingKey,
        correlationId,
        bubbleUpEmojiOrStickersets
    ) = outgoing else {
        return outgoing
    }

    let body = jerkgramQuoteBody(
        source: source,
        recoveredMedia: recoveredMedia != nil,
        languageCode: languageCode
    )

    var quoteText = authorName
    let authorLength = (authorName as NSString).length
    var originalTextStart: Int?
    if !body.text.isEmpty {
        quoteText += "\n" + body.text
        if let inner = body.originalTextOffset {
            originalTextStart = authorLength + 1 + inner
        }
    }

    let hasMedia = userMediaReference != nil || recoveredMedia != nil
    let limit = Int(hasMedia ? limits.maxCaptionLength : limits.maxMessageLength)
    let fittedQuote = JerkgramDeletedReplyText.fittedQuote(quoteText, reply: userText, limit: limit, languageCode: languageCode)
    quoteText = fittedQuote.text
    let separator = userText.isEmpty || quoteText.isEmpty ? "" : "\n\n"
    let finalText = quoteText + separator + userText
    let quoteLength = (quoteText as NSString).length
    let userOffset = ((quoteText + separator) as NSString).length

    var entities: [MessageTextEntity] = []
    entities.append(contentsOf: jerkgramShiftEntities(body.entities, by: authorLength + 1))
    if authorLength > 0 {
        if let authorUsername,
           !authorUsername.isEmpty {
            entities.append(
                MessageTextEntity(
                    range: 0 ..< authorLength,
                    type: .TextUrl(
                        url: "tg://resolve?domain=\(authorUsername)"
                    )
                )
            )
        } else if let mentionPeerId {
            entities.append(
                MessageTextEntity(
                    range: 0 ..< authorLength,
                    type: .TextMention(
                        peerId: mentionPeerId
                    )
                )
            )
        }

        entities.append(
            MessageTextEntity(
                range: 0 ..< authorLength,
                type: .Bold
            )
        )
    }

    if let originalTextStart {
        entities.append(contentsOf: jerkgramShiftEntities(
            jerkgramOriginalPortableEntities(source: source),
            by: originalTextStart
        ))
    }

    // Only the retained source prefix gets source/author formatting. The notice
    // must not inherit a truncated URL, custom emoji or source formatting range.
    entities = messageTextEntitiesInRange(entities: entities, range: NSRange(location: 0, length: fittedQuote.retainedLength), onlyQuoteable: false)
    let collapse = quoteLength > 320 || quoteText.components(separatedBy: "\n").count > 4
    if quoteLength > 0 {
        entities.append(MessageTextEntity(range: 0 ..< quoteLength, type: .BlockQuote(isCollapsed: collapse)))
    }

    var attributes: [MessageAttribute] = []
    var userEntities: [MessageTextEntity] = []
    for attribute in requestedAttributes {
        if let textAttribute = attribute as? TextEntitiesMessageAttribute {
            userEntities.append(contentsOf: textAttribute.entities)
        } else if attribute is ReplyMessageAttribute {
            continue
        } else {
            attributes.append(attribute)
        }
    }
    entities.append(contentsOf: jerkgramShiftEntities(
        userEntities,
        by: userOffset
    ))
    if !entities.isEmpty {
        attributes.append(TextEntitiesMessageAttribute(entities: entities))
    }

    return .message(
        text: finalText,
        attributes: attributes,
        inlineStickers: inlineStickers,
        mediaReference: userMediaReference ?? recoveredMedia,
        threadId: threadId,
        replyToMessageId: nil,
        replyToStoryId: replyToStoryId,
        localGroupingKey: localGroupingKey,
        correlationId: correlationId,
        bubbleUpEmojiOrStickersets: bubbleUpEmojiOrStickersets
    )
}
