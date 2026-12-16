// Copyright © 2023 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import Combine
import GRDB
import DifferenceKit
import SessionUIKit
import SessionMessagingKit
import SessionUtilitiesKit
import SignalUtilitiesKit

class UserListViewModel<T: ProfileAssociated & FetchableRecord>: SessionTableViewModel, NavigatableStateHolder, ObservableTableSource {
    public let dependencies: Dependencies
    public let navigatableState: NavigatableState = NavigatableState()
    public let state: TableDataState<Section, TableItem> = TableDataState()
    public let observableState: ObservableTableSourceState<Section, TableItem> = ObservableTableSourceState()
    private let selectedUsersSubject: CurrentValueSubject<Set<WithProfile<T>>, Never> = CurrentValueSubject([])
    
    public let searchable: Bool
    public let title: String
    public let infoBanner: InfoBanner.Info?
    public let emptyState: String?
    private let showProfileIcons: Bool
    private let request: (any FetchRequest<T>)
    private let customSorter: ((WithProfile<T>, WithProfile<T>) -> Bool)?
    private let footerTitle: String?
    private let footerAccessibility: Accessibility?
    private let onTapAction: OnTapAction
    private let onSubmitAction: OnSubmitAction
    private let memberLimit: MemberLimit?
    
    // MARK: - Initialization
    
    init(
        title: String,
        infoBanner: InfoBanner.Info? = nil,
        emptyState: String? = nil,
        showProfileIcons: Bool,
        request: (any FetchRequest<T>),
        customSorter: ((WithProfile<T>, WithProfile<T>) -> Bool)? = nil,
        footerTitle: String? = nil,
        footerAccessibility: Accessibility? = nil,
        onTap: OnTapAction = .radio,
        onSubmit: OnSubmitAction = .none,
        memberLimit: MemberLimit? = nil,
        using dependencies: Dependencies
    ) {
        self.dependencies = dependencies
        self.searchable = true
        self.title = title
        self.infoBanner = infoBanner
        self.emptyState = emptyState
        self.showProfileIcons = showProfileIcons
        self.request = request
        self.customSorter = customSorter
        self.footerTitle = footerTitle
        self.footerAccessibility = footerAccessibility
        self.onTapAction = onTap
        self.onSubmitAction = onSubmit
        self.memberLimit = memberLimit
    }
    
    // MARK: - Config
    
    public enum Section: SessionTableSection {
        case users
    }
    
    public enum TableItem: Equatable, Hashable, Differentiable {
        case user(String)
    }

    // MARK: - Content
    
    public indirect enum OnTapAction {
        case none
        case callback((UserListViewModel<T>?, WithProfile<T>) async -> Void)
        case radio
        case conditionalAction(action: (WithProfile<T>) -> OnTapAction)
        case custom(trailingAccessory: (WithProfile<T>) -> SessionCell.Accessory, onTap: (UserListViewModel<T>?, WithProfile<T>) -> Void)
    }
    
    /// The member limit of the group the list belongs to, shown under the title
    public struct MemberLimit {
        public let status: LibSession.GroupMemberLimit
        
        /// How a selection of contacts to add to the group is limited, or `nil` if the list doesn't add anyone
        public let selection: Selection?
        
        public init(status: LibSession.GroupMemberLimit, selection: Selection?) {
            self.status = status
            self.selection = selection
        }
    }
    
    public struct Selection {
        public let canRaiseLimit: Bool
        public let renew: Bool
        
        /// Called when the selection of `selectedCount` contacts only fits once the limit is raised; once the limit is raised, the
        /// handler calls `addSelection` to carry on adding the selected contacts
        public let onUpgrade: @MainActor (
            _ viewModel: UserListViewModel<T>?,
            _ selectedCount: Int,
            _ addSelection: @escaping @MainActor () -> Void
        ) -> Void
        
        public init(
            canRaiseLimit: Bool,
            renew: Bool,
            onUpgrade: @MainActor @escaping (UserListViewModel<T>?, Int, @escaping @MainActor () -> Void) -> Void
        ) {
            self.canRaiseLimit = canRaiseLimit
            self.renew = renew
            self.onUpgrade = onUpgrade
        }
    }
    
    public enum OnSubmitAction {
        case none
        case callback((UserListViewModel<T>?, Set<WithProfile<T>>) async throws -> Void)
        case publisher((UserListViewModel<T>?, Set<WithProfile<T>>) -> AnyPublisher<Void, UserListError>)
        
        var hasAction: Bool {
            switch self {
                case .none: return false
                default: return true
            }
        }
    }
    
    var bannerInfo: AnyPublisher<InfoBanner.Info?, Never> { Just(infoBanner).eraseToAnyPublisher() }
    var emptyStateTextPublisher: AnyPublisher<String?, Never> { Just(emptyState).eraseToAnyPublisher() }
    
    lazy var observation: TargetObservation = ObservationBuilderOld
        .databaseObservation(self) { [request, dependencies] db -> [WithProfile<T>] in
            try request.fetchAllWithProfiles(db, using: dependencies)
        }
        .map { [weak self, dependencies, showProfileIcons, onTapAction, selectedUsersSubject, customSorter] (users: [WithProfile<T>]) -> [SectionModel] in
            let userSessionId: SessionId = dependencies[cache: .general].sessionId
            let sortedUsers: [WithProfile<T>] = customSorter
                .map { compare in users.sorted(by: { lhs, rhs in compare(lhs, rhs) }) }
                .defaulting(to: users.sorted())
            
            return [
                SectionModel(
                    model: .users,
                    elements: sortedUsers.map { userInfo -> SessionCell.Info in
                        func finalAction(for action: OnTapAction) -> OnTapAction {
                            switch action {
                                case .conditionalAction(let targetAction):
                                    return finalAction(for: targetAction(userInfo))
                                    
                                default: return action
                            }
                        }
                        func generateAccessory(_ action: OnTapAction) -> SessionCell.Accessory? {
                            switch action {
                                case .none, .callback: return nil
                                case .custom(let accessoryGenerator, _): return accessoryGenerator(userInfo)
                                case .conditionalAction(let targetAction):
                                    return generateAccessory(targetAction(userInfo))
                                    
                                case .radio:
                                    return .radio(
                                        isSelected: selectedUsersSubject.value.contains(where: { selectedUserInfo in
                                            selectedUserInfo.profileId == userInfo.profileId
                                        })
                                    )
                            }
                        }
                        
                        let finalAction: OnTapAction = finalAction(for: onTapAction)
                        let trailingAccessory: SessionCell.Accessory? = generateAccessory(finalAction)
                        let title: String = {
                            guard userInfo.profileId != userSessionId.hexString else { return "you".localized() }
                            
                            return (
                                userInfo.profile?.displayName() ??
                                userInfo.profileId.truncated()
                            )
                        }()
                        
                        return SessionCell.Info(
                            id: .user(userInfo.profileId),
                            canReuseCell: true,
                            leadingAccessory: .profile(
                                id: userInfo.profileId,
                                profile: userInfo.profile,
                                leadingIcon: (showProfileIcons ? userInfo.value.leadingIcon : .none),
                                trailingIcon: (showProfileIcons ? userInfo.value.trailingIcon : .none)
                            ),
                            title: SessionCell.TextInfo(
                                title,
                                font: .title,
                                trailingImage: {
                                    guard dependencies[singleton: .sessionProManager].profileFeatures(for: userInfo.profile).contains(.proBadge) == true else {
                                        return nil
                                    }
                                    
                                    return SessionProBadge.trailingImage(
                                        size: .small,
                                        themeBackgroundColor: .primary
                                    )
                                }()
                            ),
                            subtitle: SessionCell.TextInfo(userInfo.itemDescription(using: dependencies), font: .subtitle),
                            trailingAccessory: trailingAccessory,
                            styling: SessionCell.StyleInfo(
                                subtitleTintColor: userInfo.itemDescriptionColor(using: dependencies),
                                allowedSeparators: [],
                                customPadding: SessionCell.Padding(
                                    top: Values.smallSpacing,
                                    bottom: Values.smallSpacing
                                ),
                                backgroundStyle: .noBackgroundEdgeToEdge
                            ),
                            accessibility: Accessibility(
                                identifier: "Contact",
                                label: title
                            ),
                            onTap: {
                                // Trigger any 'onTap' actions
                                switch finalAction {
                                    case .none: return
                                    case .callback(let callback):
                                        Task.detached(priority: .userInitiated) { [weak self] in
                                            await callback(self, userInfo)
                                        }
                                    
                                    case .custom(_, let callback): callback(self, userInfo)
                                    case .radio: break
                                    case .conditionalAction(_): return  // Shouldn't hit this case
                                }
                                
                                // Only update the selection if the accessory is a 'radio'
                                guard trailingAccessory is SessionCell.AccessoryConfig.Radio else { return }
                                
                                // Toggle the selection
                                if !selectedUsersSubject.value.contains(userInfo) {
                                    selectedUsersSubject.send(selectedUsersSubject.value.inserting(userInfo))
                                }
                                else {
                                    selectedUsersSubject.send(selectedUsersSubject.value.removing(userInfo))
                                }
                                
                                // Force the table data to be refreshed (the database wouldn't have been changed)
                                self?.forceRefresh(type: .postDatabaseQuery)
                            }
                        )
                    }
                )
            ]
        }
    
    lazy var titleCapacity: AnyPublisher<GroupCapacityInfo?, Never> = selectedUsersSubject
        .map { [memberLimit] selectedUsers -> GroupCapacityInfo? in
            guard let memberLimit: MemberLimit = memberLimit else { return nil }
            
            /// The picker only lists contacts who aren't members yet, so each selected contact will newly count toward the limit
            return GroupCapacityInfo(
                total: (memberLimit.status.count + (memberLimit.selection == nil ? 0 : selectedUsers.count)),
                limit: memberLimit.status.limit
            )
        }
        .eraseToAnyPublisher()
    
    lazy var footerButtonInfo: AnyPublisher<SessionButton.Info?, Never> = selectedUsersSubject
        .prepend([])
        .map { [weak self, footerTitle, footerAccessibility, memberLimit] selectedUsers -> SessionButton.Info? in
            guard self?.onSubmitAction.hasAction == true, let title: String = footerTitle else { return nil }
            
            let submitInfo: SessionButton.Info = SessionButton.Info(
                style: .bordered,
                title: title,
                isEnabled: !selectedUsers.isEmpty,
                accessibility: footerAccessibility,
                onTap: { self?.submit(with: selectedUsers) }
            )
            
            guard
                let status: LibSession.GroupMemberLimit = memberLimit?.status,
                let selection: Selection = memberLimit?.selection
            else { return submitInfo }
            
            switch status.addAction(
                selectedCount: selectedUsers.count,
                canRaiseLimit: selection.canRaiseLimit,
                renew: selection.renew
            ) {
                case .nothingSelected, .add: return submitInfo
                    
                case .upgrade(let renew):
                    return SessionButton.Info(
                        style: .bordered,
                        title: (renew ? "renew" : "upgradeTo").localized(),
                        inlineImage: .proBadge(),
                        isEnabled: true,
                        accessibility: footerAccessibility,
                        onTap: {
                            selection.onUpgrade(self, selectedUsers.count, { self?.submit(with: selectedUsers) })
                        }
                    )
                    
                case .overLimit(let over, _):
                    return SessionButton.Info(
                        style: .bordered,
                        title: "groupMemberLimitOver"
                            .putNumber(over)
                            .put(key: "count", value: over)
                            .localized(),
                        isEnabled: false,
                        accessibility: footerAccessibility,
                        onTap: {}
                    )
            }
        }
        .eraseToAnyPublisher()
    
    // MARK: - Functions
    
    /// Shows a toast above the footer button, which a toast in the default position would cover
    @MainActor func showFooterToast(text: String) {
        showToast(
            text: text,
            backgroundColor: .toast_background,
            inset: Values.footerGradientHeight(window: dependencies[singleton: .appContext].mainWindow)
        )
    }
    
    @MainActor private func submit(with selectedUsers: Set<WithProfile<T>>) {
        switch onSubmitAction {
            case .none: return
            
            case .callback(let submission):
                Task.detached(priority: .userInitiated) { [weak self] in
                    do {
                        try await submission(self, selectedUsers)
                        await MainActor.run { [weak self] in
                            self?.selectedUsersSubject.send([])
                            self?.forceRefresh()    // Just in case the filter was impacted
                        }
                    }
                    catch {
                        await MainActor.run { [weak self] in
                            self?.transitionToScreen(
                                ConfirmationModal(
                                    info: ConfirmationModal.Info(
                                        title: "theError".localized(),
                                        body: .text(error.localizedDescription),
                                        cancelTitle: "okay".localized(),
                                        cancelStyle: .alert_text
                                    )
                                ),
                                transitionType: .present
                            )
                        }
                    }
                }
                
                
            case .publisher(let submission):
                transitionToScreen(
                    ModalActivityIndicatorViewController(canCancel: false) { [weak self, dependencies] modalActivityIndicator in
                        submission(self, selectedUsers)
                            .subscribe(on: DispatchQueue.global(qos: .userInitiated), using: dependencies)
                            .receive(on: DispatchQueue.main, using: dependencies)
                            .sinkUntilComplete(
                                receiveCompletion: { result in
                                    switch result {
                                        case .finished:
                                            self?.selectedUsersSubject.send([])
                                            self?.forceRefresh()    // Just in case the filter was impacted
                                            modalActivityIndicator.dismiss(completion: {})
                                            
                                        case .failure(let error):
                                            modalActivityIndicator.dismiss(completion: {
                                                self?.transitionToScreen(
                                                    ConfirmationModal(
                                                        info: ConfirmationModal.Info(
                                                            title: "theError".localized(),
                                                            body: .text(error.localizedDescription),
                                                            cancelTitle: "okay".localized(),
                                                            cancelStyle: .alert_text
                                                        )
                                                    ),
                                                    transitionType: .present
                                                )
                                            })
                                    }
                                }
                            )
                    },
                    transitionType: .present
                )
        }
    }
}

// MARK: - UserListError

public enum UserListError: LocalizedError {
    case error(String)
    
    public var errorDescription: String? {
        switch self {
            case .error(let content): return content
        }
    }
}
