// Copyright © 2022 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import CallKit
import UserNotifications
import QuartzCore
import os
import SessionUIKit
import SessionMessagingKit
import SessionNetworkingKit
import SessionUtilitiesKit

// MARK: - Log.Category

private extension Log.Category {
    static let cat: Log.Category = .create("NotificationServiceExtension", defaultLevel: .info)
}

// MARK: - NotificationServiceExtension

public final class NotificationServiceExtension: UNNotificationServiceExtension {
    // Called via the OS so create a default 'Dependencies' instance
    private var dependencies: Dependencies = Dependencies.createEmpty()
    private static let loggerSetupLock: NSLock = NSLock()
    private var startTime: CFTimeInterval = 0
    private var cachedNotificationInfo: NotificationInfo = .invalid
    private let hasCompletedLock: NSLock = NSLock()
    private var _hasCompleted: Bool = false
    
    // MARK: Did receive a remote push notification request
    
    override public func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        self.startTime = CACurrentMediaTime()
        self.cachedNotificationInfo = self.cachedNotificationInfo.with(requestId: request.identifier)
        self.cachedNotificationInfo = self.cachedNotificationInfo.with(contentHandler: contentHandler)
        
        /// Create a new `Dependencies` instance each time so we don't need to worry about state from previous
        /// notifications causing issues with new notifications
        self.dependencies = Dependencies.createEmpty()
        
        /// It's technically possible for `completeSilently` to be called twice due to the NSE timeout so we need to track whether
        /// it has already been handled or not (and need to reset the flag whenever we get a new notification)
        hasCompletedLock.lock()
        self._hasCompleted = false
        hasCompletedLock.unlock()
        
        /// Create the context if we don't have it (needed before _any_ interaction with the database, and by the logger)
        if !dependencies.has(singleton: .appContext) || !dependencies[singleton: .appContext].isValid {
            dependencies.set(singleton: .appContext, to: NotificationServiceExtensionContext(using: dependencies))
            Dependencies.setIsRTLRetriever(requiresMainThread: false) {
                NotificationServiceExtensionContext.determineDeviceRTL()
            }
        }
        
        Self.setupLoggerIfNeeded()
        
        /// Abort if the main app is running
        let mainAppLease: MainAppLease.State = dependencies.mainAppLease
        
        guard !mainAppLease.isActive else {
            return self.completeSilenty(self.cachedNotificationInfo, .ignoreDueToMainAppRunning(mainAppLease))
        }
        
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            return self.completeSilenty(self.cachedNotificationInfo, .ignoreDueToNoContentFromApple)
        }
        
        Log.info(.cat, "didReceive called with requestId: \(request.identifier), \(mainAppLease), proceeding, \(availableMemory).")
        
        /// Setup the extension and handle the notification
        var notificationInfo: NotificationInfo = self.cachedNotificationInfo.with(content: content)
        var processedNotification: ProcessedNotification = (self.cachedNotificationInfo, nil, "", nil, nil)
        
        do {
            let setupResult: SetupResult = try performSetup(notificationInfo)
            notificationInfo = notificationInfo.with(mainAppUnreadCount: setupResult.mainAppUnreadCount)
            notificationInfo = try extractNotificationInfo(notificationInfo)
            try setupGroupIfNeeded(notificationInfo, userConfigsLoadedFromReplica: setupResult.userConfigsLoadedFromReplica)
            
            /// Cache the last updated timestamps for the config dumps so we don't read it from disk in `canPerformChange` when
            /// handling messages
            dependencies.mutate(cache: .libSession) { cache in
                cache.seedDumpTimestampsFromDisk()
            }
            
            processedNotification = try processNotification(notificationInfo)
            try handleNotification(processedNotification)
        }
        catch {
            handleError(
                error,
                info: notificationInfo,
                processedNotification: processedNotification,
                contentHandler: contentHandler
            )
        }
    }
    
    // MARK: - Setup
    
    /// The logger needs to be set up before anything which can complete the notification so every push leaves a line in the log,
    /// otherwise a device which receives pushes can't be told apart from one which doesn't
    ///
    /// It is kept for the life of the process, rather than replaced for each push, so a process writes one log file rather than one
    /// per push (the main app imports them all, so each file costs every later logger setup a directory scan until then) and
    /// pushes handled at the same time don't stop each other's logger. That means it needs its own `Dependencies`, otherwise it
    /// would keep the first push's alive (including its database connection)
    private static func setupLoggerIfNeeded() {
        loggerSetupLock.withLock {
            // stringlint:ignore_start
            guard !Log.loggerExists(withPrefix: "NotificationServiceExtension") else { return }
            
            let dependencies: Dependencies = Dependencies.createEmpty()
            dependencies.set(singleton: .appContext, to: NotificationServiceExtensionContext(using: dependencies))
            Log.setup(with: Logger(
                primaryPrefix: "NotificationServiceExtension",
                customDirectory: "\(dependencies[singleton: .fileManager].appSharedDataDirectoryPath)/Logs/NotificationExtension",
                using: dependencies
            ))
            // stringlint:ignore_stop
        }
    }

    private func performSetup(_ info: NotificationInfo) throws -> SetupResult {
        LibSession.clearLoggers()
        LibSession.setupLogger(using: dependencies)
        
        /// Try to load the `UserMetadata` before doing any further setup (if it doesn't exist then there is no need to continue)
        guard let userMetadata: ExtensionHelper.UserMetadata = dependencies[singleton: .extensionHelper].loadUserMetadata() else {
            throw NotificationError.notReadyForExtension
        }
        
        /// Setup Version Info
        ///
        /// **Note:** `sessionProManager` is deliberately left to be created on demand: the extension only parses messages and the
        /// main app handles them (including Pro entitlement checks) when it imports them, so it is only needed in the rare case where
        /// the extension sends a message
        dependencies.warm(cache: .appVersion)
        
        /// Configure the different targets
        SNUtilitiesKit.configure(
            networkMaxFileSize: Network.maxFileSize,
            maxValidImageDimention: ImageDataManager.DataSource.maxValidDimension,
            using: dependencies
        )
        
        /// Cache the users secret key
        dependencies.mutate(cache: .general) {
            $0.setSecretKey(ed25519SecretKey: userMetadata.ed25519SecretKey)
        }
        
        /// Load the `libSession` state into memory using the `extensionHelper`
        let cache: LibSession.Cache = LibSession.Cache(
            userSessionId: userMetadata.sessionId,
            using: dependencies
        )
        let userConfigsLoadedFromReplica: Set<ConfigDump.Variant> = dependencies[singleton: .extensionHelper].loadUserConfigState(
            into: cache,
            userSessionId: userMetadata.sessionId,
            userEd25519SecretKey: userMetadata.ed25519SecretKey
        )
        dependencies.set(cache: .libSession, to: cache)
        
        /// The `NotificationServiceExtension` needs custom behaviours for it's notification presenter so set it up here
        ///
        /// **Note:** This **MUST** happen after we have loaded the `libSession` cache as the notification settings are
        /// stored in there
        dependencies.set(singleton: .notificationsManager, to: NSENotificationPresenter(using: dependencies))
        
        return (userMetadata.unreadCount, userConfigsLoadedFromReplica)
    }
    
    private func setupGroupIfNeeded(
        _ info: NotificationInfo,
        userConfigsLoadedFromReplica: Set<ConfigDump.Variant>
    ) throws {
        let loadResult: [ConfigDump.Variant: Bool] = try dependencies.mutate(cache: .libSession) { cache in
            try dependencies[singleton: .extensionHelper].loadGroupConfigStateIfNeeded(
                into: cache,
                swarmPublicKey: info.metadata.accountId,
                userEd25519SecretKey: dependencies[cache: .general].ed25519SecretKey
            )
        }
        
        /// Log the result if it is a notification for a group
        guard
            let groupSessionId: SessionId = try? SessionId(from: info.metadata.accountId),
            groupSessionId.prefix == .group
        else { return }
        
        let resultString: String = ConfigDump.Variant.groupVariants
            .map { "\($0): \(loadResult[$0] ?? false)" }
            .joined(separator: ", ")
        Log.info(.cat, "Setup group \(info.metadata.accountId) config state (\(resultString)) for requestId: \(info.requestId).")
        
        /// A subscription can outlive the group (eg. one removed by another device), so drop pushes for groups we no longer have
        /// rather than showing a generic notification which opens an empty conversation
        let isForRemovedGroup: Bool = dependencies.mutate(cache: .libSession) { cache in
            cache.isNotificationForRemovedGroup(
                groupSessionId: groupSessionId,
                userGroupsLoadedFromReplica: userConfigsLoadedFromReplica.contains(.userGroups),
                loadedGroupConfigs: loadResult
            )
        }
        
        guard !isForRemovedGroup else { throw NotificationError.removedGroup }
    }
    
    // MARK: - Notification Handling
    
    private func extractNotificationInfo(_ info: NotificationInfo) throws -> NotificationInfo {
        let (maybeData, metadata, result) = Network.PushNotification.processNotification(
            notificationContent: info.content,
            using: dependencies
        )
        
        switch (result, maybeData, metadata.namespace.isConfigNamespace) {
            /// If we got an explicit failure, or we got a success but no content then show the fallback notification
            case (.failure, _, false), (.success, .none, false):
                throw NotificationError.processingErrorWithFallback(result, metadata)
                
            case (.success, .some(let data), _):
                return NotificationInfo(
                    content: info.content,
                    requestId: info.requestId,
                    contentHandler: info.contentHandler,
                    metadata: metadata,
                    data: data,
                    mainAppUnreadCount: info.mainAppUnreadCount
                )
                
            default: throw NotificationError.processingError(result, metadata, maybeData?.count)
        }
    }
    
    private func processNotification(_ info: NotificationInfo) throws -> ProcessedNotification {
        let processedMessage: ProcessedMessage = try MessageReceiver.parse(
            data: info.data,
            origin: .swarm(
                publicKey: info.metadata.accountId,
                namespace: {
                    switch (info.metadata.namespace, (try? SessionId(from: info.metadata.accountId))?.prefix) {
                        /// There was a bug at one point where the metadata would include a `null` value for the namespace
                        /// because the storage server didn't have an explicit `namespace_id` for the
                        /// `revokedRetrievableGroupMessages` namespace
                        ///
                        /// This code tries to work around that issue
                        ///
                        /// **Note:** This issue was present in storage server version `2.10.0` but this work-around should
                        /// be removed once the network has been fully updated with a fix
                        case (.unknown, .group):
                            return .revokedRetrievableGroupMessages
                        
                        default: return info.metadata.namespace
                    }
                }(),
                serverHash: info.metadata.hash,
                serverTimestampMs: info.metadata.createdTimestampMs,
                serverExpirationTimestamp: (
                    (TimeInterval(dependencies.networkOffsetTimestampMs() + Network.StorageServer.Message.defaultExpirationMs) / 1000)
                )
            ),
            using: dependencies
        )
        try MessageDeduplication.ensureMessageIsNotADuplicate(processedMessage, using: dependencies)
        
        var threadVariant: SessionThread.Variant?
        var threadDisplayName: String?
        
        switch processedMessage {
            case .config:
                threadVariant = nil
                threadDisplayName = nil
                
            case .standard(let threadId, let threadVariantVal, let messageInfo, _):
                threadVariant = threadVariantVal
                threadDisplayName = dependencies.mutate(cache: .libSession) { cache in
                    cache.conversationDisplayName(
                        threadId: threadId,
                        threadVariant: threadVariantVal,
                        contactProfile: nil,    /// No database access in the NSE
                        visibleMessage: messageInfo.message as? VisibleMessage,
                        openGroupName: nil,     /// Community PNs not currently supported
                        openGroupUrlInfo: nil   /// Community PNs not currently supported
                    )
                }
                
                /// There is some dedupe logic for a `CallMessage` as, depending on the state of the call, we may want to
                /// consider the message a duplicate
                try MessageDeduplication.ensureCallMessageIsNotADuplicate(
                    threadId: threadId,
                    callMessage: messageInfo.message as? CallMessage,
                    using: dependencies
                )
        }
        
        return (
            info,
            processedMessage,
            processedMessage.threadId,
            threadVariant,
            threadDisplayName
        )
    }
    
    private func handleNotification(_ notification: ProcessedNotification) throws {
        switch notification.processedMessage {
            case .none: throw MessageError.missingRequiredField("processedMessage")
            case .config(let swarmPublicKey, let namespace, let serverHash, let serverTimestampMs, let data, _):
                try handleConfigMessage(
                    notification,
                    swarmPublicKey: swarmPublicKey,
                    namespace: namespace,
                    serverHash: serverHash,
                    serverTimestampMs: serverTimestampMs,
                    data: data
                )
                
            case .standard(let threadId, let threadVariant, let messageInfo, _):
                try handleStandardMessage(
                    notification,
                    threadId: threadId,
                    threadVariant: threadVariant,
                    messageInfo: messageInfo
                )
        }
    }
    
    private func handleConfigMessage(
        _ notification: ProcessedNotification,
        swarmPublicKey: String,
        namespace: Network.StorageServer.Namespace,
        serverHash: String,
        serverTimestampMs: Int64,
        data: Data
    ) throws {
        guard let processedMessage: ProcessedMessage = notification.processedMessage else {
            throw MessageError.missingRequiredField("processedMessage")
        }
        try dependencies.mutate(cache: .libSession) { cache in
            let latestServerTimestampsMs: [ConfigDump.Variant: Int64] = try cache.mergeConfigMessages(
                swarmPublicKey: swarmPublicKey,
                messages: [
                    ConfigMessageReceiveJob.Details.MessageInfo(
                        namespace: namespace,
                        serverHash: serverHash,
                        serverTimestampMs: serverTimestampMs,
                        data: data
                    )
                ]
            )
            
            try latestServerTimestampsMs.forEach { variant, timestampMs in
                let sessionId: SessionId = SessionId(hex: swarmPublicKey, dumpVariant: variant)
                
                guard let config: LibSession.Config = cache.config(for: variant, sessionId: sessionId) else {
                    return
                }
                
                try updateConfigIfNeeded(
                    cache: cache,
                    config: config,
                    variant: variant,
                    sessionId: sessionId,
                    timestampMs: timestampMs
                )
            }
        }
        
        /// Write the message to disk via the `extensionHelper` so the main app will have it immediately instead of having to wait
        /// for a poll to return
        do {
            try dependencies[singleton: .extensionHelper].saveMessage(
                Network.StorageServer.Message(
                    snode: nil,
                    publicKey: notification.info.metadata.accountId,
                    namespace: notification.info.metadata.namespace,
                    rawMessage: Network.StorageServer.GetMessagesResponse.RawMessage(
                        base64EncodedDataString: notification.info.data.base64EncodedString(),
                        expirationMs: notification.info.metadata.expirationTimestampMs,
                        hash: notification.info.metadata.hash,
                        timestampMs: serverTimestampMs
                    )
                ),
                threadId: swarmPublicKey,
                isUnread: false,
                isMessageRequest: false
            )
        }
        catch { Log.error(.cat, "Failed to save config message to disk: \(error).") }
        
        /// Since we successfully handled the message we should now create the dedupe file for the message so we don't
        /// show duplicate PNs
        try MessageDeduplication.createDedupeFile(processedMessage, using: dependencies)
        
        /// No notification should be shown for config messages so we can just succeed silently here
        completeSilenty(notification.info, .success(notification.info.metadata))
    }
    
    private func updateConfigIfNeeded(
        cache: LibSessionCacheType,
        config: LibSession.Config?,
        variant: ConfigDump.Variant,
        sessionId: SessionId,
        timestampMs: Int64
    ) throws {
        /// A merge which produced no dump changed no config, so the replica (and the "config last changed" date its modification
        /// date carries) must be left alone - advancing it would make messages already received by this extension look outdated
        /// to the main app when it imports them
        guard cache.configNeedsDump(config) else { return }
        
        /// Update the replicated extension config dump (this way any subsequent push notifications will use the correct
        /// data - eg. group encryption keys)
        try dependencies[singleton: .extensionHelper].replicate(
            dump: cache.createDump(
                config: config,
                for: variant,
                sessionId: sessionId,
                timestampMs: timestampMs
            ),
            replaceExisting: true
        )
    }
    
    private func handleStandardMessage(
        _ notification: ProcessedNotification,
        threadId: String,
        threadVariant: SessionThread.Variant,
        messageInfo: MessageReceiveJob.Details.MessageInfo
    ) throws {
        /// Throw if the message is outdated and shouldn't be processed (this is based on pretty flaky logic which checks if the config
        /// has been updated since the message was sent - this should be reworked to be less edge-case prone in the future)
        try MessageReceiver.throwIfMessageOutdated(
            message: messageInfo.message,
            threadId: threadId,
            threadVariant: threadVariant,
            openGroupUrlInfo: nil,  /// Communities current don't support PNs
            using: dependencies
        )
        
        /// No need to check blinded ids as Communities currently don't support PNs
        let userSessionId: SessionId = dependencies[cache: .general].sessionId
        let currentUserSessionIds: Set<String> = [userSessionId.hexString]
        
        /// Define the `displayNameRetriever` so it can be reused
        let displayNameRetriever: DisplayNameRetriever = { [dependencies] sessionId, inMessageBody in
            (dependencies
                .mutate(cache: .libSession) { cache in
                    cache.profile(
                        contactId: sessionId,
                        threadId: threadId,
                        threadVariant: threadVariant,
                        visibleMessage: (messageInfo.message as? VisibleMessage)
                    )
                }?
                .displayName(
                    /// Don't want to show the id in a PN unless it's part of the body
                    includeSessionIdSuffix: (threadVariant == .community && inMessageBody)
                ))
                .defaulting(to: sessionId.truncated())
        }
        
        /// Handle any specific logic needed for the notification extension based on the message type
        switch messageInfo.message {
            /// These have no notification-related behaviours so no need to do anything
            case is TypingIndicator, is DataExtractionNotification, is ExpirationTimerUpdate,
                is MessageRequestResponse:
                break
            
            /// `ReadReceipt` and `UnsendRequest` messages only include basic information which can be used to lookup a
            /// message so need database access in order to do anything (including removing existing notifications) so just ignore them
            case is ReadReceipt, is UnsendRequest: break
            
            /// The invite control message for `group` conversations can result in a member who was kicked from a group
            /// being re-added so we should handle that case (as it could result in the user starting to get valid notifications again)
            ///
            /// Otherwise just save the message to disk
            case let inviteMessage as GroupUpdateInviteMessage:
                try MessageReceiver.validateGroupInvite(message: inviteMessage, using: dependencies)
                try handleGroupInviteOrPromotion(
                    notification,
                    groupSessionId: inviteMessage.groupSessionId,
                    groupName: inviteMessage.groupName,
                    memberAuthData: inviteMessage.memberAuthData,
                    groupIdentitySeed: nil,
                    messageInfo: messageInfo,
                    currentUserSessionIds: currentUserSessionIds,
                    displayNameRetriever: displayNameRetriever
                )
                return
            
            /// The promote control message for `group` conversations can result in a member who was kicked from a group
            /// being re-added so we should handle that case (as it could result in the user starting to get valid notifications again)
            ///
            /// Otherwise just save the message to disk
            case let promoteMessage as GroupUpdatePromoteMessage:
                guard
                    let groupIdentityKeyPair: KeyPair = dependencies[singleton: .crypto].generate(
                        .ed25519KeyPair(seed: Array(promoteMessage.groupIdentitySeed))
                    )
                else { throw CryptoError.invalidSeed }
                
                try handleGroupInviteOrPromotion(
                    notification,
                    groupSessionId: SessionId(.group, publicKey: groupIdentityKeyPair.publicKey),
                    groupName: promoteMessage.groupName,
                    memberAuthData: nil,
                    groupIdentitySeed: promoteMessage.groupIdentitySeed,
                    messageInfo: messageInfo,
                    currentUserSessionIds: currentUserSessionIds,
                    displayNameRetriever: displayNameRetriever
                )
                return
                
            /// The `kickedMessage` for a `group` conversation will result in the credentials for the group being removed and
            /// if the device receives subsequent notifications for the group which fail to decrypt (due to key rotation after being kicked)
            /// then they will fail silently instead of using the fallback notification
            ///
            /// **Note:** LibSession system message doesn't need a proper `decodedMessage` (though it does need a
            /// `sender` so set that to be consistent with other message handling - the "group" sends these messages)
            case let libSessionMessage as LibSessionMessage:
                let info: [MessageReceiver.LibSessionMessageInfo] = try MessageReceiver.decryptLibSessionMessage(
                    threadId: threadId,
                    threadVariant: threadVariant,
                    message: libSessionMessage,
                    decodedMessage: .empty(sender: SessionId(.group, hex: threadId)),
                    using: dependencies
                )
                
                try info.forEach { senderSessionId, domain, plaintext in
                    switch domain {
                        case LibSession.Crypto.Domain.kickedMessage:
                            /// Ensure the `groupKicked` message was valid before continuing
                            ///
                            /// A notification can't show whether the user can still read the group, so a kick which needs
                            /// that answer is left for the poller, which fetches the same kick
                            try LibSessionMessage.validateGroupKickedMessage(
                                plaintext: plaintext,
                                userSessionId: userSessionId,
                                groupSessionId: senderSessionId,
                                serverTimestampMs: libSessionMessage.serverTimestampMs,
                                groupAccess: .unknown,
                                using: dependencies
                            )
                            
                            /// Mark the group as kicked and save the updated config dump
                            try dependencies.mutate(cache: .libSession) { cache in
                                try cache.markAsKicked(groupSessionIds: [senderSessionId.hexString])
                                
                                guard let config: LibSession.Config = cache.config(for: .userGroups, sessionId: userSessionId) else {
                                    return
                                }
                                
                                try updateConfigIfNeeded(
                                    cache: cache,
                                    config: config,
                                    variant: .userGroups,
                                    sessionId: userSessionId,
                                    timestampMs: (
                                        libSessionMessage.sentTimestampMs.map { Int64($0) } ??
                                        Int64(dependencies.dateNow.timeIntervalSince1970 * 1000)
                                    )
                                )
                            }
                            
                        default: Log.error(.messageReceiver, "Received libSession encrypted message with unsupported domain: \(domain)")
                    }
                }
                
                /// Save the message and generate any deduplication files needed
                try saveMessage(
                    notification,
                    threadId: threadId,
                    threadVariant: threadVariant,
                    isMessageRequest: dependencies.mutate(cache: .libSession) { libSession in
                        libSession.isMessageRequest(threadId: threadId, threadVariant: threadVariant)
                    },
                    messageInfo: messageInfo,
                    currentUserSessionIds: currentUserSessionIds
                )
                completeSilenty(notification.info, .success(notification.info.metadata))
                return
                
            case let callMessage as CallMessage:
                switch callMessage.kind {
                    case .preOffer: Log.info(.calls, "Received pre-offer message with uuid: \(callMessage.uuid).")
                    case .offer: Log.info(.calls, "Received offer message (\(callMessage.uuid))")
                    case .answer: Log.info(.calls, "Received answer message (\(callMessage.uuid)).")
                    case .endCall: Log.info(.calls, "Received end call message (\(callMessage.uuid)).")
                    case .provisionalAnswer, .iceCandidates: break
                }
                
                let areCallsEnabled: Bool = dependencies.mutate(cache: .libSession) { cache in
                    cache.get(.areCallsEnabled)
                }
                let hasMicrophonePermission: Bool = {
                    switch Permissions.microphone {
                        case .undetermined: return dependencies[defaults: .appGroup, key: .lastSeenHasMicrophonePermission]
                        default: return (Permissions.microphone == .granted)
                    }
                }()
                let isCallOngoing: Bool = (
                    dependencies[defaults: .appGroup, key: .isCallOngoing] &&
                    (dependencies[defaults: .appGroup, key: .lastCallPreOffer] != nil)
                )
                
                let handling: MessageReceiver.CallMessageExtensionHandling = MessageReceiver.callMessageExtensionHandling(
                    for: callMessage,
                    areCallsEnabled: areCallsEnabled,
                    hasMicrophonePermission: hasMicrophonePermission,
                    isCallOngoing: isCallOngoing,
                    ongoingCallUuid: dependencies[defaults: .appGroup, key: .ongoingCallUuid]
                )
                
                /// Handle the call as needed
                switch handling {
                    case .unableToReceiveCall(let state):
                        /// Update the `CallMessage.state` value so the correct notification logic can occur
                        callMessage.state = state
                    
                    case .respondBusy:
                        guard let sender: String = callMessage.sender else {
                            throw MessageError.missingRequiredField("sender")
                        }
                        guard
                            let userEdKeyPair: KeyPair = dependencies[singleton: .crypto].generate(
                                .ed25519KeyPair(seed: dependencies[cache: .general].ed25519Seed)
                            )
                        else { throw CryptoError.invalidSeed }
                        
                        /// Update the `CallMessage.state` value so the correct notification logic can occur
                        callMessage.state = .missed
                        Log.info(.calls, "Sending end call message because there is an ongoing call.")
                        
                        let semaphore: DispatchSemaphore = DispatchSemaphore(value: 0)
                        Task(priority: .userInitiated) {
                            do {
                                try await MessageReceiver.sendIncomingCallOfferInBusyStateResponse(
                                    threadId: threadId,
                                    message: callMessage,
                                    disappearingMessagesConfiguration: dependencies.mutate(cache: .libSession) { cache in
                                        cache.disappearingMessagesConfig(threadId: threadId, threadVariant: threadVariant)
                                    },
                                    authMethod: Authentication.standard(
                                        sessionId: SessionId(.standard, hex: sender),
                                        ed25519PublicKey: userEdKeyPair.publicKey,
                                        ed25519SecretKey: userEdKeyPair.secretKey
                                    ),
                                    onEvent: { _ in },  /// Do nothing for any of the message sending events
                                    using: dependencies
                                )
                            }
                            catch {
                                Log.error(.cat, "Failed to send incoming call offer in busy state response: \(error)")
                            }
                            semaphore.signal()
                        }
                        let result = semaphore.wait(timeout: .now() + .seconds(Int(Network.defaultTimeout)))
                        
                        if result == .timedOut || isAlreadyCompleted() {
                            throw NotificationError.timeout
                        }
                        
                        /// Show the notification and write the message to disk
                        break
                        
                    case .reportIncomingCall:
                        let isMessageRequest: Bool = dependencies.mutate(cache: .libSession) { libSession in
                            libSession.isMessageRequest(threadId: threadId, threadVariant: threadVariant)
                        }
                        
                        guard let sender: String = callMessage.sender, !sender.isEmpty else {
                            throw MessageError.missingRequiredField("sender")
                        }
                        guard let sentTimestampMs: UInt64 = callMessage.sentTimestampMs, sentTimestampMs > 0 else {
                            throw MessageError.missingRequiredField("sentTimestampMs")
                        }
                        guard
                            threadVariant == .contact,
                            !isMessageRequest
                        else { throw MessageError.invalidMessage("Calls are only supported in 1-to-1 conversations") }
                        
                        /// Save the message and generate any deduplication files needed
                        try saveMessage(
                            notification,
                            threadId: threadId,
                            threadVariant: threadVariant,
                            isMessageRequest: isMessageRequest,
                            messageInfo: messageInfo,
                            currentUserSessionIds: currentUserSessionIds
                        )
                        
                        /// Handle the message as a successful call
                        return handleSuccessForIncomingCall(
                            notification,
                            threadVariant: threadVariant,
                            callMessage: callMessage,
                            sender: sender,
                            sentTimestampMs: sentTimestampMs,
                            displayNameRetriever: displayNameRetriever
                        )
                        
                    case .leaveForMainApp:
                        Log.info(.calls, "Leaving \(callMessage.kind) message for the ongoing call (\(callMessage.uuid)) to the main app.")
                        completeSilenty(notification.info, .ignoreDueToMainAppRunning(dependencies.mainAppLease))
                        return
                    
                    case .standard: break  /// Send all other cases through the standard notification handling
                }
                
            case is VisibleMessage: break
            
            /// An unknown type from someone else gets a placeholder (and so a notification) only in an existing, visible conversation,
            /// anything else (including a newer-format message, which can't be attributed to anyone) is just saved for the main app
            case let unsupportedMessage as UnsupportedMessage
                where unsupportedMessage.placement == .incoming && dependencies.mutate(cache: .libSession, { cache in
                    cache.conversationInConfig(
                        threadId: threadId,
                        threadVariant: threadVariant,
                        visibleOnly: true,
                        openGroupUrlInfo: nil
                    ) == true
                }):
                break
            
            /// For any other message we don't have any custom handling (and don't want to show a notification) so just save these
            /// messages to disk to be processed on next launch (letting the main app do any error handling) and just complete silently
            default:
                try saveMessage(
                    notification,
                    threadId: threadId,
                    threadVariant: threadVariant,
                    isMessageRequest: dependencies.mutate(cache: .libSession) { libSession in
                        libSession.isMessageRequest(threadId: threadId, threadVariant: threadVariant)
                    },
                    messageInfo: messageInfo,
                    currentUserSessionIds: currentUserSessionIds
                )
                completeSilenty(notification.info, .success(notification.info.metadata))
                return
        }
        
        /// Save and notify for the message
        try saveAndNotify(
            notification,
            threadId: threadId,
            threadVariant: threadVariant,
            messageInfo: messageInfo,
            currentUserSessionIds: currentUserSessionIds,
            displayNameRetriever: displayNameRetriever
        )
        
        /// Since we succeeded we can complete silently
        completeSilenty(notification.info, .success(notification.info.metadata))
    }
    
    private func handleGroupInviteOrPromotion(
        _ notification: ProcessedNotification,
        groupSessionId: SessionId,
        groupName: String,
        memberAuthData: Data?,
        groupIdentitySeed: Data?,
        messageInfo: MessageReceiveJob.Details.MessageInfo,
        currentUserSessionIds: Set<String>,
        displayNameRetriever: DisplayNameRetriever
    ) throws {
        typealias GroupInfo = (
            wasMessageRequest: Bool,
            isMessageRequest: Bool,
            wasKickedFromGroup: Bool,
            authMethod: AuthenticationMethod?
        )
        let userSessionId: SessionId = dependencies[cache: .general].sessionId
        let groupInfo: GroupInfo = try dependencies.mutate(cache: .libSession) { cache in
            let groupIdentityKeyPair: KeyPair? = groupIdentitySeed.map {
                dependencies[singleton: .crypto].generate(.ed25519KeyPair(seed: Array($0)))
            }
            let wasKickedFromGroup: Bool = cache.wasKickedFromGroup(groupSessionId: groupSessionId)
            let wasMessageRequest: Bool = cache.isMessageRequest(threadId: groupSessionId.hexString, threadVariant: .group)
            let authMethod: AuthenticationMethod? = {
                switch (groupIdentityKeyPair?.secretKey, memberAuthData) {
                    case (.some(let privateKey), _) where !privateKey.isEmpty:
                        return Authentication.groupAdmin(
                            groupSessionId: groupSessionId,
                            ed25519SecretKey: Array(privateKey)
                        )
                        
                    case (_, .some(let authData)) where !authData.isEmpty:
                        return Authentication.groupMember(
                            groupSessionId: groupSessionId,
                            authData: authData
                        )
                        
                    default: return nil
                }
            }()
            
            guard
                (memberAuthData != nil || groupIdentityKeyPair != nil),
                let sentTimestampMs: UInt64 = messageInfo.message.sentTimestampMs,
                let config: LibSession.Config = cache.config(for: .userGroups, sessionId: userSessionId)
            else { return (wasMessageRequest, wasMessageRequest, wasKickedFromGroup, authMethod) }
            
            /// Add the group credentials key to the `userGroups` config (only include the name if this is a message request as we
            /// don't want to override a value we already have stored)
            try LibSession.upsert(
                groups: [
                    LibSession.GroupUpdateInfo(
                        groupSessionId: groupSessionId.hexString,
                        groupIdentityPrivateKey: groupIdentityKeyPair.map { Data($0.secretKey) },
                        name: (wasMessageRequest ? groupName : nil),
                        authData: memberAuthData,
                        joinedAt: (wasMessageRequest ? TimeInterval(sentTimestampMs / 1000) : nil),
                        invited: (wasMessageRequest ? true : nil)
                    )
                ],
                in: config,
                using: dependencies
            )
            
            /// If we were previously marked as kicked from the group then we need to explicitly mark the user as invited again to
            /// clear the kicked state
            if wasKickedFromGroup {
                try cache.markAsInvited(groupSessionIds: [groupSessionId.hexString])
            }
            
            /// Save the updated `userGroups` config
            try updateConfigIfNeeded(
                cache: cache,
                config: config,
                variant: .userGroups,
                sessionId: userSessionId,
                timestampMs: Int64(sentTimestampMs)
            )
            
            /// If the invite should be auto-approved then do so
            let senderIsApproved: Bool? = messageInfo.message.sender.map { sender in
                guard !dependencies[feature: .updatedGroupsDisableAutoApprove] else { return false }
                
                return cache.isContactApproved(contactId: sender)
            }
            
            if senderIsApproved == true {
                try LibSession.upsert(
                    groups: [
                        LibSession.GroupUpdateInfo(
                            groupSessionId: groupSessionId.hexString,
                            invited: false
                        )
                    ],
                    in: config,
                    using: dependencies
                )
            }
            
            /// If we were given a `groupIdentityPrivateKey` and have a `groupKeys` config then we also need to
            /// update it with the admin key
            guard
                let groupIdentitySeed: Data = groupIdentitySeed,
                let groupKeysConfig: LibSession.Config = cache.config(for: .groupKeys, sessionId: groupSessionId)
            else { return (wasMessageRequest, (wasMessageRequest && senderIsApproved != true), wasKickedFromGroup, authMethod) }
            
            try cache.loadAdminKey(
                groupIdentitySeed: groupIdentitySeed,
                groupSessionId: groupSessionId
            )
            try updateConfigIfNeeded(
                cache: cache,
                config: groupKeysConfig,
                variant: .groupKeys,
                sessionId: groupSessionId,
                timestampMs: Int64(sentTimestampMs)
            )
            
            return (wasMessageRequest, (wasMessageRequest && senderIsApproved != true), wasKickedFromGroup, authMethod)
        }
        
        switch (groupInfo.wasKickedFromGroup, groupInfo.wasMessageRequest) {
            /// If the user was previously kicked from the group then we don't want to show a notification (as they aren't _really_ invited
            /// in this case, and it's more likely they were mistakenly removed and re-added when this occurs)
            ///
            /// Additionally, if the group isn't a message request (ie. is currently in the "invited" state, even prior to auto-approval) then
            /// we don't want to show a notification for any "invite" or "promote" messages as the user should get proper notifications
            /// via the group itself for anything that is relevant
            case (true, _), (_, false):
                try saveMessage(
                    notification,
                    threadId: groupSessionId.hexString,
                    threadVariant: .group,
                    isMessageRequest: groupInfo.isMessageRequest,
                    messageInfo: messageInfo,
                    currentUserSessionIds: currentUserSessionIds
                )
                
            /// Otherwise we want to save the message and trigger the notification
            case (false, true):
                try saveAndNotify(
                    notification,
                    threadId: groupSessionId.hexString,
                    threadVariant: .group,
                    messageInfo: messageInfo,
                    currentUserSessionIds: currentUserSessionIds,
                    displayNameRetriever: displayNameRetriever
                )
        }
        
        /// If the group was auto-approved then we also want to try to subscribe for push notifications for the group (if we can get the cached push token)
        if
            groupInfo.wasMessageRequest && !groupInfo.isMessageRequest,
            let token: String = dependencies[defaults: .standard, key: .deviceToken],
            let authMethod: AuthenticationMethod = groupInfo.authMethod
        {
            /// Since this is an API call we need to wait for it to complete before we trigger the `completeSilently` logic
            Log.info(.cat, "Group invitation was auto-approved, attempting to subscribe for PNs.")
            let semaphore: DispatchSemaphore = DispatchSemaphore(value: 0)
            Task(priority: .userInitiated) {
                _ = try? await Network.PushNotification.subscribe(
                    token: Data(hex: token),
                    swarms: [(groupSessionId, authMethod)],
                    using: dependencies
                )
                semaphore.signal()
            }
            _ = semaphore.wait(timeout: .now() + .seconds(Int(Network.defaultTimeout)))
            
            completeSilenty(notification.info, .success(notification.info.metadata))
            return
        }
        
        /// Since we succeeded we can complete silently
        completeSilenty(notification.info, .success(notification.info.metadata))
    }
    
    private func saveMessage(
        _ notification: ProcessedNotification,
        threadId: String,
        threadVariant: SessionThread.Variant,
        isMessageRequest: Bool,
        messageInfo: MessageReceiveJob.Details.MessageInfo,
        currentUserSessionIds: Set<String>
    ) throws {
        guard let processedMessage: ProcessedMessage = notification.processedMessage else {
            throw MessageError.missingRequiredField("processedMessage")
        }
        
        /// Write the message to disk via the `extensionHelper` so the main app will have it immediately instead of having to wait
        /// for a poll to return
        do {
            guard let sentTimestamp: UInt64 = messageInfo.message.sentTimestampMs, sentTimestamp > 0 else {
                throw MessageError.missingRequiredField("sentTimestamp")
            }
            
            try dependencies[singleton: .extensionHelper].saveMessage(
                Network.StorageServer.Message(
                    snode: nil,
                    publicKey: notification.info.metadata.accountId,
                    namespace: notification.info.metadata.namespace,
                    rawMessage: Network.StorageServer.GetMessagesResponse.RawMessage(
                        base64EncodedDataString: notification.info.data.base64EncodedString(),
                        expirationMs: notification.info.metadata.expirationTimestampMs,
                        hash: notification.info.metadata.hash,
                        timestampMs: Int64(sentTimestamp)
                    )
                ),
                threadId: threadId,
                isUnread: (
                    /// Ensure the type of message can actually be unread
                    Interaction.Variant(
                        message: messageInfo.message,
                        currentUserSessionIds: currentUserSessionIds
                    )?.canBeUnread == true &&
                    /// Ensure the message hasn't been read on another device
                    dependencies.mutate(cache: .libSession, { cache in
                        !cache.timestampAlreadyRead(
                            threadId: threadId,
                            threadVariant: threadVariant,
                            timestampMs: messageInfo.decodedMessage.sentTimestampMs,
                            openGroupUrlInfo: nil  /// Communities currently don't support PNs
                        )
                    }) &&
                    {
                        /// If it's not a `CallMessage` or is a `preOffer` than it can be unread
                        guard
                            let callMessage: CallMessage = messageInfo.message as? CallMessage,
                            callMessage.kind != .preOffer
                        else { return true }
                        
                        /// If there is a dedupe record for the `preOffer` of this call, or a dedupe record for the call in general
                        /// then it would have already incremented the unread count so this message shouldn't count
                        do {
                            try MessageDeduplication.ensureMessageIsNotADuplicate(
                                threadId: threadId,
                                uniqueIdentifier: MessageDeduplication.callPreOfferDedupeIdentifier(
                                    for: callMessage.uuid
                                ),
                                using: dependencies
                            )
                            try MessageDeduplication.ensureMessageIsNotADuplicate(
                                threadId: threadId,
                                uniqueIdentifier: callMessage.uuid,
                                using: dependencies
                            )
                        }
                        catch { return false }
                        
                        /// Otherwise the call should increment the count
                        return true
                    }()
                ),
                isMessageRequest: isMessageRequest
            )
            
            /// Since we successfully handled the message we should now create the dedupe file for the message so we don't
            /// show duplicate PNs
            ///
            /// **Note:** If we fail to write the message to disk then we don't want to create the dedupe files as that would mean
            /// when the main app receives the message it would incorrectly be considered a duplicate (due to the dedupe file) so
            /// in that case the user may receive duplicate PNs (as the lesser of the two evils)
            try MessageDeduplication.createDedupeFile(processedMessage, using: dependencies)
            try MessageDeduplication.createCallDedupeFilesIfNeeded(
                threadId: threadId,
                callMessage: messageInfo.message as? CallMessage,
                using: dependencies
            )
        }
        catch { Log.error(.cat, "Failed to save message to disk: \(error).") }
    }
    
    private func saveAndNotify(
        _ notification: ProcessedNotification,
        threadId: String,
        threadVariant: SessionThread.Variant,
        messageInfo: MessageReceiveJob.Details.MessageInfo,
        currentUserSessionIds: Set<String>,
        displayNameRetriever: DisplayNameRetriever
    ) throws {
        /// Since we are going to save the message and generate deduplication files we need to determine whether we would want
        /// to show the message in case it is a message request (this is done by checking if there are already any dedupe records
        /// for this conversation so needs to be done before they are generated)
        let isMessageRequest: Bool = dependencies.mutate(cache: .libSession) { cache in
            cache.isMessageRequest(
                threadId: threadId,
                threadVariant: threadVariant
            )
        }
        let shouldShowForMessageRequest: Bool = (!isMessageRequest ? false :
            !dependencies[singleton: .extensionHelper].hasDedupeRecordSinceLastCleared(threadId: threadId)
        )
        
        /// Save the message and generate any deduplication files needed
        try saveMessage(
            notification,
            threadId: threadId,
            threadVariant: threadVariant,
            isMessageRequest: isMessageRequest,
            messageInfo: messageInfo,
            currentUserSessionIds: currentUserSessionIds
        )
        
        /// Try to show a notification for the message
        let proto: SNProtoContent = try messageInfo.decodedMessage.decodeProtoContent()
        try dependencies[singleton: .notificationsManager].notifyUser(
            cat: .cat,
            message: messageInfo.message,
            threadId: threadId,
            threadVariant: threadVariant,
            interactionIdentifier: notification.info.metadata.hash,
            interactionVariant: Interaction.Variant(
                message: messageInfo.message,
                currentUserSessionIds: currentUserSessionIds
            ),
            attachmentDescriptionInfo: proto.dataMessage?.attachments.map { attachment in
                Attachment.DescriptionInfo(id: "", proto: attachment)
            },
            openGroupUrlInfo: nil,  /// Communities currently don't support PNs
            applicationState: .background,
            extensionBaseUnreadCount: notification.info.mainAppUnreadCount,
            currentUserSessionIds: currentUserSessionIds,
            displayNameRetriever: displayNameRetriever,
            groupNameRetriever: { threadId, threadVariant in
                switch threadVariant {
                    case .group:
                        let groupId: SessionId = SessionId(.group, hex: threadId)
                        return dependencies.mutate(cache: .libSession) { cache in
                            cache.groupName(groupSessionId: groupId)
                        }
                        
                    case .community: return nil  /// Communities currently don't support PNs
                    default: return nil
                }
            },
            shouldShowForMessageRequest: { shouldShowForMessageRequest }
        )
    }
    
    private func handleError(
        _ error: Error,
        info: NotificationInfo,
        processedNotification: ProcessedNotification?,
        contentHandler: ((UNNotificationContent) -> Void)
    ) {
        switch (error, (try? SessionId(from: info.metadata.accountId))?.prefix, info.metadata.namespace.isConfigNamespace) {
            case (NotificationError.timeout, _, _):
                self.completeSilenty(info, .errorTimeout)
            
            case (NotificationError.notReadyForExtension, _, _):
                self.completeSilenty(info, .errorNotReadyForExtensions)
                
            case (NotificationError.removedGroup, _, _):
                self.completeSilenty(info, .ignoreDueToRemovedGroup)
                
            case (NotificationError.processingErrorWithFallback(let result, let errorMetadata), _, _):
                self.handleFailure(
                    info.with(metadata: errorMetadata),
                    threadId: processedNotification?.threadId,
                    threadVariant: processedNotification?.threadVariant,
                    threadDisplayName: processedNotification?.threadDisplayName,
                    resolution: .errorProcessing(result)
                )
                
            /// Just log if the notification was too long (a ~2k message should be able to fit so these will most commonly be call
            /// or config messages)
            case (NotificationError.processingError(let result, let errorMetadata, _), _, _) where result == .successTooLong:
                self.completeSilenty(info.with(metadata: errorMetadata), .ignoreDueToContentSize(errorMetadata))
                
            case (NotificationError.processingError(let result, let errorMetadata, let actualLength), _, _) where result == .failureNoOrInvalidContent:
                self.completeSilenty(info.with(metadata: errorMetadata), .errorNoContent(errorMetadata, actualLength))
                
            case (NotificationError.processingError(let result, let errorMetadata, _), _, _) where result == .legacyFailure:
                self.completeSilenty(info.with(metadata: errorMetadata), .errorLegacyPushNotification)
                
            case (NotificationError.processingError(let result, let errorMetadata, _), _, _):
                self.completeSilenty(info.with(metadata: errorMetadata), .errorProcessing(result))
                
            case (CryptoError.invalidSeed, _, _):
                self.completeSilenty(info, .ignoreDueToCryptoError(.invalidSeed))
            
            case (MessageError.selfSend, _, _):
                self.completeSilenty(info, .ignoreDueToSelfSend)
                
            case (MessageError.outdatedMessage, _, _):
                self.completeSilenty(info, .ignoreDueToOutdatedMessage)
                
            case (MessageError.ignorableMessage, _, _):
                self.completeSilenty(info, .ignoreDueToRequiresNoNotification)
                
            case (MessageError.ignorableMessageRequestMessage, _, _):
                self.completeSilenty(info, .ignoreDueToMessageRequest)
                
            case (MessageError.duplicateMessage, _, _):
                self.completeSilenty(info, .ignoreDueToDuplicateMessage)
                
            case (MessageError.duplicatedCall(let uuid), _, _):
                self.completeSilenty(info, .ignoreDueToDuplicateCall(uuid))
                
            /// If it was a `decodingFailed` error, but it was for a config namespace then just fail silently (don't
            /// want to show the fallback notification in this case)
            case (MessageError.decodingFailed, _, true):
                self.completeSilenty(info, .errorMessageHandling(.decodingFailed, info.metadata))
                
            /// If it was a `decodingFailed` error for a group conversation and the group doesn't exist or
            /// doesn't have auth info (ie. group destroyed or member kicked), then just fail silently (don't want
            /// to show the fallback notification in these cases)
            case (MessageError.decodingFailed, .group, _):
                guard
                    let threadId: String = processedNotification?.threadId,
                    dependencies.mutate(cache: .libSession, { cache in
                        cache.hasCredentials(groupSessionId: SessionId(.group, hex: threadId))
                    })
                else {
                    self.completeSilenty(info, .errorMessageHandling(.decodingFailed, info.metadata))
                    return
                }
                
                /// The thread exists and we should have been able to decrypt so show the fallback message
                self.handleFailure(
                    info,
                    threadId: processedNotification?.threadId,
                    threadVariant: processedNotification?.threadVariant,
                    threadDisplayName: processedNotification?.threadDisplayName,
                    resolution: .errorMessageHandling(.decodingFailed, info.metadata)
                )
                
            case (let msgError as MessageError, _, _):
                self.handleFailure(
                    info,
                    threadId: processedNotification?.threadId,
                    threadVariant: processedNotification?.threadVariant,
                    threadDisplayName: processedNotification?.threadDisplayName,
                    resolution: .errorMessageHandling(msgError, info.metadata)
                )
                
            default:
                self.handleFailure(
                    info,
                    threadId: processedNotification?.threadId,
                    threadVariant: processedNotification?.threadVariant,
                    threadDisplayName: processedNotification?.threadDisplayName,
                    resolution: .errorOther(error)
                )
        }
    }
    
    // MARK: Handle completion
    
    override public func serviceExtensionTimeWillExpire() {
        /// Called just before the extension will be terminated by the system
        completeSilenty(cachedNotificationInfo, .errorTimeout)
    }
    
    private func completeSilenty(_ info: NotificationInfo, _ resolution: NotificationResolution) {
        /// Ensure we only run this once
        guard shouldProceedWithCompletion() else {
            Log.info(.cat, "Ignoring call to 'completeSilenly', contentHandler already called, requestId: \(info.requestId).")
            Log.flush()
            return
        }
        
        _hasCompleted = true
        hasCompletedLock.unlock()
        
        let silentContent: UNMutableNotificationContent = UNMutableNotificationContent()
        
        switch resolution {
            case .ignoreDueToMainAppRunning: break
            default:
                /// Since we will have already written the message to disk at this stage we can just add the number of unread message files
                /// directly to the `mainAppUnreadCount` in order to get the updated unread count
                if let unreadPendingMessageCount: Int = dependencies[singleton: .extensionHelper].unreadMessageCount() {
                    silentContent.badge = NSNumber(value: info.mainAppUnreadCount + unreadPendingMessageCount)
                }
        }
        
        let duration: CFTimeInterval = (CACurrentMediaTime() - startTime)
        Log.custom(resolution.logLevel, [.cat], "\(resolution) after \(.seconds(duration), unit: .ms), requestId: \(info.requestId), \(availableMemory).")
        Log.flush {
            info.contentHandler(silentContent)
        }
    }
    
    private func handleSuccessForIncomingCall(
        _ notification: ProcessedNotification,
        threadVariant: SessionThread.Variant,
        callMessage: CallMessage,
        sender: String,
        sentTimestampMs: UInt64,
        displayNameRetriever: @escaping DisplayNameRetriever
    ) {
        guard Preferences.isCallKitSupported else {
            Log.info(.cat, "CallKit not supported, handling call as a failure, requestId: \(notification.info.requestId).")
            return handleFailureForVoIP(
                notification,
                threadVariant: threadVariant,
                callMessage: callMessage,
                displayNameRetriever: displayNameRetriever
            )
        }
        
        let payload: [String: Any] = [
            VoipPayloadKey.uuid.rawValue: callMessage.uuid,
            VoipPayloadKey.caller.rawValue: sender,
            VoipPayloadKey.timestamp.rawValue: sentTimestampMs,
            VoipPayloadKey.contactName.rawValue: (
                displayNameRetriever(sender, false) ??
                sender.truncated()
            )
        ]
        
        Log.info(.cat, "Notifying CallKit of new call, requestId: \(notification.info.requestId).")
        CXProvider.reportNewIncomingVoIPPushPayload(payload) { [weak self, dependencies] error in
            guard let self else {
                Log.error(.cat, "Self deallocated in CallKit callback, requestId: \(notification.info.requestId).")
                return
            }
            
            if let error = error {
                Log.error(.cat, "Failed to notify main app of call message: \(error), \(notification.info.requestId).")
                handleFailureForVoIP(
                    notification,
                    threadVariant: threadVariant,
                    callMessage: callMessage,
                    displayNameRetriever: displayNameRetriever
                )
            }
            else {
                dependencies[defaults: .appGroup, key: .lastCallPreOffer] = Date()
                completeSilenty(notification.info, .successCall)
            }
        }
    }
    
    /// The fallback paths construct their own `UNMutableNotificationContent` rather than going through
    /// `NotificationContent.toMutableContent(shouldPlaySound:)`, so nothing else attaches the user's sound to them -
    /// any path which builds content by hand must call this or its notification is delivered silently
    private func applyNotificationSound(
        to content: UNMutableNotificationContent,
        notificationSettings: Preferences.NotificationSettings
    ) {
        /// `didReceive` aborts when the main app is active, so the extension only ever presents notifications on behalf
        /// of a backgrounded app - the "quiet" variants exist for the in-app case and never apply here
        content.sound = notificationSettings.sound.notificationSound(isQuiet: false)
    }
    
    private func handleFailureForVoIP(
        _ notification: ProcessedNotification,
        threadVariant: SessionThread.Variant,
        callMessage: CallMessage,
        displayNameRetriever: DisplayNameRetriever
    ) {
        if isAlreadyCompleted() {
            Log.info(.cat, "Extension already completed, skipping VoIP failure handling for requestId: \(notification.info.requestId).")
            return
        }
        
        let content: UNMutableNotificationContent = UNMutableNotificationContent()
        content.userInfo = [ NotificationUserInfoKey.isFromRemote: true ]
        content.title = Constants.app_name
        applyNotificationSound(
            to: content,
            notificationSettings: dependencies[singleton: .notificationsManager].settings(
                threadId: notification.threadId,
                threadVariant: threadVariant
            )
        )
        content.body = callMessage.sender
            .map { sender in displayNameRetriever(sender, false) }
            .map { senderDisplayName in
                "callsIncoming"
                    .put(key: "name", value: senderDisplayName)
                    .localized()
            }
            .defaulting(to: "callsIncomingUnknown".localized())
        
        /// Since we will have already written the message to disk at this stage we can just add the number of unread message files
        /// directly to the `mainAppUnreadCount` in order to get the updated unread count
        if let unreadPendingMessageCount: Int = dependencies[singleton: .extensionHelper].unreadMessageCount() {
            content.badge = NSNumber(value: notification.info.mainAppUnreadCount + unreadPendingMessageCount)
        }
        
        let request = UNNotificationRequest(
            identifier: notification.info.requestId,
            content: content,
            trigger: nil
        )
        
        Log.info(.cat, "Attempting to add notification for call failure, requestId: \(notification.info.requestId).")
        let semaphore = DispatchSemaphore(value: 0)
        var addError: Error?
        
        UNUserNotificationCenter.current().add(request) { error in
            addError = error
            semaphore.signal()
        }
        let result = semaphore.wait(timeout: .now() + .seconds(3))
        
        if isAlreadyCompleted() {
            Log.info(.cat, "Extension completed during notification add, requestId: \(notification.info.requestId).")
            return
        }
        
        switch result {
            case .success:
                if let addError {
                    Log.error(.cat, "Failed to add notification request for requestId: \(notification.info.requestId) due to error: \(addError).")
                } else {
                    Log.info(.cat, "Successfully added notification request for requestId: \(notification.info.requestId).")
                }
                
            case .timedOut:
                /// Continue from this case anyway as it's possible the callback just didn't fire in time but we want to resolve
                /// execution normally
                Log.error(.cat, "Timed out waiting for UNUserNotificationCenter.add() for requestId: \(notification.info.requestId).")
        }
        
        completeSilenty(notification.info, .errorCallFailure)
    }

    private func handleFailure(
        _ info: NotificationInfo,
        threadId: String?,
        threadVariant: SessionThread.Variant?,
        threadDisplayName: String?,
        resolution: NotificationResolution
    ) {
        let duration: CFTimeInterval = (CACurrentMediaTime() - startTime)
        let targetThreadVariant: SessionThread.Variant = (threadVariant ?? .contact) /// Fallback to `contact`
        let notificationSettings: Preferences.NotificationSettings = dependencies[singleton: .notificationsManager].settings(
            threadId: info.metadata.accountId,
            threadVariant: targetThreadVariant
        )
        let hasOrigin: Bool = resolution.description.contains(info.metadata.messageOriginString)
        Log.error(.cat, "\(resolution) after \(.seconds(duration), unit: .ms), showing generic failure message\(hasOrigin ? "" : " for message from \(info.metadata.messageOriginString)"), requestId: \(info.requestId), \(availableMemory).")
        
        /// Attach the metadata to the notification (if we got far enough to get it - use the explicit `threadVariant` provided, otherwise
        /// try to infer it based on the `accountId` or `threadId` from processing the notification)
        ///
        /// **Note:** All `1-to-1` notifications will have the current users session id for the `accountId` value so only attach
        /// the `accountId` as the `threadId` for group notifications (for which it'll _actually_ be the group id)
        info.content.title = Constants.app_name
        applyNotificationSound(to: info.content, notificationSettings: notificationSettings)
        info.content.userInfo = {
            switch (info.metadata, threadId, try? SessionId.Prefix(from: info.metadata.accountId)) {
                case (_, .some(let threadId), _):
                    return dependencies[singleton: .notificationsManager].notificationUserInfo(
                        threadId: threadId,
                        threadVariant: (
                            threadVariant ??
                            ((try? SessionId.Prefix(from: threadId)) == .group ? .group : .contact)
                        )
                     )
                
                case (.invalid, _, .group):
                    return dependencies[singleton: .notificationsManager].notificationUserInfo(
                        threadId: info.metadata.accountId,
                        threadVariant: .group
                     )
                
                case (.invalid, _, _), (_, .none, _):
                    return [ NotificationUserInfoKey.isFromRemote: true ]
            }
        }()
        
        /// If it's a notification for a group conversation, the notification preferences are right and we have a name for the group
        /// then we should include it in the notification content
        switch (targetThreadVariant, notificationSettings.previewType, threadDisplayName) {
            case (.group, .nameAndPreview, .some(let name)), (.group, .nameNoPreview, .some(let name)),
                (.legacyGroup, .nameAndPreview, .some(let name)), (.legacyGroup, .nameNoPreview, .some(let name)):
                info.content.body = "messageNewYouveGotGroup"
                    .putNumber(1)
                    .put(key: "group_name", value: name)
                    .localized()
                
            default:
                info.content.body = "messageNewYouveGot"
                    .putNumber(1)
                    .localized()
        }
        
        guard shouldProceedWithCompletion() else {
            Log.info(.cat, "Ignoring call to 'handleFailure', contentHandler already called, requestId: \(info.requestId).")
            Log.flush()
            return
        }
        
        Log.flush {
            info.contentHandler(info.content)
        }
    }
}

// MARK: - Convenience

private extension NotificationServiceExtension {
    /// How much more memory the extension can use before the system terminates it
    // stringlint:ignore_contents
    var availableMemory: String {
        "available memory: \(String(format: "%.1f", Double(os_proc_available_memory()) / (1024 * 1024)))MB"
    }
    
    private func isAlreadyCompleted() -> Bool {
        hasCompletedLock.lock()
        defer { hasCompletedLock.unlock() }
        return _hasCompleted
    }
    
    private func shouldProceedWithCompletion() -> Bool {
        hasCompletedLock.lock()
        defer { hasCompletedLock.unlock() }
        
        guard !_hasCompleted else { return false }
        _hasCompleted = true
        return true
    }
    
    struct NotificationInfo {
        static let invalid: NotificationInfo = NotificationInfo(
            content: UNMutableNotificationContent(),
            requestId: "N/A", // stringlint:ignore
            contentHandler: { _ in },
            metadata: .invalid,
            data: Data(),
            mainAppUnreadCount: 0
        )
        
        let content: UNMutableNotificationContent
        let requestId: String
        let contentHandler: ((UNNotificationContent) -> Void)
        let metadata: Network.PushNotification.NotificationMetadata
        let data: Data
        let mainAppUnreadCount: Int
        
        func with(
            requestId: String? = nil,
            content: UNMutableNotificationContent? = nil,
            contentHandler: ((UNNotificationContent) -> Void)? = nil,
            metadata: Network.PushNotification.NotificationMetadata? = nil,
            mainAppUnreadCount: Int? = nil
        ) -> NotificationInfo {
            return NotificationInfo(
                content: (content ?? self.content),
                requestId: (requestId ?? self.requestId),
                contentHandler: (contentHandler ?? self.contentHandler),
                metadata: (metadata ?? self.metadata),
                data: data,
                mainAppUnreadCount: (mainAppUnreadCount ?? self.mainAppUnreadCount)
            )
        }
    }
    
    typealias SetupResult = (
        mainAppUnreadCount: Int,
        userConfigsLoadedFromReplica: Set<ConfigDump.Variant>
    )
    
    typealias ProcessedNotification = (
        info: NotificationInfo,
        processedMessage: ProcessedMessage?,
        threadId: String,
        threadVariant: SessionThread.Variant?,
        threadDisplayName: String?
    )
    
    enum NotificationError: Error {
        case notReadyForExtension
        case processingErrorWithFallback(Network.PushNotification.ProcessResult, Network.PushNotification.NotificationMetadata)
        case processingError(Network.PushNotification.ProcessResult, Network.PushNotification.NotificationMetadata, Int?)
        case removedGroup
        case timeout
    }
}
