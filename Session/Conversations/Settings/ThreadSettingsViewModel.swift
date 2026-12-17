// Copyright © 2022 Rangeproof Pty Ltd. All rights reserved.

import SwiftUI
import Foundation
import PhotosUI
import Combine
import Lucide
import GRDB
import DifferenceKit
import SessionUIKit
import SessionMessagingKit
import SignalUtilitiesKit
import SessionUtilitiesKit
import SessionNetworkingKit

// MARK: - Log.Category

public extension Log.Category {
    static let threadSettingsViewModel: Log.Category = .create("ThreadSettingsViewModel", defaultLevel: .warn)
}

// MARK: - ThreadSettingsViewModel

class ThreadSettingsViewModel: SessionListScreenContent.ViewModelType, NavigationItemSource, NavigatableStateHolder {
    public let dependencies: Dependencies
    public let navigatableState: NavigatableState = NavigatableState()
    public let state: SessionListScreenContent.ListItemDataState<Section, ListItem> = SessionListScreenContent.ListItemDataState()
    public var imageDataManager: ImageDataManagerType { dependencies[singleton: .imageDataManager] }
    
    /// This value is the current state of the view
    @MainActor @Published private(set) var internalState: ViewModelState
    private var observationTask: Task<Void, Never>?
    
    /// Refreshes the group's member limit and PRO badge once its Pro status lapses, which happens without any config change
    private var groupProStatusRefreshTask: Task<Void, Never>?
    
    private let didTriggerSearch: () -> ()
    private var updatedName: String?
    private var updatedDescription: String?
    private var onDisplayPictureSelected: ((ImageDataManager.DataSource, CGRect?) -> Void)?
    private lazy var imagePickerHandler: ImagePickerHandler = ImagePickerHandler(
        onTransition: { [weak self] in self?.transitionToScreen($0, transitionType: $1) },
        onImagePicked: { [weak self] source, cropRect in
            self?.onDisplayPictureSelected?(source, cropRect)
        },
        using: dependencies
    )
    
    // MARK: - Initialization
    
    @MainActor init(
        threadInfo: ConversationInfoViewModel,
        didTriggerSearch: @escaping () -> (),
        using dependencies: Dependencies
    ) {
        self.dependencies = dependencies
        self.didTriggerSearch = didTriggerSearch
        self.internalState = ViewModelState.initialState(threadInfo: threadInfo, using: dependencies)
        
        self.observationTask = ObservationBuilder
            .initialValue(self.internalState)
            .using(dependencies: dependencies)
            .query(ThreadSettingsViewModel.queryState)
            .assign { [weak self] updatedState in
                guard let self = self else { return }
                
                self.groupProStatusRefreshTask?.cancel()
                self.groupProStatusRefreshTask = updatedState.threadInfo.groupInfo?.memberLimit?.scheduleProStatusRefresh(
                    groupSessionId: updatedState.threadInfo.id,
                    using: self.dependencies
                )
                self.state.updateTableData(updatedState.sections(viewModel: self, previousState: self.internalState))
                self.internalState = updatedState
            }
    }
    
    deinit {
        groupProStatusRefreshTask?.cancel()
    }
    
    // MARK: - Config
    
    enum ProfileImageStatus: Equatable {
        case normal
        case expanded
        case qrCode
    }
    
    enum NavItem: Equatable {
        case edit
    }
    
    public enum Section: SessionListScreenContent.ListSection {
        case conversationInfo
        case sessionId
        case sessionIdNoteToSelf
        case content
        case adminActions
        case destructiveActions
        
        public var title: String? {
            switch self {
                case .sessionId: return "accountId".localized()
                case .sessionIdNoteToSelf: return "accountIdYours".localized()
                case .adminActions: return "adminSettings".localized()
                default: return nil
            }
        }
        
        public var style: SessionListScreenContent.ListSectionStyle {
            switch self {
                case .sessionId, .sessionIdNoteToSelf: return .titleSeparator
                case .adminActions, .destructiveActions, .content: return .titleRoundedContent
                default: return .none
            }
        }
        
        public var divider: Bool {
            switch self {
                case .conversationInfo: return false
                default: return true
            }
        }
        
        public var footer: String? { return nil }
        
        public var extraVerticalPadding: CGFloat { return 0 }
        
        public var shadow: Bool { return false }
    }
    
    public enum ListItem: Differentiable {
        case avatar
        case displayName
        case contactName
        case threadDescription
        case sessionId
        
        case copyThreadId
        case searchConversation
        case disappearingMessages
        case pinConversation
        case notifications
        case addToOpenGroup
        case groupMembers
        case askAdminToUpgradeGroup
        case upgradeGroup
        case removeGroupPro
        case attachments
        
        case editGroup
        case promoteAdmins
        case debugSetCustomDisplayPicture
        
        case blockUser
        case hideNoteToSelf
        case clearAllMessages
        case leaveCommunity
        case leaveGroup
        case deleteConversation
        case deleteContact
        
        case debugDeleteAttachmentsBeforeNow
    }
    
    lazy var rightNavItems: AnyPublisher<[SessionNavItem<NavItem>], Never> = $internalState
        .map { [weak self] state -> [SessionNavItem<NavItem>] in
            let canEditDisplayName: Bool = (
                !state.threadInfo.isNoteToSelf &&
                (
                    state.threadInfo.variant == .contact ||
                    state.threadInfo.groupInfo?.currentUserRole == .admin
                )
            )
            
            guard canEditDisplayName else { return [] }
            
            return [
                SessionNavItem(
                    id: .edit,
                    image: Lucide.image(icon: .pencil, size: 22)?
                        .withRenderingMode(.alwaysTemplate),
                    style: .plain,
                    accessibilityIdentifier: "Edit Nickname",
                    action: { [weak self] in
                        guard let info: ConfirmationModal.Info = self?.updateDisplayNameModal(state: state) else {
                            return
                        }
                        
                        self?.transitionToScreen(ConfirmationModal(info: info), transitionType: .present)
                    }
                )
            ]
        }
        .eraseToAnyPublisher()
    
    // MARK: - Content
    
    public struct ViewModelState: ObservableKeyProvider {
        let threadInfo: ConversationInfoViewModel
        let dataCache: ConversationDataCache
        
        @MainActor public func sections(viewModel: ThreadSettingsViewModel, previousState: ViewModelState) -> [SectionModel] {
            ThreadSettingsViewModel.sections(
                state: self,
                viewModel: viewModel
            )
        }
        
        public var observedKeys: Set<ObservableKey> {
            var result: Set<ObservableKey> = [
                .appLifecycle(.willEnterForeground),
                .databaseLifecycle(.resumed),
                .updateScreen(ThreadSettingsViewModel.self),
                .conversationUpdated(threadInfo.id),
                .conversationDeleted(threadInfo.id),
                .profile(threadInfo.userSessionId.hexString),
                .typingIndicator(threadInfo.id),
                .messageCreated(threadId: threadInfo.id),
                .recentReactionsUpdated
            ]

            if SessionId.Prefix.isCommunityBlinded(threadInfo.id) {
                result.insert(.anyContactUnblinded)
            }

            result.insert(contentsOf: threadInfo.observedKeys)

            return result
        }
        
        static func initialState(
            threadInfo: ConversationInfoViewModel,
            using dependencies: Dependencies
        ) -> ViewModelState {
            let dataCache: ConversationDataCache = ConversationDataCache(
                userSessionId: dependencies[cache: .general].sessionId,
                context: ConversationDataCache.Context(
                    source: .conversationSettings(threadId: threadInfo.id),
                    requireFullRefresh: false,
                    requireAuthMethodFetch: false,
                    requiresMessageRequestCountUpdate: false,
                    requiresPinnedConversationCountUpdate: false,
                    requiresInitialUnreadInteractionInfo: false,
                    requireRecentReactionEmojiUpdate: false
                )
            )
            
            return ViewModelState(
                threadInfo: threadInfo,
                dataCache: dataCache
            )
        }
    }
    
    @MainActor var title: String {
        switch internalState.threadInfo.variant {
            case .contact: return "sessionSettings".localized()
            case .legacyGroup, .group, .community: return "deleteAfterGroupPR1GroupSettings".localized()
        }
    }
    
    @Sendable private static func queryState(
        previousState: ViewModelState,
        events: [ObservedEvent],
        isInitialQuery: Bool,
        using dependencies: Dependencies
    ) async -> ViewModelState {
        var threadInfo: ConversationInfoViewModel = previousState.threadInfo
        var dataCache: ConversationDataCache = previousState.dataCache

        /// If there are no events we want to process then just return the current state
        guard isInitialQuery || !events.isEmpty else { return previousState }
        
        /// Split the events between those that need database access and those that don't
        let changes: EventChangeset = events.split(by: { $0.handlingStrategy })

        /// Update the context
        dataCache.withContext(
            source: .conversationSettings(threadId: threadInfo.id),
            requireFullRefresh: (
                isInitialQuery ||
                changes.containsAny(
                    .appLifecycle(.willEnterForeground),
                    .databaseLifecycle(.resumed)
                )
            )
        )
        
        /// Process cache updates first
        dataCache = await ConversationDataHelper.applyNonDatabaseEvents(
            changes,
            currentCache: dataCache,
            using: dependencies
        )
        
        /// Then determine the fetch requirements
        let fetchRequirements: ConversationDataHelper.FetchRequirements = ConversationDataHelper.determineFetchRequirements(
            for: changes,
            currentCache: dataCache,
            itemCache: [threadInfo.id: threadInfo],
            loadPageEvent: nil
        )

        /// Peform any database changes
        if fetchRequirements.needsAnyFetch {
            do {
                guard dependencies[singleton: .storage].syncState.state != .suspended else {
                    throw StorageError.databaseSuspended
                }
                
                try await dependencies[singleton: .storage].read { db in
                    /// Fetch any required data from the cache
                    dataCache = try ConversationDataHelper.fetchFromDatabase(
                        db,
                        requirements: fetchRequirements,
                        currentCache: dataCache,
                        using: dependencies
                    )
                }
            } catch {
                let eventList: String = changes.databaseEvents.map { "\($0)" }.joined(separator: ", ")
                Log.critical(.threadSettingsViewModel, "Failed to fetch state for events [\(eventList)], due to error: \(error)")
            }
        }
        else if !changes.databaseOnlyEvents.isEmpty {
            let eventList: String = changes.databaseOnlyEvents.map { "\($0)" }.joined(separator: ", ")
            Log.warn(.threadSettingsViewModel, "Fetch requirements indicated no fetch was required even though there were database only events, they will be ignored [\(eventList)].")
        }
        
        /// Peform any `libSession` changes
        if fetchRequirements.needsAnyFetch {
            do {
                dataCache = try ConversationDataHelper.fetchFromLibSession(
                    requirements: fetchRequirements,
                    cache: dataCache,
                    using: dependencies
                )
            }
            catch {
                Log.warn(.threadSettingsViewModel, "Failed to handle \(changes.libSessionEvents.count) libSession event(s) due to error: \(error).")
            }
        }
        
        /// Regenerate the `threadInfo` now that the `dataCache` is updated
        if let thread: SessionThread = dataCache.thread(for: threadInfo.id) {
            threadInfo = ConversationInfoViewModel(
                thread: thread,
                dataCache: dataCache,
                using: dependencies
            )
        }

        /// Generate the new state
        return ViewModelState(
            threadInfo: threadInfo,
            dataCache: dataCache
        )
    }
    
    @MainActor private static func sections(
        state: ViewModelState,
        viewModel: ThreadSettingsViewModel
    ) -> [SectionModel] {
        let threadDisplayName: String = state.threadInfo.displayName.deformatted()
        let isThreadHidden: Bool = (
            !state.threadInfo.shouldBeVisible ||
            state.threadInfo.pinnedPriority == LibSession.hiddenPriority
        )

        let showThreadPubkey: Bool = (
            state.threadInfo.variant == .contact || (
                state.threadInfo.variant == .group &&
                viewModel.dependencies[feature: .groupsShowPubkeyInConversationSettings]
            )
        )
        
        // MARK: - Conversation Info
        
        let conversationInfoSection: SectionModel = SectionModel(
            model: .conversationInfo,
            elements: [
                SessionListScreenContent.ListItemInfo(
                    id: .avatar,
                    variant: .profilePicture(
                        info: ListItemProfilePicture.Info(
                            sessionId: state.threadInfo.id,
                            qrCodeImage: {
                                guard state.threadInfo.variant != .group else { return nil }
                                
                                return QRCode.generate(
                                    for: state.threadInfo.qrCodeString,
                                    hasBackground: false,
                                    iconName: "SessionWhite40" // stringlint:ignore
                                )
                            }(),
                            size: .hero,
                            profileInfo: ProfilePictureView.Info.generateInfoFrom(
                                size: .hero,
                                publicKey: state.threadInfo.id,
                                threadVariant: state.threadInfo.variant,
                                displayPictureUrl: state.threadInfo.displayPictureUrl,
                                profile: state.threadInfo.profile,
                                additionalProfile: state.threadInfo.additionalProfile,
                                using: viewModel.dependencies
                            )
                        )
                    )
                ),
                SessionListScreenContent.ListItemInfo(
                    id: .displayName,
                    variant: .tappableText(
                        info: ListItemTappableText.Info(
                            text: threadDisplayName,
                            font: Fonts.Headings.H4,
                            imageAttachment: {
                                guard
                                    state.threadInfo.shouldShowProBadge &&
                                    !state.threadInfo.isNoteToSelf
                                else { return nil }
                                
                                return SessionListScreenContent.TextInfo.ImageAttachment(
                                    position: .trailing,
                                    cacheKey: .themedKey(
                                        SessionProBadge.Size.medium.cacheKey,
                                        themeBackgroundColor: .primary
                                    ),
                                    accessibilityLabel: SessionProBadge.accessibilityLabel,
                                    viewGenerator: { SessionProBadge(size: .medium) }
                                )
                            }(),
                            /// A contact's badge stays part of the name's element; a group's badge shows its Pro status, which UI tests
                            /// check on its own
                            imageAccessibilityIdentifier: (state.threadInfo.variant == .group ? "group-settings-pro-badge" : nil),
                            onTextTap: { [weak viewModel] in
                                guard let info: ConfirmationModal.Info = viewModel?.updateDisplayNameModal(state: state) else {
                                    return
                                }
                                
                                viewModel?.transitionToScreen(ConfirmationModal(info: info), transitionType: .present)
                            },
                            onImageTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                                guard state.threadInfo.variant != .group else {
                                    dependencies[singleton: .sessionProManager].showGroupActivatedCTA(
                                        presenting: { [weak viewModel] modal in
                                            viewModel?.transitionToScreen(modal, transitionType: .present)
                                        }
                                    )
                                    return
                                }
                                
                                /// **The gate reads ACCESS.** The prompt below is covered by the DISPLAY guard in
                                /// `showSessionProCTAIfNeeded`, so a user whose plan reads active but whose proof isn't valid yet sees
                                /// nothing rather than an upsell
                                guard !dependencies[singleton: .sessionProManager].currentUserHasProAccess else {
                                    guard let info: ConfirmationModal.Info = viewModel?.updateDisplayNameModal(state: state) else {
                                        return
                                    }
                                    
                                    viewModel?.transitionToScreen(ConfirmationModal(info: info), transitionType: .present)
                                    
                                    return
                                }
                                
                                dependencies[singleton: .sessionProManager].showSessionProCTAIfNeeded(
                                    .generic(
                                        renew: dependencies[singleton: .sessionProManager]
                                            .currentUserCurrentProState
                                            .status == .expired
                                    ),
                                    onConfirm: {
                                        dependencies[singleton: .sessionProManager].showSessionProBottomSheetIfNeeded(
                                            presenting: { [weak viewModel] bottomSheet in
                                                viewModel?.transitionToScreen(bottomSheet, transitionType: .present)
                                            }
                                        )
                                    },
                                    presenting: { [weak viewModel] modal in
                                        viewModel?.transitionToScreen(modal, transitionType: .present)
                                    }
                                )
                            }
                        )
                    ),
                    accessibility: Accessibility(
                        identifier: "Username",
                        label: threadDisplayName
                    )
                ),
                
                (state.threadInfo.contactInfo == nil || threadDisplayName == state.threadInfo.contactInfo?.displayName ? nil :
                    SessionListScreenContent.ListItemInfo(
                        id: .contactName,
                        variant: .cell(
                            info: ListItemCell.Info(
                                title: SessionListScreenContent.TextInfo(
                                    "(\(state.threadInfo.contactInfo?.displayName ?? ""))", // stringlint:ignore
                                    font: .Body.baseRegular,
                                    alignment: .center,
                                    color: .textSecondary
                                )
                            )
                        )
                    )
                ),
                
                state.threadInfo.conversationDescription.map { conversationDescription in
                    SessionListScreenContent.ListItemInfo(
                        id: .threadDescription,
                        variant: .cell(
                            info: ListItemCell.Info(
                                title: SessionListScreenContent.TextInfo(
                                    conversationDescription,
                                    font: .Body.baseRegular,
                                    alignment: .center,
                                    color: .textSecondary,
                                    interaction: .expandable
                                )
                            )
                        ),
                        accessibility: Accessibility(
                            identifier: "Description",
                            label: conversationDescription
                        )
                    )
                }
            ].compactMap { $0 }
        )
        
        // MARK: - Session Id
        
        let sessionIdSection: SectionModel = SectionModel(
            model: (state.threadInfo.isNoteToSelf ? .sessionIdNoteToSelf : .sessionId),
            elements: [
                SessionListScreenContent.ListItemInfo(
                    id: .sessionId,
                    variant: .cell(
                        info: ListItemCell.Info(
                            title: SessionListScreenContent.TextInfo(
                                state.threadInfo.id,
                                font: .Display.extraLarge,
                                alignment: .center,
                                interaction: .copy
                            )
                        )
                    ),
                    accessibility: Accessibility(
                        identifier: "Session ID",
                        label: state.threadInfo.id
                    )
                )
            ]
        )
        
        // MARK: - Users kicked from groups
        
        guard state.threadInfo.groupInfo?.wasKicked != true else {
            return [
                conversationInfoSection,
                SectionModel(
                    model: .destructiveActions,
                    elements: [
                        SessionListScreenContent.ListItemInfo(
                            id: .leaveGroup,
                            variant: .cell(
                                info: ListItemCell.Info(
                                    leadingAccessory: .icon(
                                        .trash2,
                                        tintColor: .danger
                                    ),
                                    title: SessionListScreenContent.TextInfo(
                                        "groupDelete".localized(),
                                        font: .Headings.H8,
                                        color: .danger
                                    )
                                )
                            ),
                            accessibility: Accessibility(
                                identifier: "Leave group",
                                label: "Leave group"
                            ),
                            confirmationInfo: ConfirmationModal.Info(
                                title: "groupDelete".localized(),
                                body: .attributedText(
                                    "groupDeleteDescriptionMember"
                                        .put(key: "group_name", value: threadDisplayName)
                                        .localizedFormatted(baseFont: ConfirmationModal.explanationFont)
                                ),
                                confirmTitle: "delete".localized(),
                                confirmStyle: .danger,
                                cancelStyle: .alert_text
                            ),
                            onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                                viewModel?.dismissScreen(type: .popToRoot) {
                                    Task(priority: .userInitiated) {
                                        try? await dependencies[singleton: .storage].write { db in
                                            try SessionThread.deleteOrLeave(
                                                db,
                                                type: .leaveGroupAsync,
                                                threadId: state.threadInfo.id,
                                                threadVariant: state.threadInfo.variant,
                                                using: dependencies
                                            )
                                        }
                                    }
                                }
                            }
                        )
                    ]
                )
            ]
        }
        
        // MARK: - Standard Actions
        
        let standardActionsSection: SectionModel = SectionModel(
            model: .content,
            elements: [
                (state.threadInfo.variant == .legacyGroup || state.threadInfo.variant == .group ? nil :
                    SessionListScreenContent.ListItemInfo(
                        id: .copyThreadId,
                        variant: .cell(
                            info: ListItemCell.Info(
                                leadingAccessory: .icon(.copy),
                                title: SessionListScreenContent.TextInfo(
                                    (state.threadInfo.variant == .community ?
                                        "communityUrlCopy".localized() :
                                        "accountIDCopy".localized()
                                    ),
                                    font: .Headings.H8
                                )
                            )
                        ),
                        accessibility: Accessibility(
                            identifier: "Copy Session ID"
                        ),
                        onTap: { [weak viewModel] in
                            switch state.threadInfo.variant {
                                case .contact, .legacyGroup, .group:
                                    UIPasteboard.general.string = state.threadInfo.id

                                case .community:
                                    guard
                                        let communityInfo: ConversationInfoViewModel.CommunityInfo = state.threadInfo.communityInfo,
                                        let urlString: String = LibSession.communityUrlFor(
                                            server: communityInfo.server,
                                            roomToken: communityInfo.roomToken,
                                            publicKey: communityInfo.publicKey
                                        )
                                    else { return }

                                    UIPasteboard.general.string = urlString
                            }

                            viewModel?.showToast(
                                text: "copied".localized(),
                                backgroundColor: .backgroundSecondary
                            )
                        }
                    )
                ),

                SessionListScreenContent.ListItemInfo(
                    id: .searchConversation,
                    variant: .cell(
                        info: ListItemCell.Info(
                            leadingAccessory: .icon(.search),
                            title: SessionListScreenContent.TextInfo(
                                "searchConversation".localized(),
                                font: .Headings.H8
                            )
                        )
                    ),
                    accessibility: Accessibility(
                        identifier: "Search"
                    ),
                    onTap: { [weak viewModel] in viewModel?.didTriggerSearch() }
                ),
                
                (
                    state.threadInfo.variant == .community ||
                    state.threadInfo.isBlocked ||
                    state.threadInfo.groupInfo?.currentUserRole == .admin ? nil :
                    SessionListScreenContent.ListItemInfo(
                        id: .disappearingMessages,
                        variant: .cell(
                            info: ListItemCell.Info(
                                leadingAccessory: .icon(.timer),
                                title: SessionListScreenContent.TextInfo(
                                    "disappearingMessages".localized(),
                                    font: .Headings.H8
                                ),
                                description: SessionListScreenContent.TextInfo(
                                    {
                                        guard
                                            let config: DisappearingMessagesConfiguration = state.threadInfo.disappearingMessagesConfiguration,
                                            config.isEnabled
                                        else { return "off".localized() }
                                        
                                        return (config.type ?? .unknown)
                                            .localizedState(
                                                durationString: config.durationString
                                            )
                                    }(),
                                    font: .Body.smallRegular,
                                    color: .textPrimary
                                )
                            )
                        ),
                        accessibility: Accessibility(
                            identifier: "Disappearing Messages"
                        ),
                        onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                            viewModel?.transitionToScreen(
                                SessionTableViewController(
                                    viewModel: ThreadDisappearingMessagesSettingsViewModel(
                                        threadId: state.threadInfo.id,
                                        threadVariant: state.threadInfo.variant,
                                        currentUserRole: state.threadInfo.groupInfo?.currentUserRole,
                                        config: (
                                            state.threadInfo.disappearingMessagesConfiguration ??
                                            DisappearingMessagesConfiguration.defaultWith(state.threadInfo.id)
                                        ),
                                        using: dependencies
                                    )
                                )
                            )
                        }
                    )
                ),
                
                (state.threadInfo.isBlocked ? nil :
                    SessionListScreenContent.ListItemInfo(
                        id: .pinConversation,
                        variant: .cell(
                            info: ListItemCell.Info(
                                leadingAccessory: .icon(
                                    (state.threadInfo.pinnedPriority > 0 ?
                                        .pinOff :
                                        .pin
                                    )
                                ),
                                title: SessionListScreenContent.TextInfo(
                                    (
                                        state.threadInfo.pinnedPriority  > 0 ?
                                            "pinUnpinConversation".localized() :
                                            "pinConversation".localized()
                                    ),
                                    font: .Headings.H8
                                )
                            )
                        ),
                        accessibility: Accessibility(
                            identifier: "Pin Conversation"
                        ),
                        onTap: { [weak viewModel] in
                            Task {
                                await viewModel?.toggleConversationPinnedStatus(
                                    threadInfo: state.threadInfo
                                )
                            }
                        }
                    )
                 ),
                
                (state.threadInfo.isNoteToSelf || state.threadInfo.isBlocked ? nil :
                    SessionListScreenContent.ListItemInfo(
                        id: .notifications,
                        variant: .cell(
                            info: ListItemCell.Info(
                                leadingAccessory: .icon(
                                    {
                                        if state.threadInfo.onlyNotifyForMentions {
                                            return .atSign
                                        }
                                        
                                        if state.threadInfo.mutedUntilTimestamp != nil {
                                            return .volumeOff
                                        }
                                        
                                        return .volume2
                                    }()
                                ),
                                title: SessionListScreenContent.TextInfo(
                                    "sessionNotifications".localized(),
                                    font: .Headings.H8
                                ),
                                description: SessionListScreenContent.TextInfo(
                                    {
                                        if state.threadInfo.onlyNotifyForMentions {
                                            return "notificationsMentionsOnly".localized()
                                        }
                                        
                                        if state.threadInfo.mutedUntilTimestamp != nil {
                                            return "notificationsMuted".localized()
                                        }
                                        
                                        return "notificationsAllMessages".localized()
                                    }(),
                                    font: .Body.smallRegular,
                                    color: .textPrimary
                                )
                            )
                        ),
                        accessibility: Accessibility(
                            identifier: "Notifications"
                        ),
                        onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                            viewModel?.transitionToScreen(
                                SessionTableViewController(
                                    viewModel: ThreadNotificationSettingsViewModel(
                                        threadId: state.threadInfo.id,
                                        threadVariant: state.threadInfo.variant,
                                        threadOnlyNotifyForMentions: state.threadInfo.onlyNotifyForMentions,
                                        threadMutedUntilTimestamp: state.threadInfo.mutedUntilTimestamp,
                                        using: dependencies
                                    )
                                )
                            )
                        }
                    )
                ),
                
                (state.threadInfo.variant != .community ? nil :
                    SessionListScreenContent.ListItemInfo(
                        id: .addToOpenGroup,
                        variant: .cell(
                            info: ListItemCell.Info(
                                leadingAccessory: .icon(.userRoundPlus),
                                title: SessionListScreenContent.TextInfo(
                                    "membersInvite".localized(),
                                    font: .Headings.H8
                                )
                            )
                        ),
                        accessibility: Accessibility(
                            identifier: "Invite Contacts"
                        ),
                        onTap: { [weak viewModel] in viewModel?.inviteUsersToCommunity(threadInfo: state.threadInfo) }
                    )
                ),
                
                (state.threadInfo.groupInfo?.currentUserRole == nil ? nil :
                    SessionListScreenContent.ListItemInfo(
                        id: .groupMembers,
                        variant: .cell(
                            info: ListItemCell.Info(
                                leadingAccessory: .icon(.usersRound),
                                title: SessionListScreenContent.TextInfo(
                                    "groupMembers".localized(),
                                    font: .Headings.H8
                                ),
                                description: state.threadInfo.groupInfo?.memberLimit.map { status in
                                    SessionListScreenContent.TextInfo(
                                        "groupMemberCount"
                                            .put(key: "count", value: status.count.formatted())
                                            .put(key: "limit", value: status.limit.formatted())
                                            .localized(),
                                        font: .Body.smallRegular,
                                        /// Follows the bar's colours so the count changes at the same point as the rows which
                                        /// depend on it
                                        color: {
                                            switch LibSession.GroupMemberLimit.capacity(total: status.count, limit: status.limit) {
                                                case .normal: return .textPrimary
                                                case .nearlyFull: return .warning
                                                case .full: return .danger
                                            }
                                        }(),
                                        accessibility: Accessibility(identifier: "group-member-count")
                                    )
                                }
                            )
                        ),
                        accessibility: Accessibility(
                            identifier: "Group members"
                        ),
                        onTap: { [weak viewModel] in viewModel?.viewMembers(state: state) }
                    )
                ),
                
                (!viewModel.canShowAskAdminToUpgradeGroup(state: state) ? nil :
                    SessionListScreenContent.ListItemInfo(
                        id: .askAdminToUpgradeGroup,
                        variant: .cell(
                            info: ListItemCell.Info(
                                leadingAccessory: .proBadge(size: .small, themeBackgroundColor: .primary),
                                title: SessionListScreenContent.TextInfo(
                                    "proGroupUpgrade".localized(),
                                    font: .Headings.H8,
                                    color: .primary
                                )
                            )
                        ),
                        accessibility: Accessibility(
                            identifier: "request-group-upgrade-menu-option"
                        ),
                        onTap: { [weak viewModel] in
                            viewModel?.dependencies[singleton: .sessionProManager].showSessionProCTAIfNeeded(
                                .groupNonAdmin(limit: LibSession.proGroupMemberLimit),
                                presenting: { [weak viewModel] modal in
                                    viewModel?.transitionToScreen(modal, transitionType: .present)
                                }
                            )
                        }
                    )
                ),
                
                SessionListScreenContent.ListItemInfo(
                    id: .attachments,
                    variant: .cell(
                        info: ListItemCell.Info(
                            leadingAccessory: .icon(.file),
                            title: SessionListScreenContent.TextInfo(
                                "attachments".localized(),
                                font: .Headings.H8
                            )
                        )
                    ),
                    accessibility: Accessibility(
                        identifier: "All media"
                    ),
                    onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                        viewModel?.transitionToScreen(
                            MediaGalleryViewModel.createAllMediaViewController(
                                threadId: state.threadInfo.id,
                                threadVariant: state.threadInfo.variant,
                                threadTitle: threadDisplayName,
                                focusedAttachmentId: nil,
                                using: dependencies
                            )
                        )
                    }
                )
            ].compactMap { $0 }
        )
        
        // MARK: - Admin Actions
        
        var adminActionsSection: SectionModel?
        
        if state.threadInfo.groupInfo?.currentUserRole == .admin {
            adminActionsSection = SectionModel(
                model: .adminActions,
                elements: [
                    viewModel.upgradeGroupItem(state: state),
                    SessionListScreenContent.ListItemInfo(
                        id: .editGroup,
                        variant: .cell(
                            info: ListItemCell.Info(
                                leadingAccessory: .icon(.userRoundPen),
                                title: SessionListScreenContent.TextInfo(
                                    "manageMembers".localized(),
                                    font: .Headings.H8
                                )
                            )
                        ),
                        accessibility: Accessibility(
                            identifier: "Manage Members"
                        ),
                        onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                            viewModel?.transitionToScreen(
                                SessionTableViewController(
                                    viewModel: EditGroupViewModel(
                                        threadId: state.threadInfo.id,
                                        using: dependencies
                                    )
                                )
                            )
                        }
                    )
                ].compactMap { $0 }
            )
            
            if viewModel.dependencies[feature: .updatedGroupsAllowPromotions] {
                adminActionsSection?.elements.append(
                    SessionListScreenContent.ListItemInfo(
                        id: .promoteAdmins,
                        variant: .cell(
                            info: ListItemCell.Info(
                                leadingAccessory: .icon(
                                    UIImage(named: "table_ic_group_edit")?
                                        .withRenderingMode(.alwaysTemplate)
                                ),
                                title: SessionListScreenContent.TextInfo(
                                    "adminPromote".localized(),
                                    font: .Headings.H8
                                )
                            )
                        ),
                        accessibility: Accessibility(
                            identifier: "Promote admins",
                            label: "Promote admins"
                        ),
                        onTap: { [weak viewModel] in
                            viewModel?.promoteAdmins(state: state)
                        }
                    )
                )
            }
            
            adminActionsSection?.elements.append(
                SessionListScreenContent.ListItemInfo(
                    id: .disappearingMessages,
                    variant: .cell(
                        info: ListItemCell.Info(
                            leadingAccessory: .icon(.timer),
                            title: SessionListScreenContent.TextInfo(
                                "disappearingMessages".localized(),
                                font: .Headings.H8
                            ),
                            description: SessionListScreenContent.TextInfo(
                                {
                                    guard
                                        let config: DisappearingMessagesConfiguration = state.threadInfo.disappearingMessagesConfiguration,
                                        config.isEnabled
                                    else { return "off".localized() }
                                   
                                    return (config.type ?? .unknown)
                                        .localizedState(durationString: config.durationString)
                                }(),
                                font: .Body.smallRegular,
                                color: .textSecondary
                            )
                        )
                    ),
                    accessibility: Accessibility(
                        identifier: "Disappearing Messages"
                    ),
                    onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                        viewModel?.transitionToScreen(
                            SessionTableViewController(
                                viewModel: ThreadDisappearingMessagesSettingsViewModel(
                                    threadId: state.threadInfo.id,
                                    threadVariant: state.threadInfo.variant,
                                    currentUserRole: state.threadInfo.groupInfo?.currentUserRole,
                                    config: (
                                        state.threadInfo.disappearingMessagesConfiguration ??
                                        DisappearingMessagesConfiguration.defaultWith(state.threadInfo.id)
                                    ),
                                    using: dependencies
                                )
                            )
                        )
                    }
                )
            )
            
            // FIXME: [GROUPS REBUILD] Need to build this properly in a future release
            if viewModel.dependencies[feature: .updatedGroupsAllowDisplayPicture] {
                adminActionsSection?.elements.append(
                    SessionListScreenContent.ListItemInfo(
                        id: .debugSetCustomDisplayPicture,
                        variant: .cell(
                            info: ListItemCell.Info(
                                leadingAccessory: .icon(
                                    Lucide.image(icon: .image, size: 24)?
                                        .withRenderingMode(.alwaysTemplate)
                                ),
                                title: SessionListScreenContent.TextInfo(
                                    "[DEBUG] Set Custom Display Picture",    // stringlint:disable
                                    font: .Headings.H8
                                )
                            )
                        ),
                        onTap: { [weak viewModel] in
                            viewModel?.updateGroupDisplayPicture(
                                state: state,
                                currentUrl: state.threadInfo.displayPictureUrl
                            )
                        }
                    )
                )
            }
            
            if let removeGroupProItem: SessionListScreenContent.ListItemInfo<ListItem> = viewModel.removeGroupProItem(state: state) {
                adminActionsSection?.elements.append(removeGroupProItem)
            }
        }
        
        // MARK: - Destructive Actions
        
        var destructiveActionsSection: SectionModel = SectionModel(
            model: .destructiveActions,
            elements: []
        )
        
        if !state.threadInfo.isNoteToSelf && state.threadInfo.variant == .contact {
            destructiveActionsSection.elements.append(
                SessionListScreenContent.ListItemInfo(
                    id: .blockUser,
                    variant: .cell(
                        info: ListItemCell.Info(
                            leadingAccessory: (state.threadInfo.isBlocked ?
                                .icon(
                                    .userRoundCheck,
                                    tintColor: .danger
                                ) :
                                .icon(
                                    UIImage(named: "ic_user_round_ban")?.withRenderingMode(.alwaysTemplate),
                                    tintColor: .danger
                                )
                            ),
                            title: SessionListScreenContent.TextInfo(
                                (state.threadInfo.isBlocked ?
                                    "blockUnblock".localized() :
                                    "block".localized()
                                ),
                                font: .Headings.H8,
                                color: .danger
                            )
                        )
                    ),
                    accessibility: Accessibility(
                        identifier: "Block"
                    ),
                    confirmationInfo: ConfirmationModal.Info(
                        title: (state.threadInfo.isBlocked ?
                            "blockUnblock".localized() :
                            "block".localized()
                        ),
                        body: (state.threadInfo.isBlocked ?
                            .attributedText(
                                "blockUnblockName"
                                    .put(key: "name", value: threadDisplayName)
                                    .localizedFormatted(baseFont: ConfirmationModal.explanationFont)
                            ) :
                            .attributedText(
                                "blockDescription"
                                    .put(key: "name", value: threadDisplayName)
                                    .localizedFormatted(baseFont: ConfirmationModal.explanationFont)
                            )
                        ),
                        confirmTitle: (state.threadInfo.isBlocked ?
                            "blockUnblock".localized() :
                            "block".localized()
                        ),
                        confirmStyle: .danger,
                        cancelStyle: .alert_text
                    ),
                    onTap: { [weak viewModel] in
                        viewModel?.updateBlockedState(
                            from: state.threadInfo.isBlocked,
                            isBlocked: !state.threadInfo.isBlocked,
                            threadId: state.threadInfo.id,
                            displayName: threadDisplayName
                        )
                    }
                )
            )
        }
        
        if state.threadInfo.isNoteToSelf {
            destructiveActionsSection.elements.append(
                SessionListScreenContent.ListItemInfo(
                    id: .hideNoteToSelf,
                    variant: .cell(
                        info: ListItemCell.Info(
                            leadingAccessory: .icon(
                                isThreadHidden ? .eye : .eyeOff,
                                tintColor: isThreadHidden ? .textPrimary : .danger
                            ),
                            title: SessionListScreenContent.TextInfo(
                                isThreadHidden ? "showNoteToSelf".localized() : "noteToSelfHide".localized(),
                                font: .Headings.H8,
                                color: isThreadHidden ? .textPrimary : .danger
                            )
                        )
                    ),
                    accessibility: Accessibility(
                        identifier: (isThreadHidden ? "Show Note to Self" : "Hide Note to Self")
                    ),
                    confirmationInfo: ConfirmationModal.Info(
                        title: isThreadHidden ? "showNoteToSelf".localized() : "noteToSelfHide".localized(),
                        body: (isThreadHidden ?
                            .attributedText(
                                "showNoteToSelfDescription"
                                    .localizedFormatted(baseFont: ConfirmationModal.explanationFont)
                            ) :
                            .attributedText(
                                "hideNoteToSelfDescription"
                                    .localizedFormatted(baseFont: ConfirmationModal.explanationFont)
                            )
                        ),
                        confirmTitle: isThreadHidden ? "show".localized() : "hide".localized(),
                        confirmStyle: isThreadHidden ? .alert_text : .danger,
                        cancelStyle: .alert_text
                    ),
                    onTap: { [dependencies = viewModel.dependencies] in
                        Task(priority: .userInitiated) {
                            try? await dependencies[singleton: .storage].write { db in
                                if isThreadHidden {
                                    try SessionThread.update(
                                        db,
                                        id: state.threadInfo.id,
                                        values: SessionThread.TargetValues(
                                            shouldBeVisible: .setTo(true)
                                        ),
                                        using: dependencies
                                    )
                                } else {
                                    try SessionThread.deleteOrLeave(
                                        db,
                                        type: .hideContactConversation,
                                        threadId: state.threadInfo.id,
                                        threadVariant: state.threadInfo.variant,
                                        using: dependencies
                                    )
                                }
                            }
                        }
                    }
                )
            )
        }
        
        destructiveActionsSection.elements.append(
            SessionListScreenContent.ListItemInfo(
                id: .clearAllMessages,
                variant: .cell(
                    info: ListItemCell.Info(
                        leadingAccessory: .icon(
                            UIImage(named: "ic_message_trash")?.withRenderingMode(.alwaysTemplate),
                            tintColor: .danger
                        ),
                        title: SessionListScreenContent.TextInfo(
                            "clearMessages".localized(),
                            font: .Headings.H8,
                            color: .danger
                        )
                    )
                ),
                accessibility: Accessibility(
                    identifier: "Clear All Messages"
                ),
                confirmationInfo: ConfirmationModal.Info(
                    title: "clearMessages".localized(),
                    body: {
                        guard !state.threadInfo.isNoteToSelf else {
                            return .attributedText(
                                "clearMessagesNoteToSelfDescriptionUpdated"
                                    .localizedFormatted(baseFont: ConfirmationModal.explanationFont)
                            )
                        }
                        
                        switch state.threadInfo.variant {
                            case .contact:
                                return .attributedText(
                                    "clearMessagesChatDescriptionUpdated"
                                        .put(key: "name", value: threadDisplayName)
                                        .localizedFormatted(baseFont: ConfirmationModal.explanationFont)
                                )
                            case .legacyGroup:
                                return .attributedText(
                                    "clearMessagesGroupDescriptionUpdated"
                                        .put(key: "group_name", value: threadDisplayName)
                                        .localizedFormatted(baseFont: ConfirmationModal.explanationFont)
                                )
                            case .community:
                                return .attributedText(
                                    "clearMessagesCommunityUpdated"
                                        .put(key: "community_name", value: threadDisplayName)
                                        .localizedFormatted(baseFont: ConfirmationModal.explanationFont)
                                )
                            case .group:
                                if state.threadInfo.groupInfo?.currentUserRole == .admin {
                                    return .radio(
                                        explanation: "clearMessagesGroupAdminDescriptionUpdated"
                                            .put(key: "group_name", value: threadDisplayName)
                                            .localizedFormatted(baseFont: ConfirmationModal.explanationFont),
                                        warning: nil,
                                        options: [
                                            ConfirmationModal.Info.Body.RadioOptionInfo(
                                                title: "clearOnThisDevice".localized(),
                                                enabled: true,
                                                selected: true,
                                                accessibility: Accessibility(
                                                    identifier: "",
                                                    label: ""
                                                )
                                            ),
                                            ConfirmationModal.Info.Body.RadioOptionInfo(
                                                title: "clearMessagesForEveryone".localized(),
                                                enabled: true,
                                                selected: false,
                                                accessibility: Accessibility(
                                                    identifier: "",
                                                    label: ""
                                                )
                                            )
                                        ]
                                    )
                                } else {
                                    return .attributedText(
                                        "clearMessagesGroupDescriptionUpdated"
                                            .put(key: "group_name", value: threadDisplayName)
                                            .localizedFormatted(baseFont: ConfirmationModal.explanationFont)
                                    )
                                }
                        }
                    }(),
                    confirmTitle: "clear".localized(),
                    confirmStyle: .danger,
                    cancelStyle: .alert_text,
                    dismissOnConfirm: false,
                    onConfirm: { [weak viewModel, dependencies = viewModel.dependencies] modal in
                        if state.threadInfo.variant == .group && state.threadInfo.groupInfo?.currentUserRole == .admin {
                            /// Determine the selected action index
                            let selectedIndex: Int = {
                                switch modal.info.body {
                                    case .radio(_, _, let options):
                                        return options
                                            .enumerated()
                                            .first(where: { _, value in value.selected })
                                            .map { index, _ in index }
                                            .defaulting(to: 0)
                                    
                                    default: return 0
                                }
                            }()
                            
                            // Don't update the group if the selected option is `Clear on this device`
                            if selectedIndex != 0 {
                                viewModel?.deleteAllMessagesBeforeNow(state: state)
                            }
                        }
                        
                        Task(priority: .userInitiated) {
                            do {
                                try await dependencies[singleton: .storage].write { db in
                                    try Interaction.markAllAsDeleted(
                                        db,
                                        threadId: state.threadInfo.id,
                                        threadVariant: state.threadInfo.variant,
                                        options: [.local, .noArtifacts],
                                        using: dependencies
                                    )
                                }
                                
                                await MainActor.run {
                                    modal.dismiss(animated: true) {
                                        viewModel?.showToast(
                                            text: "deleteMessageDeleted"
                                                .putNumber(0)
                                                .localized(),
                                            backgroundColor: .backgroundSecondary
                                        )
                                    }
                                }
                            }
                            catch {
                                Log.error("Failed to clear messages due to error: \(error)")
                                await MainActor.run {
                                    modal.dismiss(animated: true) {
                                        viewModel?.showToast(
                                            text: "deleteMessageFailed"
                                                .putNumber(0)
                                                .localized(),
                                            backgroundColor: .backgroundSecondary
                                        )
                                    }
                                }
                            }
                        }
                    }
                )
            )
        )
    
        if state.threadInfo.variant == .community {
            destructiveActionsSection.elements.append(
                SessionListScreenContent.ListItemInfo(
                    id: .leaveCommunity,
                    variant: .cell(
                        info: ListItemCell.Info(
                            leadingAccessory: .icon(
                                .logOut,
                                tintColor: .danger
                            ),
                            title: SessionListScreenContent.TextInfo(
                                "communityLeave".localized(),
                                font: .Headings.H8,
                                color: .danger
                            )
                        )
                    ),
                    accessibility: Accessibility(
                        identifier: "Leave Community"
                    ),
                    confirmationInfo: ConfirmationModal.Info(
                        title: "communityLeave".localized(),
                        body: .attributedText(
                            "groupLeaveDescription"
                                .put(key: "group_name", value: threadDisplayName)
                                .localizedFormatted(baseFont: ConfirmationModal.explanationFont)
                        ),
                        confirmTitle: "leave".localized(),
                        confirmStyle: .danger,
                        cancelStyle: .alert_text
                    ),
                    onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                        viewModel?.dismissScreen(type: .popToRoot) {
                            Task(priority: .userInitiated) {
                                try? await dependencies[singleton: .storage].write { db in
                                    try SessionThread.deleteOrLeave(
                                        db,
                                        type: .deleteCommunityAndContent,
                                        threadId: state.threadInfo.id,
                                        threadVariant: state.threadInfo.variant,
                                        using: dependencies
                                    )
                                }
                            }
                        }
                    }
                )
            )
        }
        
        if
            state.threadInfo.groupInfo?.currentUserRole != nil || (
                state.threadInfo.groupInfo?.currentUserRole == .admin &&
                (state.threadInfo.groupInfo?.numAdmins ?? 0) > 1
            )
        {
            destructiveActionsSection.elements.append(
                SessionListScreenContent.ListItemInfo(
                    id: .leaveGroup,
                    variant: .cell(
                        info: ListItemCell.Info(
                            leadingAccessory: .icon(
                                .logOut,
                                tintColor: .danger
                            ),
                            title: SessionListScreenContent.TextInfo(
                                "groupLeave".localized(),
                                font: .Headings.H8,
                                color: .danger
                            )
                        )
                    ),
                    accessibility: Accessibility(
                        identifier: "Leave group",
                        label: "Leave group"
                    ),
                    confirmationInfo: ConfirmationModal.Info(
                        title: "groupLeave".localized(),
                        body: .attributedText(
                            "groupLeaveDescription"
                                .put(key: "group_name", value: threadDisplayName)
                                .localizedFormatted(baseFont: ConfirmationModal.explanationFont)
                        ),
                        confirmTitle: "leave".localized(),
                        confirmStyle: .danger,
                        cancelStyle: .alert_text
                    ),
                    onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                        viewModel?.dismissScreen(type: .popToRoot) {
                            Task(priority: .userInitiated) {
                                try? await dependencies[singleton: .storage].write { db in
                                    try SessionThread.deleteOrLeave(
                                        db,
                                        type: .leaveGroupAsync,
                                        threadId: state.threadInfo.id,
                                        threadVariant: state.threadInfo.variant,
                                        using: dependencies
                                    )
                                }
                            }
                        }
                    }
                )
            )
        }
        
        if state.threadInfo.groupInfo?.currentUserRole == .admin {
            destructiveActionsSection.elements.append(
                SessionListScreenContent.ListItemInfo(
                    id: .leaveGroup,
                    variant: .cell(
                        info: ListItemCell.Info(
                            leadingAccessory: .icon(
                                .trash2,
                                tintColor: .danger
                            ),
                            title: SessionListScreenContent.TextInfo(
                                "groupDelete".localized(),
                                font: .Headings.H8,
                                color: .danger
                            )
                        )
                    ),
                    accessibility: Accessibility(
                        identifier: "Delete group",
                        label: "Delete group"
                    ),
                    confirmationInfo: ConfirmationModal.Info(
                        title: "groupDelete".localized(),
                        body: .attributedText(
                            "groupDeleteDescription"
                                .put(key: "group_name", value: threadDisplayName)
                                .localizedFormatted(baseFont: ConfirmationModal.explanationFont)
                        ),
                        confirmTitle: "delete".localized(),
                        confirmStyle: .danger,
                        cancelStyle: .alert_text
                    ),
                    onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                        viewModel?.dismissScreen(type: .popToRoot) {
                            Task(priority: .userInitiated) {
                                try? await dependencies[singleton: .storage].write { db in
                                    try SessionThread.deleteOrLeave(
                                        db,
                                        type: .deleteGroupAndContentForEveryoneAsync,
                                        threadId: state.threadInfo.id,
                                        threadVariant: state.threadInfo.variant,
                                        using: dependencies
                                    )
                                }
                            }
                        }
                    }
                )
            )
        }
        
        if !state.threadInfo.isNoteToSelf && state.threadInfo.variant == .contact {
            destructiveActionsSection.elements.append(
                SessionListScreenContent.ListItemInfo(
                    id: .deleteConversation,
                    variant: .cell(
                        info: ListItemCell.Info(
                            leadingAccessory: .icon(
                                .trash2,
                                tintColor: .danger
                            ),
                            title: SessionListScreenContent.TextInfo(
                                "conversationsDelete".localized(),
                                font: .Headings.H8,
                                color: .danger
                            )
                        )
                    ),
                    accessibility: Accessibility(
                        identifier: "Delete Conversation"
                    ),
                    confirmationInfo: ConfirmationModal.Info(
                        title: "conversationsDelete".localized(),
                        body: .attributedText(
                            "deleteConversationDescription"
                                .put(key: "name", value: threadDisplayName)
                                .localizedFormatted(baseFont: ConfirmationModal.explanationFont)
                        ),
                        confirmTitle: "delete".localized(),
                        confirmStyle: .danger,
                        cancelStyle: .alert_text
                    ),
                    onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                        viewModel?.dismissScreen(type: .popToRoot) {
                            Task(priority: .userInitiated) {
                                try? await dependencies[singleton: .storage].write { db in
                                    try SessionThread.deleteOrLeave(
                                        db,
                                        type: .deleteContactConversationAndMarkHidden,
                                        threadId: state.threadInfo.id,
                                        threadVariant: state.threadInfo.variant,
                                        using: dependencies
                                    )
                                }
                            }
                        }
                    }
                )
            )
            
            destructiveActionsSection.elements.append(
                SessionListScreenContent.ListItemInfo(
                    id: .deleteContact,
                    variant: .cell(
                        info: ListItemCell.Info(
                            leadingAccessory: .icon(
                                UIImage(named: "ic_user_round_trash")?.withRenderingMode(.alwaysTemplate),
                                tintColor: .danger
                            ),
                            title: SessionListScreenContent.TextInfo(
                                "contactDelete".localized(),
                                font: .Headings.H8,
                                color: .danger
                            )
                        )
                    ),
                    accessibility: Accessibility(
                        identifier: "Delete Contact"
                    ),
                    confirmationInfo: ConfirmationModal.Info(
                        title: "contactDelete".localized(),
                        body: .attributedText(
                            "deleteContactDescription"
                                .put(key: "name", value: threadDisplayName)
                                .localizedFormatted(baseFont: ConfirmationModal.explanationFont),
                            scrollMode: .never
                        ),
                        confirmTitle: "delete".localized(),
                        confirmStyle: .danger,
                        cancelStyle: .alert_text
                    ),
                    onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                        viewModel?.dismissScreen(type: .popToRoot) {
                            Task(priority: .userInitiated) {
                                try? await dependencies[singleton: .storage].write { db in
                                    try SessionThread.deleteOrLeave(
                                        db,
                                        type: .deleteContactConversationAndContact,
                                        threadId: state.threadInfo.id,
                                        threadVariant: state.threadInfo.variant,
                                        using: dependencies
                                    )
                                }
                            }
                        }
                    }
                )
            )
        }
        
        // FIXME: [GROUPS REBUILD] Need to build this properly in a future release
        if
            state.threadInfo.variant == .group &&
            viewModel.dependencies[feature: .updatedGroupsDeleteAttachmentsBeforeNow]
        {
            destructiveActionsSection.elements.append(
                SessionListScreenContent.ListItemInfo(
                    id: .debugDeleteAttachmentsBeforeNow,
                    variant: .cell(
                        info: ListItemCell.Info(
                            leadingAccessory: .icon(
                                Lucide.image(icon: .trash2, size: 24)?
                                    .withRenderingMode(.alwaysTemplate),
                                tintColor: .danger
                            ),
                            title: SessionListScreenContent.TextInfo(
                                "[DEBUG] Delete all arrachments before now",    // stringlint:disable
                                font: .Headings.H8,
                                color: .danger
                            )
                        )
                    ),
                    confirmationInfo: ConfirmationModal.Info(
                        title: "delete".localized(),
                        body: .text("Are you sure you want to delete all attachments (and their associated messages) sent before now for all group members?"),   // stringlint:disable
                        confirmTitle: "delete".localized(),
                        confirmStyle: .danger,
                        cancelStyle: .alert_text
                    ),
                    onTap: { [weak viewModel] in viewModel?.deleteAllAttachmentsBeforeNow(state: state) }
                )
            )
        }
        
        return [
            conversationInfoSection,
            (!showThreadPubkey ? nil : sessionIdSection),
            standardActionsSection,
            adminActionsSection,
            destructiveActionsSection
        ].compactMap { $0 }
    }
    
    // MARK: - Functions
    
    private func inviteUsersToCommunity(threadInfo: ConversationInfoViewModel) {
        guard
            let communityInfo: ConversationInfoViewModel.CommunityInfo = threadInfo.communityInfo,
            let communityUrl: String = LibSession.communityUrlFor(
                server: communityInfo.server,
                roomToken: communityInfo.roomToken,
                publicKey: communityInfo.publicKey
            )
        else { return }
        
        let contact: TypedTableAlias<Contact> = TypedTableAlias()
        let groupMember: TypedTableAlias<GroupMember> = TypedTableAlias()
        
        self.transitionToScreen(
            SessionTableViewController(
                viewModel: UserListViewModel<Contact>(
                    title: "membersInvite".localized(),
                    emptyState: "contactNone".localized(),
                    showProfileIcons: false,
                    request: SQLRequest("""
                        SELECT \(contact.allColumns)
                        FROM \(contact)
                        LEFT JOIN \(groupMember) ON (
                            \(groupMember[.groupId]) = \(threadInfo.id) AND
                            \(groupMember[.profileId]) = \(contact[.id])
                        )
                        WHERE (
                            \(groupMember[.profileId]) IS NULL AND
                            \(contact[.isApproved]) = TRUE AND
                            \(contact[.didApproveMe]) = TRUE AND
                            \(contact[.isBlocked]) = FALSE AND
                            \(contact[.id]) NOT IN \(threadInfo.currentUserSessionIds)
                        )
                    """),
                    footerTitle: "membersInviteTitle".localized(),
                    footerAccessibility: Accessibility(
                        identifier: "Invite contacts button"
                    ),
                    onSubmit: .callback { [dependencies] viewModel, selectedUserInfo in
                        viewModel?.showToast(
                            text: "groupInviteSending"
                                .putNumber(selectedUserInfo.count)
                                .localized(),
                            backgroundColor: .backgroundSecondary
                        )
                        
                        Task(priority: .userInitiated) {
                            try? await dependencies[singleton: .storage].write { db in
                                try selectedUserInfo.forEach { userInfo in
                                    let sentTimestampMs: Int64 = dependencies.networkOffsetTimestampMs()
                                    let thread: SessionThread = try SessionThread.upsert(
                                        db,
                                        id: userInfo.profileId,
                                        variant: .contact,
                                        values: SessionThread.TargetValues(
                                            creationDateTimestamp: .useExistingOrSetTo(TimeInterval(sentTimestampMs) / 1000),
                                            shouldBeVisible: .useExisting
                                        ),
                                        using: dependencies
                                    )
                                    
                                    try LinkPreview(
                                        url: communityUrl,
                                        variant: .openGroupInvitation,
                                        title: communityInfo.name,
                                        using: dependencies
                                    )
                                    .upsert(db)
                                    
                                    let destinationDisappearingMessagesConfiguration: DisappearingMessagesConfiguration? = try? DisappearingMessagesConfiguration
                                        .filter(id: userInfo.profileId)
                                        .filter(DisappearingMessagesConfiguration.Columns.isEnabled == true)
                                        .fetchOne(db)
                                    let interaction: Interaction = try Interaction(
                                        threadId: thread.id,
                                        threadVariant: thread.variant,
                                        authorId: threadInfo.userSessionId.hexString,
                                        variant: .standardOutgoing,
                                        timestampMs: sentTimestampMs,
                                        expiresInSeconds: destinationDisappearingMessagesConfiguration?.expiresInSeconds(),
                                        expiresStartedAtMs: destinationDisappearingMessagesConfiguration?.initialExpiresStartedAtMs(
                                            sentTimestampMs: Double(sentTimestampMs)
                                        ),
                                        linkPreviewUrl: communityUrl,
                                        using: dependencies
                                    )
                                    .inserted(db)
                                    Interaction.recordSentMessageForSeedBanner(db, threadVariant: thread.variant, using: dependencies)
                                    
                                    try MessageSender.send(
                                        db,
                                        interaction: interaction,
                                        threadId: thread.id,
                                        threadVariant: thread.variant,
                                        using: dependencies
                                    )
                                    
                                    /// Trigger disappear after read
                                    DisappearingMessagesJob.startExpirationIfNeeded(
                                        db,
                                        interaction: interaction,
                                        startedAtMs: Double(sentTimestampMs),
                                        using: dependencies
                                    )
                                }
                            }
                        }
                    },
                    using: dependencies
                )
            ),
            transitionType: .push
        )
    }
    
    public static func createMemberListViewController(
        threadId: String,
        transitionToConversation: @escaping @MainActor (ConversationInfoViewModel?) -> Void,
        using dependencies: Dependencies
    ) -> UIViewController {
        let limitInputs: LibSession.GroupMemberLimit.Inputs = LibSession.GroupMemberLimit.Inputs(using: dependencies)
        let memberLimit: LibSession.GroupMemberLimit? = (try? SessionId(from: threadId)).flatMap { groupSessionId in
            dependencies.mutate(cache: .libSession) { cache in
                cache.groupMemberLimit(groupSessionId: groupSessionId, inputs: limitInputs)
            }
        }
        
        return SessionTableViewController(
            viewModel: UserListViewModel(
                title: "groupMembers".localized(),
                showProfileIcons: true,
                request: GroupMember
                    .select(
                        GroupMember.Columns.groupId,
                        GroupMember.Columns.profileId,
                        max(GroupMember.Columns.role).forKey(GroupMember.Columns.role.name),
                        GroupMember.Columns.roleStatus,
                        GroupMember.Columns.isHidden
                    )
                    .filter(GroupMember.Columns.groupId == threadId)
                    .group(GroupMember.Columns.profileId),
                onTap: .callback { _, memberInfo in
                    let maybeThreadInfo: ConversationInfoViewModel? = try? await dependencies[singleton: .storage].write { db in
                        try SessionThread.upsert(
                            db,
                            id: memberInfo.profileId,
                            variant: .contact,
                            values: SessionThread.TargetValues(
                                creationDateTimestamp: .useExistingOrSetTo(
                                    dependencies.networkOffsetTimestampMs() / 1000
                                ),
                                shouldBeVisible: .useExisting,
                                isDraft: .useExistingOrSetTo(true)
                            ),
                            using: dependencies
                        )

                        return try ConversationViewModel.fetchConversationInfo(
                            db,
                            threadId: memberInfo.profileId,
                            using: dependencies
                        )
                    }
                    
                    await MainActor.run {
                        transitionToConversation(maybeThreadInfo)
                    }
                },
                memberLimit: memberLimit.map { UserListViewModel<GroupMember>.MemberLimit(status: $0, selection: nil) },
                using: dependencies
            )
        )
    }
    
    /// Members who aren't admins can ask an admin to upgrade a group which isn't Pro once it is nearly full, which is when the limit
    /// starts to matter to them
    @MainActor fileprivate func canShowAskAdminToUpgradeGroup(state: ViewModelState) -> Bool {
        guard
            dependencies[feature: .sessionProEnabled],
            let groupInfo: ConversationInfoViewModel.GroupInfo = state.threadInfo.groupInfo,
            groupInfo.currentUserRole != nil,
            groupInfo.currentUserRole != .admin,
            let status: LibSession.GroupMemberLimit = groupInfo.memberLimit,
            !status.isPro
        else { return false }
        
        return (LibSession.GroupMemberLimit.capacity(total: status.count, limit: status.limit) != .normal)
    }
    
    /// Any admin of a group which isn't Pro can upgrade it with their Session Pro (or be offered it)
    @MainActor fileprivate func upgradeGroupItem(state: ViewModelState) -> SessionListScreenContent.ListItemInfo<ListItem>? {
        guard
            dependencies[feature: .sessionProEnabled],
            state.threadInfo.groupInfo?.currentUserRole == .admin,
            let status: LibSession.GroupMemberLimit = state.threadInfo.groupInfo?.memberLimit,
            !status.isPro,
            let groupSessionId: SessionId = try? SessionId(from: state.threadInfo.id)
        else { return nil }
        
        return SessionListScreenContent.ListItemInfo(
            id: .upgradeGroup,
            variant: .cell(
                info: ListItemCell.Info(
                    leadingAccessory: .proBadge(size: .small, themeBackgroundColor: .primary),
                    title: SessionListScreenContent.TextInfo(
                        "proGroupUpgrade".localized(),
                        font: .Headings.H8,
                        color: .primary
                    )
                )
            ),
            accessibility: Accessibility(
                identifier: "upgrade-group-menu-option"
            ),
            onTap: { [weak self] in self?.upgradeGroup(groupSessionId: groupSessionId, status: status) }
        )
    }
    
    /// An admin whose own proof makes the group Pro can stop sharing it
    @MainActor fileprivate func removeGroupProItem(state: ViewModelState) -> SessionListScreenContent.ListItemInfo<ListItem>? {
        guard
            dependencies[feature: .sessionProEnabled],
            state.threadInfo.groupInfo?.currentUserRole == .admin,
            state.threadInfo.groupInfo?.memberLimit?.isPro == true,
            let groupSessionId: SessionId = try? SessionId(from: state.threadInfo.id),
            LibSession.hasOwnAdminProProof(groupSessionId: groupSessionId, using: dependencies)
        else { return nil }
        
        return SessionListScreenContent.ListItemInfo(
            id: .removeGroupPro,
            variant: .cell(
                info: ListItemCell.Info(
                    leadingAccessory: .icon(.circleX, tintColor: .danger),
                    title: SessionListScreenContent.TextInfo(
                        "proGroupRemove".localized(),
                        font: .Headings.H8,
                        color: .danger
                    )
                )
            ),
            accessibility: Accessibility(
                identifier: "remove-group-pro-menu-option"
            ),
            confirmationInfo: ConfirmationModal.Info(
                title: "proGroupRemove".localized(),
                body: .text(
                    "proGroupRemoveDescription"
                        .put(key: "limit", value: LibSession.standardGroupMemberLimit)
                        .localized(),
                    /// The explanation is long, and scrolling would hide part of what the admin is agreeing to
                    scrollMode: .never
                ),
                confirmTitle: "remove".localized(),
                confirmStyle: .danger,
                confirmAccessibility: Accessibility(identifier: "remove-group-pro-confirm-button"),
                cancelStyle: .alert_text
            ),
            onTap: { [dependencies] in
                Task.detached(priority: .userInitiated) {
                    do {
                        try await dependencies[singleton: .storage].write { db in
                            try LibSession.eraseOwnAdminProProof(db, groupSessionId: groupSessionId, using: dependencies)
                        }
                    }
                    catch {
                        Log.error(.threadSettingsViewModel, "Failed to remove group Pro due to error: \(error)")
                    }
                }
            }
        )
    }
    
    @MainActor private func upgradeGroup(groupSessionId: SessionId, status: LibSession.GroupMemberLimit) {
        guard let credential: LibSession.AdminProCredential = LibSession.AdminProCredential.current(using: dependencies) else {
            dependencies[singleton: .sessionProManager].showLargerGroupsCTA(
                limit: status.limit,
                presenting: { [weak self] modal in self?.transitionToScreen(modal, transitionType: .present) },
                showToast: { [weak self] text in self?.showToast(text: text, backgroundColor: .toast_background) }
            )
            return
        }
        
        confirmUpgradeGroup(groupSessionId: groupSessionId, credential: credential, using: dependencies)
    }
    
    private func viewMembers(state: ViewModelState) {
        self.transitionToScreen(
            ThreadSettingsViewModel.createMemberListViewController(
                threadId: state.threadInfo.id,
                transitionToConversation: { [weak self, dependencies] maybeThreadInfo in
                    guard let threadInfo: ConversationInfoViewModel = maybeThreadInfo else {
                        self?.transitionToScreen(
                            ConfirmationModal(
                                info: ConfirmationModal.Info(
                                    title: "theError".localized(),
                                    body: .text("errorUnknown".localized()),
                                    cancelTitle: "okay".localized(),
                                    cancelStyle: .alert_text
                                )
                            ),
                            transitionType: .present
                        )
                        return
                    }
                    
                    self?.transitionToScreen(
                        ConversationVC(
                            threadInfo: threadInfo,
                            focusedInteractionInfo: nil,
                            using: dependencies
                        ),
                        transitionType: .push
                    )
                },
                using: dependencies
            )
        )
    }
    
    private func promoteAdmins(state: ViewModelState) {
        guard dependencies[feature: .updatedGroupsAllowPromotions] else { return }
        
        let groupMember: TypedTableAlias<GroupMember> = TypedTableAlias()
        
        /// Submitting and resending using the same logic
        func send(
            _ viewModel: UserListViewModel<GroupMember>?,
            _ memberInfo: [(id: String, profile: Profile?)],
            isResend: Bool
        ) {
            /// Show a toast immediately that we are sending invitations
            viewModel?.showToast(
                text: "adminSendingPromotion"
                    .putNumber(memberInfo.count)
                    .localized(),
                backgroundColor: .backgroundSecondary
            )
            
            /// Actually trigger the sending process
            Task.detached(priority: .userInitiated) { [dependencies] in
                do {
                    try await MessageSender.promoteGroupMembers(
                        groupSessionId: SessionId(.group, hex: state.threadInfo.id),
                        members: memberInfo,
                        isResend: isResend,
                        using: dependencies
                    )
                }
                catch {
                    let memberIds: [String] = memberInfo.map(\.id)
                    
                    /// Flag the members as failed
                    try await dependencies[singleton: .storage].write { db in
                        try? GroupMember
                            .filter(GroupMember.Columns.groupId == state.threadInfo.id)
                            .filter(memberIds.contains(GroupMember.Columns.profileId))
                            .updateAllAndConfig(
                                db,
                                GroupMember.Columns.roleStatus.set(to: GroupMember.RoleStatus.failed),
                                using: dependencies
                            )
                    }
                    
                    /// Show a toast that the promotions failed to send
                    await MainActor.run {
                        viewModel?.showToast(
                            text: GroupPromoteMemberJob.failureMessage(
                                groupName: (state.threadInfo.groupInfo?.name ?? "groupUnknown".localized()),
                                memberIds: memberIds,
                                profileInfo: memberInfo.reduce(into: [:]) { result, next in
                                    result[next.id] = next.profile
                                }
                            ),
                            backgroundColor: .backgroundSecondary
                        )
                    }
                }
            }
        }
        
        /// Show the selection list
        self.transitionToScreen(
            SessionTableViewController(
                viewModel: UserListViewModel<GroupMember>(
                    title: "promote".localized(),
                    // FIXME: Localise this
                    emptyState: "There are no group members which can be promoted.",
                    showProfileIcons: true,
                    request: SQLRequest("""
                        SELECT \(groupMember.allColumns)
                        FROM \(groupMember)
                        WHERE (
                            \(groupMember[.groupId]) == \(state.threadInfo.id) AND (
                                \(groupMember[.role]) == \(GroupMember.Role.admin) OR
                                (
                                    \(groupMember[.role]) != \(GroupMember.Role.admin) AND
                                    \(groupMember[.roleStatus]) == \(GroupMember.RoleStatus.accepted)
                                )
                            )
                        )
                        GROUP BY \(groupMember[.profileId])
                    """),
                    footerTitle: "promote".localized(),
                    onTap: .conditionalAction(
                        action: { memberInfo in
                            guard memberInfo.profileId != memberInfo.currentUserSessionId.hexString else {
                                return .none
                            }
                            
                            switch (memberInfo.value.role, memberInfo.value.roleStatus) {
                                case (.standard, _): return .radio
                                default:
                                    return .custom(
                                        trailingAccessory: { _ in
                                            .highlightingBackgroundLabel(
                                                title: "resend".localized()
                                            )
                                        },
                                        onTap: { viewModel, info in
                                            send(viewModel, [(info.profileId, info.profile)], isResend: true)
                                        }
                                    )
                            }
                        }
                    ),
                    onSubmit: .callback { viewModel, selectedInfo in
                        send(viewModel, selectedInfo.map { ($0.profileId, $0.profile) }, isResend: false)
                    },
                    using: dependencies
                )
            ),
            transitionType: .push
        )
    }
    
    private func updateNickname(
        state: ViewModelState,
        current: String?,
        displayName: String
    ) -> ConfirmationModal.Info {
        /// Set `updatedName` to `current` so we can disable the "save" button when there are no changes and don't need to worry about retrieving them in the confirmation closure
        self.updatedName = current
        let currentUserSessionId: SessionId = dependencies[cache: .general].sessionId
        
        return ConfirmationModal.Info(
            title: "nicknameSet".localized(),
            body: .input(
                explanation: "nicknameDescription"
                    .put(key: "name", value: displayName)
                    .localizedFormatted(baseFont: ConfirmationModal.explanationFont),
                info: ConfirmationModal.Info.Body.InputInfo(
                    placeholder: "nicknameEnter".localized(),
                    initialValue: current,
                    accessibility: Accessibility(
                        identifier: "Username input"
                    ),
                    inputChecker: { text in
                        let nickname: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        
                        guard !Profile.isTooLong(profileName: nickname) else {
                            return "nicknameErrorShorter".localized()
                        }
                        
                        return nil
                    }
                ),
                onChange: { [weak self] updatedName in self?.updatedName = updatedName }
            ),
            confirmTitle: "save".localized(),
            confirmEnabled: .afterChange { [weak self] _ in
                self?.updatedName != current &&
                self?.updatedName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            },
            cancelTitle: "remove".localized(),
            cancelStyle: .danger,
            cancelEnabled: .bool(current?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false),
            hasCloseButton: true,
            dismissOnConfirm: false,
            onConfirm: { [weak self, dependencies] modal in
                guard
                    let finalNickname: String = (self?.updatedName ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .nullIfEmpty
                else { return }
                
                /// Check if the data violates the size constraints
                guard !Profile.isTooLong(profileName: finalNickname) else {
                    modal.updateContent(withError: "nicknameErrorShorter".localized())
                    return
                }
                
                /// Update the nickname
                Task(priority: .userInitiated) {
                    try? await dependencies[singleton: .storage].write { db in
                        try Profile.updateIfNeeded(
                            db,
                            publicKey: state.threadInfo.id,
                            nicknameUpdate: .contactUpdate(finalNickname),
                            profileUpdateTimestamp: nil,                              /// Not set for `nickname`
                            currentUserSessionIds: [currentUserSessionId.hexString],  /// Contact thread
                            using: dependencies
                        )
                    }
                    
                    await MainActor.run {
                        modal.dismiss(animated: true)
                    }
                }
            },
            onCancel: { [dependencies] modal in
                /// Remove the nickname
                Task(priority: .userInitiated) {
                    try? await dependencies[singleton: .storage].write { db in
                        try Profile.updateIfNeeded(
                            db,
                            publicKey: state.threadInfo.id,
                            nicknameUpdate: .contactUpdate(nil),
                            profileUpdateTimestamp: nil,                              /// Not set for `nickname`
                            currentUserSessionIds: [currentUserSessionId.hexString],  /// Contact thread
                            using: dependencies
                        )
                    }
                    
                    await MainActor.run {
                        modal.dismiss(animated: true)
                    }
                }
            }
        )
    }
    
    private func updateGroupNameAndDescription(
        state: ViewModelState,
        currentName: String,
        currentDescription: String?,
        isUpdatedGroup: Bool
    ) -> ConfirmationModal.Info {
        /// Set the `updatedName` and `updatedDescription` values to the current values so we can disable the "save" button when there are
        /// no changes and don't need to worry about retrieving them in the confirmation closure
        self.updatedName = currentName
        self.updatedDescription = currentDescription
        return ConfirmationModal.Info(
            title: "updateGroupInformation".localized(),
            body: { [weak self] in
                return .dualInput(
                    explanation: "updateGroupInformationDescription"
                        .localizedFormatted(baseFont: ConfirmationModal.explanationFont),
                    firstInfo: ConfirmationModal.Info.Body.InputInfo(
                        placeholder: "groupNameEnter".localized(),
                        initialValue: currentName,
                        clearButton: true,
                        accessibility: Accessibility(
                            identifier: "Group name text field"
                        ),
                        inputChecker: { text in
                            let groupName: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !LibSession.isTooLong(groupName: groupName) else {
                                return "groupNameEnterShorter".localized()
                            }
                            return nil
                        }
                    ),
                    secondInfo: ConfirmationModal.Info.Body.InputInfo(
                        placeholder: "groupDescriptionEnter".localized(),
                        initialValue: currentDescription,
                        clearButton: true,
                        accessibility: Accessibility(
                            identifier: "Group description text field"
                        ),
                        inputChecker: { text in
                            let groupDescription: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !LibSession.isTooLong(groupDescription: groupDescription) else {
                                return "updateGroupInformationEnterShorterDescription".localized()
                            }
                            return nil
                        }
                    ),
                    onChange: { updatedName, updatedDescription in
                        self?.updatedName = updatedName
                        self?.updatedDescription = updatedDescription
                    }
                )
            }(),
            confirmTitle: "save".localized(),
            confirmEnabled: .afterChange { [weak self] _ in
                self?.updatedName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false && (
                    self?.updatedName != currentName ||
                    self?.updatedDescription != currentDescription
                )
            },
            cancelStyle: .danger,
            dismissOnConfirm: false,
            onConfirm: { [weak self, dependencies] modal in
                guard
                    let finalName: String = (self?.updatedName ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .nullIfEmpty
                else { return }
                
                let finalDescription: String? = self?.updatedDescription
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                
                /// Check if the data violates any of the size constraints
                let maybeNameError: String? = LibSession.isTooLong(groupName: finalName) ?
                    "groupNameEnterShorter".localized() : nil
                let maybeDescriptionError: String? = LibSession.isTooLong(groupDescription: (finalDescription ?? "")) ?
                    "updateGroupInformationEnterShorterDescription".localized() : nil
                
                guard maybeNameError == nil && maybeDescriptionError == nil else {
                    modal.updateContent(withError: maybeNameError, additionalError: maybeDescriptionError)
                    return
                }
                
                /// Update the group appropriately
                Task.detached(priority: .userInitiated) {
                    try? await MessageSender.updateGroup(
                        groupSessionId: state.threadInfo.id,
                        name: finalName,
                        groupDescription: finalDescription,
                        using: dependencies
                    )
                }
                
                modal.dismiss(animated: true)
            }
        )
    }
    
    private func updateGroupDisplayPicture(state: ViewModelState, currentUrl: String?) {
        guard dependencies[feature: .updatedGroupsAllowDisplayPicture] else { return }
        
        let iconName: String = "profile_placeholder" // stringlint:ignore
        var hasSetNewProfilePicture: Bool = false
        let currentSource: ImageDataManager.DataSource? = {
            let source: ImageDataManager.DataSource? = currentUrl
                .map { try? dependencies[singleton: .displayPictureManager].path(for: $0) }
                .map { ImageDataManager.DataSource.url(URL(fileURLWithPath: $0)) }
            
            return (source?.contentExists == true ? source : nil)
        }()
        let body: ConfirmationModal.Info.Body = .image(
            source: nil,
            placeholder: (
                currentSource ??
                Lucide.image(icon: .image, size: 40).map { image in
                    ImageDataManager.DataSource.image(
                        iconName,
                        image
                            .withTintColor(#colorLiteral(red: 0.631372549, green: 0.6352941176, blue: 0.631372549, alpha: 1), renderingMode: .alwaysTemplate)
                            .withCircularBackground(backgroundColor: #colorLiteral(red: 0.1764705882, green: 0.1764705882, blue: 0.1764705882, alpha: 1))
                    )
                }
            ),
            leadingIcon: .none,
            trailingIcon: (currentUrl != nil ? .pencil : .rightPlus),
            style: .circular,
            description: nil,   // FIXME: Need to add Group Pro display pic description
            accessibility: Accessibility(
                identifier: "Upload",
                label: "Upload"
            ),
            dataManager: self.imageDataManager,
            onProBageTapped: nil,   // FIXME: Need to add Group Pro display pic CTA
            onClick: { [weak self] onDisplayPictureSelected in
                self?.onDisplayPictureSelected = { source, cropRect in
                    onDisplayPictureSelected(.image(
                        source: source,
                        cropRect: cropRect,
                        replacementLeadingIcon: nil,
                        replacementTrailingIcon: .pencil,
                        replacementCancelTitle: "clear".localized()
                    ))
                    hasSetNewProfilePicture = true
                }
                self?.showPhotoLibraryForAvatar()
            }
        )
        
        self.transitionToScreen(
            ConfirmationModal(
                info: ConfirmationModal.Info(
                    title: "groupSetDisplayPicture".localized(),
                    body: body,
                    confirmTitle: "save".localized(),
                    confirmEnabled: .afterChange { info in
                        switch info.body {
                            case .image(.some(let source), _, _, _, _, _, _, _, _, _): return source.contentExists
                            default: return false
                        }
                    },
                    cancelTitle: "remove".localized(),
                    cancelEnabled: (currentUrl != nil ? .bool(true) : .afterChange { info in
                        switch info.body {
                            case .image(.some(let source), _, _, _, _, _, _, _, _, _): return source.contentExists
                            default: return false
                        }
                    }),
                    hasCloseButton: true,
                    dismissOnConfirm: false,
                    onConfirm: { [weak self] modal in
                        switch modal.info.body {
                            case .image(.some(let source), _, _, _, let style, _, _, _, _, _):
                                // FIXME: Need to add Group Pro display pic CTA
                                self?.updateGroupDisplayPicture(
                                    state: state,
                                    displayPictureUpdate: .groupUploadImage(
                                        source: source,
                                        cropRect: style.cropRect
                                    ),
                                    onUploadComplete: { [weak modal] in
                                        Task { @MainActor in modal?.close() }
                                    }
                                )
                                
                            default: modal.close()
                        }
                    },
                    onCancel: { [weak self] modal in
                        if hasSetNewProfilePicture {
                            modal.updateContent(
                                with: modal.info.with(
                                    body: body,
                                    cancelTitle: "remove".localized()
                                )
                            )
                            hasSetNewProfilePicture = false
                        } else {
                            self?.updateGroupDisplayPicture(
                                state: state,
                                displayPictureUpdate: .groupRemove,
                                onUploadComplete: { [weak modal] in
                                    Task { @MainActor in modal?.close() }
                                }
                            )
                        }
                    }
                )
            ),
            transitionType: .present
        )
    }
    
    @MainActor private func showPhotoLibraryForAvatar() {
        Permissions.requestLibraryPermissionIfNeeded(isSavingMedia: false, using: dependencies) { [weak self] granted in
            guard granted else { return }
            
            DispatchQueue.main.async {
                var configuration: PHPickerConfiguration = PHPickerConfiguration()
                configuration.selectionLimit = 1
                configuration.filter = .any(of: [.images, .livePhotos])
                
                let picker: PHPickerViewController = PHPickerViewController(configuration: configuration)
                picker.delegate = self?.imagePickerHandler
                
                self?.transitionToScreen(picker, transitionType: .present)
            }
        }
    }
    
    private func updateGroupDisplayPicture(
        state: ViewModelState,
        displayPictureUpdate: DisplayPictureManager.Update,
        onUploadComplete: @escaping () -> ()
    ) {
        switch displayPictureUpdate {
            case .none: onUploadComplete()
            default: break
        }
        
        Task.detached(priority: .userInitiated) { [weak self, dependencies] in
            var targetUpdate: DisplayPictureManager.Update = displayPictureUpdate
            var indicator: ModalActivityIndicatorViewController?
            
            do {
                switch displayPictureUpdate {
                    case .none, .currentUserRemove, .currentUserUpdateTo, .contactRemove,
                        .contactUpdateTo:
                        throw AttachmentError.invalidStartState
                        
                    case .groupRemove, .groupUpdateTo: break
                    case .groupUploadImage(let source, let cropRect):
                        /// Show a blocking loading indicator while uploading but not while updating or syncing the group configs
                        indicator = await MainActor.run { [weak self] in
                            let indicator: ModalActivityIndicatorViewController = ModalActivityIndicatorViewController(onAppear: { _ in })
                            self?.transitionToScreen(indicator, transitionType: .present)
                            return indicator
                        }
                        
                        let pendingAttachment: PendingAttachment = PendingAttachment(
                            source: .media(source),
                            using: dependencies
                        )
                        let preparedAttachment: PreparedAttachment = try await dependencies[singleton: .displayPictureManager]
                            .prepareDisplayPicture(
                                attachment: pendingAttachment,
                                fallbackIfConversionTakesTooLong: true,
                                cropRect: cropRect
                            )
                        let result = try await dependencies[singleton: .displayPictureManager]
                            .uploadDisplayPicture(preparedAttachment: preparedAttachment)
                        await MainActor.run { onUploadComplete() }
                        
                        targetUpdate = .groupUpdateTo(
                            url: result.downloadUrl,
                            key: result.encryptionKey
                        )
                }
            }
            catch {
                let message: String = {
                    switch (displayPictureUpdate, error) {
                        case (.groupRemove, _): return "profileDisplayPictureRemoveError".localized()
                        case (_, AttachmentError.fileSizeTooLarge):
                            return "profileDisplayPictureSizeError".localized()
                            
                        default: return "errorConnection".localized()
                    }
                }()
                
                await indicator?.dismiss { [weak self] in
                    self?.transitionToScreen(
                        ConfirmationModal(
                            info: ConfirmationModal.Info(
                                title: "deleteAfterLegacyGroupsGroupUpdateErrorTitle".localized(),
                                body: .text(message),
                                cancelTitle: "okay".localized(),
                                cancelStyle: .alert_text,
                                dismissType: .single
                            )
                        ),
                        transitionType: .present
                    )
                }
                return
            }
            
            let existingDownloadUrl: String? = try? await dependencies[singleton: .storage].read { db in
                try? ClosedGroup
                    .filter(id: state.threadInfo.id)
                    .select(.displayPictureUrl)
                    .asRequest(of: String.self)
                    .fetchOne(db)
            }
            
            do {
                try await MessageSender.updateGroup(
                    groupSessionId: state.threadInfo.id,
                    displayPictureUpdate: targetUpdate,
                    using: dependencies
                )
                
                /// Remove any cached avatar image value (only want to do so if the above update succeeded)
                if
                    let existingDownloadUrl: String = existingDownloadUrl,
                    let existingFilePath: String = try? dependencies[singleton: .displayPictureManager]
                        .path(for: existingDownloadUrl)
                {
                    Task { [weak self, dependencies] in
                        await self?.imageDataManager.removeImage(
                            identifier: existingFilePath
                        )
                        try? dependencies[singleton: .fileManager].removeItem(atPath: existingFilePath)
                    }
                }
            }
            catch {}
            
            await indicator?.dismiss()
        }
    }
    
    private func updateBlockedState(
        from oldBlockedState: Bool,
        isBlocked: Bool,
        threadId: String,
        displayName: String
    ) {
        guard oldBlockedState != isBlocked else { return }
        
        Task(priority: .userInitiated) { [dependencies] in
            try? await dependencies[singleton: .storage].write { [dependencies] db in
                try Contact
                    .filter(id: threadId)
                    .updateAllAndConfig(
                        db,
                        Contact.Columns.isBlocked.set(to: isBlocked),
                        using: dependencies
                    )
                db.addContactEvent(id: threadId, change: .isBlocked(isBlocked))
            }
        }
    }
    
    private func toggleConversationPinnedStatus(threadInfo: ConversationInfoViewModel) async {
        let isCurrentlyPinned: Bool = (threadInfo.pinnedPriority > LibSession.visiblePriority)
        
        /// The pin limit is an entitlement, so it's gated on Pro **access** rather than on the displayed plan status
        if
            dependencies[feature: .sessionProEnabled] &&
            !isCurrentlyPinned &&
            !dependencies[singleton: .sessionProManager].currentUserHasProAccess
        {
            /// Only used to pick the CTA's wording, which follows the *displayed* status
            let sessionProState: SessionPro.State = await dependencies[singleton: .sessionProManager]
                .state
                .first(defaultValue: .invalid)
            
            // TODO: [Database Relocation] Retrieve the full conversation list from lib session and check the pinnedPriority that way instead of using the database
            do {
                let numPinnedConversations: Int = try await dependencies[singleton: .storage].write { [dependencies] db in
                    let numPinnedConversations: Int = try SessionThread
                        .filter(SessionThread.Columns.pinnedPriority > LibSession.visiblePriority)
                        .fetchCount(db)
                    
                    guard numPinnedConversations < SessionPro.PinnedConversationLimit else {
                        return numPinnedConversations
                    }
                    
                    // We have the space to pin the conversation, so do so
                    try SessionThread.update(
                        db,
                        id: threadInfo.id,
                        values: SessionThread.TargetValues(
                            shouldBeVisible: .setTo(true),
                            pinnedPriority: .setTo(threadInfo.pinnedPriority <= LibSession.visiblePriority ?
                                1 :
                                LibSession.visiblePriority
                            )
                        ),
                        using: dependencies
                    )
                    
                    return -1
                }
                
                /// If we already have too many conversations pinned then we need to show the CTA modal
                guard numPinnedConversations > 0 else { return }

                _ = await MainActor.run { [weak self, dependencies] in
                    dependencies[singleton: .sessionProManager].showSessionProCTAIfNeeded(
                        .morePinnedConvos(
                            isOverTheLimit: (numPinnedConversations > SessionPro.PinnedConversationLimit),
                            renew: (sessionProState.status == .expired)
                        ),
                        onConfirm: { [weak self] in
                            dependencies[singleton: .sessionProManager].showSessionProBottomSheetIfNeeded(
                                presenting: { [weak self] bottomSheet in
                                    self?.transitionToScreen(bottomSheet, transitionType: .present)
                                }
                            )
                        },
                        presenting: { [weak self] modal in
                            self?.transitionToScreen(modal, transitionType: .present)
                        }
                    )
                }
            }
            catch {}
            return
        }
        
        // If we are unpinning then no need to check the current count, just unpin immediately
        _ = try? await dependencies[singleton: .storage].write { [dependencies] db in
            try SessionThread.update(
                db,
                id: threadInfo.id,
                values: SessionThread.TargetValues(
                    shouldBeVisible: .setTo(true),
                    pinnedPriority: .setTo(threadInfo.pinnedPriority <= LibSession.visiblePriority ?
                        1 :
                        LibSession.visiblePriority
                    )
                ),
                using: dependencies
            )
        }
    }
    
    private func deleteAllMessagesBeforeNow(state: ViewModelState) {
        guard state.threadInfo.variant == .group else { return }
        
        Task(priority: .userInitiated) { [dependencies] in
            try? await dependencies[singleton: .storage].write { [dependencies] db in
                try LibSession.deleteMessagesBefore(
                    db,
                    groupSessionId: SessionId(.group, hex: state.threadInfo.id),
                    timestamp: (dependencies.networkOffsetTimestampMs() / 1000),
                    using: dependencies
                )
            }
        }
    }
    
    private func deleteAllAttachmentsBeforeNow(state: ViewModelState) {
        guard state.threadInfo.variant == .group else { return }
        
        Task(priority: .userInitiated) { [dependencies] in
            try? await dependencies[singleton: .storage].write { [dependencies] db in
                try LibSession.deleteAttachmentsBefore(
                    db,
                    groupSessionId: SessionId(.group, hex: state.threadInfo.id),
                    timestamp: (dependencies.networkOffsetTimestampMs() / 1000),
                    using: dependencies
                )
            }
        }
    }
    
    // MARK: - Confirmation Modals
    
    private func updateDisplayNameModal(state: ViewModelState) -> ConfirmationModal.Info? {
        guard !state.threadInfo.isNoteToSelf else { return nil }
        
        switch (state.threadInfo.variant, state.threadInfo.groupInfo?.currentUserRole) {
            case (.contact, _):
                return self.updateNickname(
                    state: state,
                    current: state.threadInfo.profile?.nickname,
                    displayName: (
                        /// **Note:** We want to use the `profile` directly rather than `threadViewModel.displayName`
                        /// as the latter would use the `nickname` here which is incorrect
                        state.threadInfo.profile?.displayName(ignoreNickname: true) ??
                        state.threadInfo.displayName.deformatted()
                    )
                )
            
            case (.group, .admin), (.legacyGroup, .admin):
                return self.updateGroupNameAndDescription(
                    state: state,
                    currentName: state.threadInfo.displayName.deformatted(),
                    currentDescription: state.threadInfo.conversationDescription,
                    isUpdatedGroup: (state.threadInfo.variant == .group)
                )
            
            case (.community, _), (.legacyGroup, _), (.group, _): return nil
        }
    }
    
    private func showQRCodeLightBox(for threadInfo: ConversationInfoViewModel) {
        guard
            let qrCodeImage: UIImage = QRCode.generate(
                for: threadInfo.qrCodeString,
                hasBackground: false,
                iconName: "SessionWhite40" // stringlint:ignore
            )?.withRenderingMode(.alwaysTemplate)
        else { return }
        
        let viewController = SessionHostingViewController(
            rootView: LightBox(
                itemsToShare: [
                    QRCode.qrCodeImageWithBackground(
                        image: qrCodeImage,
                        size: CGSize(width: 400, height: 400),
                        insets: UIEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
                    )
                ]
            ) {
                VStack {
                    Spacer()
                    
                    QRCodeView(
                        qrCodeImage: qrCodeImage,
                        themeStyle: ThemeManager.currentTheme.interfaceStyle
                    )
                    .aspectRatio(1, contentMode: .fit)
                    .frame(
                        maxWidth: .infinity,
                        maxHeight: .infinity
                    )
                    
                    Spacer()
                }
                .backgroundColor(themeColor: .newConversation_background)
            },
            customizedNavigationBackground: .backgroundSecondary
        )
        viewController.modalPresentationStyle = .fullScreen
        self.transitionToScreen(viewController, transitionType: .present)
    }
}

// MARK: - Convenience

private extension ObservedEvent {
    var handlingStrategy: EventHandlingStrategy {
        let threadInfoStrategy: EventHandlingStrategy? = ConversationInfoViewModel.handlingStrategy(for: self)
        let localStrategy: EventHandlingStrategy = {
            switch (key, key.generic) {
                case (.appLifecycle(.willEnterForeground), _): return .databaseQuery
                case (.databaseLifecycle(.resumed), _): return .databaseQuery

                default: return .directCacheUpdate
            }
        }()

        return localStrategy.union(threadInfoStrategy ?? .none)
    }
}

private extension ConversationInfoViewModel {
    var qrCodeString: String {
        switch self.variant {
            case .contact, .legacyGroup, .group: return id
            case .community:
                guard
                    let communityInfo: CommunityInfo = self.communityInfo,
                    let urlString: String = LibSession.communityUrlFor(
                        server: communityInfo.server,
                        roomToken: communityInfo.roomToken,
                        publicKey: communityInfo.publicKey
                    )
                else { return "" }

                return urlString
        }
    }
}

// MARK: - Upgrade Group

extension NavigatableStateHolder {
    /// Stores the admin's proof in the group once they confirm, which they need to because it lets every member see that they have
    /// Session Pro
    @MainActor func confirmUpgradeGroup(
        groupSessionId: SessionId,
        credential: LibSession.AdminProCredential,
        using dependencies: Dependencies,
        onUpgraded: @escaping @MainActor () -> Void = {}
    ) {
        transitionToScreen(
            ConfirmationModal(
                info: ConfirmationModal.Info(
                    title: "proGroupUpgrade".localized(),
                    body: .text(
                        "proGroupUpgradeDescription"
                            .put(key: "limit", value: LibSession.proGroupMemberLimit)
                            .localized()
                    ),
                    confirmTitle: "upgrade".localized(),
                    confirmStyle: .primary,
                    confirmAccessibility: Accessibility(identifier: "upgrade-group-confirm-button"),
                    cancelStyle: .alert_text,
                    onConfirm: { _ in
                        Task.detached(priority: .userInitiated) {
                            do {
                                try await dependencies[singleton: .storage].write { db in
                                    try LibSession.upgradeGroupWithAdminProProof(
                                        db,
                                        groupSessionId: groupSessionId,
                                        credential: credential,
                                        using: dependencies
                                    )
                                }
                                await MainActor.run { onUpgraded() }
                            }
                            catch {
                                Log.error(.libSession, "Failed to upgrade group due to error: \(error)")
                            }
                        }
                    }
                )
            ),
            transitionType: .present
        )
    }
}
