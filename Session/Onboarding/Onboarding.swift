// Copyright © 2022 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import Combine
import GRDB
import UIKit
import SessionUIKit
import SessionUtilitiesKit
import SessionMessagingKit
import SessionNetworkingKit

// MARK: - Cache

public extension Singleton {
    static let onboarding: SingletonConfig<OnboardingManagerType> = Dependencies.create(
        identifier: "onboarding",
        createInstance: { dependencies, _ in Onboarding.Manager(flow: .none, using: dependencies) }
    )
}

// MARK: - Log.Category

public extension Log.Category {
    static let onboarding: Log.Category = .create("Onboarding", defaultLevel: .info)
}

// MARK: - Onboarding

public enum Onboarding {
    public enum State: CustomStringConvertible {
        case unknown
        case noUser
        case noUserInvalidKeyPair
        case noUserInvalidSeedGeneration
        case missingName
        case completed
        
        // stringlint:ignore_contents
        public var description: String {
            switch self {
                case .unknown: return "Unknown"
                case .noUser: return "No User"
                case .noUserInvalidKeyPair: return "No User Invalid Key Pair"
                case .noUserInvalidSeedGeneration: return "No User Invalid Seed Generation"
                case .missingName: return "Missing Name"
                case .completed: return "Completed"
            }
        }
    }
    
    public enum Flow: CaseIterable {
        case none
        case register
        case restore
        case devSettings
    }
    
    public enum RegistrationError: Swift.Error {
        /// Registration was asked to write an identity into a database which already contains user data
        ///
        /// Not recoverable by retrying: it means the "do I have an account?" decision was answered wrongly, and
        /// whatever it missed is still on disk
        case userDataAlreadyPresent

        /// Restore was asked to write an identity into a database which holds another account's data, or data whose account
        /// can't be identified
        ///
        /// Not recoverable by retrying with the same recovery password: completing it would leave that data behind the
        /// restored Session ID with no copy of the key it belongs to
        case otherAccountDataPresent
    }
    
    enum SeedSource {
        case qrCode
        case mnemonic
        
        var genericErrorMessage: String {
            switch self {
                case .qrCode: "qrNotRecoveryPassword".localized()
                case .mnemonic: "recoveryPasswordErrorMessageGeneric".localized()
            }
        }
    }
}

// MARK: - Onboarding + User data detection

extension Onboarding {
    /// Answers "is there data?" rather than "is there an account?" - threads and interactions count alongside the
    /// identity rows because the state this exists to catch is a database whose identity could not be read, where the
    /// rows can be absent while everything the user cares about is still there
    ///
    /// **Callers rely on this being `false` for a database which has run its migrations and has no registered
    /// user.** Anything which creates a thread or an interaction before registration completes breaks that, and the
    /// symptom is every new registration being refused rather than anything failing here
    static func databaseContainsUserData(_ db: ObservingDatabase) throws -> Bool {
        if try Identity.hasStoredIdentity(db) { return true }
        if try SessionThread.fetchCount(db) > 0 { return true }
        
        return (try Interaction.fetchCount(db) > 0)
    }

    /// Whether registering a new account would write over data which belongs to an existing one
    ///
    /// Data belongs to an account when something records that account - the identity rows, the copy of the key kept for the
    /// extensions or the user config dumps - or when it includes messages, which registering would leave behind a new Session
    /// ID. The caller passes `extensionMetadataSessionId` only when that copy holds a key
    ///
    /// Conversations without messages don't count. A device signed out on an older version can be left holding only an empty
    /// conversation, and refusing there would leave a user who has lost their recovery password with no way into the app
    static func databaseContainsAccountData(
        _ db: ObservingDatabase,
        extensionMetadataSessionId: SessionId?
    ) throws -> Bool {
        guard try databaseContainsUserData(db) else { return false }
        guard try !Identity.hasStoredIdentity(db) else { return true }
        guard extensionMetadataSessionId == nil else { return true }
        guard try AppSetup.userConfigSessionIds(db).isEmpty else { return true }

        return (try Interaction.fetchCount(db) > 0)
    }

    /// Whether restoring `restoringSessionId` would write over data which belongs to a different account
    ///
    /// The owner comes from the first record of it which exists: the identity rows, then the copy of the key kept for the
    /// extensions, then the user config dumps (which are only ever written for the account's own Session ID). The caller passes
    /// `extensionMetadataSessionId` only when that copy holds a key, because a copy without one says nothing about the owner
    ///
    /// When none of those records exist, messages still count as another account's, because restoring over messages whose owner
    /// is unknown can't be undone. Conversations without messages don't block the restore. A device signed out on an older
    /// version can be left holding only an empty conversation, and refusing there would leave clearing the device as the only
    /// way back into the account
    ///
    /// Restoring the same account over its own data has to stay allowed - it is how someone who lands on onboarding with their
    /// database intact gets back in
    static func databaseContainsOtherAccountData(
        _ db: ObservingDatabase,
        restoringSessionId: SessionId,
        extensionMetadataSessionId: SessionId?,
        using dependencies: Dependencies
    ) throws -> Bool {
        guard try databaseContainsUserData(db) else { return false }

        /// Any identity row at all is an identity which would be overwritten, so one whose account can't be derived counts as
        /// another account's rather than falling through to the weaker evidence below
        if try Identity.hasStoredIdentity(db) {
            return (try storedIdentitySessionId(db, using: dependencies) != restoringSessionId)
        }

        if let extensionMetadataSessionId: SessionId = extensionMetadataSessionId {
            return (extensionMetadataSessionId != restoringSessionId)
        }

        let userConfigSessionIds: Set<String> = try AppSetup.userConfigSessionIds(db)

        guard userConfigSessionIds.isEmpty else {
            return (userConfigSessionIds != [restoringSessionId.hexString])
        }

        return (try Interaction.fetchCount(db) > 0)
    }

    private static func storedIdentitySessionId(_ db: ObservingDatabase, using dependencies: Dependencies) throws -> SessionId? {
        if let x25519PublicKey: Data = try Identity.fetchOne(db, id: .x25519PublicKey)?.data {
            return SessionId(.standard, publicKey: Array(x25519PublicKey))
        }

        guard
            let ed25519SecretKey: Data = try Identity.fetchOne(db, id: .ed25519SecretKey)?.data,
            let keyPairs: (ed25519KeyPair: KeyPair, x25519KeyPair: KeyPair) = AppSetup.identityKeyPairs(
                ed25519SecretKey: Array(ed25519SecretKey),
                using: dependencies
            )
        else { return nil }

        return SessionId(.standard, publicKey: keyPairs.x25519KeyPair.publicKey)
    }

    /// Answers "can this account be recovered?" from a single exported log: whether the database still holds the account's data,
    /// and whether the copy of the key kept for the extensions survives and belongs to that data
    ///
    /// **Booleans and counts only.** This runs exactly when an account has gone missing, so nothing which identifies one - a key
    /// or a Session ID, even truncated - may appear in it
    static func recoveryDiagnostics(using dependencies: Dependencies) async -> String? {
        typealias DatabaseInfo = (
            identityRows: Int,
            threads: Int,
            interactions: Int,
            userConfigSessionIds: Set<String>,
            hasNoteToSelf: Bool?
        )

        let databasePath: String = "\(Storage.sharedDatabaseDirectoryPath)/\(Storage.dbFileName)"

        guard dependencies[singleton: .fileManager].fileExists(atPath: databasePath) else { return nil }

        let metadataExists: Bool = dependencies[singleton: .extensionHelper].userMetadataExists()
        let metadata: ExtensionHelper.UserMetadata? = (metadataExists ?
            dependencies[singleton: .extensionHelper].loadUserMetadata() :
            nil
        )
        let metadataKeySessionId: SessionId? = metadata
            .flatMap { AppSetup.identityKeyPairs(ed25519SecretKey: $0.ed25519SecretKey, using: dependencies) }
            .map { SessionId(.standard, publicKey: $0.x25519KeyPair.publicKey) }
        let databaseInfo: DatabaseInfo? = try? await dependencies[singleton: .storage].read { db in
            (
                try Identity.fetchCount(db),
                try SessionThread.fetchCount(db),
                try Interaction.fetchCount(db),
                try AppSetup.userConfigSessionIds(db),
                try metadataKeySessionId.map { try SessionThread.exists(db, id: $0.hexString) }
            )
        }
        let attachmentsInfo: (files: Int, bytes: Int) = {
            let enumerator: FileManager.DirectoryEnumerator? = dependencies[singleton: .fileManager].enumerator(
                at: URL(fileURLWithPath: dependencies[singleton: .attachmentManager].sharedDataAttachmentsDirPath()),
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
            )

            return (enumerator?.allObjects ?? []).reduce(into: (0, 0)) { result, next in
                guard
                    let values: URLResourceValues = try? (next as? URL)?.resourceValues(
                        forKeys: [.isRegularFileKey, .fileSizeKey]
                    ),
                    values.isRegularFile == true
                else { return }

                result.files += 1
                result.bytes += (values.fileSize ?? 0)
            }
        }()

        func yesNo(_ value: Bool?) -> String {
            switch value {
                case .some(true): return "yes"
                case .some(false): return "no"
                case .none: return "n/a"
            }
        }

        // stringlint:ignore_start
        return [
            "database: \(dependencies[singleton: .fileManager].fileSize(of: databasePath).map { "\($0) bytes" } ?? "unknown size")",
            "wal: \(dependencies[singleton: .fileManager].fileSize(of: "\(databasePath)-wal").map { "\($0) bytes" } ?? "missing")",
            "identity rows: \(databaseInfo.map { "\($0.identityRows)" } ?? "unreadable")",
            "threads: \(databaseInfo.map { "\($0.threads)" } ?? "unreadable")",
            "interactions: \(databaseInfo.map { "\($0.interactions)" } ?? "unreadable")",
            "accounts in user config dumps: \(databaseInfo.map { "\($0.userConfigSessionIds.count)" } ?? "unreadable")",
            "extension metadata exists: \(yesNo(metadataExists))",
            "decrypts: \(yesNo(metadataExists ? metadata != nil : nil))",
            "has key: \(yesNo(metadata.map { !$0.ed25519SecretKey.isEmpty }))",
            "key matches metadata Session ID: \(yesNo(metadataKeySessionId.map { $0 == metadata?.sessionId }))",
            "key matches user config dumps: \(yesNo(metadataKeySessionId.flatMap { sessionId in databaseInfo.map { $0.userConfigSessionIds.contains(sessionId.hexString) } }))",
            "key has Note to Self: \(yesNo(databaseInfo?.hasNoteToSelf))",
            "attachments: \(attachmentsInfo.files) files, \(attachmentsInfo.bytes) bytes"
        ].joined(separator: ", ")
        // stringlint:ignore_stop
    }

    /// Shown when registration wrote nothing: either it refused to overwrite an existing account, or storing the
    /// identity failed
    ///
    /// For a refusal, restarting is the whole remedy: the identity is on disk and the read which missed it runs again on
    /// the next launch, so the account comes back on its own. For a failed write, restarting returns to onboarding so it
    /// can be tried again. Exporting the logs is the other half either way, since a user who hits this is the only
    /// available source of evidence for it
    ///
    /// **Nothing here may suggest reinstalling, restoring or clearing data**, including via the message text. A
    /// user who was refused registration has no recovery password - that is why they were being offered registration -
    /// so the copy on disk is the only one there is, and any of those three destroys it
    @MainActor static func showRegistrationRefusedAlert(for error: Error, using dependencies: Dependencies) {
        /// A restore refused for another account's data has its own remedy, which restarting isn't
        if case Onboarding.RegistrationError.otherAccountDataPresent = error {
            return showOtherAccountDataAlert(using: dependencies)
        }
        
        let alert: UIAlertController = UIAlertController(
            title: Constants.app_name,
            message: "shareExtensionDatabaseError".localized(),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "helpReportABugExportLogs".localized(), style: .default) { _ in
            HelpViewModel.shareLogs(viewControllerToDismiss: alert, using: dependencies)
        })
        alert.addAction(UIAlertAction(title: "quit".localized(), style: .default) { _ in
            Log.flushAndTerminate()
        })
        
        present(alert, using: dependencies)
    }

    /// Shown when a restore was refused because the device holds a different account's data
    ///
    /// Clearing the device is offered for someone who means to switch accounts and no longer has the other recovery password,
    /// but only as an explicit choice behind the same confirmation the startup database error uses - the data is never removed
    /// without the user asking
    ///
    /// `onDismiss` runs when the user backs out without clearing. The QR scanner resumes from it: resuming before then would
    /// re-scan a code still in view straight away and loop the whole check behind this alert
    @MainActor static func showOtherAccountDataAlert(
        onDismiss: (() -> Void)? = nil,
        using dependencies: Dependencies
    ) {
        let alert: UIAlertController = UIAlertController(
            title: Constants.app_name,
            message: "recoveryPasswordErrorMessageOtherAccount".localized(),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "clearDevice".localized(), style: .destructive) { _ in
            let confirmation: UIAlertController = UIAlertController(
                title: "clearDevice".localized(),
                message: "databaseErrorClearDeviceWarning".localized(),
                preferredStyle: .alert
            )
            confirmation.addAction(UIAlertAction(title: "clear".localized(), style: .destructive) { _ in
                Log.critical(.onboarding, "User chose to clear the device after a restore over another account's data was refused.")
                NukeDataModal.deleteAllLocalData(using: dependencies)
            })
            confirmation.addAction(UIAlertAction(title: "cancel".localized(), style: .cancel) { _ in onDismiss?() })
            present(confirmation, using: dependencies)
        })
        alert.addAction(UIAlertAction(title: "cancel".localized(), style: .cancel) { _ in onDismiss?() })

        present(alert, using: dependencies)
    }

    /// Onboarding runs inside a pushed navigation stack and `present` on a controller which is already presenting is silently
    /// dropped, so this has to resolve to whatever is actually frontmost
    @MainActor private static func present(_ alert: UIAlertController, using dependencies: Dependencies) {
        let presenter: UIViewController? = (
            dependencies[singleton: .appContext].frontMostViewController ??
            dependencies[singleton: .appContext].mainWindow?.rootViewController
        )
        presenter?.present(alert, animated: true, completion: nil)
    }
}

// MARK: - Onboarding.Manager

extension Onboarding {
    actor Manager: OnboardingManagerType {
        private let dependencies: Dependencies
        nonisolated public let syncState: OnboardingManagerSyncState = OnboardingManagerSyncState()
        public let id: UUID
        public let initialFlow: Onboarding.Flow
        public var state: AsyncStream<State> { stateStream.stream }
        public var displayName: AsyncStream<String?> { displayNameStream.stream }
        
        public var seed: Data = Data()
        public var ed25519KeyPair: KeyPair = .empty
        public var x25519KeyPair: KeyPair = .empty
        public var userSessionId: SessionId = .invalid
        public var useAPNS: Bool = false
        
        private var hasInitialDisplayName: Bool = false
        private var userProfileConfigMessage: ProcessedMessage?
        private var retrieveDisplayNameTask: Task<Void, Never>?
        private let stateStream: CurrentValueAsyncStream<State> = CurrentValueAsyncStream(.unknown)
        private let displayNameStream: CurrentValueAsyncStream<String?> = CurrentValueAsyncStream(nil)
        
        // MARK: - Initialization
        
        init(flow: Onboarding.Flow, using dependencies: Dependencies) {
            self.dependencies = dependencies
            self.id = dependencies.randomUUID()
            self.initialFlow = flow
        }
        
        /// This initializer should only be used in the `DeveloperSettingsViewModel` when swapping between network service layers
        init(
            ed25519KeyPair: KeyPair,
            x25519KeyPair: KeyPair,
            displayName: String,
            using dependencies: Dependencies
        ) {
            self.dependencies = dependencies
            self.id = dependencies.randomUUID()
            self.initialFlow = .devSettings
            self.seed = Data()
            self.ed25519KeyPair = ed25519KeyPair
            self.x25519KeyPair = x25519KeyPair
            self.userSessionId = SessionId(.standard, publicKey: x25519KeyPair.publicKey)
            self.useAPNS = dependencies[defaults: .standard, key: .isUsingFullAPNs]
            self.hasInitialDisplayName = !displayName.isEmpty
            
            Task { [weak self] in
                self?.syncState.update(state: .completed)
                await self?.stateStream.send(.completed)
                await self?.displayNameStream.send(displayName)
            }
        }
        
        deinit {
            Task { [stateStream, displayNameStream] in
                await stateStream.finishCurrentStreams()
                await displayNameStream.finishCurrentStreams()
            }
        }
        
        // MARK: - Functions
        
        public func loadInitialState() async throws {
            /// Try to load the users `ed25519SecretKey` from the general cache and generate the key pairs from it
            let ed25519SecretKey: [UInt8] = dependencies[cache: .general].ed25519SecretKey
            ed25519KeyPair = {
                guard
                    !ed25519SecretKey.isEmpty,
                    let ed25519Seed: Data = dependencies[singleton: .crypto].generate(
                        .ed25519Seed(ed25519SecretKey: ed25519SecretKey)
                    ),
                    let ed25519KeyPair: KeyPair = dependencies[singleton: .crypto].generate(
                        .ed25519KeyPair(seed: Array(ed25519Seed))
                    )
                else { return .empty }
                
                return ed25519KeyPair
            }()
            x25519KeyPair = {
                guard
                    ed25519KeyPair != .empty,
                    let x25519PublicKey: [UInt8] = dependencies[singleton: .crypto].generate(
                        .x25519(ed25519Pubkey: ed25519KeyPair.publicKey)
                    ),
                    let x25519SecretKey: [UInt8] = dependencies[singleton: .crypto].generate(
                        .x25519(ed25519Seckey: ed25519KeyPair.secretKey)
                    )
                else { return .empty }
                
                return KeyPair(publicKey: x25519PublicKey, secretKey: x25519SecretKey)
            }()
            
            /// Retrieve the users `displayName` from `libSession` (the source of truth)
            ///
            /// **Note:** If the `ed25519SecretKey` is empty then we don't have an account yet so don't want to try to
            /// access the invalid `libSession` cache)
            let displayName: String = await {
                guard !ed25519SecretKey.isEmpty else { return "" }
                
                Log.info(.onboarding, "Account should exist, waiting for libSession to be initialised before continuing initial state load")
                await dependencies.untilInitialised(cache: .libSession)
                return dependencies.mutate(cache: .libSession) { $0.profile }.name
            }()
            
            hasInitialDisplayName = !displayName.isEmpty
            userSessionId = (x25519KeyPair != .empty ?
                SessionId(.standard, publicKey: x25519KeyPair.publicKey) :
                .invalid
            )
            
            let expectedState: Onboarding.State = {
                guard ed25519KeyPair != .empty else { return .noUser }
                guard x25519KeyPair != .empty else { return .noUserInvalidKeyPair }
                guard hasInitialDisplayName else { return .missingName }
                
                return .completed
            }()
            
            /// `.noUser` is the state which offers account creation, and creating one writes over whatever is already
            /// in the database. Reaching it with data on disk is therefore never a legitimate new user, and this is the
            /// last point in the chain where the evidence still exists: once a new identity is written there is nothing
            /// left to say what was there before
            if expectedState == .noUser {
                do {
                    let databaseContainsUserData: Bool = try await dependencies[singleton: .storage].read { db in
                        try Onboarding.databaseContainsUserData(db)
                    }
                    
                    if databaseContainsUserData {
                        Log.critical(.onboarding, "No user found in memory but the database contains user data.")
                    }
                }
                catch {
                    Log.critical(.onboarding, "No user found in memory and could not check the database: \(error)")
                }

                /// Only the manager created at launch logs this - the flows started from the landing screen run this same path
                /// again and would repeat it. It enumerates the attachments directory, so it mustn't hold up the onboarding UI
                if initialFlow == .none {
                    Task.detached(priority: .utility) { [dependencies] in
                        guard let diagnostics: String = await Onboarding.recoveryDiagnostics(using: dependencies) else {
                            return
                        }

                        Log.info(.onboarding, "Recovery diagnostics - \(diagnostics).")
                    }
                }
            }
            
            /// Update the cached values depending on the `initialState`
            switch expectedState {
                case .unknown, .noUser, .noUserInvalidKeyPair, .noUserInvalidSeedGeneration:
                    /// Remove the `LibSession.Cache` just in case (to ensure no previous state remains)
                    dependencies.remove(cache: .libSession)
                    
                    /// Try to generate the identity data
                    guard
                        let finalSeedData: Data = dependencies[singleton: .crypto].generate(.randomBytes(16)),
                        let identity: (ed25519KeyPair: KeyPair, x25519KeyPair: KeyPair) = try? Identity.generate(
                            from: finalSeedData,
                            using: dependencies
                        )
                    else {
                        /// Seed or identity generation failed so leave the `Onboarding.Cache` in an invalid state for the UI to
                        /// recover somehow
                        syncState.update(state: .noUserInvalidSeedGeneration)
                        await stateStream.send(.noUserInvalidSeedGeneration)
                        return
                    }
                    
                    /// The identity data was successfully generated so store it for the onboarding process
                    let finalState: Onboarding.State = (expectedState == .noUserInvalidKeyPair ?
                        .noUserInvalidKeyPair :
                        .noUser
                    )
                    seed = finalSeedData
                    ed25519KeyPair = identity.ed25519KeyPair
                    x25519KeyPair = identity.x25519KeyPair
                    userSessionId = SessionId(.standard, publicKey: identity.x25519KeyPair.publicKey)
                    syncState.update(state: finalState)
                    await stateStream.send(finalState)
                    
                case .missingName, .completed:
                    useAPNS = dependencies[defaults: .standard, key: .isUsingFullAPNs]
                    syncState.update(state: expectedState)
                    await stateStream.send(expectedState)
                    
                    /// If we know we are missing the name then we need to emit a non-null value to the `displayNameStream`
                    Task { [weak self] in
                        await self?.displayNameStream.send(displayName)
                    }
            }
        }
        
        // MARK: - Functions
        
        public func setSeedData(_ seedData: Data) throws {
            /// Generate the keys and store them
            let identity: (ed25519KeyPair: KeyPair, x25519KeyPair: KeyPair) = try Identity.generate(
                from: seedData,
                using: dependencies
            )
            seed = seedData
            ed25519KeyPair = identity.ed25519KeyPair
            x25519KeyPair = identity.x25519KeyPair
            userSessionId = SessionId(.standard, publicKey: identity.x25519KeyPair.publicKey)
            
            /// Kick off the request to get the display name
            retrieveDisplayNameTask?.cancel()
            retrieveDisplayNameTask = Task(priority: .userInitiated) { [weak self, userSessionId, dependencies] in
                /// **Note:** We trigger this as a "background poll" as doing so means the received messages will be
                /// processed immediately rather than async as part of a Job
                let poller: CurrentUserPoller = CurrentUserPoller(
                    pollerName: "Onboarding Poller", // stringlint:ignore
                    destination: .swarm(userSessionId.hexString),
                    swarmDrainStrategy: .alwaysRandom,
                    namespaces: [.configUserProfile],
                    failureCount: 0,
                    numConsecutiveEmptyPolls: 0,
                    shouldStoreMessages: false,
                    logStartAndStopCalls: false,
                    customAuthMethod: Authentication.standard(
                        sessionId: userSessionId,
                        ed25519PublicKey: identity.ed25519KeyPair.publicKey,
                        ed25519SecretKey: identity.ed25519KeyPair.secretKey
                    ),
                    key: nil,
                    using: dependencies
                )
                guard !Task.isCancelled else { return }
                
                do {
                    /// There is currently a bug in the Storage Server where messages may not be replicated across all swarm
                    /// nodes so if we don't receive a `UserProfile` message then we should loop through other nodes in
                    /// the swarm until either we receive the message, or until we have checked each node
                    while true {
                        /// If we've previously retrieved a node and have drained the swarm then we should break out of the
                        /// loop (otherwise we will just loop endlessly and try to poll different nodes)
                        let hasRetrievedSnode: Bool = await poller.swarmDrainer.hasRetrievedSnode
                        let isDrained: Bool = await poller.swarmDrainer.isDrained
                        
                        if hasRetrievedSnode && isDrained {
                            break
                        }
                        
                        let messages: [ProcessedMessage] = try await poller
                            .poll(forceSynchronousProcessing: true)
                            .response
                        
                        guard !Task.isCancelled else { return }
                        guard
                            let targetMessage: ProcessedMessage = messages.last, /// Just in case there are multiple
                            case let .config(_, _, serverHash, serverTimestampMs, data, _) = targetMessage
                        else { continue }
                        
                        /// In order to process the config message we need to create and load a `libSession` cache, but we don't
                        /// want to load this into memory at this stage in case the user cancels the onboarding process part way through
                        let cache: LibSession.Cache = LibSession.Cache(
                            userSessionId: userSessionId,
                            using: dependencies
                        )
                        cache.loadDefaultStateFor(
                            variant: .userProfile,
                            sessionId: userSessionId,
                            userEd25519SecretKey: identity.ed25519KeyPair.secretKey,
                            groupEd25519SecretKey: nil
                        )
                        _ = try cache.mergeConfigMessages(
                            swarmPublicKey: userSessionId.hexString,
                            messages: [
                                ConfigMessageReceiveJob.Details.MessageInfo(
                                    namespace: .configUserProfile,
                                    serverHash: serverHash,
                                    serverTimestampMs: serverTimestampMs,
                                    data: data
                                )
                            ]
                        )
                        
                        guard !Task.isCancelled else { return }
                        
                        /// Only store the `displayName` returned from the swarm if the user hasn't provided one in the display
                        /// name step (otherwise the user could enter a display name and have it immediately overwritten due to the
                        /// config request running slow)
                        if
                            await self?.hasInitialDisplayName != true,
                            let displayName: String = cache.displayName,
                            !displayName.isEmpty
                        {
                            await self?.displayNameStream.send(displayName)
                        }
                        
                        await self?.setUserProfileConfigMessage(targetMessage)
                        break
                    }
                }
                catch {
                    Log.warn(.onboarding, "Failed to retrieve existing profile information due to error: \(error).")
                    
                    /// Always emit a value if we got a response (doesn't matter it it was a successful response or not, we just
                    /// want to finish loading)
                    await self?.displayNameStream.send(self?.displayNameStream.getCurrent() ?? "")
                }
            }
        }
        
        func setUseAPNS(_ useAPNS: Bool) async {
            self.useAPNS = useAPNS
        }
        
        func setDisplayName(_ displayName: String) async {
            retrieveDisplayNameTask?.cancel()
            
            await displayNameStream.send(displayName)
        }
        
        private func setUserProfileConfigMessage(_ userProfileConfigMessage: ProcessedMessage) {
            self.userProfileConfigMessage = userProfileConfigMessage
        }
        
        /// Returns the Session ID from the copy of the key kept for the extensions, when that copy holds a key
        ///
        /// Versions up to 2.15.5 overwrote the metadata with an empty key and an invalid Session ID whenever there was no user,
        /// so metadata in that state is not a record of who owns the database
        private func usableExtensionMetadataSessionId() -> SessionId? {
            guard
                dependencies[singleton: .extensionHelper].userMetadataExists(),
                let metadata: ExtensionHelper.UserMetadata = dependencies[singleton: .extensionHelper].loadUserMetadata(),
                !metadata.ed25519SecretKey.isEmpty,
                metadata.sessionId != .invalid
            else { return nil }

            return metadata.sessionId
        }

        func databaseContainsOtherAccountData() async throws -> Bool {
            let restoringSessionId: SessionId = userSessionId
            let extensionMetadataSessionId: SessionId? = usableExtensionMetadataSessionId()

            return try await dependencies[singleton: .storage].read { [dependencies] db in
                try Onboarding.databaseContainsOtherAccountData(
                    db,
                    restoringSessionId: restoringSessionId,
                    extensionMetadataSessionId: extensionMetadataSessionId,
                    using: dependencies
                )
            }
        }

        func completeRegistration() async throws {
            /// Registration stores the identity with `upsert` and deletes nothing else, so registering into a database
            /// which already has one replaces that identity in place and leaves its conversations, contacts and messages
            /// behind a new Session ID - with no copy of the overwritten key and no database backup to go back to. A
            /// `register` flow reaching a database which already holds an account's data means the "do I have an account?"
            /// decision was answered wrongly, so refuse instead of completing it
            ///
            /// A read which fails has to refuse as well: "I could not tell" is not "it is empty", and confusing those
            /// two is the failure this whole guard exists to catch
            ///
            /// This runs before anything else because every step below is a side effect
            if initialFlow == .register {
                let extensionMetadataSessionId: SessionId? = usableExtensionMetadataSessionId()
                let databaseContainsAccountData: Bool = try await dependencies[singleton: .storage].read { db in
                    try Onboarding.databaseContainsAccountData(db, extensionMetadataSessionId: extensionMetadataSessionId)
                }
                
                guard !databaseContainsAccountData else {
                    Log.critical(.onboarding, "Refusing to register into a database which already contains user data.")
                    throw Onboarding.RegistrationError.userDataAlreadyPresent
                }
            }

            /// Restore stores the identity the same way, so restoring a different account replaces the existing one just as
            /// registering would. The same account is allowed through: its identity rows are rewritten with identical values
            ///
            /// The recovery password screen checks this too so the user hears about it there, but this is the check that guards
            /// the write
            if initialFlow == .restore {
                guard try await !databaseContainsOtherAccountData() else {
                    Log.critical(.onboarding, "Refusing to restore an account into a database which holds another account's data.")
                    throw Onboarding.RegistrationError.otherAccountDataPresent
                }
            }
            
            /// Cache the users session id (so we don't need to fetch it from the database every time)
            dependencies.mutate(cache: .general) {
                $0.setSecretKey(ed25519SecretKey: ed25519KeyPair.secretKey)
            }
            
            /// If we had a proper `initialFlow` then create a new `libSession` cache for the user
            if initialFlow != .none {
                dependencies.set(
                    cache: .libSession,
                    to: LibSession.Cache(
                        userSessionId: userSessionId,
                        using: dependencies
                    )
                )
            }
            
            let originalState: State = await stateStream.getCurrent()
            let displayName: String = (await displayNameStream.getCurrent() ?? "")
            do {
                try await dependencies[singleton: .storage].write { [self] db in
                    /// Only update the identity/contact/Note to Self state if we have a proper `initialFlow`
                    if initialFlow != .none {
                        /// Store the user identity information
                        try Identity.store(
                            db,
                            ed25519KeyPair: ed25519KeyPair,
                            x25519KeyPair: x25519KeyPair
                        )
                        
                        /// Create a contact for the current user and set their approval/trusted statuses so they don't get weird behaviours
                        try Contact
                            .fetchOrCreate(db, id: userSessionId.hexString, using: dependencies)
                            .upsert(db)
                        try Contact
                            .filter(id: userSessionId.hexString)
                            .updateAll( /// Current user `Contact` record not synced so no need to use `updateAllAndConfig`
                                db,
                                Contact.Columns.isTrusted.set(to: true),    /// Always trust the current user
                                Contact.Columns.isApproved.set(to: true),
                                Contact.Columns.didApproveMe.set(to: true)
                            )
                        db.addContactEvent(id: userSessionId.hexString, change: .isTrusted(true))
                        db.addContactEvent(id: userSessionId.hexString, change: .isApproved(true))
                        db.addContactEvent(id: userSessionId.hexString, change: .didApproveMe(true))
                        
                        /// If we don't have the `Note to Self` thread then create it (not visible by default)
                        if (try? SessionThread.exists(db, id: userSessionId.hexString)) != true {
                            try ThreadCreationContext.$isOnboarding.withValue(true) {
                                try SessionThread.upsert(
                                    db,
                                    id: userSessionId.hexString,
                                    variant: .contact,
                                    values: SessionThread.TargetValues(shouldBeVisible: .setTo(false)),
                                    using: dependencies
                                )
                            }
                        }
                        
                        /// Load the initial `libSession` state (won't have been created on launch due to lack of ed25519 key)
                        let profile: Profile = try dependencies.mutate(cache: .libSession) { cache in
                            try cache.loadState(db, userEd25519SecretKey: ed25519KeyPair.secretKey)
                            
                            /// If we have a `userProfileConfigMessage` then we should try to handle it here as if we don't then
                            /// we won't even process it (because the hash may be deduped via another process)
                            if let userProfileConfigMessage: ProcessedMessage = userProfileConfigMessage {
                                try? cache.handleConfigMessages(
                                    db,
                                    swarmPublicKey: userSessionId.hexString,
                                    messages: ConfigMessageReceiveJob
                                        .Details(messages: [userProfileConfigMessage])
                                        .messages
                                )
                            }
                            else {
                                /// We need to explicitly set the `priority` value to `hiddenPriority` for new accounts
                                /// otherwise it won't actually get synced correctly and could result in linking a second device and
                                /// having the 'Note to Self' conversation incorrectly being visible
                                try? LibSession.updateNoteToSelf(
                                    db,
                                    priority: LibSession.hiddenPriority,
                                    using: dependencies
                                )
                            }
                            
                            /// Update the `displayName` and trigger a dump/push of the config
                            try? cache.performAndPushChange(db, for: .userProfile) {
                                try? cache.updateProfile(displayName: displayName)
                            }
                            
                            /// Return the profile generated by libSession (since it should be the source-of-truth
                            return cache.profile
                        }
                        
                        /// Clear the `lastNameUpdate` timestamp and forcibly set the `displayName` provided
                        /// during the onboarding step (we do this after handling the config message because we want
                        /// the value provided during onboarding to superseed any retrieved from the config)
                        ///
                        /// **Note:** Also need to add "change" events for all profile values afterwards because otherwise the
                        /// UI may not update correctly in some places
                        try profile.upsert(db)
                        try Profile.updateIfNeeded(
                            db,
                            publicKey: userSessionId.hexString,
                            displayNameUpdate: .currentUserUpdate(displayName),
                            displayPictureUpdate: .none,
                            proUpdate: .none,
                            profileUpdateTimestamp: dependencies.dateNow.timeIntervalSince1970,
                            cacheSource: .database, /// Force it to source from the database so name is saved
                            currentUserSessionIds: [userSessionId.hexString],
                            using: dependencies
                        )
                        db.addAllProfileChangeEvents(profile: profile)
                        
                        /// Emit observation events (_shouldn't_ be needed since this is happening during onboarding but
                        /// doesn't hurt just to be safe)
                        db.addEvent(useAPNS, forKey: .isUsingFullAPNs)
                    }
                }
            }
            catch {
                Log.critical(.onboarding, "Failed to save user details to database due to error: \(error)")

                /// Carrying on would run the rest of the session on an account which exists only in memory: everything written
                /// afterwards lands in the database with no identity beside it, so the next launch finds no user over a database
                /// full of that user's data. Undo the in-memory state and fail instead, so the user can retry
                ///
                /// The other flows reuse an identity which is already loaded, so clearing it would take the existing account away
                if initialFlow == .register || initialFlow == .restore {
                    dependencies.mutate(cache: .general) { $0.setSecretKey(ed25519SecretKey: []) }
                    dependencies.remove(cache: .libSession)
                    throw error
                }
            }
            
            /// No need to show the seed again if the user is restoring (just in case only set the value if it hasn't already
            /// been set - this will prevent us from unintentionally re-showing the seed banner)
            if initialFlow == .register || initialFlow == .restore {
                await dependencies.set(.hasViewedSeed, (initialFlow == .restore))
            }
            
            /// Now that the onboarding process is completed we can store the `UserMetadata` for the Share and Notification
            /// extensions (prior to this point the account is in an invalid state so they can't be used)
            do {
                try dependencies[singleton: .extensionHelper].saveUserMetadata(
                    sessionId: userSessionId,
                    ed25519SecretKey: ed25519KeyPair.secretKey,
                    unreadCount: 0
                )
            } catch { Log.error(.onboarding, "Falied to save user metadata: \(error)") }
            
            /// Store whether the user wants to use APNS
            dependencies[defaults: .standard, key: .isUsingFullAPNs] = useAPNS
            
            /// Log the resolution
            switch (initialFlow, originalState) {
                case (.none, _), (.devSettings, _): break
                case (.register, _): Log.info(.onboarding, "Registration completed")
                case (.restore, .missingName): Log.info(.onboarding, "Missing name replaced")
                case (.restore, _): Log.info(.onboarding, "Restore account completed")
            }
            
            /// Now flag the state as completed
            syncState.update(state: .completed)
            await stateStream.send(.completed)
            
            /// Perform a config sync if needed (this needs to be done for new accounts to ensure the initial state is synced correctly)
            await ConfigurationSyncJob.enqueue(
                swarmPublicKey: userSessionId.hexString,
                using: dependencies
            )
        }
    }
}

// MARK: - OnboardingManagerSyncState

/// We manually handle thread-safety using the `NSLock` so can ensure this is `Sendable`
public final class OnboardingManagerSyncState: @unchecked Sendable {
    private let lock = NSLock()
    private var _state: Onboarding.State = .unknown
    
    public var state: Onboarding.State { lock.withLock { _state } }

    func update(state: Onboarding.State) {
        lock.withLock { self._state = state }
    }
}

// MARK: - OnboardingManagerType

public protocol OnboardingManagerType: Actor {
    @available(*, deprecated, message: "Should try to refactor the code to use proper async/await")
    nonisolated var syncState: OnboardingManagerSyncState { get }
    
    var id: UUID { get }
    var initialFlow: Onboarding.Flow { get }
    var state: AsyncStream<Onboarding.State> { get }
    var displayName: AsyncStream<String?> { get }
    
    var seed: Data { get }
    var ed25519KeyPair: KeyPair { get }
    var x25519KeyPair: KeyPair { get }
    var userSessionId: SessionId { get }
    var useAPNS: Bool { get }
    
    func loadInitialState() async throws
    func setSeedData(_ seedData: Data) async throws
    func setUseAPNS(_ useAPNS: Bool) async
    func setDisplayName(_ displayName: String) async
    
    /// Whether restoring the account from the current seed would write over a different account's data (see
    /// `Onboarding.databaseContainsOtherAccountData`)
    ///
    /// - Throws: if the database could not be read
    func databaseContainsOtherAccountData() async throws -> Bool
    
    /// Complete the registration process storing the created/updated user state in the database and creating
    /// the `libSession` state if needed
    ///
    /// - Throws: `Onboarding.RegistrationError.userDataAlreadyPresent` if registering into a database which already contains
    /// user data, `Onboarding.RegistrationError.otherAccountDataPresent` if restoring into one which holds another account's
    /// data, the underlying error if that could not be determined, or the error from storing the identity during a `register` or
    /// `restore` flow - in every case nothing has been written
    func completeRegistration() async throws
}
