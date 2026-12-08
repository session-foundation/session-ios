// Copyright © 2022 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import GRDB
import SessionUIKit
import SessionUtilitiesKit
import SessionNetworkingKit

// MARK: - Log.Category

public extension Log.Category {
    static let messageReceiver: Log.Category = .create("MessageReceiver", defaultLevel: .info)
}

// MARK: - MessageReceiver

public enum MessageReceiver {
    private static var lastEncryptionKeyPairRequest: [String: Date] = [:]
    
    public static func parse(
        data: Data,
        origin: Message.Origin,
        groupAccess: LibSessionMessage.GroupAccess = .unknown,
        using dependencies: Dependencies
    ) throws -> ProcessedMessage {
        /// Config messages are custom-handled internally within `libSession` so just return the data directly
        guard !origin.isConfigNamespace else {
            guard case .swarm(let publicKey, let namespace, let serverHash, let timestampMs, _) = origin else {
                throw MessageError.invalidConfigMessageHandling
            }
            
            return .config(
                publicKey: publicKey,
                namespace: namespace,
                serverHash: serverHash,
                serverTimestampMs: timestampMs,
                data: data,
                uniqueIdentifier: serverHash
            )
        }
        
        /// The group "revoked retrievable" namespace uses custom encryption so we need to custom handle it
        guard !origin.isRevokedRetrievableNamespace else {
            guard case .swarm(let publicKey, _, let serverHash, let serverTimestampMs, let serverExpirationTimestamp) = origin else {
                throw MessageError.invalidRevokedRetrievalMessageHandling
            }

            let message: LibSessionMessage = LibSessionMessage(ciphertext: data)
            message.serverHash = serverHash
            /// Retain the swarm timestamp so a stale/replayed `groupKicked` control message can be rejected downstream
            /// (see `validateGroupKickedMessage`)
            message.serverTimestampMs = serverTimestampMs
            message.groupAccess = groupAccess
            
            return .standard(
                threadId: publicKey,
                threadVariant: .group,
                messageInfo: MessageReceiveJob.Details.MessageInfo(
                    message: message,
                    variant: .libSessionMessage,
                    threadVariant: .group,
                    serverExpirationTimestamp: serverExpirationTimestamp,
                    /// LibSession system message doesn't need a proper `decodedMessage` (though it does need a
                    /// `sender` so set that to be consistent with other message handling - the "group" sends these messages)
                    decodedMessage: .empty(sender: SessionId(.group, hex: publicKey))
                ),
                uniqueIdentifier: serverHash
            )
        }
        
        if let processedMessage: ProcessedMessage = UnsupportedMessage.processedNewerFormatMessage(
            data: data,
            origin: origin,
            using: dependencies
        ) {
            return processedMessage
        }

        /// For all other cases we can just decode the message
        let decodedMessage: DecodedMessage = try dependencies[singleton: .crypto].tryGenerate(
            .decodedMessage(
                encodedMessage: data,
                origin: origin
            )
        )

        let threadId: String
        let threadVariant: SessionThread.Variant
        let serverExpirationTimestamp: TimeInterval?
        let uniqueIdentifier: String
        let userSessionId: SessionId = dependencies[cache: .general].sessionId
        let proto: SNProtoContent = try decodedMessage.decodeProtoContent()

        if let processedMessage: ProcessedMessage = try UnsupportedMessage.processedUnknownTypeMessage(
            data: data,
            origin: origin,
            proto: proto,
            decodedMessage: decodedMessage,
            using: dependencies
        ) {
            return processedMessage
        }

        let message: Message = try Message.createMessageFrom(proto, decodedMessage: decodedMessage, using: dependencies)
        message.sender = decodedMessage.sender.hexString
        message.sentTimestampMs = decodedMessage.sentTimestampMs
        message.sigTimestampMs = (proto.hasSigTimestamp ? proto.sigTimestamp : nil)
        message.receivedTimestampMs = dependencies.networkOffsetTimestampMs()
        
        /// If the `decodedPro` content on the message wasn't verified by `libSession` at decode time then we should remove any
        /// pro content from the message itself as it's invalid (see `SessionPro.DecodedProForMessage.isVerified`)
        if decodedMessage.decodedPro?.isVerified != true {
            message.proMessageFeatures = nil
            message.proProfileFeatures = nil
            message.proProof = nil
        }
        
        /// Perform validation and assign additional message values based on the origin
        switch origin {
            case .community(let openGroupId, _, _, let messageServerId, let whisper, let whisperMods, let whisperTo):
                /// Don't allow control messages in community conversations
                guard message is VisibleMessage else {
                    throw MessageError.communitiesDoNotSupportControlMessages
                }
                
                threadId = openGroupId
                threadVariant = .community
                serverExpirationTimestamp = nil
                uniqueIdentifier = "\(messageServerId)"
                message.openGroupServerMessageId = UInt64(messageServerId)
                message.openGroupWhisper = whisper
                message.openGroupWhisperMods = whisperMods
                message.openGroupWhisperTo = whisperTo
                
            case .communityInbox(_, let messageServerId, _, _, _):
                /// Don't process community inbox messages if the sender is blocked
                guard
                    dependencies.mutate(cache: .libSession, { cache in
                        !cache.isContactBlocked(contactId: decodedMessage.sender.hexString)
                    }) ||
                    message.processWithBlockedSender
                else { throw MessageError.senderBlocked }
                
                /// Ignore self sends if needed
                guard message.isSelfSendValid || decodedMessage.sender != userSessionId else {
                    throw MessageError.selfSend
                }
                
                threadId = decodedMessage.sender.hexString
                threadVariant = .contact
                serverExpirationTimestamp = nil
                uniqueIdentifier = "\(messageServerId)"
                message.openGroupServerMessageId = UInt64(messageServerId)
                
            case .swarm(let publicKey, let namespace, let serverHash, _, let expirationTimestamp):
                /// Don't process 1-to-1 or group messages if the sender is blocked
                guard
                    dependencies.mutate(cache: .libSession, { cache in
                        !cache.isContactBlocked(contactId: decodedMessage.sender.hexString)
                    }) ||
                    message.processWithBlockedSender
                else { throw MessageError.senderBlocked }
                
                /// Ignore self sends if needed
                guard message.isSelfSendValid || decodedMessage.sender != userSessionId else {
                    throw MessageError.selfSend
                }
                
                switch namespace {
                    case .default:
                        threadId = Message.threadId(
                            forMessage: message,
                            destination: .contact(publicKey: decodedMessage.sender.hexString),
                            using: dependencies
                        )
                        threadVariant = .contact
                        
                    case .groupMessages:
                        threadId = publicKey
                        threadVariant = .group
                        
                    default:
                        Log.warn(.messageReceiver, "Couldn't process message due to invalid namespace.")
                        throw MessageError.unknownMessage(decodedMessage)
                }
                
                serverExpirationTimestamp = expirationTimestamp
                uniqueIdentifier = serverHash
                message.serverHash = serverHash
                message.attachDisappearingMessagesConfiguration(from: proto)
        }
        
        /// Ensure the message is valid
        try message.validateMessage(isSending: false)
        
        return .standard(
            threadId: threadId,
            threadVariant: threadVariant,
            messageInfo: MessageReceiveJob.Details.MessageInfo(
                message: message,
                variant: try Message.Variant(from: message) ?? {
                    throw MessageError.invalidMessage("Unknown message type: \(type(of: message))")
                }(),
                threadVariant: threadVariant,
                serverExpirationTimestamp: serverExpirationTimestamp,
                decodedMessage: decodedMessage
            ),
            uniqueIdentifier: uniqueIdentifier
        )
    }
    
    // MARK: - Handling
    
    public static func handle(
        _ db: ObservingDatabase,
        threadId: String,
        threadVariant: SessionThread.Variant,
        message: Message,
        decodedMessage: DecodedMessage,
        serverExpirationTimestamp: TimeInterval?,
        suppressNotifications: Bool,
        currentUserSessionIds: Set<String>,
        wasValidatedOnReceipt: Bool = false,
        using dependencies: Dependencies
    ) throws -> InsertedInteractionInfo? {
        /// Throw if the message is outdated and shouldn't be processed (this is based on pretty flaky logic which checks if the config
        /// has been updated since the message was sent - this should be reworked to be less edge-case prone in the future)
        try throwIfMessageOutdated(
            message: message,
            threadId: threadId,
            threadVariant: threadVariant,
            openGroupUrlInfo: (threadVariant != .community ? nil :
                try? LibSession.OpenGroupUrlInfo.fetchOne(db, id: threadId)
            ),
            wasValidatedOnReceipt: wasValidatedOnReceipt,
            using: dependencies
        )
        
        MessageReceiver.updateContactDisappearingMessagesVersionIfNeeded(
            db,
            messageVariant: Message.Variant(from: message),
            contactId: decodedMessage.sender.hexString,
            decodedMessage: decodedMessage,
            using: dependencies
        )
        
        let interactionInfo: InsertedInteractionInfo?
        switch message {
            case let message as ReadReceipt:
                interactionInfo = nil
                try MessageReceiver.handleReadReceipt(
                    db,
                    message: message,
                    decodedMessage: decodedMessage,
                    serverExpirationTimestamp: serverExpirationTimestamp,
                    using: dependencies
                )
                
            case let message as TypingIndicator:
                interactionInfo = nil
                try MessageReceiver.handleTypingIndicator(
                    db,
                    threadId: threadId,
                    threadVariant: threadVariant,
                    message: message,
                    using: dependencies
                )
                
            case is GroupUpdateInviteMessage, is GroupUpdateInfoChangeMessage,
                is GroupUpdateMemberChangeMessage, is GroupUpdatePromoteMessage, is GroupUpdateMemberLeftMessage,
                is GroupUpdateMemberLeftNotificationMessage, is GroupUpdateInviteResponseMessage,
                is GroupUpdateDeleteMemberContentMessage:
                interactionInfo = try MessageReceiver.handleGroupUpdateMessage(
                    db,
                    threadId: threadId,
                    threadVariant: threadVariant,
                    message: message,
                    decodedMessage: decodedMessage,
                    serverExpirationTimestamp: serverExpirationTimestamp,
                    suppressNotifications: suppressNotifications,
                    currentUserSessionIds: currentUserSessionIds,
                    using: dependencies
                )
                
            case let message as DataExtractionNotification:
                interactionInfo = try MessageReceiver.handleDataExtractionNotification(
                    db,
                    threadId: threadId,
                    threadVariant: threadVariant,
                    message: message,
                    decodedMessage: decodedMessage,
                    serverExpirationTimestamp: serverExpirationTimestamp,
                    using: dependencies
                )
                
            case let message as ExpirationTimerUpdate:
                interactionInfo = try MessageReceiver.handleExpirationTimerUpdate(
                    db,
                    threadId: threadId,
                    threadVariant: threadVariant,
                    message: message,
                    decodedMessage: decodedMessage,
                    serverExpirationTimestamp: serverExpirationTimestamp,
                    using: dependencies
                )
                
            case let message as UnsendRequest:
                interactionInfo = nil
                try MessageReceiver.handleUnsendRequest(
                    db,
                    threadId: threadId,
                    threadVariant: threadVariant,
                    message: message,
                    decodedMessage: decodedMessage,
                    using: dependencies
                )
                
            case let message as CallMessage:
                interactionInfo = try MessageReceiver.handleCallMessage(
                    db,
                    threadId: threadId,
                    threadVariant: threadVariant,
                    message: message,
                    decodedMessage: decodedMessage,
                    suppressNotifications: suppressNotifications,
                    using: dependencies
                )
                
            case let message as MessageRequestResponse:
                interactionInfo = try MessageReceiver.handleMessageRequestResponse(
                    db,
                    message: message,
                    decodedMessage: decodedMessage,
                    currentUserSessionIds: currentUserSessionIds,
                    using: dependencies
                )
                
            case let message as VisibleMessage:
                interactionInfo = try MessageReceiver.handleVisibleMessage(
                    db,
                    threadId: threadId,
                    threadVariant: threadVariant,
                    message: message,
                    decodedMessage: decodedMessage,
                    serverExpirationTimestamp: serverExpirationTimestamp,
                    suppressNotifications: suppressNotifications,
                    currentUserSessionIds: currentUserSessionIds,
                    using: dependencies
                )
            
            case let message as LibSessionMessage:
                interactionInfo = nil
                try MessageReceiver.handleLibSessionMessage(
                    db,
                    threadId: threadId,
                    threadVariant: threadVariant,
                    message: message,
                    decodedMessage: decodedMessage,
                    using: dependencies
                )
                
            case let message as UnsupportedMessage:
                interactionInfo = try MessageReceiver.handleUnsupportedMessage(
                    db,
                    threadId: threadId,
                    threadVariant: threadVariant,
                    message: message,
                    serverExpirationTimestamp: serverExpirationTimestamp,
                    using: dependencies
                )
            
            default: throw MessageError.unknownMessage(decodedMessage)
        }
        
        // Perform any required post-handling logic
        try MessageReceiver.postHandleMessage(
            db,
            threadId: threadId,
            threadVariant: threadVariant,
            message: message,
            insertedInteractionInfo: interactionInfo,
            using: dependencies
        )
        
        return interactionInfo
    }
    
    public static func postHandleMessage(
        _ db: ObservingDatabase,
        threadId: String,
        threadVariant: SessionThread.Variant,
        message: Message,
        insertedInteractionInfo: InsertedInteractionInfo?,
        using dependencies: Dependencies
    ) throws {
        // When handling any message type which has related UI we want to make sure the thread becomes
        // visible (the only other spot this flag gets set is when sending messages)
        let shouldBecomeVisible: Bool = {
            /// A message from ourselves is not someone getting in touch, so it should never bring a hidden conversation
            /// back - the rule is "another person contacted you", and the sender is what says whether that happened.
            ///
            /// **Note:** Keyed on the sender rather than on the conversation. Note to Self is the case that made this
            /// visible, since its incoming messages are all our own synced from another device, but the same is true of
            /// any conversation we have hidden and then sent to elsewhere. The un-hide is written through
            /// `updateAllAndConfig`, and `shouldBeVisible` is a config-synced column, so it does not stay local - it
            /// pushes and reverts the hide on every device.
            /// `sender` is populated for every received message on the way in (see `handle`), so this is the
            /// same value the rest of the receive path keys on
            guard message.sender != dependencies[cache: .general].sessionId.hexString else { return false }

            switch message {
                case is ReadReceipt: return false
                case is TypingIndicator: return false
                case is UnsendRequest: return false
                case is CallMessage: return (threadId != dependencies[cache: .general].sessionId.hexString)
                    
                /// These are sent to the one-to-one conversation so they shouldn't make that visible
                case is GroupUpdateInviteMessage, is GroupUpdatePromoteMessage:
                    return false
                    
                /// These are sent to the group conversation but we have logic so you can only ever "leave" a group, you can't "hide" it
                /// so that it re-appears when a new message is received so the thread shouldn't become visible for any of them
                case is GroupUpdateInfoChangeMessage, is GroupUpdateMemberChangeMessage,
                    is GroupUpdateMemberLeftMessage, is GroupUpdateMemberLeftNotificationMessage,
                    is GroupUpdateInviteResponseMessage, is GroupUpdateDeleteMemberContentMessage:
                    return false
            
                /// Currently this is just for handling the `groupKicked` message which is sent to a group so the same rules as above apply
                case is LibSessionMessage: return false
                
                /// A placeholder is only ever added to a visible conversation so there's nothing to un-hide
                case is UnsupportedMessage: return false
                    
                default: return true
            }
        }()
        
        // Start the disappearing messages timer if needed
        // For disappear after send, this is necessary so the message will disappear even if it is not read
        if threadVariant != .community {
            db.afterCommit(dedupeId: "PostInsertDisappearingMessagesJob") {  // stringlint:ignore
                Task(priority: .medium) {
                    await DisappearingMessagesJob.scheduleNextRunIfNeeded(using: dependencies)
                }
            }
        }
        
        // Only check the current visibility state if we should become visible for this message type
        guard shouldBecomeVisible else { return }
        
        /// Only update the thread if it's hidden or still flagged as a draft as we don't want to trigger a config update if not needed
        ///
        /// **Note:** A thread can be both visible and a draft if it was created as a draft before this was prevented, it needs to stop
        /// being a draft or leaving the conversation will delete it
        let needsUpdate: Bool = try SessionThread
            .filter(id: threadId)
            .filter(SessionThread.Columns.shouldBeVisible == false || SessionThread.Columns.isDraft == true)
            .isNotEmpty(db)

        guard needsUpdate else { return }
        
        try SessionThread.update(
            db,
            id: threadId,
            values: SessionThread.TargetValues(
                shouldBeVisible: .setTo(true),
                isDraft: .setTo(false)
            ),
            using: dependencies
        )
    }
    
    public static func handleOpenGroupReactions(
        _ db: ObservingDatabase,
        threadId: String,
        openGroupMessageServerId: Int64,
        openGroupReactions: [Reaction]
    ) throws {
        struct InteractionInfo: Decodable, FetchableRecord {
            let id: Int64
            let variant: Interaction.Variant
        }
        struct ReactionInfo: Decodable, FetchableRecord {
            let rowID: Int64
            let emoji: String
        }
        
        guard let interactionInfo: InteractionInfo = try? Interaction
            .select(.id, .variant)
            .filter(Interaction.Columns.threadId == threadId)
            .filter(Interaction.Columns.openGroupServerMessageId == openGroupMessageServerId)
            .asRequest(of: InteractionInfo.self)
            .fetchOne(db)
        else { throw MessageError.invalidMessage("Could not find message reaction is associated to") }
        
        // If the user locally deleted the message then we don't want to process reactions for it
        guard !interactionInfo.variant.isDeletedMessage else { return }
        
        let removedReactions: [ReactionInfo] = try Reaction
            .select(Column.rowID, Reaction.Columns.emoji)
            .filter(Reaction.Columns.interactionId == interactionInfo.id)
            .asRequest(of: ReactionInfo.self)
            .fetchAll(db)
        
        _ = try Reaction
            .filter(Reaction.Columns.interactionId == interactionInfo.id)
            .deleteAll(db)
        
        // Send events
        removedReactions.forEach { reaction in
            db.addReactionEvent(
                id: reaction.rowID,
                messageId: interactionInfo.id,
                change: .removed(reaction.emoji)
            )
        }
        
        for reaction in openGroupReactions {
            try reaction.with(interactionId: interactionInfo.id).insert(db)
            
            // Send event
            db.addReactionEvent(
                id: db.lastInsertedRowID,
                messageId: interactionInfo.id,
                change: .added(reaction.emoji)
            )
        }
    }
    
    /// - Parameter wasValidatedOnReceipt: Set for messages the notification extension already validated when it received them (ie.
    /// the import path). It skips **only** the trailing hidden-conversation check, which is the one whose answer drifts after receipt:
    /// its baseline moves forwards with every config change, including ones unrelated to the conversation, and a conversation which
    /// has never been in the config cannot be told apart from one the user deleted (see the `deleted_contacts` TODO above) - so by
    /// import time it discards messages the user has already been shown a notification for.
    ///
    /// The group checks are deliberately **still** applied, because their answers remain meaningful (and are recoverable if they were
    /// wrong): being kicked removes the group's messages, so a message inserted afterwards would be an orphan the user cannot get
    /// rid of, and a message predating `deleteBefore` must not reappear after the history was cleared. A group check which fails
    /// because the main app has not caught up yet is not a permanent loss either - the caller removes the deduplication record on
    /// failure, so a later poll can reprocess the message once the state is in place.
    public static func throwIfMessageOutdated(
        message: Message,
        threadId: String,
        threadVariant: SessionThread.Variant,
        openGroupUrlInfo: LibSession.OpenGroupUrlInfo?,
        wasValidatedOnReceipt: Bool = false,
        using dependencies: Dependencies
    ) throws {
        // TODO: [Database Relocation] Need the "deleted_contacts" logic to handle the 'throwIfMessageOutdated' case
        // TODO: [Database Relocation] Need a way to detect _when_ the NTS conversation was hidden (so an old message won't re-show it)
        switch (threadVariant, message) {
            case (_, is ReadReceipt): return /// No visible artifact created so better to keep for more reliable read states
            case (_, is UnsendRequest): return /// We should always process the removal of messages just in case
            
            /// The raw message is always retained (the handler decides whether there is a conversation to show it in)
            case (_, is UnsupportedMessage): return
            
            /// These group update messages update the group state so should be processed even if they were old
            case (.group, is GroupUpdateInviteResponseMessage): return
            case (.group, is GroupUpdateDeleteMemberContentMessage): return
            case (.group, is GroupUpdateMemberLeftMessage): return
                
            /// A `LibSessionMessage` may not contain a timestamp and may contain custom instructions regardless of the
            /// state of the group so we should always process it (it should contain it's own versioning which can be used to determine
            /// if it's old)
            case (.group, is LibSessionMessage): return
            
            /// No special logic for these, just make sure that either the conversation is already visible, or we are allowed to
            /// make a config change
            case (.contact, _), (.community, _), (.legacyGroup, _): break
                
            /// If the destination is a group then ensure:
            /// • We have credentials
            /// • The group hasn't been destroyed
            /// • The user wasn't kicked from the group
            /// • The message wasn't sent before all messages/attachments were deleted
            case (.group, _):
                let messageSentTimestamp: TimeInterval = TimeInterval((message.sentTimestampMs ?? 0) / 1000)
                let groupSessionId: SessionId = SessionId(.group, hex: threadId)
                
                /// Ensure the group is able to receive messages
                try dependencies.mutate(cache: .libSession) { cache in
                    guard
                        cache.hasCredentials(groupSessionId: groupSessionId),
                        !cache.groupIsDestroyed(groupSessionId: groupSessionId),
                        !cache.wasKickedFromGroup(groupSessionId: groupSessionId)
                    else { throw MessageError.outdatedMessage }
                    
                    return
                }
                
                /// Ensure the message shouldn't have been deleted
                try dependencies.mutate(cache: .libSession) { cache in
                    let deleteBefore: TimeInterval = (cache.groupDeleteBefore(groupSessionId: groupSessionId) ?? 0)
                    let deleteAttachmentsBefore: TimeInterval = (cache.groupDeleteAttachmentsBefore(groupSessionId: groupSessionId) ?? 0)
                    
                    guard
                        (
                            deleteBefore == 0 ||
                            messageSentTimestamp > deleteBefore
                        ) && (
                            deleteAttachmentsBefore == 0 ||
                            (message as? VisibleMessage)?.dataMessageHasAttachments == false ||
                            messageSentTimestamp > deleteAttachmentsBefore
                        )
                    else { throw MessageError.outdatedMessage }
                    
                    return
                }
        }
        
        guard !wasValidatedOnReceipt else { return }

        /// If the conversation is not visible in the config and the message was sent before the last config update (minus a buffer period)
        /// then we can assume that the user has hidden/deleted the conversation and it shouldn't be reshown by this (old) message
        try dependencies.mutate(cache: .libSession) { cache in
            let conversationInConfig: Bool? = cache.conversationInConfig(
                threadId: threadId,
                threadVariant: threadVariant,
                visibleOnly: true,
                openGroupUrlInfo: openGroupUrlInfo
            )
            let canPerformConfigChange: Bool? = cache.canPerformChange(
                threadId: threadId,
                threadVariant: threadVariant,
                changeTimestampMs: message.sentTimestampMs
                    .map { Int64($0) }
                    .defaulting(to: dependencies.networkOffsetTimestampMs())
            )
            
            switch (conversationInConfig, canPerformConfigChange) {
                case (false, false): throw MessageError.outdatedMessage
                default: break
            }
        }
        
        /// If we made it here then the message is not outdated
    }
    
    /// Notify any observers of newly received messages
    public static func prepareNotificationsForInsertedInteractions(
        _ db: ObservingDatabase,
        insertedInteractionInfo: InsertedInteractionInfo?,
        isMessageRequest: Bool,
        using dependencies: Dependencies
    ) {
        guard let info: InsertedInteractionInfo = insertedInteractionInfo else { return }
        
        /// This allows observing for an event where a message request receives an unread message
        if isMessageRequest && !info.wasRead {
            db.addEvent(
                MessageEvent(id: info.interactionId, threadId: info.threadId, change: nil),
                forKey: .messageRequestUnreadMessageReceived
            )
        }
        
        /// Need to re-show the message requests section if we received a new message request
        if isMessageRequest && info.numPreviousInteractionsForMessageRequest == 0 {
            dependencies.set(db, .hasHiddenMessageRequests, false)
        }
    }
}
