// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.

import UIKit
import SessionUIKit
import SessionUtilitiesKit

// MARK: - Singleton

public extension Singleton {
    static let donationsManager: SingletonConfig<DonationsManager> = Dependencies.create(
        identifier: "donationsManager",
        createInstance: { dependencies, _ in DonationsManager(using: dependencies) }
    )
}

// MARK: - DonationsManager

public class DonationsManager {
    public static let modalVariant: DonationCTAModal.Variant = .ongoingAppeal
    
    /// Whether the CTA modal is shown without being asked for, on its schedule after the conversation list appears. The Settings
    /// "Donate" row and the Developer Settings "Show Donations CTA Modal" action present it on request regardless
    ///
    /// While this is `false` the automatic schedule neither reads nor writes any donation state, so setting it to `true` resumes the
    /// schedule where each user left it
    public static let isAutomaticCTAEnabled: Bool = false
    
    /// If a trigger reset hasn't occurred since this date then we will do so when creating the `DonationsManager` and store the
    /// reset date in `UserDefaults` to avoid subsequent requests unless this date is moved further into the future
    private static let donationTriggersResetDate: Date = Date(timeIntervalSince1970: 1783296000)
    private static let appInstallAppearanceDelay: TimeInterval = (7 * 24 * 60 * 60) /// 7 days
    
    /// The Interfold announcement is only shown once the app has been installed for longer than this
    static let interfoldAnnouncementMinimumInstallAge: TimeInterval = (7 * 24 * 60 * 60) /// 7 days
    
    /// The Interfold announcement is never shown at or after this date (2027-01-16 00:00:00 UTC), so that it isn't shown long
    /// after the news it carries
    static let interfoldAnnouncementEndDate: Date = Date(timeIntervalSince1970: 1800057600)
    
    /// The page that the Interfold announcement's "Read More" button opens
    static let interfoldAnnouncementUrl: String = "https://getsession.org/blog/session-is-joining-the-interfold-ecosystem"
    
    private static let appearanceDelays: [TimeInterval] = [
        0,                   /// Immediate
        (3 * 24 * 60 * 60),  /// 3 days after the first appearance
        (7 * 24 * 60 * 60),  /// 7 days after the previous appearance
        (21 * 24 * 60 * 60)  /// 21 days after the previous appearance
    ]
    
    private let dependencies: Dependencies
    private let automaticCTAEnabled: Bool
    
    // MARK: - Initialization
    
    public init(
        automaticCTAEnabled: Bool = DonationsManager.isAutomaticCTAEnabled,
        using dependencies: Dependencies
    ) {
        self.dependencies = dependencies
        self.automaticCTAEnabled = automaticCTAEnabled
        
        /// If we haven't reset the triggers since `donationTriggersResetDate` then we should do so
        if dependencies[defaults: .standard, key: .donationsCTAModalLastResetTimestamp] < DonationsManager.donationTriggersResetDate.timeIntervalSince1970 {
            dependencies[defaults: .standard].removeObject(forKey: .donationsUrlOpenCount, using: dependencies)
            dependencies[defaults: .standard].removeObject(forKey: .donationsUrlCopyCount, using: dependencies)
            dependencies[defaults: .standard].removeObject(forKey: .donationsCTAModalAppearanceCount, using: dependencies)
            dependencies[defaults: .standard].removeObject(forKey: .donationsCTAModalLastAppearanceTimestamp, using: dependencies)
            
            /// Store the current timestamp so we don't reset again
            dependencies[defaults: .standard, key: .donationsCTAModalLastResetTimestamp] = dependencies.dateNow.timeIntervalSince1970
        }
    }
    
    // MARK: - Functions
    
    /// Returns whether the CTA modal is due to be shown on its automatic schedule the next time the conversation list appears.
    /// This is always `false` while the automatic CTA is disabled
    public var isAutomaticCTADue: Bool {
        guard automaticCTAEnabled else { return false }
        
        /// If the user has opened or copied the donations url then we shouldn't show the CTA modal again
        guard
            dependencies[defaults: .standard, key: .donationsUrlOpenCount] == 0 &&
            dependencies[defaults: .standard, key: .donationsUrlCopyCount] == 0
        else { return false }
        
        /// Don't show the modal if the app has been installed for less than 7 days
        guard dependencies.dateNow.timeIntervalSince(dependencies.appInstallationDate) > DonationsManager.appInstallAppearanceDelay else {
            return false
        }
        
        /// Ensure there are still automatic appearances remaining
        let appearanceCount: Int = dependencies[defaults: .standard, key: .donationsCTAModalAppearanceCount]
        
        guard appearanceCount < DonationsManager.appearanceDelays.count else { return false }
        
        let nextAppearanceDelay: TimeInterval = DonationsManager.appearanceDelays[min(appearanceCount, DonationsManager.appearanceDelays.count - 1)]
        let lastAppearanceTimestamp: TimeInterval = dependencies[defaults: .standard, key: .donationsCTAModalLastAppearanceTimestamp]
        let timeSinceLastAppearance: TimeInterval = dependencies.dateNow.timeIntervalSince(Date(timeIntervalSince1970: lastAppearanceTimestamp))
        
        return (
            timeSinceLastAppearance > 0 &&
            timeSinceLastAppearance > nextAppearanceDelay
        )
    }
    
    /// Returns whether the CTA modal was last presented less than `duration` ago, however it was presented. Other prompts on the
    /// conversation list use this so that they do not appear straight after the CTA
    public func wasCTAShown(within duration: TimeInterval) -> Bool {
        let lastAppearanceTimestamp: TimeInterval = dependencies[defaults: .standard, key: .donationsCTAModalLastAppearanceTimestamp]
        
        return (
            lastAppearanceTimestamp > 0 &&
            dependencies.dateNow.timeIntervalSince1970 - lastAppearanceTimestamp < duration
        )
    }
    
    /// Returns whether the Interfold announcement is due to be shown the next time the conversation list appears
    public var isInterfoldAnnouncementDue: Bool {
        return DonationsManager.shouldShowInterfoldAnnouncement(
            now: dependencies.dateNow,
            appInstallationDate: dependencies.appInstallationDate,
            hasShown: dependencies[defaults: .standard, key: .hasShownInterfoldAnnouncement]
        )
    }
    
    /// Returns whether the Interfold announcement was scheduled to be shown less than `duration` ago. Other prompts on the
    /// conversation list use this so that they do not appear on the same launch as the announcement or straight after it
    public func wasInterfoldAnnouncementShown(within duration: TimeInterval) -> Bool {
        let shownTimestamp: TimeInterval = dependencies[defaults: .standard, key: .interfoldAnnouncementShownTimestamp]
        
        return (
            shownTimestamp > 0 &&
            dependencies.dateNow.timeIntervalSince1970 - shownTimestamp < duration
        )
    }
    
    /// Schedules the CTA modal if it is due on its automatic schedule and returns whether it was scheduled
    ///
    /// Home calls this only on an appearance that no higher priority prompt has taken (see `HomePromptArbiter`). Nothing is
    /// recorded until the modal is presented, so a CTA that is not scheduled stays due for a later appearance
    @MainActor public func scheduleAutomaticCTAIfDue() -> Bool {
        guard isAutomaticCTADue else { return false }
        
        /// Show the modal after 1 second
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(1)) { [dependencies] in
            dependencies.notifyAsync(key: .showDonationsCTAModal)
        }
        
        return true
    }
    
    /// Schedules the Interfold announcement if it is due and returns whether it was scheduled
    ///
    /// Home calls this only on an appearance that no higher priority prompt has taken (see `HomePromptArbiter`), so an
    /// announcement that is not scheduled is not recorded as shown and stays due for a later appearance
    @MainActor public func scheduleInterfoldAnnouncementIfDue() -> Bool {
        guard isInterfoldAnnouncementDue else { return false }
        
        /// The announcement is recorded as shown when it is scheduled rather than when it is presented, so that another
        /// appearance of the conversation list during the delay below can't schedule it a second time
        dependencies[defaults: .standard, key: .hasShownInterfoldAnnouncement] = true
        dependencies[defaults: .standard, key: .interfoldAnnouncementShownTimestamp] = dependencies.dateNow.timeIntervalSince1970
        
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(1)) { [dependencies] in
            dependencies.notifyAsync(key: .showInterfoldAnnouncementModal)
        }
        
        return true
    }
    
    /// Makes the Interfold announcement due again after `scheduleInterfoldAnnouncementIfDue` scheduled it but it could not be
    /// presented, because it is recorded as shown when it is scheduled
    public func interfoldAnnouncementWasNotPresented() {
        dependencies[defaults: .standard].removeObject(forKey: .hasShownInterfoldAnnouncement, using: dependencies)
        dependencies[defaults: .standard].removeObject(forKey: .interfoldAnnouncementShownTimestamp, using: dependencies)
    }
    
    @MainActor public func openDonationsUrlModal(superPresenter: UIViewController? = nil) -> ConfirmationModal? {
        guard let url: URL = URL(string: Constants.urls.donations) else { return nil }
        
        return ConfirmationModal(
            info: .openUrl(
                url,
                hasCloseButton: true,
                dismissType: .single,
                onConfirm: { [dependencies] modal in
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                    (superPresenter ?? modal).dismiss(animated: true)
                    
                    /// Increment the open counter
                    dependencies[defaults: .standard, key: .donationsUrlOpenCount] += 1
                },
                onCancel: { [dependencies] modal in
                    UIPasteboard.general.string = url.absoluteString
                    (superPresenter ?? modal).dismiss(animated: true)
                    
                    /// Increment the copy counter
                    dependencies[defaults: .standard, key: .donationsUrlCopyCount] += 1
                }
            )
        )
    }
    
    /// Presents the CTA modal over `presenter`
    ///
    /// `afterClosed` is called once the modal has been closed from its own controls. It is not called if something else
    /// dismisses the modal
    @MainActor public func presentDonationsCTAModal(in presenter: UIViewController, afterClosed: (() -> Void)? = nil) {
        let sessionProModal: ModalHostingViewController = ModalHostingViewController(
            modal: DonationCTAModal(
                variant: DonationsManager.modalVariant,
                dataManager: dependencies[singleton: .imageDataManager],
                dismissType: .single,
                donatePressed: { [weak self, weak presenter, dependencies] in
                    switch DonationsManager.modalVariant {
                        case .powerfulForces:
                            guard let modal: ConfirmationModal = self?.openDonationsUrlModal(superPresenter: presenter) else {
                                return
                            }
                            
                            presenter?.presentedViewController?.present(modal, animated: true)
                            
                        case .interfoldAnnouncement: break
                            
                        case .appeal, .ongoingAppeal:
                            guard let url: URL = URL(string: Constants.urls.donations) else { return }
                            
                            /// Intentionally skip the open url modal
                            UIApplication.shared.open(url, options: [:], completionHandler: nil)
                            
                            /// Increment the open counter
                            dependencies[defaults: .standard, key: .donationsUrlOpenCount] += 1
                    }
                },
                skipPressed: afterClosed
            )
        )
        
        presenter.present(sessionProModal, animated: true)
        
        /// Increment the appearance counter and set the last appearance timestamp
        dependencies[defaults: .standard, key: .donationsCTAModalAppearanceCount] += 1
        dependencies[defaults: .standard, key: .donationsCTAModalLastAppearanceTimestamp] = dependencies.dateNow.timeIntervalSince1970
    }
    
    /// Presents the Interfold announcement over `presenter`
    ///
    /// `afterClosed` is called once the announcement has been closed from its own controls and, if "Read More" was pressed,
    /// once the open url confirmation that follows it has closed too. It is not called if something else dismisses the
    /// announcement
    @MainActor public func presentInterfoldAnnouncementModal(in presenter: UIViewController, afterClosed: (() -> Void)? = nil) {
        var readMorePressed: Bool = false
        
        presenter.present(
            ModalHostingViewController(
                modal: DonationCTAModal(
                    variant: .interfoldAnnouncement,
                    dataManager: dependencies[singleton: .imageDataManager],
                    dismissType: .single,
                    donatePressed: { readMorePressed = true },
                    /// The open url confirmation is presented from `presenter` once the announcement has been dismissed, because
                    /// the announcement dismisses itself, and anything presented over it, straight after `donatePressed` is called
                    skipPressed: { [weak presenter] in
                        guard
                            readMorePressed,
                            let presenter: UIViewController = presenter,
                            let url: URL = URL(string: DonationsManager.interfoldAnnouncementUrl)
                        else {
                            afterClosed?()
                            return
                        }
                        
                        presenter.present(
                            ConfirmationModal(
                                info: ConfirmationModal.Info.openUrl(
                                    url,
                                    hasCloseButton: true,
                                    onConfirm: { modal in
                                        UIApplication.shared.open(url, options: [:], completionHandler: nil)
                                        modal.dismiss(animated: true)
                                    },
                                    onCancel: { modal in
                                        UIPasteboard.general.string = url.absoluteString
                                        modal.dismiss(animated: true)
                                    }
                                ).with(afterClosed: afterClosed)
                            ),
                            animated: true
                        )
                    }
                )
            ),
            animated: true
        )
    }
    
    /// Returns whether the Interfold announcement should be shown on this appearance of the conversation list
    ///
    /// The announcement is shown at most once, only once the app has been installed for longer than
    /// `interfoldAnnouncementMinimumInstallAge`, and only before `interfoldAnnouncementEndDate`
    static func shouldShowInterfoldAnnouncement(
        now: Date,
        appInstallationDate: Date,
        hasShown: Bool
    ) -> Bool {
        guard !hasShown else { return false }
        guard now < interfoldAnnouncementEndDate else { return false }
        
        return (now.timeIntervalSince(appInstallationDate) > interfoldAnnouncementMinimumInstallAge)
    }
    
    public func cachedState() -> [String: Any] {
        return [
            UserDefaults.BoolKey.hasShownInterfoldAnnouncement.rawValue: dependencies[defaults: .standard, key: .hasShownInterfoldAnnouncement],
            UserDefaults.DoubleKey.interfoldAnnouncementShownTimestamp.rawValue: dependencies[defaults: .standard, key: .interfoldAnnouncementShownTimestamp],
            UserDefaults.DoubleKey.donationsCTAModalLastAppearanceTimestamp.rawValue: dependencies[defaults: .standard, key: .donationsCTAModalLastAppearanceTimestamp],
            UserDefaults.IntKey.donationsUrlOpenCount.rawValue: dependencies[defaults: .standard, key: .donationsUrlOpenCount],
            UserDefaults.IntKey.donationsUrlCopyCount.rawValue: dependencies[defaults: .standard, key: .donationsUrlCopyCount],
            UserDefaults.IntKey.donationsCTAModalAppearanceCount.rawValue: dependencies[defaults: .standard, key: .donationsCTAModalAppearanceCount]
        ]
    }
    
    public func restoreState(_ state: [String: Any]) {
        if let value: Bool = state[UserDefaults.BoolKey.hasShownInterfoldAnnouncement.rawValue] as? Bool {
            dependencies[defaults: .standard, key: .hasShownInterfoldAnnouncement] = value
        }
        
        if let value: Double = state[UserDefaults.DoubleKey.interfoldAnnouncementShownTimestamp.rawValue] as? Double {
            dependencies[defaults: .standard, key: .interfoldAnnouncementShownTimestamp] = value
        }
        
        if let value: Double = state[UserDefaults.DoubleKey.donationsCTAModalLastAppearanceTimestamp.rawValue] as? Double {
            dependencies[defaults: .standard, key: .donationsCTAModalLastAppearanceTimestamp] = value
        }
        
        if let value: Int = state[UserDefaults.IntKey.donationsUrlOpenCount.rawValue] as? Int {
            dependencies[defaults: .standard, key: .donationsUrlOpenCount] = value
        }
        
        if let value: Int = state[UserDefaults.IntKey.donationsUrlCopyCount.rawValue] as? Int {
            dependencies[defaults: .standard, key: .donationsUrlCopyCount] = value
        }
        
        if let value: Int = state[UserDefaults.IntKey.donationsCTAModalAppearanceCount.rawValue] as? Int {
            dependencies[defaults: .standard, key: .donationsCTAModalAppearanceCount] = value
        }
    }
}

// MARK: - UserDefaults

// stringlint:disable_contents
public extension UserDefaults.BoolKey {
    static let hasShownInterfoldAnnouncement: UserDefaults.BoolKey = "hasShownInterfoldAnnouncement"
}

// stringlint:disable_contents
public extension UserDefaults.DoubleKey {
    static let interfoldAnnouncementShownTimestamp: UserDefaults.DoubleKey = "interfoldAnnouncementShownTimestamp"
    static let donationsCTAModalLastAppearanceTimestamp: UserDefaults.DoubleKey = "donationsCTAModalLastAppearanceTimestamp"
    static let donationsCTAModalLastResetTimestamp: UserDefaults.DoubleKey = "donationsCTAModalLastResetTimestamp"
}

// stringlint:disable_contents
public extension UserDefaults.IntKey {
    static let donationsUrlOpenCount: UserDefaults.IntKey = "donationsUrlOpenCount"
    static let donationsUrlCopyCount: UserDefaults.IntKey = "donationsUrlCopyCount"
    static let donationsCTAModalAppearanceCount: UserDefaults.IntKey = "donationsCTAModalAppearanceCount"
}

// MARK: - ObservableKey

// stringlint:disable_contents
public extension ObservableKey {
    static let showDonationsCTAModal: ObservableKey = ObservableKey("showDonationsCTAModal", .showDonationsCTAModal)
    static let showInterfoldAnnouncementModal: ObservableKey = ObservableKey("showInterfoldAnnouncementModal", .showInterfoldAnnouncementModal)
}

// stringlint:disable_contents
public extension GenericObservableKey {
    static let showDonationsCTAModal: GenericObservableKey = "showDonationsCTAModal"
    static let showInterfoldAnnouncementModal: GenericObservableKey = "showInterfoldAnnouncementModal"
}
