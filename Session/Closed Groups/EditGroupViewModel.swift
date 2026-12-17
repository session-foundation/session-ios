// Copyright © 2023 Rangeproof Pty Ltd. All rights reserved.

import UIKit
import Combine
import GRDB
import DifferenceKit
import SessionUIKit
import SessionNetworkingKit
import SessionMessagingKit
import SessionUtilitiesKit
import SignalUtilitiesKit

class EditGroupViewModel: SessionTableViewModel, NavigatableStateHolder, ObservableTableSource {
    public let dependencies: Dependencies
    public let navigatableState: NavigatableState = NavigatableState()
    public let state: TableDataState<Section, TableItem> = TableDataState()
    public let observableState: ObservableTableSourceState<Section, TableItem> = ObservableTableSourceState()
    private let selectedIdsSubject: CurrentValueSubject<(name: String, ids: Set<String>), Never> = CurrentValueSubject(("", []))
    private let capacitySubject: CurrentValueSubject<GroupCapacityInfo?, Never> = CurrentValueSubject(nil)
    
    private let threadId: String
    private let userSessionId: SessionId
    private var inviteByIdValue: String?
    
    // MARK: - Initialization
    
    init(threadId: String, using dependencies: Dependencies) {
        self.dependencies = dependencies
        self.threadId = threadId
        self.userSessionId = dependencies[cache: .general].sessionId
    }
    
    // MARK: - Config
    
    public enum Section: SessionTableSection {
        case groupInfo
        case invite
        case members
        
        public var title: String? {
            switch self {
                case .members: return "groupMembers".localized()
                default: return nil
            }
        }
        
        var style: SessionTableSectionStyle {
            switch self {
                case .members: return .titleEdgeToEdgeContent
                default: return .none
            }
        }
    }
    
    public enum TableItem: Equatable, Hashable, Differentiable {
        case avatar
        case groupName
        case groupDescription
        
        case invite
        case inviteById
        
        case member(String)
    }

    // MARK: - Content
    
    private struct State: Equatable {
        let group: ClosedGroup
        let profile: Profile?
        let additionalProfile: Profile?
        let members: [WithProfile<GroupMember>]
        let isValid: Bool
        
        static let invalidState: State = State(
            group: ClosedGroup(threadId: "", name: "", formationTimestamp: 0, shouldPoll: false, invited: false),
            profile: nil,
            additionalProfile: nil,
            members: [],
            isValid: false
        )
    }
    
    let title: String = "groupEdit".localized()
    lazy var titleCapacity: AnyPublisher<GroupCapacityInfo?, Never> = capacitySubject.eraseToAnyPublisher()
    
    lazy var observation: TargetObservation = ObservationBuilderOld
        .databaseObservation(self) { [dependencies, threadId, userSessionId] db -> State in
            guard let group: ClosedGroup = try ClosedGroup.fetchOne(db, id: threadId) else {
                return State.invalidState
            }
            
            var profileFront: Profile?
            var profileBack: Profile?
            let hasDownloadedDisplayPicture: Bool = {
                guard
                    let displayPictureUrl: String = group.displayPictureUrl,
                    let path: String = try? dependencies[singleton: .displayPictureManager]
                        .path(for: displayPictureUrl),
                    dependencies[singleton: .fileManager].fileExists(atPath: path)
                else { return false }
                
                return true
            }()
            
            if !hasDownloadedDisplayPicture {
                let frontProfileId: String? = try GroupMember
                    .filter(GroupMember.Columns.groupId == threadId)
                    .filter(GroupMember.Columns.role == GroupMember.Role.standard)
                    .filter(GroupMember.Columns.profileId != userSessionId.hexString)
                    .select(min(GroupMember.Columns.profileId))
                    .asRequest(of: String.self)
                    .fetchOne(db)
                let backProfileId: String? = try GroupMember
                    .filter(GroupMember.Columns.groupId == threadId)
                    .filter(GroupMember.Columns.role == GroupMember.Role.standard)
                    .filter(GroupMember.Columns.profileId != userSessionId.hexString)
                    .filter(GroupMember.Columns.profileId != frontProfileId)
                    .select(max(GroupMember.Columns.profileId))
                    .asRequest(of: String.self)
                    .fetchOne(db)
                
                profileFront = try frontProfileId.map { try Profile.fetchOne(db, id: $0) }
                profileBack = try Profile.fetchOne(db, id: backProfileId ?? userSessionId.hexString)
            }
            
            return State(
                group: group,
                profile: profileBack,
                additionalProfile: profileFront,
                members: try GroupMember
                    .filter(GroupMember.Columns.groupId == threadId)
                    .fetchAllWithProfiles(db, using: dependencies),
                isValid: true
            )
        }
        .compactMap { [weak self] state -> [SectionModel]? in self?.content(state) }
    
    private func content(_ state: State) -> [SectionModel] {
        /// The member rows changing is what triggers this, and the count against the limit changes with them
        capacitySubject.send(
            currentMemberLimit().map { GroupCapacityInfo(total: $0.count, limit: $0.limit) }
        )
        
        guard state.isValid else {
            return [
                SectionModel(
                    model: .groupInfo,
                    elements: [
                        SessionCell.Info(
                            id: .groupName,
                            title: SessionCell.TextInfo(
                                "errorUnknown".localized(),
                                font: .subtitle,
                                alignment: .center
                            ),
                            styling: SessionCell.StyleInfo(
                                tintColor: .textSecondary,
                                alignment: .centerHugging,
                                customPadding: SessionCell.Padding(top: Values.smallSpacing),
                                backgroundStyle: .noBackground
                            )
                        )
                    ]
                )
            ]
        }
        
        let userSessionId: SessionId = dependencies[cache: .general].sessionId
        let isUpdatedGroup: Bool = (((try? SessionId.Prefix(from: threadId)) ?? .group) == .group)
        let sortedMembers: [WithProfile<GroupMember>] = {
            guard !isUpdatedGroup else { return state.members }
            
            // FIXME: Remove this once legacy groups are deprecated
            /// In legacy groups there would be both `standard` and `admin` `GroupMember` entries for admins so
            /// pre-process the members in order to remove the duplicates
            return Array(state.members
                .sorted(by: { lhs, rhs in lhs.value.role.rawValue < rhs.value.role.rawValue })
                .reduce(into: [:]) { result, next in result[next.profileId] = next }
                .values)
        }()
        .sorted(by: { lhs, rhs in GroupMember.compareForManagement(lhs: lhs, rhs: rhs) })
        
        return [
            SectionModel(
                model: .groupInfo,
                elements: [
                    SessionCell.Info(
                        id: .avatar,
                        accessory: .profile(
                            id: threadId,
                            size: .hero,
                            threadVariant: (isUpdatedGroup ? .group : .legacyGroup),
                            displayPictureUrl: state.group.displayPictureUrl,
                            profile: state.profile,
                            additionalProfile: state.additionalProfile,
                            accessibility: nil
                        ),
                        styling: SessionCell.StyleInfo(
                            alignment: .centerHugging,
                            customPadding: SessionCell.Padding(
                                leading: 0,
                                bottom: Values.smallSpacing
                            ),
                            backgroundStyle: .noBackground
                        ),
                        accessibility: Accessibility(
                            label: "Profile picture"
                        )
                    ),
                    SessionCell.Info(
                        id: .groupName,
                        title: SessionCell.TextInfo(
                            state.group.name,
                            font: .titleLarge,
                            alignment: .center,
                            editingPlaceholder: "groupNameEnter".localized()
                        ),
                        styling: SessionCell.StyleInfo(
                            alignment: .centerHugging,
                            customPadding: SessionCell.Padding(
                                top: Values.smallSpacing,
                                bottom: Values.smallSpacing
                            ),
                            backgroundStyle: .noBackground
                        ),
                        accessibility: Accessibility(
                            identifier: "Group name text field",
                            label: state.group.name
                        )
                    ),
                    ((state.group.groupDescription ?? "").isEmpty ? nil :
                        SessionCell.Info(
                            id: .groupDescription,
                            title: SessionCell.TextInfo(
                                (state.group.groupDescription ?? ""),
                                font: .subtitle,
                                alignment: .center,
                                editingPlaceholder: "groupDescriptionEnter".localized()
                            ),
                            styling: SessionCell.StyleInfo(
                                tintColor: .textSecondary,
                                alignment: .centerHugging,
                                customPadding: SessionCell.Padding(
                                    top: 0,
                                    bottom: Values.smallSpacing
                                ),
                                backgroundStyle: .noBackground
                            ),
                            accessibility: Accessibility(
                                identifier: "Group description text field",
                                label: (state.group.groupDescription ?? "")
                            )
                        )
                     )
                ].compactMap { $0 }
            ),
            SectionModel(
                model: .invite,
                elements: [
                    SessionCell.Info(
                        id: .invite,
                        leadingAccessory:  .icon(UIImage(named: "icon_invite")?.withRenderingMode(.alwaysTemplate)),
                        title: "membersInvite".localized(),
                        accessibility: Accessibility(
                            identifier: "Invite button",
                            label: "Invite button"
                        ),
                        onTap: { [weak self] in self?.inviteContacts(currentGroupName: state.group.name) }
                    ),
                    (!isUpdatedGroup || !dependencies[feature: .updatedGroupsAllowInviteById] ? nil :
                        SessionCell.Info(
                            id: .inviteById,
                            leadingAccessory:  .icon(UIImage(named: "ic_plus_24")?.withRenderingMode(.alwaysTemplate)),
                            title: "accountIdOrOnsInvite".localized(),
                            accessibility: Accessibility(
                                identifier: "Invite by id",
                                label: "Invite by id"
                            ),
                            onTap: { [weak self] in self?.inviteById(currentGroupName: state.group.name) }
                        )
                    )
                ].compactMap { $0 }
            ),
            SectionModel(
                model: .members,
                elements: sortedMembers
                    .map { memberInfo -> SessionCell.Info in
                        SessionCell.Info(
                            id: .member(memberInfo.profileId),
                            leadingAccessory:  .profile(
                                id: memberInfo.profileId,
                                profile: memberInfo.profile,
                                trailingIcon: memberInfo.value.trailingIcon
                            ),
                            title: SessionCell.TextInfo(
                                {
                                    guard memberInfo.profileId != userSessionId.hexString else { return "you".localized() }
                                    
                                    return (
                                        memberInfo.profile?.displayName() ??
                                        memberInfo.profileId.truncated()
                                    )
                                }(),
                                font: .title,
                                accessibility: Accessibility(
                                    identifier: "Contact"
                                ),
                                trailingImage: {
                                    guard memberInfo.profile?.proFeatures.contains(.proBadge) == true else {
                                        return nil
                                    }
                                    
                                    return SessionProBadge.trailingImage(
                                        size: .small,
                                        themeBackgroundColor: .primary
                                    )
                                }()
                            ),
                            subtitle: (!isUpdatedGroup ? nil : SessionCell.TextInfo(
                                memberInfo.value.statusDescription,
                                font: .subtitle,
                                accessibility: Accessibility(
                                    identifier: "Contact status"
                                )
                            )),
                            trailingAccessory: {
                                switch (memberInfo.value.role, memberInfo.value.roleStatus) {
                                    case (.admin, _), (.moderator, _), (_, .pendingRemoval): return nil
                                    case (.standard, .accepted), (.zombie, _):
                                        return .radio(
                                            isSelected: selectedIdsSubject.value.ids.contains(memberInfo.profileId)
                                        )
                                    
                                    case (.standard, _):
                                        return .highlightingBackgroundLabelAndRadio(
                                            title: "resend".localized(),
                                            isSelected: selectedIdsSubject.value.ids.contains(memberInfo.profileId),
                                            labelAccessibility: Accessibility(
                                                identifier: "Resend invite button",
                                                label: "Resend invite button"
                                            ),
                                            radioAccessibility: Accessibility(
                                                identifier: "Select contact",
                                                label: "Select contact"
                                            )
                                        )
                                }
                            }(),
                            styling: SessionCell.StyleInfo(
                                subtitleTintColor: (isUpdatedGroup ? memberInfo.value.statusDescriptionColor : nil),
                                allowedSeparators: [],
                                customPadding: SessionCell.Padding(
                                    top: Values.smallSpacing,
                                    bottom: Values.smallSpacing
                                ),
                                backgroundStyle: .noBackgroundEdgeToEdge
                            ),
                            onTapView: { [weak self, selectedIdsSubject] targetView in
                                let didTapResend: Bool = (targetView is SessionHighlightingBackgroundLabel)
                                
                                switch (memberInfo.value.role, memberInfo.value.roleStatus, didTapResend) {
                                    case (_, .pendingRemoval, _): return
                                    case (.moderator, _, _), (.admin, _, _):
                                        self?.showToast(
                                            text: "adminCannotBeRemoved".localized(),
                                            backgroundColor: .backgroundSecondary
                                        )
                                        
                                    case (.standard, _, true):
                                        self?.resendInvitations(
                                            currentGroupName: state.group.name,
                                            memberInfo: [(memberInfo.profileId, memberInfo.profile)]
                                        )
                                    
                                    case (.standard, _, false), (.zombie, _, _):
                                        if !selectedIdsSubject.value.ids.contains(memberInfo.profileId) {
                                            selectedIdsSubject.send((
                                                state.group.name,
                                                selectedIdsSubject.value.ids.inserting(memberInfo.profileId)
                                            ))
                                        }
                                        else {
                                            selectedIdsSubject.send((
                                                state.group.name,
                                                selectedIdsSubject.value.ids.removing(memberInfo.profileId)
                                            ))
                                        }
                                        
                                        // Force the table data to be refreshed (the database wouldn't
                                        // have been changed)
                                        self?.forceRefresh(type: .postDatabaseQuery)
                                }
                            }
                        )
                    }
            )
        ]
    }
    
    lazy var footerButtonInfo: AnyPublisher<SessionButton.Info?, Never> = selectedIdsSubject
        .prepend([])
        .map { currentGroupName, selectedIds in
            SessionButton.Info(
                style: .destructive,
                title: "remove".localized(),
                isEnabled: !selectedIds.isEmpty,
                accessibility: Accessibility(
                    identifier: "Remove contact button"
                ),
                onTap: { [weak self] in
                    self?.removeMembers(currentGroupName: currentGroupName, memberIds: selectedIds)
                }
            )
        }
        .eraseToAnyPublisher()
    
    // MARK: - Functions
    
    @MainActor private func inviteContacts(
        currentGroupName: String
    ) {
        let status: LibSession.GroupMemberLimit? = currentMemberLimit()
        
        guard canOpenInviteScreen(status: status) else { return }
        
        let contact: TypedTableAlias<Contact> = TypedTableAlias()
        let groupMember: TypedTableAlias<GroupMember> = TypedTableAlias()
        
        self.transitionToScreen(
            SessionTableViewController(
                viewModel: UserListViewModel<Contact>(
                    title: "membersInvite".localized(),
                    emptyState: "contactNone".localized(),
                    showProfileIcons: true,
                    request: SQLRequest("""
                        SELECT \(contact.allColumns)
                        FROM \(contact)
                        LEFT JOIN \(groupMember) ON (
                            \(groupMember[.groupId]) = \(threadId) AND
                            \(groupMember[.profileId]) = \(contact[.id])
                        )
                        WHERE (
                            \(groupMember[.profileId]) IS NULL AND
                            \(contact[.isApproved]) = TRUE AND
                            \(contact[.didApproveMe]) = TRUE AND
                            \(contact[.isBlocked]) = FALSE
                        )
                    """),
                    footerTitle: "membersInviteTitle".localized(),
                    footerAccessibility: Accessibility(
                        identifier: "Confirm invite button"
                    ),
                    onSubmit: { [weak self] in
                        .callback { viewModel, selectedMemberInfo in
                            /// The picker can't refuse a selection past the limit, so this is checked again against the group's
                            /// current state in case it changed while the picker was open
                            if
                                let latestStatus: LibSession.GroupMemberLimit = self?.currentMemberLimit(),
                                !latestStatus.canAdd(selectedMemberInfo.count)
                            {
                                throw UserListError.error(
                                    "groupMemberLimitReached"
                                        .put(key: "limit", value: latestStatus.limit)
                                        .localized()
                                )
                            }
                            
                            // Adding members is an async process and after adding members we
                            // want to return to the edit group screen so the admin can see the
                            // invitation statuses
                            self?.addMembers(
                                currentGroupName: currentGroupName,
                                memberInfo: selectedMemberInfo.map { ($0.profileId, $0.profile) }
                            )
                            self?.dismissScreen()
                        }
                    }(),
                    memberLimit: status.map { status in
                        UserListViewModel<Contact>.MemberLimit(
                            status: status,
                            selection: UserListViewModel<Contact>.Selection(
                                canRaiseLimit: canRaiseLimit(status: status),
                                renew: (dependencies[singleton: .sessionProManager].currentUserCurrentProState.status == .expired),
                                onUpgrade: { [weak self, dependencies] viewModel, selectedCount, addSelection in
                                    /// An admin with a usable proof upgrades the group and then invites the selection, anyone else is
                                    /// offered Session Pro (or told their Pro status is still being checked)
                                    guard
                                        let self = self,
                                        self.canUpgradeWithOwnPro(status: status),
                                        let groupSessionId: SessionId = try? SessionId(from: self.threadId),
                                        let credential: LibSession.AdminProCredential = LibSession.AdminProCredential
                                            .current(using: dependencies)
                                    else {
                                        dependencies[singleton: .sessionProManager].showLargerGroupsCTA(
                                            limit: status.limit,
                                            presenting: { modal in
                                                viewModel?.transitionToScreen(modal, transitionType: .present)
                                            },
                                            showToast: { text in viewModel?.showFooterToast(text: text) },
                                            afterPurchaseScreenClosed: { [weak self] in
                                                self?.continueInviteAfterPurchaseScreen(
                                                    viewModel: viewModel,
                                                    selectedCount: selectedCount,
                                                    addSelection: addSelection
                                                )
                                            }
                                        )
                                        return
                                    }
                                    
                                    viewModel?.confirmUpgradeGroup(
                                        groupSessionId: groupSessionId,
                                        credential: credential,
                                        using: dependencies,
                                        onUpgraded: addSelection
                                    )
                                }
                            )
                        )
                    },
                    using: dependencies
                )
            ),
            transitionType: .push
        )
    }
    
    @MainActor private func inviteById(currentGroupName: String) {
        // Convenience functions to avoid duplicate code
        func showError(_ errorString: String) {
            let modal: ConfirmationModal = ConfirmationModal(
                info: ConfirmationModal.Info(
                    title: "theError".localized(),
                    body: .text(errorString),
                    cancelTitle: "okay".localized(),
                    cancelStyle: .alert_text,
                    dismissType: .single
                )
            )
            self.transitionToScreen(modal, transitionType: .present)
        }
        
        let currentMemberIds: Set<String> = (tableData
            .first(where: { $0.model == .members })?
            .elements
            .compactMap { item -> String? in
                switch item.id {
                    case .member(let profileId): return profileId
                    default: return nil
                }
            })
            .defaulting(to: [])
            .asSet()
        
        guard canOpenInviteScreen(status: currentMemberLimit()) else { return }
        
        self.transitionToScreen(
            ConfirmationModal(
                info: ConfirmationModal.Info(
                    title: "accountIdOrOnsInvite".localized(),
                    body: .input(
                        explanation: nil,
                        info: ConfirmationModal.Info.Body.InputInfo(
                            placeholder: "accountIdOrOnsEnter".localized()
                        ),
                        onChange: { [weak self] updatedString in self?.inviteByIdValue = updatedString }
                    ),
                    confirmTitle: "membersInviteTitle".localized(),
                    confirmStyle: .danger,
                    cancelStyle: .alert_text,
                    dismissOnConfirm: false,
                    onConfirm: { [weak self, dependencies] modal in
                        switch (self?.inviteByIdValue, try? SessionId(from: self?.inviteByIdValue)) {
                            case (_, .some(let sessionId)) where sessionId.prefix == .standard:
                                guard !currentMemberIds.contains(sessionId.hexString) else {
                                    // FIXME: Localise this
                                    return showError("This Account ID or ONS belongs to an existing member")
                                }
                                
                                modal.dismiss(animated: true) {
                                    self?.addMembers(
                                        currentGroupName: currentGroupName,
                                        memberInfo: [(sessionId.hexString, nil)]
                                    )
                                }
                            
                            case (.none, _), (_, .some): return showError("accountIdErrorInvalid".localized())
                                
                            case (.some(let inviteByIdValue), _):
                                // This could be an ONS name
                                let viewController = ModalActivityIndicatorViewController() { [weak self, dependencies] modalActivityIndicator in
                                    Task { [weak self, modalActivityIndicator, dependencies] in
                                        do {
                                            let sessionIdHexString: String = try await Network.StorageServer.getSessionID(
                                                for: inviteByIdValue,
                                                using: dependencies
                                            )
                                            
                                            await MainActor.run {
                                                guard !currentMemberIds.contains(sessionIdHexString) else {
                                                    // FIXME: Localise this
                                                    return showError("This Account ID or ONS belongs to an existing member")
                                                }
                                                
                                                modalActivityIndicator.dismiss {
                                                    modal.dismiss(animated: true) {
                                                        self?.addMembers(
                                                            currentGroupName: currentGroupName,
                                                            memberInfo: [(sessionIdHexString, nil)]
                                                        )
                                                    }
                                                }
                                            }
                                        }
                                        catch {
                                            await MainActor.run {
                                                modalActivityIndicator.dismiss {
                                                    switch error {
                                                        case StorageServerError.onsNotFound:
                                                            return showError("onsErrorNotRecognized".localized())
                                                        default:
                                                            return showError("onsErrorUnableToSearch".localized())
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                                self?.transitionToScreen(viewController, transitionType: .present)
                        }
                    },
                    afterClosed: { [weak self] in self?.inviteByIdValue = nil }
                )
            ),
            transitionType: .present
        )
    }
    
    /// Returns the group's member count, member limit and Pro status, or `nil` if the group's configs aren't loaded
    private func currentMemberLimit() -> LibSession.GroupMemberLimit? {
        guard let groupSessionId: SessionId = try? SessionId(from: threadId) else { return nil }
        
        let inputs: LibSession.GroupMemberLimit.Inputs = LibSession.GroupMemberLimit.Inputs(using: dependencies)
        
        return dependencies.mutate(cache: .libSession) { cache in
            cache.groupMemberLimit(groupSessionId: groupSessionId, inputs: inputs)
        }
    }
    
    /// Only admins can reach the invite screens, so this only depends on the limit and the current user's Pro
    private func canRaiseLimit(status: LibSession.GroupMemberLimit) -> Bool {
        /// An admin with Session Pro raises the limit by upgrading the group rather than by buying Session Pro
        guard !canUpgradeWithOwnPro(status: status) else { return true }
        
        return status.canRaiseLimit(
            isAdmin: true,
            proEnabled: dependencies[feature: .sessionProEnabled],
            planIsActive: dependencies[singleton: .sessionProManager].currentUserProPlanIsActive
        )
    }
    
    /// Returns whether there is room to invite anyone; if not, offers Session Pro when it would raise the limit or explains the limit
    @MainActor private func canOpenInviteScreen(status: LibSession.GroupMemberLimit?) -> Bool {
        guard let status: LibSession.GroupMemberLimit = status, status.room == 0 else { return true }
        
        /// An admin with Session Pro is offered the upgrade once they've chosen who to invite
        guard !canUpgradeWithOwnPro(status: status) else { return true }
        
        guard canRaiseLimit(status: status) else {
            showToast(
                text: "groupMemberLimitReached"
                    .put(key: "limit", value: status.limit)
                    .localized(),
                backgroundColor: .toast_background
            )
            return false
        }
        
        dependencies[singleton: .sessionProManager].showLargerGroupsCTA(
            limit: status.limit,
            presenting: { [weak self] modal in
                self?.transitionToScreen(modal, transitionType: .present)
            },
            showToast: { [weak self] text in
                self?.showToast(text: text, backgroundColor: .toast_background)
            }
        )
        return false
    }
    
    /// Carries on with the picker's selection once the purchase screen the larger-groups CTA led to closes, as the admin may have
    /// bought Session Pro there (see `GroupMemberLimit.inviteAfterPurchaseScreen`)
    @MainActor private func continueInviteAfterPurchaseScreen(
        viewModel: UserListViewModel<Contact>?,
        selectedCount: Int,
        addSelection: @escaping @MainActor () -> Void
    ) {
        guard
            let status: LibSession.GroupMemberLimit = currentMemberLimit(),
            let groupSessionId: SessionId = try? SessionId(from: threadId)
        else { return }
        
        let credential: LibSession.AdminProCredential? = LibSession.AdminProCredential.current(using: dependencies)
        
        switch status.inviteAfterPurchaseScreen(
            selectedCount: selectedCount,
            proEnabled: dependencies[feature: .sessionProEnabled],
            hasUsableProof: (credential != nil),
            planIsActive: dependencies[singleton: .sessionProManager].currentUserProPlanIsActive
        ) {
            case .none: return
            case .invite: addSelection()
            case .proLoading: viewModel?.showFooterToast(text: "checkingProStatusContinue".localized())
            case .upgradeThenInvite:
                guard let credential: LibSession.AdminProCredential = credential else { return }
                
                viewModel?.confirmUpgradeGroup(
                    groupSessionId: groupSessionId,
                    credential: credential,
                    using: dependencies,
                    onUpgraded: addSelection
                )
        }
    }
    
    /// Returns whether the current user can raise the group's limit by upgrading it with their own Session Pro
    ///
    /// This includes a user whose plan reads active but whose proof isn't usable yet, who is offered the upgrade and told to wait if
    /// they take it before the proof is ready.
    private func canUpgradeWithOwnPro(status: LibSession.GroupMemberLimit) -> Bool {
        let sessionProManager: SessionProManagerType = dependencies[singleton: .sessionProManager]
        
        return (
            dependencies[feature: .sessionProEnabled] &&
            !status.isPro &&
            status.count < LibSession.proGroupMemberLimit &&
            (sessionProManager.currentUserHasProAccess || sessionProManager.currentUserProPlanIsActive)
        )
    }
    
    private func addMembers(
        currentGroupName: String,
        memberInfo: [(id: String, profile: Profile?)]
    ) {
        /// Show a toast immediately that we are sending invitations
        showToast(
            text: "groupInviteSending"
                .putNumber(memberInfo.count)
                .localized(),
            backgroundColor: .backgroundSecondary
        )
        
        /// Actually trigger the sending process
        Task.detached(priority: .userInitiated) { [weak self, threadId, dependencies] in
            do {
                try await MessageSender.addGroupMembers(
                    groupSessionId: threadId,
                    members: memberInfo,
                    allowAccessToHistoricMessages: dependencies[feature: .updatedGroupsAllowHistoricAccessOnInvite],
                    using: dependencies
                )
            }
            catch {
                let memberIds: [String] = memberInfo.map(\.id)
                
                /// Flag the members as failed
                try await dependencies[singleton: .storage].write { db in
                    try? GroupMember
                        .filter(GroupMember.Columns.groupId == threadId)
                        .filter(memberIds.contains(GroupMember.Columns.profileId))
                        .updateAllAndConfig(
                            db,
                            GroupMember.Columns.roleStatus.set(to: GroupMember.RoleStatus.failed),
                            using: dependencies
                        )
                }
                
                /// Show a toast that the invitations failed to send
                await MainActor.run { [weak self] in
                    self?.showToast(
                        text: GroupInviteMemberJob.failureMessage(
                            groupName: currentGroupName,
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
    
    private func resendInvitations(
        currentGroupName: String,
        memberInfo: [(id: String, profile: Profile?)]
    ) {
        /// Show a toast immediately that we are sending invitations
        showToast(
            text: "groupInviteSending"
                .putNumber(memberInfo.count)
                .localized(),
            backgroundColor: .backgroundSecondary
        )
        
        /// Actually trigger the sending process
        let memberIds: [String] = memberInfo.map { $0.id }
        
        Task.detached(priority: .userInitiated) { [weak self, threadId, dependencies] in
            do {
                try await MessageSender.resendInvitations(
                    groupSessionId: threadId,
                    memberIds: memberIds,
                    using: dependencies
                )
            }
            catch {
                /// Flag the members as failed
                _ = try? await dependencies[singleton: .storage].write { db in
                    try GroupMember
                        .filter(GroupMember.Columns.groupId == threadId)
                        .filter(memberIds.contains(GroupMember.Columns.profileId))
                        .updateAllAndConfig(
                            db,
                            GroupMember.Columns.roleStatus.set(to: GroupMember.RoleStatus.failed),
                            using: dependencies
                        )
                }
                
                /// Show a toast that the invitations failed to send
                await MainActor.run { [weak self] in
                    self?.showToast(
                        text: GroupInviteMemberJob.failureMessage(
                            groupName: currentGroupName,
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
    
    private func removeMembers(currentGroupName: String, memberIds: Set<String>) {
        guard !memberIds.isEmpty else { return }
        
        let memberNames: [String] = memberIds
            .compactMap { memberId in
                guard
                    let section: SectionModel = self.tableData
                        .first(where: { section in section.model == .members }),
                    let info: SessionCell.Info<TableItem> = section.elements
                        .first(where: { info in
                            switch info.id {
                                case .member(let infoMemberId): return infoMemberId == memberId
                                default: return false
                            }
                        })
                else { return memberId.truncated() }
                
                return info.title?.text
            }
        let confirmationBody: ThemedAttributedString = {
            switch memberNames.count {
                case 1:
                    return "groupRemoveDescription"
                        .put(key: "name", value: memberNames[0])
                        .put(key: "group_name", value: currentGroupName)
                        .localizedFormatted(baseFont: .systemFont(ofSize: Values.smallFontSize))
                
                case 2:
                    return "groupRemoveDescriptionTwo"
                        .put(key: "name", value: memberNames[0])
                        .put(key: "other_name", value: memberNames[1])
                        .put(key: "group_name", value: currentGroupName)
                        .localizedFormatted(baseFont: .systemFont(ofSize: Values.smallFontSize))
                
                default:
                    return "groupRemoveDescriptionMultiple"
                        .put(key: "name", value: memberNames[0])
                        .put(key: "count", value: memberNames.count - 1)
                        .put(key: "group_name", value: currentGroupName)
                        .localizedFormatted(baseFont: .systemFont(ofSize: Values.smallFontSize))
            }
        }()
        let confirmationModal: ConfirmationModal = ConfirmationModal(
            info: ConfirmationModal.Info(
                title: "remove".localized(),
                body: .attributedText(confirmationBody),
                confirmTitle: "remove".localized(),
                confirmStyle: .danger,
                cancelStyle: .alert_text,
                dismissOnConfirm: false,
                onConfirm: { [weak self, threadId, dependencies] modal in
                    Task.detached(priority: .userInitiated) { [weak self] in
                        try await MessageSender.removeGroupMembers(
                            groupSessionId: threadId,
                            memberIds: memberIds,
                            removeTheirMessages: dependencies[feature: .updatedGroupsRemoveMessagesOnKick],
                            sendMemberChangedMessage: true,
                            using: dependencies
                        )
                    }
                    
                    self?.selectedIdsSubject.send((currentGroupName, []))
                    modal.dismiss(animated: true)
                }
            )
        )
        self.transitionToScreen(confirmationModal, transitionType: .present)
    }
}
