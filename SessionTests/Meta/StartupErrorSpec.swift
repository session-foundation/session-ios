// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import GRDB
import SessionUtilitiesKit

import Quick
import Nimble

@testable import Session

class StartupErrorSpec: QuickSpec {
    override class func spec() {
        // MARK: - a StartupError
        describe("a StartupError") {
            // MARK: -- for a database too old to migrate
            context("for a database too old to migrate") {
                // MARK: ---- tells the user to update
                it("tells the user to update") {
                    expect(StartupError.databaseError(StorageError.migrationNoLongerSupported).message)
                        .to(equal("databaseErrorUpdate".localized()))
                }
            }

            // MARK: -- for any other database error
            context("for any other database error") {
                // MARK: ---- tells the user to restart
                it("tells the user to restart") {
                    let errors: [(name: String, error: Error)] = [
                        ("databaseSuspended", StorageError.databaseSuspended),
                        ("startupFailed", StorageError.startupFailed),
                        ("databaseKeyMissingWithActiveDatabase", StorageError.databaseKeyMissingWithActiveDatabase),
                        ("SQLITE_LOCKED", DatabaseError(resultCode: .SQLITE_LOCKED)),
                        ("CancellationError", CancellationError())
                    ]

                    errors.forEach { name, error in
                        expect(StartupError.databaseError(error).message)
                            .to(equal("shareExtensionDatabaseError".localized()), description: name)
                    }
                }
            }

            // MARK: -- for an unresolved onboarding state
            context("for an unresolved onboarding state") {
                // MARK: ---- tells the user to restart
                it("tells the user to restart") {
                    expect(StartupError.unresolvedOnboardingState.message)
                        .to(equal("shareExtensionDatabaseError".localized()))
                }
            }

            // MARK: -- for a startup timeout
            context("for a startup timeout") {
                // MARK: ---- tells the user it is taking a long time
                it("tells the user it is taking a long time") {
                    expect(StartupError.startupTimeout.message).to(equal("databaseErrorTimeout".localized()))
                }
            }
        }
        
        // MARK: - a StartupFailureRecovery
        describe("a StartupFailureRecovery") {
            let databaseErrors: [(name: String, error: Error)] = [
                ("startupFailed", StorageError.startupFailed),
                ("databaseSuspended", StorageError.databaseSuspended),
                ("invalidData", StorageError.invalidData),
                ("databaseKeyMissingWithActiveDatabase", StorageError.databaseKeyMissingWithActiveDatabase),
                ("SQLITE_LOCKED", DatabaseError(resultCode: .SQLITE_LOCKED))
            ]
            
            // MARK: -- when the database is suspended
            context("when the database is suspended") {
                // MARK: ---- retries once the database is resumed, whatever the error
                it("retries once the database is resumed, whatever the error") {
                    (databaseErrors + [("CancellationError", CancellationError())]).forEach { name, error in
                        expect(StartupFailureRecovery(error: error, databaseState: .suspended))
                            .to(equal(.retryOnceDatabaseResumed), description: name)
                    }
                }
            }
            
            // MARK: -- when the setup was cancelled
            context("when the setup was cancelled") {
                // MARK: ---- retries with a foreground scene if the database is usable
                it("retries with a foreground scene if the database is usable") {
                    let states: [Storage.State] = [.pendingMigrations, .readyForUse]
                    
                    states.forEach { state in
                        expect(StartupFailureRecovery(error: CancellationError(), databaseState: state))
                            .to(equal(.retryWithForegroundScene), description: "\(state)")
                    }
                }
                
                // MARK: ---- shows the alert if the database is not usable
                it("shows the alert if the database is not usable") {
                    let states: [Storage.State] = [.notSetup, .noDatabaseConnection, .performingMigrations, .migrationsFailed]
                    
                    states.forEach { state in
                        expect(StartupFailureRecovery(error: CancellationError(), databaseState: state))
                            .to(equal(.showAlert), description: "\(state)")
                    }
                }
            }
            
            // MARK: -- when the setup failed for any other reason
            context("when the setup failed for any other reason") {
                // MARK: ---- shows the alert even if the database is usable
                it("shows the alert even if the database is usable") {
                    let states: [Storage.State] = [.pendingMigrations, .readyForUse, .migrationsFailed]
                    
                    states.forEach { state in
                        databaseErrors.forEach { name, error in
                            expect(StartupFailureRecovery(error: error, databaseState: state))
                                .to(equal(.showAlert), description: "\(name) in \(state)")
                        }
                    }
                }
            }
        }
    }
}
