import Foundation
import Postbox
import TelegramCore
import TextFormat

/// "Bundle Together" forward option: several forwarded messages are sent as one new message instead of
/// separate forwards. Each original message's text becomes its own quote block, headed by the sender's
/// name in bold (unless sender names are hidden). Text typed in the input bar follows the quotes,
/// unquoted. Photos and videos are sent as one album that carries the combined text as its caption.
/// Useful for handing a whole context to a bot or AI agent at once.
///
/// The servers forward messages one by one, so a bundle is composed on the client and sent as a new
/// message: it has no "Forwarded from" header.
enum ChatForwardBundle {
    static let maxAlbumItems = 10
    static let maxTextLength = 4096

    /// Text typed in the input bar, added after the quotes.
    struct Comment: Equatable {
        var text: String
        var entities: [MessageTextEntity]
    }

    private struct Composition {
        var text: String
        var entities: [MessageTextEntity]
        var media: [(message: Message, media: Media)]
    }

    private static func isVisualMedia(_ media: Media) -> Bool {
        if media is TelegramMediaImage {
            return true
        }
        if let file = media as? TelegramMediaFile {
            return file.isVideo && !file.isInstantVideo && !file.isAnimated && !file.isVideoSticker
        }
        return false
    }

    /// Whether these messages can be bundled: at least two, each either text (a link preview is fine)
    /// or a single photo/video with an optional caption, at most `maxAlbumItems` photos/videos in total.
    static func canBundle(_ messages: [Message]) -> Bool {
        if messages.count < 2 {
            return false
        }
        var visualCount = 0
        for message in messages {
            var messageVisualCount = 0
            for media in message.media {
                if media is TelegramMediaWebpage {
                    continue
                }
                if isVisualMedia(media) {
                    messageVisualCount += 1
                    continue
                }
                return false
            }
            if messageVisualCount > 1 || (messageVisualCount == 0 && message.text.isEmpty) {
                return false
            }
            visualCount += messageVisualCount
        }
        if visualCount > maxAlbumItems {
            return false
        }
        let composition = compose(messages, hideNames: false, hideCaptions: false, comment: nil)
        return (composition.text as NSString).length <= maxTextLength
    }

    /// The input bar's text as the chat would send it (typed markdown converted, trimmed, with
    /// entities), or nil when it is empty or long enough to need more than one message.
    static func comment(inputText: NSAttributedString) -> Comment? {
        let pieces = chatComposerTextMessages(effectiveInputText: expandedInputStateAttributedString(inputText)).pieces
        guard pieces.count == 1, let piece = pieces.first else {
            return nil
        }
        return Comment(text: piece.text.string, entities: piece.entities)
    }

    private static func senderName(_ message: Message) -> String {
        if let forwardInfo = message.forwardInfo {
            if let author = forwardInfo.author {
                return EnginePeer(author).compactDisplayTitle
            }
            if let source = forwardInfo.source {
                return EnginePeer(source).compactDisplayTitle
            }
            if let authorSignature = forwardInfo.authorSignature {
                return authorSignature
            }
        }
        if let author = message.effectiveAuthor ?? message.author {
            return EnginePeer(author).compactDisplayTitle
        }
        return ""
    }

    private static func append(_ body: String, entities bodyEntities: [MessageTextEntity], to text: inout String, entities: inout [MessageTextEntity], skipQuotes: Bool) {
        let bodyStart = (text as NSString).length
        text.append(body)
        for entity in bodyEntities {
            if skipQuotes, case .BlockQuote = entity.type {
                continue
            }
            entities.append(MessageTextEntity(range: (entity.range.lowerBound + bodyStart) ..< (entity.range.upperBound + bodyStart), type: entity.type))
        }
    }

    private static func compose(_ messages: [Message], hideNames: Bool, hideCaptions: Bool, comment: Comment?) -> Composition {
        var text = ""
        var entities: [MessageTextEntity] = []
        var media: [(message: Message, media: Media)] = []

        for message in messages.sorted(by: { $0.index < $1.index }) {
            let visualMedia = message.media.first(where: { isVisualMedia($0) })
            if let visualMedia {
                media.append((message, visualMedia))
            }

            var body = message.text
            var bodyEntities = message.textEntitiesAttribute?.entities ?? []
            if visualMedia != nil && hideCaptions {
                body = ""
                bodyEntities = []
            }
            if body.isEmpty {
                continue
            }

            if !text.isEmpty {
                text.append("\n")
            }
            let blockStart = (text as NSString).length

            let name = hideNames ? "" : senderName(message)
            if !name.isEmpty {
                text.append(name)
                entities.append(MessageTextEntity(range: blockStart ..< (text as NSString).length, type: .Bold))
                text.append("\n")
            }

            // Quotes can't be nested: the whole block is already a quote.
            append(body, entities: bodyEntities, to: &text, entities: &entities, skipQuotes: true)

            entities.append(MessageTextEntity(range: blockStart ..< (text as NSString).length, type: .BlockQuote(isCollapsed: false)))
        }

        if let comment, !comment.text.isEmpty {
            if !text.isEmpty {
                text.append("\n")
            }
            append(comment.text, entities: comment.entities, to: &text, entities: &entities, skipQuotes: false)
        }

        return Composition(text: text, entities: entities, media: media)
    }

    /// The messages to send for a bundle: one text message, or one photo/video (an album when there are
    /// several) captioned with the combined text. If the text is longer than a caption may be, it is sent
    /// as its own message just before the album. `inlineStickers`, `replyTo` and `extraAttributes` come
    /// from the typed comment and go on the first message. Nil when a text-only bundle would be too long
    /// for one message.
    static func enqueueMessages(_ messages: [Message], hideNames: Bool, hideCaptions: Bool, comment: Comment?, inlineStickers: [MediaId: Media] = [:], replyTo: EngineMessageReplySubject? = nil, extraAttributes: [MessageAttribute] = [], threadId: Int64?, maxCaptionLength: Int) -> [EnqueueMessage]? {
        let composition = compose(messages, hideNames: hideNames, hideCaptions: hideCaptions, comment: comment)
        let textLength = (composition.text as NSString).length

        var textAttributes: [MessageAttribute] = []
        if !composition.entities.isEmpty {
            textAttributes.append(TextEntitiesMessageAttribute(entities: composition.entities))
        }

        func textMessage() -> EnqueueMessage {
            return .message(text: composition.text, attributes: textAttributes + extraAttributes, inlineStickers: inlineStickers, mediaReference: nil, threadId: threadId, replyToMessageId: replyTo, replyToStoryId: nil, localGroupingKey: nil, correlationId: nil, bubbleUpEmojiOrStickersets: [])
        }

        if composition.media.isEmpty {
            if textLength > maxTextLength {
                return nil
            }
            return [textMessage()]
        }

        var result: [EnqueueMessage] = []
        var captionText = composition.text
        var captionAttributes = textAttributes
        if textLength > maxCaptionLength {
            if textLength > maxTextLength {
                return nil
            }
            result.append(textMessage())
            captionText = ""
            captionAttributes = []
        }

        let groupingKey: Int64? = composition.media.count > 1 ? Int64.random(in: Int64.min ... Int64.max) : nil
        for (index, item) in composition.media.enumerated() {
            let isFirst = index == 0 && result.isEmpty
            var attributes = index == 0 ? captionAttributes : []
            if isFirst {
                attributes.append(contentsOf: extraAttributes)
            }
            result.append(.message(text: index == 0 ? captionText : "", attributes: attributes, inlineStickers: isFirst ? inlineStickers : [:], mediaReference: .message(message: MessageReference(item.message), media: item.media), threadId: threadId, replyToMessageId: isFirst ? replyTo : nil, replyToStoryId: nil, localGroupingKey: groupingKey, correlationId: nil, bubbleUpEmojiOrStickersets: []))
        }
        return result
    }

    /// What the bundle will look like once sent, for the forward options preview: the same text and
    /// album as `enqueueMessages`, shown as outgoing messages from the account, newest first.
    static func previewMessages(_ messages: [Message], hideNames: Bool, hideCaptions: Bool, comment: Comment?, accountPeer: Peer, timestamp: Int32, maxCaptionLength: Int) -> [Message] {
        let sorted = messages.sorted(by: { $0.index < $1.index })
        guard let first = sorted.first else {
            return []
        }
        var composition = compose(messages, hideNames: hideNames, hideCaptions: hideCaptions, comment: comment)
        if composition.media.isEmpty && (composition.text as NSString).length > maxTextLength {
            // Too long to include the comment: it will be sent as its own message.
            composition = compose(messages, hideNames: hideNames, hideCaptions: hideCaptions, comment: nil)
        }

        var textAttributes: [MessageAttribute] = []
        if !composition.entities.isEmpty {
            textAttributes.append(TextEntitiesMessageAttribute(entities: composition.entities))
        }

        func make(_ base: Message, id: MessageId, stableId: UInt32, text: String, attributes: [MessageAttribute], media: [Media], groupingKey: Int64?) -> Message {
            var flags = base.flags
            flags.remove(.Incoming)
            flags.remove(.IsIncomingMask)
            return Message(stableId: stableId, stableVersion: base.stableVersion, id: id, globallyUniqueId: nil, groupingKey: groupingKey, groupInfo: nil, threadId: base.threadId, timestamp: timestamp, flags: flags, tags: base.tags, globalTags: base.globalTags, localTags: base.localTags, customTags: base.customTags, forwardInfo: nil, author: accountPeer, text: text, attributes: attributes, media: media, peers: base.peers, associatedMessages: base.associatedMessages, associatedMessageIds: base.associatedMessageIds, associatedMedia: base.associatedMedia, associatedThreadInfo: nil, associatedStories: base.associatedStories)
        }

        if composition.media.isEmpty {
            return [make(first, id: first.id, stableId: first.stableId, text: composition.text, attributes: textAttributes, media: [], groupingKey: nil)]
        }

        var result: [Message] = []
        var captionText = composition.text
        var captionAttributes = textAttributes
        if (composition.text as NSString).length > maxCaptionLength {
            // A separate text message before the album, shown under an id no real message uses.
            let textId = MessageId(peerId: first.id.peerId, namespace: first.id.namespace, id: first.id.id - 1)
            result.append(make(first, id: textId, stableId: UInt32.max - 1, text: composition.text, attributes: textAttributes, media: [], groupingKey: nil))
            captionText = ""
            captionAttributes = []
        }

        let groupingKey: Int64? = composition.media.count > 1 ? 1 : nil
        for (index, item) in composition.media.enumerated() {
            result.append(make(item.message, id: item.message.id, stableId: item.message.stableId, text: index == 0 ? captionText : "", attributes: index == 0 ? captionAttributes : [], media: [item.media], groupingKey: groupingKey))
        }
        return result.reversed()
    }
}
