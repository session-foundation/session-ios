// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import GRDB
import TestUtilities

import Quick
import Nimble

@testable import SessionUtilitiesKit

class StorageSpec: AsyncSpec {
    override class func spec() {
        // MARK: Configuration

        @TestState var dependencies: TestDependencies! = TestDependencies()
        @TestState var mockFileManager: MockFileManager! = .create(using: dependencies)
        @TestState var mockKeychain: MockKeychain! = .create(using: dependencies)

        beforeEach {
            dependencies.set(singleton: .fileManager, to: mockFileManager)
            dependencies.set(singleton: .keychain, to: mockKeychain)
            try await mockFileManager.defaultInitialSetup()
            try await mockKeychain
                .when { try $0.migrateLegacyKeyIfNeeded(legacyKey: .any, legacyService: .any, toKey: .dbCipherKeySpec) }
                .thenReturn(())
        }

        // MARK: - Storage
        describe("Storage") {
            // MARK: -- when a database exists but its encryption key does not
            context("when a database exists but its encryption key does not") {
                beforeEach {
                    try await mockFileManager.when { $0.fileExists(atPath: .any) }.thenReturn(true)
                    try await mockKeychain
                        .when { try $0.data(forKey: .dbCipherKeySpec) }
                        .thenThrow(
                            KeychainStorageError.failure(
                                code: errSecItemNotFound,
                                logCategory: .keychain,
                                description: "not found"
                            )
                        )
                }

                // MARK: ---- fails with databaseKeyMissingWithActiveDatabase
                it("fails with databaseKeyMissingWithActiveDatabase") {
                    let storage: Storage = Storage.create(using: dependencies)

                    await expect { try await storage.perform(migrations: []) }
                        .to(throwError { error in
                            switch error {
                                case StorageError.databaseKeyMissingWithActiveDatabase: break
                                default: fail("Expected databaseKeyMissingWithActiveDatabase, got \(error)")
                            }
                        })
                }

                // MARK: ---- does not generate a replacement key
                ///
                /// Generating one cannot open the existing database and destroys the evidence, after which a lost
                /// key is indistinguishable from a corrupt database
                it("does not generate a replacement key") {
                    let storage: Storage = Storage.create(using: dependencies)
                    _ = try? await storage.perform(migrations: [])

                    await mockKeychain
                        .verify {
                            try $0.getOrGenerateEncryptionKey(
                                forKey: .dbCipherKeySpec,
                                length: .any,
                                cat: .any,
                                legacyKey: .any,
                                legacyService: .any
                            )
                        }
                        .wasNotCalled()
                }
            }

            // MARK: -- when the key exists but is the wrong length
            ///
            /// A key of the wrong length cannot open the database, so it is as unusable as an absent one. Without this
            /// the read succeeds, the guard does not fire, and `getOrGenerateEncryptionKey` replaces the key and
            /// overwrites the evidence - the exact behaviour the guard exists to prevent
            context("when the key exists but is the wrong length") {
                beforeEach {
                    try await mockFileManager.when { $0.fileExists(atPath: .any) }.thenReturn(true)
                    try await mockKeychain
                        .when { try $0.data(forKey: .dbCipherKeySpec) }
                        .thenReturn(Data([1, 2, 3]))
                }

                // MARK: ---- fails with databaseKeyMissingWithActiveDatabase
                it("fails with databaseKeyMissingWithActiveDatabase") {
                    let storage: Storage = Storage.create(using: dependencies)

                    await expect { try await storage.perform(migrations: []) }
                        .to(throwError { error in
                            switch error {
                                case StorageError.databaseKeyMissingWithActiveDatabase: break
                                default: fail("Expected databaseKeyMissingWithActiveDatabase, got \(error)")
                            }
                        })
                }

                // MARK: ---- does not generate a replacement key
                it("does not generate a replacement key") {
                    let storage: Storage = Storage.create(using: dependencies)
                    _ = try? await storage.perform(migrations: [])

                    await mockKeychain
                        .verify {
                            try $0.getOrGenerateEncryptionKey(
                                forKey: .dbCipherKeySpec,
                                length: .any,
                                cat: .any,
                                legacyKey: .any,
                                legacyService: .any
                            )
                        }
                        .wasNotCalled()
                }
            }

            // MARK: -- when the keychain is inaccessible rather than empty
            ///
            /// The keychain cannot be read before the device's first unlock, and the app can be launched in the
            /// background. Treating that as a lost key would offer to destroy the data of a user whose key is fine
            context("when the keychain is inaccessible rather than empty") {
                beforeEach {
                    try await mockFileManager.when { $0.fileExists(atPath: .any) }.thenReturn(true)
                    try await mockKeychain
                        .when { try $0.data(forKey: .dbCipherKeySpec) }
                        .thenThrow(
                            KeychainStorageError.failure(
                                code: errSecInteractionNotAllowed,
                                logCategory: .keychain,
                                description: "locked"
                            )
                        )
                    try await mockKeychain
                        .when {
                            try $0.getOrGenerateEncryptionKey(
                                forKey: .dbCipherKeySpec,
                                length: .any,
                                cat: .any,
                                legacyKey: .any,
                                legacyService: .any
                            )
                        }
                        .thenThrow(KeychainStorageError.keySpecInaccessible)
                }

                // MARK: ---- does not report the key as missing
                it("does not report the key as missing") {
                    let storage: Storage = Storage.create(using: dependencies)

                    await expect { try await storage.perform(migrations: []) }
                        .to(throwError { error in
                            switch error {
                                case StorageError.databaseKeyMissingWithActiveDatabase:
                                    fail("An inaccessible keychain must not be reported as a missing key")

                                default: break
                            }
                        })
                }
            }

            // MARK: -- when there is no database
            context("when there is no database") {
                beforeEach {
                    try await mockFileManager.when { $0.fileExists(atPath: .any) }.thenReturn(false)
                    try await mockKeychain
                        .when { try $0.data(forKey: .dbCipherKeySpec) }
                        .thenThrow(
                            KeychainStorageError.failure(
                                code: errSecItemNotFound,
                                logCategory: .keychain,
                                description: "not found"
                            )
                        )
                    try await mockKeychain
                        .when {
                            try $0.getOrGenerateEncryptionKey(
                                forKey: .dbCipherKeySpec,
                                length: .any,
                                cat: .any,
                                legacyKey: .any,
                                legacyService: .any
                            )
                        }
                        .thenThrow(KeychainStorageError.keySpecCreationFailed)
                }

                // MARK: ---- does not report the key as missing
                ///
                /// An absent key with no database is an ordinary fresh install, not a lost key
                it("does not report the key as missing") {
                    let storage: Storage = Storage.create(using: dependencies)

                    await expect { try await storage.perform(migrations: []) }
                        .to(throwError { error in
                            switch error {
                                case StorageError.databaseKeyMissingWithActiveDatabase:
                                    fail("A fresh install must not be reported as a missing key")

                                default: break
                            }
                        })
                }
            }

            // MARK: -- when migrating
            context("when migrating") {
                @TestState var storage: Storage!

                beforeEach {
                    storage = try Storage.createForTesting(using: dependencies)
                    _ = await storage.state.first(where: { $0 == .pendingMigrations })
                }

                // MARK: ---- refuses to migrate while suspended
                ///
                /// Migrating would write to the database in the background, and moving out of `suspended` would leave nothing
                /// to resume it, so a startup waiting for the resume would never finish
                it("refuses to migrate while suspended") {
                    await storage.suspendDatabaseAccess()

                    await expect { try await storage.perform(migrations: [StorageSpecMigration.self]) }
                        .to(throwError { error in
                            switch error {
                                case StorageError.databaseSuspended: break
                                default: fail("Expected databaseSuspended, got \(error)")
                            }
                        })
                    await expect { await storage.state.first() }.to(equal(.suspended))
                }

                // MARK: ---- migrates once resumed
                it("migrates once resumed") {
                    await storage.suspendDatabaseAccess()
                    _ = try? await storage.perform(migrations: [StorageSpecMigration.self])
                    await storage.resumeDatabaseAccess()

                    await expect { await storage.state.first() }.to(equal(.pendingMigrations))
                    try await storage.perform(migrations: [StorageSpecMigration.self])
                    await expect { await storage.state.first() }.to(equal(.readyForUse))
                }

                // MARK: ---- marks a migration which aborts as failed rather than suspended
                ///
                /// Nothing resumes a database which wasn't suspended by `suspendDatabaseAccess`, so reporting this as a
                /// suspension would leave startup waiting forever
                it("marks a migration which aborts as failed rather than suspended") {
                    await expect { try await storage.perform(migrations: [StorageSpecAbortingMigration.self]) }
                        .to(throwError())
                    await expect { await storage.state.first() }.to(equal(.migrationsFailed))
                }

                // MARK: ---- resumes ready for use when a migration finishes while suspended
                ///
                /// A migration between statements can't be interrupted, so it can finish after the suspension; resuming into
                /// `pendingMigrations` would then leave everything waiting for `readyForUse` (like the `JobRunner`) waiting forever
                it("resumes ready for use when a migration finishes while suspended") {
                    let migrating: Task<Void, Error> = Task {
                        try await storage.perform(migrations: [StorageSpecBlockingMigration.self])
                    }
                    await Task.detached { StorageSpecBlockingMigration.started.wait() }.value
                    let suspending: Task<Void, Never> = Task { await storage.suspendDatabaseAccess() }
                    _ = await storage.state.first(where: { $0 == .suspended })
                    StorageSpecBlockingMigration.finish.signal()
                    try await migrating.value
                    await suspending.value
                    await storage.resumeDatabaseAccess()

                    await expect { await storage.state.first() }.to(equal(.readyForUse))
                }
            }
            
            // MARK: -- when suspended with a write in progress
            ///
            /// These use a file-backed `DatabasePool` observing GRDB's suspension notifications (as the app's database does), and a
            /// second connection to see whether the SQLite write lock is held
            context("when suspended with a write in progress") {
                @TestState var directory: URL! = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("StorageSpec-\(UUID().uuidString)")
                @TestState var pool: DatabasePool!
                @TestState var storage: Storage!
                @TestState var probe: DatabaseQueue!
                
                beforeEach {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let path: String = directory.appendingPathComponent("db.sqlite").path
                    var config: Configuration = Configuration()
                    config.observesSuspensionNotifications = true
                    pool = try DatabasePool(path: path, configuration: config)
                    try await pool.write { db in try db.execute(sql: "CREATE TABLE storageSpecRows (value TEXT)") }
                    
                    storage = Storage.createForTesting(writer: pool, using: dependencies)
                    try await storage.perform(migrations: [])
                    
                    var probeConfig: Configuration = Configuration()
                    probeConfig.busyMode = .immediateError
                    probe = try DatabaseQueue(path: path, configuration: probeConfig)
                }
                
                afterEach {
                    NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
                    try? FileManager.default.removeItem(at: directory)
                }
                
                // MARK: ---- releases the write lock without waiting for the write to finish
                it("releases the write lock without waiting for the write to finish") {
                    let write: StorageSpecLongWrite = StorageSpecLongWrite(storage: storage, inSavepoint: false)
                    await write.waitUntilStarted()
                    expect(StorageSpecLock.isFree(probe)).to(beFalse())
                    
                    storage.suspendImmediately(waitingUpTo: 0)
                    
                    await expect(StorageSpecLock.isFree(probe)).toEventually(beTrue(), timeout: .milliseconds(250))
                    await write.finish()
                }
                
                // MARK: ---- rolls the write back and works normally once resumed
                ///
                /// A transaction GRDB believed was still open at the end of the write would trip its
                /// `preconditionNoUnsafeTransactionLeft` and crash the test run
                it("rolls the write back and works normally once resumed") {
                    let write: StorageSpecLongWrite = StorageSpecLongWrite(storage: storage, inSavepoint: false)
                    await write.waitUntilStarted()
                    storage.suspendImmediately(waitingUpTo: 0)
                    await write.finish()
                    
                    await storage.resumeDatabaseAccess()
                    try await storage.write { db in try db.execute(sql: "INSERT INTO storageSpecRows (value) VALUES ('after')") }
                    
                    let values: [String] = try await storage.read { db in
                        try String.fetchAll(db, sql: "SELECT value FROM storageSpecRows")
                    }
                    expect(values).to(equal(["after"]))
                }
                
                // MARK: ---- rolls back a write nested in a savepoint
                it("rolls back a write nested in a savepoint") {
                    let write: StorageSpecLongWrite = StorageSpecLongWrite(storage: storage, inSavepoint: true)
                    await write.waitUntilStarted()
                    storage.suspendImmediately(waitingUpTo: 0)
                    
                    await expect(StorageSpecLock.isFree(probe)).toEventually(beTrue(), timeout: .milliseconds(250))
                    await write.finish()
                    await storage.resumeDatabaseAccess()
                    try await storage.write { db in try db.execute(sql: "INSERT INTO storageSpecRows (value) VALUES ('after')") }
                    
                    let count: Int? = try await storage.read { db in
                        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM storageSpecRows")
                    }
                    expect(count).to(equal(1))
                }
                
                // MARK: ---- waits for a write busy with other work to release the write lock
                ///
                /// Callers give their background time back as soon as the suspension returns, and a write busy outside SQLite keeps the
                /// lock until its next statement or its commit
                it("waits for a write busy with other work to release the write lock") {
                    let started: DispatchSemaphore = DispatchSemaphore(value: 0)
                    let write: Task<Void, Error> = Task {
                        try await storage.write { db in
                            try db.execute(sql: "INSERT INTO storageSpecRows (value) VALUES ('first')")
                            started.signal()
                            
                            /// Work which doesn't touch the database, eg. decrypting a poll batch
                            usleep(500_000)
                        }
                    }
                    await Task.detached { started.wait() }.value
                    
                    let start: Date = Date()
                    await storage.suspendDatabaseAccess()
                    
                    expect(StorageSpecLock.isFree(probe)).to(beTrue())
                    expect(Date().timeIntervalSince(start)).to(beLessThan(1.5))
                    _ = try? await write.value
                }
                
                // MARK: ---- stops waiting for a write which outlasts the limit
                it("stops waiting for a write which outlasts the limit") {
                    let write: StorageSpecLongWrite = StorageSpecLongWrite(storage: storage, inSavepoint: false)
                    await write.waitUntilStarted()
                    
                    let start: Date = Date()
                    await storage.suspendDatabaseAccess(waitingForWritesUpTo: 0.3)
                    
                    expect(Date().timeIntervalSince(start)).to(beGreaterThan(0.25))
                    expect(Date().timeIntervalSince(start)).to(beLessThan(1))
                    await write.finish()
                }
                
                // MARK: ---- can be resumed straight after an immediate suspension
                ///
                /// The state change of `suspendImmediately` lands asynchronously, so a resume arriving first must not be lost
                it("can be resumed straight after an immediate suspension") {
                    storage.suspendImmediately(waitingUpTo: 0)
                    await storage.resumeDatabaseAccess()
                    
                    await expect { await storage.state.first() }.to(equal(.readyForUse))
                    try await storage.write { db in try db.execute(sql: "INSERT INTO storageSpecRows (value) VALUES ('after')") }
                    
                    let count: Int? = try await storage.read { db in
                        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM storageSpecRows")
                    }
                    expect(count).to(equal(1))
                }
                
                // MARK: ---- is not marked as failed when an immediate suspension interrupts a migration
                ///
                /// `suspendImmediately` suspends SQLite access before the state changes, so a migration failing from it must still end
                /// up suspended (and resumable) rather than `migrationsFailed`, which nothing would ever resume
                it("is not marked as failed when an immediate suspension interrupts a migration") {
                    var config: Configuration = Configuration()
                    config.observesSuspensionNotifications = true
                    let pool: DatabasePool = try DatabasePool(
                        path: directory.appendingPathComponent("migrating.sqlite").path,
                        configuration: config
                    )
                    let migratingStorage: Storage = Storage.createForTesting(writer: pool, using: dependencies)
                    let migrating: Task<Void, Error> = Task {
                        try await migratingStorage.perform(migrations: [StorageSpecInterruptedMigration.self])
                    }
                    await Task.detached { StorageSpecInterruptedMigration.started.wait() }.value
                    
                    migratingStorage.suspendImmediately(waitingUpTo: 0)
                    StorageSpecInterruptedMigration.finish.signal()
                    _ = try? await migrating.value
                    
                    /// `AppDelegate.handleFailedEnvironmentSetup` reads `syncState` as soon as the migration throws, and would show
                    /// the startup error for anything but `.suspended`
                    expect(migratingStorage.syncState.state).to(equal(.suspended))
                    await expect { await migratingStorage.state.first() }.to(equal(.suspended))
                    await migratingStorage.resumeDatabaseAccess()
                    await expect { await migratingStorage.state.first() }.to(equal(.pendingMigrations))
                }
                
                // MARK: ---- releases the write lock at the next statement of a write which pauses between statements
                ///
                /// A cancelled database access throws `CancellationError` from every later statement instead of performing GRDB's
                /// suspension rollback, so cancelling a write which is busy with other work would leave it holding the lock until it returned
                it("releases the write lock at the next statement of a write which pauses between statements") {
                    let write: StorageSpecLongWrite = StorageSpecLongWrite(storage: storage, inSavepoint: false, pauseAfterStart: 0.5)
                    await write.waitUntilStarted()
                    await storage.suspendDatabaseAccess(waitingForWritesUpTo: 0)
                    
                    await expect(StorageSpecLock.isFree(probe)).toEventually(beTrue(), timeout: .seconds(1))
                    await write.finish()
                }
                
                // MARK: ---- only waits once when several expiring tasks suspend together
                it("only waits once when several expiring tasks suspend together") {
                    let write: StorageSpecLongWrite = StorageSpecLongWrite(storage: storage, inSavepoint: false)
                    await write.waitUntilStarted()
                    storage.suspendImmediately(waitingUpTo: 0.3)
                    
                    let start: Date = Date()
                    storage.suspendImmediately(waitingUpTo: 0.3)
                    
                    expect(Date().timeIntervalSince(start)).to(beLessThan(0.1))
                    await write.finish()
                }
                
                // MARK: ---- releases the write lock when the caller of a suspended write is cancelled
                ///
                /// An expiring background task suspends the database and then cancels its work, and a cancelled write throws
                /// `CancellationError` instead of being rolled back, so the cancellation must not reach a write while suspended
                it("releases the write lock when the caller of a suspended write is cancelled") {
                    let write: StorageSpecLongWrite = StorageSpecLongWrite(storage: storage, inSavepoint: false, pauseAfterStart: 0.5)
                    await write.waitUntilStarted()
                    storage.suspendImmediately(waitingUpTo: 0)
                    write.cancel()
                    
                    await expect(StorageSpecLock.isFree(probe)).toEventually(beTrue(), timeout: .seconds(1))
                    await write.finish()
                }
                
                // MARK: ---- counts a write as running until its commit has finished
                ///
                /// The transaction keeps the write lock through the COMMIT GRDB runs after the write's closure returns
                it("counts a write as running until its commit has finished") {
                    let commit: StorageSpecSlowCommit = StorageSpecSlowCommit()
                    pool.add(transactionObserver: commit, extent: .observerLifetime)
                    let write: Task<Void, Error> = Task {
                        try await storage.write { db in
                            try db.execute(sql: "INSERT INTO storageSpecRows (value) VALUES ('first')")
                        }
                    }
                    await commit.waitUntilCommitting()
                    
                    let start: Date = Date()
                    storage.suspendImmediately(waitingUpTo: 0.3)
                    let waited: TimeInterval = Date().timeIntervalSince(start)
                    commit.finish()
                    
                    expect(waited).to(beGreaterThan(0.25))
                    _ = try? await write.value
                }
                
                // MARK: ---- still waits for running writes when the database was already suspended
                ///
                /// Backgrounding usually suspends the database before any background task expires, and the expiry is the last chance
                /// for a running write to reach its next statement (and be rolled back) before the app is suspended
                it("still waits for running writes when the database was already suspended") {
                    let write: StorageSpecLongWrite = StorageSpecLongWrite(storage: storage, inSavepoint: false)
                    await write.waitUntilStarted()
                    await storage.suspendDatabaseAccess(waitingForWritesUpTo: 0)
                    
                    let start: Date = Date()
                    storage.suspendImmediately(waitingUpTo: 0.3)
                    
                    expect(Date().timeIntervalSince(start)).to(beGreaterThan(0.25))
                    await write.finish()
                }
            }
        }
    }
}

// MARK: - StorageSpecInterruptedMigration

private enum StorageSpecInterruptedMigration: Migration {
    static let identifier: String = "StorageSpecInterruptedMigration"
    static let minExpectedRunDuration: TimeInterval = 0
    static let createdTables: [(TableRecord & FetchableRecord).Type] = []
    static let started: DispatchSemaphore = DispatchSemaphore(value: 0)
    static let finish: DispatchSemaphore = DispatchSemaphore(value: 0)

    static func migrate(_ db: ObservingDatabase, using dependencies: Dependencies) throws {
        started.signal()
        finish.wait()
        try db.execute(sql: "CREATE TABLE storageSpecInterruptedTable (id INTEGER PRIMARY KEY)")
    }
}

// MARK: - StorageSpecLock

private enum StorageSpecLock {
    /// `BEGIN IMMEDIATE` with no busy timeout fails while another connection holds the write lock
    static func isFree(_ probe: DatabaseQueue) -> Bool {
        do {
            try probe.writeWithoutTransaction { db in
                try db.execute(sql: "BEGIN IMMEDIATE")
                try db.execute(sql: "ROLLBACK")
            }
            return true
        }
        catch { return false }
    }
}

// MARK: - StorageSpecSlowCommit

/// Holds up the next commit in `databaseWillCommit`, which GRDB calls after the write's closure has returned and before the COMMIT,
/// with the write lock still held
private final class StorageSpecSlowCommit: TransactionObserver, @unchecked Sendable {
    private let committing: DispatchSemaphore = DispatchSemaphore(value: 0)
    private let finished: DispatchSemaphore = DispatchSemaphore(value: 0)
    
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) {}
    func databaseDidCommit(_ db: Database) {}
    func databaseDidRollback(_ db: Database) {}
    
    func databaseWillCommit() throws {
        committing.signal()
        finished.wait()
    }
    
    func waitUntilCommitting() async {
        await Task.detached { [committing] in committing.wait() }.value
    }
    
    func finish() {
        finished.signal()
    }
}

// MARK: - StorageSpecLongWrite

/// A write which takes the lock and then keeps going for about two seconds, swallowing every statement error the way a caller
/// processing a batch item by item might, so only GRDB's suspension can release the lock early
private final class StorageSpecLongWrite: @unchecked Sendable {
    private let started: DispatchSemaphore = DispatchSemaphore(value: 0)
    private var task: Task<Void, Never>?
    
    init(storage: Storage, inSavepoint: Bool, pauseAfterStart: TimeInterval = 0) {
        task = Task { [started] in
            _ = try? await storage.write { db in
                let insertRows: () throws -> Void = {
                    try db.execute(sql: "INSERT INTO storageSpecRows (value) VALUES ('first')")
                    started.signal()
                    
                    /// Work which doesn't touch the database, eg. decrypting the next message
                    if pauseAfterStart > 0 { usleep(UInt32(pauseAfterStart * 1_000_000)) }
                    
                    for _ in 0..<400 {
                        try? db.execute(sql: "INSERT INTO storageSpecRows (value) VALUES ('more')")
                        usleep(5_000)
                    }
                }
                
                switch inSavepoint {
                    case true: try db.inSavepoint { try insertRows(); return .commit }
                    case false: try insertRows()
                }
            }
        }
    }
    
    func waitUntilStarted() async {
        await Task.detached { [started] in started.wait() }.value
    }
    
    func finish() async {
        await task?.value
    }
    
    func cancel() {
        task?.cancel()
    }
}

// MARK: - Test Types

private enum StorageSpecMigration: Migration {
    static let identifier: String = "StorageSpecMigration"
    static let minExpectedRunDuration: TimeInterval = 0
    static let createdTables: [(TableRecord & FetchableRecord).Type] = []

    static func migrate(_ db: ObservingDatabase, using dependencies: Dependencies) throws {
        try db.execute(sql: "CREATE TABLE storageSpecTable (id INTEGER PRIMARY KEY)")
    }
}

private enum StorageSpecAbortingMigration: Migration {
    static let identifier: String = "StorageSpecAbortingMigration"
    static let minExpectedRunDuration: TimeInterval = 0
    static let createdTables: [(TableRecord & FetchableRecord).Type] = []

    static func migrate(_ db: ObservingDatabase, using dependencies: Dependencies) throws {
        throw DatabaseError(resultCode: .SQLITE_ABORT)
    }
}

private enum StorageSpecBlockingMigration: Migration {
    static let identifier: String = "StorageSpecBlockingMigration"
    static let minExpectedRunDuration: TimeInterval = 0
    static let createdTables: [(TableRecord & FetchableRecord).Type] = []
    static let started: DispatchSemaphore = DispatchSemaphore(value: 0)
    static let finish: DispatchSemaphore = DispatchSemaphore(value: 0)

    static func migrate(_ db: ObservingDatabase, using dependencies: Dependencies) throws {
        started.signal()
        finish.wait()
        try db.execute(sql: "CREATE TABLE storageSpecBlockingTable (id INTEGER PRIMARY KEY)")
    }
}
