// Copyright © 2024 Rangeproof Pty Ltd. All rights reserved.
//
// stringlint:disable

import Foundation
import GRDB
import SessionUIKit
import SessionUtilitiesKit

internal enum StartupError: Error, CustomStringConvertible {
    case databaseError(Error)
    case startupTimeout
    
    /// Startup finished without determining whether there is an account, so neither onboarding nor the home screen is safe to show
    case unresolvedOnboardingState
    
    public var description: String {
        switch self {
            case .databaseError(StorageError.startupFailed), .databaseError(DatabaseError.SQLITE_LOCKED), .databaseError(StorageError.databaseSuspended):
                return "Database startup failed"
            case .databaseError(StorageError.migrationNoLongerSupported): return "Unsupported version"
            case .databaseError(StorageError.databaseKeyMissingWithActiveDatabase): return "Database key missing"
            case .databaseError: return "Database error"
            case .startupTimeout: return "Startup timeout"
            case .unresolvedOnboardingState: return "Onboarding state unresolved"
        }
    }
    
    var message: String {
        switch self {
            case .databaseError(StorageError.migrationNoLongerSupported):
                return "databaseErrorUpdate"
                    .localized()

            /// A missing key could be the keychain failing to read rather than the key being gone, and a restart reads it again;
            /// if it really is gone the alert still offers Clear Device, whose confirmation covers the Recovery Password
            ///
            /// **This must not suggest reinstalling.** Deleting the app deletes the database and attachments with it, so a
            /// transient error which a restart would have fixed becomes a lost account for anyone without their Recovery
            /// Password
            case .databaseError, .unresolvedOnboardingState:
                return "shareExtensionDatabaseError"
                    .localized()
            
            case .startupTimeout:
                return "databaseErrorTimeout"
                    .localized()
        }
    }
}

// MARK: - StartupFailureRecovery

/// How startup carries on after the environment setup fails
///
/// A setup can fail without anything being wrong with the database: when the app runs out of background time part way through
/// startup the setup task is cancelled, and showing the startup alert for that would offer to clear an account which is fine
internal enum StartupFailureRecovery: Equatable {
    /// The failure isn't one startup can recover from by itself, so the startup alert is shown
    case showAlert
    
    /// The setup was cancelled while it waited for a suspended database, so its database part is run again once the database
    /// is resumed
    case retryOnceDatabaseResumed
    
    /// The setup was cancelled while the database was usable, so its database part is run again once a scene is in the foreground
    ///
    /// This happens when a launch in the background waits for a scene which doesn't connect until the app is foregrounded, long
    /// after the background time ran out. Waiting for a foreground scene means a setup cancelled in the background isn't run again
    /// until it can finish, rather than straight away with no background time left
    case retryWithForegroundScene
    
    init(error: Error, databaseState: Storage.State) {
        switch (databaseState, error) {
            case (.suspended, _): self = .retryOnceDatabaseResumed
            case (.pendingMigrations, is CancellationError), (.readyForUse, is CancellationError):
                self = .retryWithForegroundScene
            
            default: self = .showAlert
        }
    }
}
