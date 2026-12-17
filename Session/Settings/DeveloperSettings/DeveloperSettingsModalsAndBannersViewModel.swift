// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.
//
// stringlint:disable

import UIKit
import Combine
import GRDB
import DifferenceKit
import SessionUIKit
import SessionNetworkingKit
import SessionMessagingKit
import SessionUtilitiesKit

class DeveloperSettingsModalsAndBannersViewModel: SessionListScreenContent.ViewModelType, NavigatableStateHolder {
    public let dependencies: Dependencies
    public let navigatableState: NavigatableState = NavigatableState()
    public let state: SessionListScreenContent.ListItemDataState<Section, ListItem> = SessionListScreenContent.ListItemDataState()
    public var imageDataManager: ImageDataManagerType { dependencies[singleton: .imageDataManager] }
    
    /// This value is the current state of the view
    @MainActor @Published private(set) var internalState: State
    private var observationTask: Task<Void, Never>?
    
    // MARK: - Initialization
    
    @MainActor init(using dependencies: Dependencies) {
        self.dependencies = dependencies
        self.internalState = State.initialState(using: dependencies)
        
        /// Bind the state
        self.observationTask = ObservationBuilder
            .initialValue(self.internalState)
            .using(dependencies: dependencies)
            .query(DeveloperSettingsModalsAndBannersViewModel.queryState)
            .assign { [weak self] updatedState in
                guard let self = self else { return }
                
                let oldState: State = self.internalState
                self.internalState = updatedState
                self.state.updateTableData(updatedState.sections(viewModel: self, previousState: oldState))
            }
    }
    
    // MARK: - Config
    
    public enum Section: SessionListScreenContent.ListSection {
        case interfoldAnnouncement
        case donations
        case appReview
        case versionDeprecation
        
        public var title: String? {
            switch self {
                case .interfoldAnnouncement: return "Interfold Announcement"
                case .donations: return "Donations"
                case .appReview: return "App Review"
                case .versionDeprecation: return "Version Deprecation"
            }
        }
        
        public var style: SessionListScreenContent.ListSectionStyle {
            switch self {
                case .interfoldAnnouncement: return .titleRoundedContent
                case .donations: return .titleRoundedContent
                case .appReview: return .titleRoundedContent
                case .versionDeprecation: return .titleRoundedContent
            }
        }
        
        public var divider: Bool { return true }
        public var footer: String? { return nil }
        public var extraVerticalPadding: CGFloat { return 0 }
        public var shadow: Bool { return false }
    }
    
    public enum ListItem: Hashable, Differentiable, CaseIterable {
        case showInterfoldAnnouncementModal
        case resetInterfoldAnnouncement
        
        case showDonationsCTAModal
        case donationsCTAModalAppearanceCount
        case donationsCTAModalLastAppearanceTimestamp
        case donationsCTAModalLastResetTimestamp
        case customFirstInstallDateTime
        case donationsUrlOpenCount
        case donationsUrlCopyCount
        
        case resetAppReviewPrompt
        
        case versionDeprecationWarning
        case versionDeprecationMinimum
        
        // MARK: - Conformance
        
        public typealias DifferenceIdentifier = String
        
        public var differenceIdentifier: String {
            switch self {
                case .showInterfoldAnnouncementModal: return "showInterfoldAnnouncementModal"
                case .resetInterfoldAnnouncement: return "resetInterfoldAnnouncement"
                case .showDonationsCTAModal: return "showDonationsCTAModal"
                case .donationsCTAModalAppearanceCount: return "donationsCTAModalAppearanceCount"
                case .donationsCTAModalLastAppearanceTimestamp: return "donationsCTAModalLastAppearanceTimestamp"
                case .donationsCTAModalLastResetTimestamp: return "donationsCTAModalLastResetTimestamp"
                case .customFirstInstallDateTime: return "customFirstInstallDateTime"
                case .donationsUrlOpenCount: return "donationsUrlOpenCount"
                case .donationsUrlCopyCount: return "donationsUrlCopyCount"
                case .resetAppReviewPrompt: return "resetAppReviewPrompt"
                case .versionDeprecationWarning: return "versionDeprecationWarning"
                case .versionDeprecationMinimum: return "versionDeprecationMinimum"
            }
        }
        
        public func isContentEqual(to source: ListItem) -> Bool {
            self.differenceIdentifier == source.differenceIdentifier
        }
        
        public static var allCases: [ListItem] {
            var result: [ListItem] = []
            switch ListItem.showInterfoldAnnouncementModal {
                case .showInterfoldAnnouncementModal: result.append(.showInterfoldAnnouncementModal); fallthrough
                case .resetInterfoldAnnouncement: result.append(.resetInterfoldAnnouncement); fallthrough
                case .showDonationsCTAModal: result.append(.showDonationsCTAModal); fallthrough
                case .donationsCTAModalAppearanceCount: result.append(.donationsCTAModalAppearanceCount); fallthrough
                case .donationsCTAModalLastAppearanceTimestamp: result.append(.donationsCTAModalLastAppearanceTimestamp); fallthrough
                case .donationsCTAModalLastResetTimestamp: result.append(.donationsCTAModalLastResetTimestamp); fallthrough
                case .customFirstInstallDateTime: result.append(.customFirstInstallDateTime); fallthrough
                case .donationsUrlOpenCount: result.append(.donationsUrlOpenCount); fallthrough
                case .donationsUrlCopyCount: result.append(.donationsUrlCopyCount); fallthrough
                case .resetAppReviewPrompt: result.append(.resetAppReviewPrompt); fallthrough
                case .versionDeprecationWarning: result.append(.versionDeprecationWarning); fallthrough
                case .versionDeprecationMinimum:
                    result.append(.versionDeprecationMinimum)
            }
            
            return result
        }
    }
    
    // MARK: - Content
    
    public struct State: Equatable, ObservableKeyProvider {
        let donationsCTAModalAppearanceCount: Int
        let donationsCTAModalLastAppearanceTimestamp: TimeInterval
        let donationsCTAModalLastResetTimestamp: TimeInterval
        let customFirstInstallDateTime: TimeInterval
        let donationsUrlOpenCount: Int
        let donationsUrlCopyCount: Int
        
        let versionDeprecationWarning: Bool
        let versionDeprecationMinimum: Int
        
        @MainActor public func sections(viewModel: DeveloperSettingsModalsAndBannersViewModel, previousState: State) -> [SectionModel] {
            DeveloperSettingsModalsAndBannersViewModel.sections(
                state: self,
                previousState: previousState,
                viewModel: viewModel
            )
        }
        
        public let observedKeys: Set<ObservableKey> = [
            .userDefault(.donationsCTAModalAppearanceCount),
            .userDefault(.donationsCTAModalLastAppearanceTimestamp),
            .userDefault(.donationsCTAModalLastResetTimestamp),
            .feature(.customFirstInstallDateTime),
            .userDefault(.donationsUrlOpenCount),
            .userDefault(.donationsUrlCopyCount),
            .feature(.versionDeprecationWarning),
            .feature(.versionDeprecationMinimum)
        ]
        
        static func initialState(using dependencies: Dependencies) -> State {
            return State(
                donationsCTAModalAppearanceCount: dependencies[defaults: .standard, key: .donationsCTAModalAppearanceCount],
                donationsCTAModalLastAppearanceTimestamp: dependencies[defaults: .standard, key: .donationsCTAModalLastAppearanceTimestamp],
                donationsCTAModalLastResetTimestamp: dependencies[defaults: .standard, key: .donationsCTAModalLastResetTimestamp],
                customFirstInstallDateTime: dependencies[feature: .customFirstInstallDateTime],
                donationsUrlOpenCount: dependencies[defaults: .standard, key: .donationsUrlOpenCount],
                donationsUrlCopyCount: dependencies[defaults: .standard, key: .donationsUrlCopyCount],
                versionDeprecationWarning: dependencies[feature: .versionDeprecationWarning],
                versionDeprecationMinimum: dependencies[feature: .versionDeprecationMinimum]
            )
        }
    }
    
    let title: String = "Developer Modal and Banner Settings"
    
    @Sendable private static func queryState(
        previousState: State,
        events: [ObservedEvent],
        isInitialQuery: Bool,
        using dependencies: Dependencies
    ) async -> State {
        return State(
            donationsCTAModalAppearanceCount: dependencies[defaults: .standard, key: .donationsCTAModalAppearanceCount],
            donationsCTAModalLastAppearanceTimestamp: dependencies[defaults: .standard, key: .donationsCTAModalLastAppearanceTimestamp],
            donationsCTAModalLastResetTimestamp: dependencies[defaults: .standard, key: .donationsCTAModalLastResetTimestamp],
            customFirstInstallDateTime: dependencies[feature: .customFirstInstallDateTime],
            donationsUrlOpenCount: dependencies[defaults: .standard, key: .donationsUrlOpenCount],
            donationsUrlCopyCount: dependencies[defaults: .standard, key: .donationsUrlCopyCount],
            versionDeprecationWarning: dependencies[feature: .versionDeprecationWarning],
            versionDeprecationMinimum: dependencies[feature: .versionDeprecationMinimum]
        )
    }
    
    private static func sections(
        state: State,
        previousState: State,
        viewModel: DeveloperSettingsModalsAndBannersViewModel
    ) -> [SectionModel] {
        let interfoldAnnouncement: SectionModel = SectionModel(
            model: .interfoldAnnouncement,
            elements: [
                SessionListScreenContent.ListItemInfo(
                    id: .showInterfoldAnnouncementModal,
                    variant: .cell(
                        info: ListItemCell.Info(
                            title: SessionListScreenContent.TextInfo("Show Interfold Announcement", font: .Body.largeBold),
                            description: .htmlTagged("""
                            Forcibly show the Interfold announcement modal.

                            <b>Note:</b> This doesn't record the announcement as shown.
                            """),
                            trailingAccessory: .icon(.squareArrowOutUpRight)
                        )
                    ),
                    onTap: { [dependencies = viewModel.dependencies] in
                        guard let frontMostViewController: UIViewController = dependencies[singleton: .appContext].frontMostViewController else {
                            return
                        }

                        dependencies[singleton: .donationsManager].presentInterfoldAnnouncementModal(in: frontMostViewController)
                    }
                ),
                SessionListScreenContent.ListItemInfo(
                    id: .resetInterfoldAnnouncement,
                    variant: .cell(
                        info: ListItemCell.Info(
                            title: SessionListScreenContent.TextInfo("Reset Interfold Announcement", font: .Body.largeBold),
                            description: .htmlTagged("""
                            Clears the record of the Interfold announcement having been shown, so it shows again on the next conversation list appearance if the app was installed more than 7 days ago (see "Custom First Install Date/Time") and it is before 2027-01-16 UTC.
                            """),
                            trailingAccessory: .highlightingBackgroundLabel(title: "Reset")
                        )
                    ),
                    onTap: { [weak viewModel] in
                        viewModel?.resetInterfoldAnnouncement()
                    }
                )
            ]
        )
        let donations: SectionModel = SectionModel(
            model: .donations,
            elements: [
                SessionListScreenContent.ListItemInfo(
                    id: .showDonationsCTAModal,
                    variant: .cell(
                        info: ListItemCell.Info(
                            title: SessionListScreenContent.TextInfo("Show Donations CTA Modal", font: .Body.largeBold),
                            description: .htmlTagged("""
                            Forcibly show the docations CTA modal.

                            <b>Note:</b> This will result in the various counters being incremented.
                            """),
                            trailingAccessory: .icon(.squareArrowOutUpRight)
                        )
                    ),
                    onTap: { [dependencies = viewModel.dependencies] in
                        guard let frontMostViewController: UIViewController = dependencies[singleton: .appContext].frontMostViewController else {
                            return
                        }

                        dependencies[singleton: .donationsManager].presentDonationsCTAModal(in: frontMostViewController)
                    }
                ),
                SessionListScreenContent.ListItemInfo(
                    id: .donationsCTAModalAppearanceCount,
                    variant: .cell(
                        info: ListItemCell.Info(
                            title: SessionListScreenContent.TextInfo("Donations CTA Modal Appearance Count", font: .Body.largeBold),
                            description: .htmlTagged("""
                            The number of times the donations CTA modal has appeared.

                            <b>Current Value:</b> \(devValue: state.donationsCTAModalAppearanceCount)

                            <b>Note:</b> An value of 0 will reset the "Last Appeared Timestamp".
                            """),
                            trailingAccessory: .icon(.squarePen)
                        )
                    ),
                    onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                        DeveloperSettingsViewModel.showModalForMockableNumber(
                            title: "Donations CTA Modal Appearance Count",
                            explanation: "The number of times the donations CTA modal has appeared.",
                            defaults: .standard,
                            key: .donationsCTAModalAppearanceCount,
                            minValue: 0,
                            navigatableStateHolder: viewModel,
                            onValueChanged: { newValue in
                                guard (newValue ?? 0) == 0 else { return }

                                dependencies[defaults: .standard].removeObject(
                                    forKey: UserDefaults.DoubleKey.donationsCTAModalLastAppearanceTimestamp.rawValue,
                                    using: dependencies
                                )
                            },
                            using: dependencies
                        )
                    }
                ),
                SessionListScreenContent.ListItemInfo(
                    id: .donationsCTAModalLastAppearanceTimestamp,
                    variant: .cell(
                        info: ListItemCell.Info(
                            title: SessionListScreenContent.TextInfo("Donations CTA Last Appeared Timestamp", font: .Body.largeBold),
                            description: .htmlTagged("""
                            The last time the donations CTA modal has appeared.

                            <b>Current Value:</b> \(devValue: state.donationsCTAModalLastAppearanceTimestamp)
                            """),
                            trailingAccessory: .icon(.squarePen)
                        )
                    ),
                    onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                        DeveloperSettingsViewModel.showModalForMockableDate(
                            title: "Donations CTA Modal Last Appearance Date/Time",
                            explanation: "The date/time the donations CTA modal last appeared.",
                            defaults: .standard,
                            key: .donationsCTAModalLastAppearanceTimestamp,
                            navigatableStateHolder: viewModel,
                            using: dependencies
                        )
                    }
                ),
                SessionListScreenContent.ListItemInfo(
                    id: .donationsCTAModalLastResetTimestamp,
                    variant: .cell(
                        info: ListItemCell.Info(
                            title: SessionListScreenContent.TextInfo("Donations CTA Last Reset Timestamp", font: .Body.largeBold),
                            description: .htmlTagged("""
                            The last time the donations CTA modal triggers were reset (remove to trigger a reset on the next launch).

                            <b>Current Value:</b> \(devValue: state.donationsCTAModalLastResetTimestamp)
                            """),
                            trailingAccessory: .icon(.squarePen)
                        )
                    ),
                    onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                        DeveloperSettingsViewModel.showModalForMockableDate(
                            title: "Donations CTA Modal Last Reset Date/Time",
                            explanation: "The date/time the donations CTA modal triggers were last reset.",
                            defaults: .standard,
                            key: .donationsCTAModalLastResetTimestamp,
                            navigatableStateHolder: viewModel,
                            using: dependencies
                        )
                    }
                ),
                SessionListScreenContent.ListItemInfo(
                    id: .customFirstInstallDateTime,
                    variant: .cell(
                        info: ListItemCell.Info(
                            title: SessionListScreenContent.TextInfo("Custom First Install Date/Time", font: .Body.largeBold),
                            description: .htmlTagged("""
                            Specify a custom date/time that the app was first installed.

                            <b>Current Value:</b> \(devValue: viewModel.dependencies[feature: .customFirstInstallDateTime])
                            """),
                            trailingAccessory: .icon(.squarePen)
                        )
                    ),
                    onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                        DeveloperSettingsViewModel.showModalForMockableDate(
                            title: "Custom First Install Date/Time",
                            explanation: "The custom date/time the app was first installed.",
                            feature: .customFirstInstallDateTime,
                            navigatableStateHolder: viewModel,
                            using: dependencies
                        )
                    }
                ),
                SessionListScreenContent.ListItemInfo(
                    id: .donationsUrlOpenCount,
                    variant: .cell(
                        info: ListItemCell.Info(
                            title: SessionListScreenContent.TextInfo("Donations URL Open Count", font: .Body.largeBold),
                            description: .htmlTagged("""
                            The number of times the user has opened the donations URL.

                            <b>Current Value:</b> \(devValue: state.donationsUrlOpenCount)
                            """),
                            trailingAccessory: .icon(.squarePen)
                        )
                    ),
                    onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                        DeveloperSettingsViewModel.showModalForMockableNumber(
                            title: "Donations URL Open Count",
                            explanation: "The number of times the user has opened the donations URL.",
                            defaults: .standard,
                            key: .donationsUrlOpenCount,
                            minValue: 0,
                            navigatableStateHolder: viewModel,
                            using: dependencies
                        )
                    }
                ),
                SessionListScreenContent.ListItemInfo(
                    id: .donationsUrlCopyCount,
                    variant: .cell(
                        info: ListItemCell.Info(
                            title: SessionListScreenContent.TextInfo("Donations URL Copy Count", font: .Body.largeBold),
                            description: .htmlTagged("""
                            The number of times the user has copied the donations URL.

                            <b>Current Value:</b> \(devValue: state.donationsUrlCopyCount)
                            """),
                            trailingAccessory: .icon(.squarePen)
                        )
                    ),
                    onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                        DeveloperSettingsViewModel.showModalForMockableNumber(
                            title: "Donations URL Copy Count",
                            explanation: "The number of times the user has copied the donations URL.",
                            defaults: .standard,
                            key: .donationsUrlCopyCount,
                            minValue: 0,
                            navigatableStateHolder: viewModel,
                            using: dependencies
                        )
                    }
                )
            ]
        )
        let appReview: SectionModel = SectionModel(
            model: .appReview,
            elements: [
                SessionListScreenContent.ListItemInfo(
                    id: .resetAppReviewPrompt,
                    variant: .cell(
                        info: ListItemCell.Info(
                            title: SessionListScreenContent.TextInfo("Reset App Review Prompt", font: .Body.largeBold),
                            description: .htmlTagged("""
                            Clears user default settings for the app review prompt, enabling quicker testing of various display conditions.
                            """),
                            trailingAccessory: .highlightingBackgroundLabel(title: "Reset")
                        )
                    ),
                    onTap: { [weak viewModel] in
                        viewModel?.resetAppReviewPrompt()
                    }
                )
            ]
        )
        let versionDeprecation: SectionModel = SectionModel(
            model: .versionDeprecation,
            elements: [
                SessionListScreenContent.ListItemInfo(
                    id: .versionDeprecationWarning,
                    variant: .cell(
                        info: ListItemCell.Info(
                            title: SessionListScreenContent.TextInfo("Version Deprecation Banner", font: .Body.largeBold),
                            description: .htmlTagged("""
                            Enable the banner that warns users when their operating system (iOS 15.x or earlier) is nearing the end of support or cannot access the latest features.
                            """),
                            trailingAccessory: .toggle(
                                state.versionDeprecationWarning,
                                oldValue: previousState.versionDeprecationWarning
                            )
                        )
                    ),
                    onTap: { [dependencies = viewModel.dependencies] in
                        dependencies.set(
                            feature: .versionDeprecationWarning,
                            to: !state.versionDeprecationWarning
                        )
                    }
                ),
                SessionListScreenContent.ListItemInfo(
                    id: .versionDeprecationMinimum,
                    variant: .cell(
                        info: ListItemCell.Info(
                            title: SessionListScreenContent.TextInfo("Version Deprecation Minimum Version", font: .Body.largeBold),
                            description: .htmlTagged("""
                            The minimum version allowed before showing version deprecation warning.
                            """),
                            trailingAccessory: .dropDown("iOS \(state.versionDeprecationMinimum)")
                        )
                    ),
                    onTap: { [weak viewModel, dependencies = viewModel.dependencies] in
                        viewModel?.transitionToScreen(
                            SessionTableViewController(
                                viewModel: SessionListViewModel<WarningVersion>(
                                    title: "Minimum iOS Version",
                                    options: [
                                        WarningVersion(version: 16),
                                        WarningVersion(version: 17),
                                        WarningVersion(version: 18)
                                    ],
                                    behaviour: .autoDismiss(
                                        initialSelection: WarningVersion(version: state.versionDeprecationMinimum),
                                        onOptionSelected: { selected in
                                            dependencies.set(feature: .versionDeprecationMinimum, to: selected.version)
                                        }
                                    ),
                                    using: dependencies
                                )
                            )
                        )
                    }
                )
            ]
        )
        
        return [interfoldAnnouncement, donations, appReview, versionDeprecation]
    }
    
    // MARK: - Functions
    
    public static func disableDeveloperMode(using dependencies: Dependencies) {
        ListItem.allCases.forEach { item in
            switch item {
                case .showInterfoldAnnouncementModal, .resetInterfoldAnnouncement, .showDonationsCTAModal, .resetAppReviewPrompt:
                    break   /// These are actions rather than values stored as "features" so no need to do anything
                    
                case .donationsUrlOpenCount, .donationsUrlCopyCount, .donationsCTAModalAppearanceCount,
                    .donationsCTAModalLastAppearanceTimestamp, .donationsCTAModalLastResetTimestamp:
                    break   /// These are _actual_ values so we shouldn't reset them - the changes just apply permanently
                    
                case .customFirstInstallDateTime:
                    guard dependencies.hasSet(feature: .customFirstInstallDateTime) else { return }
                    
                    dependencies.reset(feature: .customFirstInstallDateTime)
                    
                case .versionDeprecationWarning:
                    guard dependencies.hasSet(feature: .versionDeprecationWarning) else { return }
                    
                    dependencies.reset(feature: .versionDeprecationWarning)
                    
                case .versionDeprecationMinimum:
                    guard dependencies.hasSet(feature: .versionDeprecationMinimum) else { return }
                    
                    dependencies.reset(feature: .versionDeprecationMinimum)
            }
        }
    }
    
    private func resetInterfoldAnnouncement() {
        dependencies[defaults: .standard].removeObject(forKey: .hasShownInterfoldAnnouncement, using: dependencies)
        
        showToast(
            text: "Cleared",
            backgroundColor: .backgroundSecondary
        )
    }
    
    private func resetAppReviewPrompt() {
        dependencies[defaults: .standard, key: .didShowAppReviewPrompt] = false
        dependencies[defaults: .standard, key: .hasVisitedPathScreen] = false
        dependencies[defaults: .standard, key: .hasPressedDonateButton] = false
        dependencies[defaults: .standard, key: .hasChangedTheme] = false
        
        showToast(
            text: "Cleared",
            backgroundColor: .backgroundSecondary
        )
    }
}
