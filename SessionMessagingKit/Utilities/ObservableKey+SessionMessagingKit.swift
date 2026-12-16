// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.
//
// stringlint:disable

import Foundation
import SessionUtilitiesKit

public extension ObservableKey {
    static let isUsingFullAPNs: ObservableKey = "isUsingFullAPNs"
    
    static func setting(_ key: Setting.BoolKey) -> ObservableKey { ObservableKey(key.rawValue, .setting) }
    static func setting(_ key: Setting.EnumKey) -> ObservableKey { ObservableKey(key.rawValue, .setting) }

    
    static func loadPage(_ screenType: Any.Type) -> ObservableKey {
        ObservableKey("loadPage-\(screenType)", .loadPage)
    }
    
    static func updateSelection(_ screenType: Any.Type, _ id: String) -> ObservableKey {
        ObservableKey("updateSelection-\(screenType)-\(id)", .updateSelection)
    }
    
    static func clearSelection(_ screenType: Any.Type) -> ObservableKey {
        ObservableKey("clearSelection-\(screenType)", .clearSelection)
    }
    
    static func updateScreen(_ screenType: Any.Type) -> ObservableKey {
        ObservableKey("updateScreen-\(screenType)", .updateScreen)
    }
    
    static func typingIndicator(_ threadId: String) -> ObservableKey {
        ObservableKey("typingIndicator-\(threadId)", .typingIndicator)
    }
    
    // MARK: - Contacts
    
    static func profile(_ id: String) -> ObservableKey {
        ObservableKey("profile-\(id)", .profile)
    }
    static func contact(_ id: String) -> ObservableKey {
        ObservableKey("contact-\(id)", .contact)
    }
    
    static let anyContactBlockedStatusChanged: ObservableKey = {
        ObservableKey("anyContactBlockedStatusChanged", .anyContactBlockedStatusChanged)
    }()
    static let anyContactUnblinded: ObservableKey = ObservableKey("anyContactUnblinded", .anyContactUnblinded)
    static let anyProfileProStatusChanged: ObservableKey = {
        ObservableKey("anyProfileProStatusChanged", .anyProfileProStatusChanged)
    }()

    // MARK: - Conversations
    
    static let conversationCreated: ObservableKey = ObservableKey("conversationCreated", .conversationCreated)
    static let anyConversationPinnedPriorityChanged: ObservableKey = {
        ObservableKey("anyConversationPinnedPriorityChanged", .anyConversationPinnedPriorityChanged)
    }()
    
    static func conversationUpdated(_ id: String) -> ObservableKey {
        ObservableKey("conversationUpdated-\(id)", .conversationUpdated)
    }
    static func conversationDeleted(_ id: String) -> ObservableKey {
        ObservableKey("conversationDeleted-\(id)", .conversationDeleted)
    }
    static let anyConversationDeleted: ObservableKey = "anyConversationDeleted"
    
    // MARK: - Messages
    
    static let anyMessageCreatedInAnyConversation: ObservableKey = "anyMessageCreatedInAnyConversation"
    
    static func messageCreated(threadId: String) -> ObservableKey {
        ObservableKey("messageCreated-\(threadId)", .messageCreated)
    }
    static func messageUpdated(id: Int64?, threadId: String) -> ObservableKey {
        ObservableKey("messageUpdated-\(threadId)-\(id.map { "\($0)" } ?? "NULL")", .messageUpdated)
    }
    static func messageDeleted(id: Int64?, threadId: String) -> ObservableKey {
        ObservableKey("messageDeleted-\(threadId)-\(id.map { "\($0)" } ?? "NULL")", .messageDeleted)
    }
    
    static func attachmentCreated(messageId: Int64?) -> ObservableKey {
        ObservableKey("attachmentUpdated-\(messageId.map { "\($0)" } ?? "NULL")", .attachmentCreated)
    }
    static func attachmentUpdated(id: String, messageId: Int64?) -> ObservableKey {
        ObservableKey("attachmentUpdated-\(id)-\(messageId.map { "\($0)" } ?? "NULL")", .attachmentUpdated)
    }
    static func attachmentDeleted(id: String, messageId: Int64?) -> ObservableKey {
        ObservableKey("attachmentDeleted-\(id)-\(messageId.map { "\($0)" } ?? "NULL")", .attachmentDeleted)
    }
    
    static let recentReactionsUpdated: ObservableKey = "recentReactionsUpdated"
    static func reactionsChanged(messageId: Int64) -> ObservableKey {
        ObservableKey("reactionsChanged-\(messageId)", .reactionsChanged)
    }
    
    // MARK: - Message Requests
    
    static let messageRequestAccepted: ObservableKey = "messageRequestAccepted"
    static let messageRequestDeleted: ObservableKey = "messageRequestDeleted"
    static let messageRequestMessageRead: ObservableKey = "messageRequestMessageRead"
    static let messageRequestUnreadMessageReceived: ObservableKey = "messageRequestUnreadMessageReceived"
    
    // MARK: - Groups
    
    static func groupInfo(groupId: String) -> ObservableKey {
        ObservableKey("groupInfo-\(groupId)", .groupInfo)
    }
    
    static func groupMemberCreated(threadId: String) -> ObservableKey {
        ObservableKey("groupMemberCreated-\(threadId)", .groupMemberCreated)
    }
    static func groupMemberUpdated(profileId: String, threadId: String) -> ObservableKey {
        ObservableKey("groupMemberUpdated-\(threadId)-\(profileId)", .groupMemberUpdated)
    }
    
    static func anyGroupMemberDeleted(threadId: String) -> ObservableKey {
        ObservableKey("anyGroupMemberDeleted-\(threadId)", .anyGroupMemberDeleted)
    }
    static func groupMemberDeleted(profileId: String, threadId: String) -> ObservableKey {
        ObservableKey("groupMemberDeleted-\(threadId)-\(profileId)", .groupMemberDeleted)
    }
}

public extension GenericObservableKey {
    static let setting: GenericObservableKey = "setting"
    static let loadPage: GenericObservableKey = "loadPage"
    static let updateSelection: GenericObservableKey = "updateSelection"
    static let clearSelection: GenericObservableKey = "clearSelection"
    static let updateScreen: GenericObservableKey = "updateScreen"
    static let typingIndicator: GenericObservableKey = "typingIndicator"
    static let profile: GenericObservableKey = "profile"
    static let contact: GenericObservableKey = "contact"
    static let anyContactBlockedStatusChanged: GenericObservableKey = "anyContactBlockedStatusChanged"
    static let anyContactUnblinded: GenericObservableKey = "anyContactUnblinded"
    static let anyProfileProStatusChanged: GenericObservableKey = "anyProfileProStatusChanged"

    static let conversationCreated: GenericObservableKey = "conversationCreated"
    static let anyConversationPinnedPriorityChanged: GenericObservableKey = "anyConversationPinnedPriorityChanged"
    static let conversationUpdated: GenericObservableKey = "conversationUpdated"
    static let conversationDeleted: GenericObservableKey = "conversationDeleted"
    static let messageCreated: GenericObservableKey = "messageCreated"
    static let messageUpdated: GenericObservableKey = "messageUpdated"
    static let messageDeleted: GenericObservableKey = "messageDeleted"
    static let attachmentCreated: GenericObservableKey = "attachmentCreated"
    static let attachmentUpdated: GenericObservableKey = "attachmentUpdated"
    static let attachmentDeleted: GenericObservableKey = "attachmentDeleted"
    static let reactionsChanged: GenericObservableKey = "reactionsChanged"
    
    static let groupInfo: GenericObservableKey = "groupInfo"
    static let groupMemberCreated: GenericObservableKey = "groupMemberCreated"
    static let groupMemberUpdated: GenericObservableKey = "groupMemberUpdated"
    static let anyGroupMemberDeleted: GenericObservableKey = "anyGroupMemberDeleted"
    static let groupMemberDeleted: GenericObservableKey = "groupMemberDeleted"
}

// MARK: - Event Payloads - General

public enum CRUDEvent<T> {
    case created
    case updated(T)
    case deleted
    
    var change: T? {
        switch self {
            case .updated(let value): return value
            case .created, .deleted: return nil
        }
    }
}

public struct LoadPageEvent: Hashable, CustomStringConvertible {
    public let target: Target
    
    public enum Target: Hashable {
        case initial
        case initialPageAround(AnyHashable)
        case previousPage(Int)
        case nextPage(Int)
        case jumpTo(AnyHashable, Int)
    }
    
    public static var initial: LoadPageEvent { LoadPageEvent(target: .initial) }
    
    public static func initialPageAround<ID: Hashable>(id: ID) -> LoadPageEvent {
        LoadPageEvent(target: .initialPageAround(id))
    }
    
    public static func previousPage(firstIndex: Int) -> LoadPageEvent {
        LoadPageEvent(target: .previousPage(firstIndex))
    }
    
    public static func nextPage(lastIndex: Int) -> LoadPageEvent {
        LoadPageEvent(target: .nextPage(lastIndex))
    }
    
    public static func jumpTo<ID: Hashable>(id: ID, padding: Int) -> LoadPageEvent {
        LoadPageEvent(target: .jumpTo(id, padding))
    }
    
    public var description: String {
        switch target {
            case .initial: return "initial"
            case .initialPageAround: return "initialPageAround"
            case .previousPage: return "previousPage"
            case .nextPage: return "nextPage"
            case .jumpTo: return "jumpTo"
        }
    }
}

public struct UpdateSelectionEvent: Hashable {
    public let id: String
    public let isSelected: Bool
    
    public init(id: String, isSelected: Bool) {
        self.id = id
        self.isSelected = isSelected
    }
}

public struct TypingIndicatorEvent: Hashable {
    public let threadId: String
    public let change: Change
    
    public enum Change: Hashable {
        case started
        case stopped
    }
}

// MARK: - Event Payloads - Contacts

public struct ProfileEvent: Hashable, CustomStringConvertible {
    public let id: String
    public let change: Change
    
    public enum Change: Hashable {
        case name(String)
        case nickname(String?)
        case displayPictureUrl(String?)
        case proStatus(
            isPro: Bool,
            profileFeatures: SessionPro.ProfileFeatures,
            expiryUnixTimestampSeconds: UInt64,
            revocationTagHex: String?
        )
    }
    
    public var description: String {
        switch change {
            case .name: return "name"
            case .nickname: return "nickname"
            case .displayPictureUrl: return "displayPictureUrl"
            case .proStatus: return "proStatus"
        }
    }
}

public extension ObservingDatabase {
    func addProfileEvent(id: String, change: ProfileEvent.Change) {
        self.addEvent(ObservedEvent(key: .profile(id), value: ProfileEvent(id: id, change: change)))

        /// A pro status change alters *when* a profile's derived pro state next goes stale, so `SessionProManager` needs to
        /// re-evaluate its invalidation schedule - it can't watch the per-id keys since it doesn't know the ids up front
        switch change {
            case .proStatus: self.addEvent(ObservedEvent(key: .anyProfileProStatusChanged, value: nil))
            case .name, .nickname, .displayPictureUrl: break
        }
    }

    func addAllProfileChangeEvents(profile: Profile) {
        switch ProfileEvent.Change.name("") {
            case .name:
                addProfileEvent(id: profile.id, change: .name(profile.name))
                fallthrough
            
            case .nickname:
                addProfileEvent(id: profile.id, change: .nickname(profile.nickname))
                fallthrough
            
            case .displayPictureUrl:
                addProfileEvent(id: profile.id, change: .nickname(profile.displayPictureUrl))
                fallthrough
                
            case .proStatus:
                addProfileEvent(
                    id: profile.id,
                    change: .proStatus(
                        isPro: Profile.ProState(
                            profileFeatures: profile.proFeatures,
                            expiryUnixTimestampSeconds: profile.proExpiryUnixTimestampSeconds,
                            revocationTagHex: profile.proRevocationTagHex
                        ).isPro,
                        profileFeatures: profile.proFeatures,
                        expiryUnixTimestampSeconds: profile.proExpiryUnixTimestampSeconds,
                        revocationTagHex: profile.proRevocationTagHex
                    )
                )
                break
        }
    }
}

public struct ContactEvent: Hashable, CustomStringConvertible {
    public let id: String
    public let change: Change
    
    public enum Change: Hashable {
        case isTrusted(Bool)
        case isApproved(Bool)
        case isBlocked(Bool)
        case didApproveMe(Bool)
        case unblinded(blindedId: String, unblindedId: String)
    }
    
    public var description: String {
        switch change {
            case .isTrusted: return "isTrusted"
            case .isApproved: return "isApproved"
            case .isBlocked: return "isBlocked"
            case .didApproveMe: return "didApproveMe"
            case .unblinded: return "unblinded"
        }
    }
}

public extension ObservingDatabase {
    func addContactEvent(id: String, change: ContactEvent.Change) {
        let event: ContactEvent = ContactEvent(id: id, change: change)
        
        /// When certain contact events occur some screens want to respond to them regardless of whether the current observation
        /// window includes the record, so we need to emit generic "any" events for these cases
        switch change {
            case .isBlocked: addEvent(ObservedEvent(key: .anyContactBlockedStatusChanged, value: event))
            case .unblinded: addEvent(ObservedEvent(key: .anyContactUnblinded, value: event))
            default: break
        }
        
        addEvent(ObservedEvent(key: .contact(id), value: event))
    }
}

// MARK: - Event Payloads - Conversations

public struct ConversationEvent: Hashable, CustomStringConvertible {
    public let id: String
    public let variant: SessionThread.Variant
    public let change: Change?
    
    public enum Change: Hashable {
        case displayName(String)
        case description(String?)
        case displayPictureUrl(String?)
        case pinnedPriority(Int32)
        case shouldBeVisible(Bool)
        case mutedUntilTimestamp(TimeInterval?)
        case onlyNotifyForMentions(Bool)
        case markedAsUnread(Bool)
        case isDraft(Bool)
        
        case messageDraft(String?)
        case disappearingMessageConfiguration(DisappearingMessagesConfiguration?)
        case unreadCount
        
        case markedAsDestroyed
        case markedAsKicked
        
        /// A group's member count, member limit or Pro status may have changed; these are read from libSession so carry no value
        case proStatus
    }
    
    public var description: String {
        switch change {
            case .displayName: return "displayName"
            case .description: return "description"
            case .displayPictureUrl: return "displayPictureUrl"
            case .pinnedPriority: return "pinnedPriority"
            case .shouldBeVisible: return "shouldBeVisible"
            case .mutedUntilTimestamp: return "mutedUntilTimestamp"
            case .onlyNotifyForMentions: return "onlyNotifyForMentions"
            case .markedAsUnread: return "markedAsUnread"
            case .isDraft: return "isDraft"
                
            case .messageDraft: return "messageDraft"
            case .disappearingMessageConfiguration: return "disappearingMessageConfiguration"
            case .unreadCount: return "unreadCount"
                
            case .markedAsDestroyed: return "markedAsDestroyed"
            case .markedAsKicked: return "markedAsKicked"
            case .proStatus: return "proStatus"
            case .none: return "<no change>"
        }
    }
}

public extension ObservingDatabase {
    func addConversationEvent(
        id: String,
        variant: SessionThread.Variant,
        type: CRUDEvent<ConversationEvent.Change>
    ) {
        let event: ConversationEvent = ConversationEvent(id: id, variant: variant, change: type.change)
        
        switch type {
            case .created: addEvent(ObservedEvent(key: .conversationCreated, value: event))
            case .updated:
                addEvent(ObservedEvent(key: .conversationUpdated(id), value: event))
                
                if case .pinnedPriority = type.change {
                    addEvent(ObservedEvent(key: .anyConversationPinnedPriorityChanged, value: event))
                }
                
            case .deleted:
                addEvent(ObservedEvent(key: .conversationDeleted(id), value: event))
                addEvent(ObservedEvent(key: .anyConversationDeleted, value: event))
        }
    }
}

// MARK: - Event Payloads - Messages

public struct MessageEvent: Hashable, CustomStringConvertible {
    public let id: Int64?
    public let threadId: String
    public let change: Change?
    
    public enum Change: Hashable {
        case wasRead(Bool)
        case state(Interaction.State)
        case recipientReadTimestampMs(Int64)
        case markedAsDeleted
        case expirationTimerStarted(TimeInterval, Double)
    }
    
    public var description: String {
        switch change {
            case .wasRead: return "wasRead"
            case .state: return "state"
            case .recipientReadTimestampMs: return "recipientReadTimestampMs"
            case .markedAsDeleted: return "markedAsDeleted"
            case .expirationTimerStarted: return "expirationTimerStarted"
            case .none: return "<no change>"
        }
    }
}

public extension ObservingDatabase {
    func addMessageEvent(id: Int64?, threadId: String, type: CRUDEvent<MessageEvent.Change>) {
        let event: MessageEvent = MessageEvent(id: id, threadId: threadId, change: type.change)
        
        switch type {
            case .created:
                /// When a message is created we need to emit both a thread-specific event and a generic event as the home screen
                /// will only observe thread-specific message events for the currently loaded pages (and receiving a message would
                /// result in a conversation that might be off the screen being moved up into the loaded page range)
                addEvent(ObservedEvent(key: .anyMessageCreatedInAnyConversation, value: event))
                addEvent(ObservedEvent(key: .messageCreated(threadId: threadId), value: event))
                
            case .updated: addEvent(ObservedEvent(key: .messageUpdated(id: id, threadId: threadId), value: event))
            case .deleted: addEvent(ObservedEvent(key: .messageDeleted(id: id, threadId: threadId), value: event))
        }
    }
}

public struct AttachmentEvent: Hashable, CustomStringConvertible {
    public let id: String
    public let messageId: Int64?
    public let change: Change?
    
    public enum Change: Hashable {
        case state(Attachment.State)
    }
    
    public var description: String {
        switch change {
            case .state: return "state"
            case .none: return "<no change>"
        }
    }
}

public extension ObservingDatabase {
    func addAttachmentEvent(id: String, messageId msgId: Int64?, type: CRUDEvent<AttachmentEvent.Change>) {
        let event: AttachmentEvent = AttachmentEvent(id: id, messageId: msgId, change: type.change)
        
        switch type {
            case .created: addEvent(ObservedEvent(key: .attachmentCreated(messageId: msgId), value: event))
            case .updated: addEvent(ObservedEvent(key: .attachmentUpdated(id: id, messageId: msgId), value: event))
            case .deleted: addEvent(ObservedEvent(key: .attachmentDeleted(id: id, messageId: msgId), value: event))
        }
    }
}

public struct ReactionEvent: Hashable, CustomStringConvertible {
    public let id: Int64
    public let messageId: Int64
    public let change: Change
    
    public enum Change: Hashable {
        case added(String)
        case removed(String)
    }
    
    public var description: String {
        switch change {
            case .added: return "added"
            case .removed: return "removed"
        }
    }
}

public extension ObservingDatabase {
    func addReactionEvent(id: Int64, messageId: Int64, change: ReactionEvent.Change) {
        let event: ReactionEvent = ReactionEvent(id: id, messageId: messageId, change: change)
        
        addEvent(ObservedEvent(key: .reactionsChanged(messageId: messageId), value: event))
    }
}

public struct GroupMemberEvent: Hashable, CustomStringConvertible {
    public let profileId: String
    public let threadId: String
    public let change: Change?
    
    public enum Change: Hashable {
        case role(role: GroupMember.Role, status: GroupMember.RoleStatus)
    }
    
    public var description: String {
        switch change {
            case .role: return "role"
            case .none: return "<no change>"
        }
    }
}

public extension ObservingDatabase {
    func addGroupMemberEvent(profileId: String, threadId: String, type: CRUDEvent<GroupMemberEvent.Change>) {
        let event: GroupMemberEvent = GroupMemberEvent(profileId: profileId, threadId: threadId, change: type.change)
        
        switch type {
            case .created: addEvent(ObservedEvent(key: .groupMemberCreated(threadId: threadId), value: event))
            case .updated: addEvent(ObservedEvent(key: .groupMemberUpdated(profileId: profileId, threadId: threadId), value: event))
            case .deleted:
                /// When a group member is deleted we need to emit both a profile+thread-specific event and a thread-specific event
                /// as the message list screen will only observe the thread-specific one to update user count metadata
                addEvent(ObservedEvent(key: .anyGroupMemberDeleted(threadId: threadId), value: event))
                addEvent(ObservedEvent(key: .groupMemberDeleted(profileId: profileId, threadId: threadId), value: event))
        }
    }
}
