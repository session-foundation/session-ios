// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.
//
// stringlint:disable

import Foundation
import StoreKit
import SessionUIKit
import SessionNetworkingKit
import SessionUtilitiesKit

public extension SessionPro {
    struct State: Sendable, Equatable, Hashable {
        public let sessionProEnabled: Bool
        
        public let buildVariant: BuildVariant
        public let products: [Product]
        public let plans: [SessionPro.Plan]
        public let entitledTransactions: [Transaction]
        
        public let loadingState: SessionPro.LoadingState
        public let status: Network.SessionPro.BackendUserProStatus
        public let proof: Network.SessionPro.ProProof?
        public let profileFeatures: SessionPro.ProfileFeatures
        
        public let autoRenewing: Bool
        /// Config `A`, which every status and proof response writes and which syncs between devices, so it is known before
        /// this process has a response. Controls that show no date read this one; `autoRenewing` is the response's own
        /// copy, which the dates and the grace period beside it have to agree with.
        public let autoRenewingInConfig: Bool
        public let accessExpiryTimestampSeconds: UInt64?
        /// How much longer the account is served past `E`, in seconds; `0` if none. Only meaningful paired with the
        /// `E` it arrived with — see `coverageEndTimestampSeconds`, which is the only thing that should be adding it.
        /// It is not part of the date shown to the user; that is `E` alone.
        public let gracePeriodSeconds: UInt64
        /// Unix seconds at which a refund was requested (config-synced via `user_profile_get_refund_requested`),
        /// or `0` if none. Refund-pending is no longer a per-payment backend field — it's cross-device config
        /// state — so the manager reads it from libsession and stashes it here to drive `refundingStatus`.
        public let refundRequestedTimestampSeconds: UInt64
        public let latestPaymentItem: Network.SessionPro.PaymentItem?
        public let originatingPlatform: SessionProUI.ClientPlatform
        public let originatingAccount: SessionPro.OriginatingAccount
        public let refundingStatus: SessionPro.RefundingStatus

        /// Unix seconds at which the last `get_pro_status` completed successfully, or `0` if none this process.
        /// `loadingState == .success` says a fetch succeeded at some point; this says when, which is what a warning needs
        /// before claiming its status is post-threshold. Its counterpart is the persisted
        /// `proStatusLastFetchAttemptTimestamp`: this gates display claims, that rate-limits requests.
        public let lastConfirmedStatusFetchSeconds: UInt64

        /// Whether a `get_pro_status` has confirmed this state at any point this process, for anything that must not
        /// render off unconfirmed status — at cold launch the fields a response owns are absent and `status` is inferred
        /// from the local proof.
        ///
        /// Latched, not tracked: set once on the first success and never cleared, so a later failure doesn't retract a
        /// control the user could already see.
        public var hasConfirmedStatusFetch: Bool { (lastConfirmedStatusFetchSeconds > 0) }

        /// The date to show the user: `E` itself, no arithmetic. Named separately from `accessExpiryTimestampSeconds` so
        /// a coverage test can't be written against the value the UI renders.
        public var displayTimestampSeconds: UInt64? { accessExpiryTimestampSeconds }

        /// The instant we stop being served — `E + G`, which is what the backend judges `Active`/`Expired` against.
        ///
        /// `G` must be the response's root `grace_period_duration`, never `latest_payment`'s: that one is not gated on
        /// `auto_renewing`, so a cancelled subscriber keeps a multi-week value there.
        public var coverageEndTimestampSeconds: UInt64? {
            accessExpiryTimestampSeconds.map { expiry in
                SessionPro.coverageEndSeconds(expirySeconds: expiry, gracePeriodSeconds: gracePeriodSeconds)
            }
        }

        /// Whether the store's own quick-refund window is still open, which decides whether the refund screen sends
        /// the user to the store's self-serve refund flow or to Session Support.
        ///
        /// The window is a property of the *purchase*, not of any later action: the backend supplies its expiry as
        /// `platform_refund_expiry_ts`, and its length is the store's to set, so it must be read rather than derived
        /// from a client-side date and a fixed duration. `nowSeconds` must be network time — the expiry is a backend
        /// timestamp, so comparing it against the device clock lets skew flip the branch.
        ///
        /// No payment item, or an unset expiry, means no window: refunds then go through Session Support. So does a
        /// store-less grant, which has no store to take a refund whatever its window says.
        /// Whether Manage Pro offers Cancel. Config `A` says the account renews, which a grant alone never does, so this
        /// needs no store check: a grant on top of a renewing store plan still offers it, and the tap finds that plan.
        public var offersCancel: Bool {
            status == .active && refundingStatus == .notRefunding && autoRenewingInConfig
        }

        public func isWithinQuickRefundWindow(atTimestampSeconds nowSeconds: UInt64) -> Bool {
            guard
                originatingPlatform.hasStore,
                let expirySeconds: UInt64 = latestPaymentItem?.platformRefundExpiryTimestampSeconds,
                expirySeconds > 0
            else { return false }

            return (nowSeconds < expirySeconds)
        }

        /// The same window, with the mock applied — the one place the override is resolved, so every
        /// reader goes through it rather than each deciding for itself.
        ///
        /// Prefer this over the unmocked overload above at any call site that has `dependencies`.
        public func isWithinQuickRefundWindow(
            atTimestampSeconds nowSeconds: UInt64,
            using dependencies: Dependencies
        ) -> Bool {
            guard originatingPlatform.hasStore else { return false }

            switch dependencies[feature: .mockCurrentUserSessionProQuickRefundWindow] {
                case .simulate(let mockedValue): return (mockedValue == .open)
                case .useActual: return isWithinQuickRefundWindow(atTimestampSeconds: nowSeconds)
            }
        }

        /// Whether the renewal is overdue but the account is still being served — inside `[E, E + G)`.
        ///
        /// Debounced against the crossing: at the instant `E` passes, the newest status we hold predates it, and a clean
        /// renewal looks identical to a failed one until we ask again. The `user_expiry` wake supplies that fetch.
        public func isRenewalOverdue(atTimestampSeconds nowSeconds: UInt64) -> Bool {
            guard
                autoRenewing,
                let expirySeconds: UInt64 = accessExpiryTimestampSeconds,
                expirySeconds > 0,
                let coverageEndSeconds: UInt64 = coverageEndTimestampSeconds
            else { return false }

            return (
                nowSeconds >= expirySeconds &&
                nowSeconds < coverageEndSeconds &&
                lastConfirmedStatusFetchSeconds >= expirySeconds
            )
        }
    }
}

public extension SessionPro.State {
    static let invalid: SessionPro.State = SessionPro.State(
        sessionProEnabled: false,
        buildVariant: .appStore,
        products: [],
        plans: [],
        entitledTransactions: [],
        loadingState: .loading,
        status: .never,
        proof: nil,
        profileFeatures: .none,
        autoRenewing: false,
        autoRenewingInConfig: false,
        accessExpiryTimestampSeconds: 0,
        gracePeriodSeconds: 0,
        refundRequestedTimestampSeconds: 0,
        latestPaymentItem: nil,
        originatingPlatform: .iOS,
        originatingAccount: .originatingAccount,
        refundingStatus: .notRefunding,
        lastConfirmedStatusFetchSeconds: 0
    )
}

internal extension SessionPro.State {
    func with(
        products: Update<[Product]> = .useExisting,
        plans: Update<[SessionPro.Plan]> = .useExisting,
        entitledTransactions: Update<[Transaction]> = .useExisting,
        loadingState: Update<SessionPro.LoadingState> = .useExisting,
        status: Update<Network.SessionPro.BackendUserProStatus> = .useExisting,
        proof: Update<Network.SessionPro.ProProof?> = .useExisting,
        profileFeatures: Update<SessionPro.ProfileFeatures> = .useExisting,
        autoRenewing: Update<Bool> = .useExisting,
        autoRenewingInConfig: Update<Bool> = .useExisting,
        accessExpiryTimestampSeconds: Update<UInt64?> = .useExisting,
        gracePeriodSeconds: Update<UInt64> = .useExisting,
        refundRequestedTimestampSeconds: Update<UInt64> = .useExisting,
        latestPaymentItem: Update<Network.SessionPro.PaymentItem?> = .useExisting,
        lastConfirmedStatusFetchSeconds: Update<UInt64> = .useExisting,
        using dependencies: Dependencies
    ) -> SessionPro.State {
        let finalBuildVariant: BuildVariant = {
            switch dependencies[feature: .mockCurrentUserSessionProBuildVariant] {
                case .simulate(let mockedValue): return mockedValue
                case .useActual: return BuildVariant.current
            }
        }()
        let finalLoadingState: SessionPro.LoadingState = {
            switch dependencies[feature: .mockCurrentUserSessionProLoadingState] {
                case .simulate(let mockedValue): return mockedValue
                case .useActual: return loadingState.or(self.loadingState)
            }
        }()
        let finalStatus: Network.SessionPro.BackendUserProStatus = {
            switch dependencies[feature: .mockCurrentUserSessionProBackendStatus] {
                case .simulate(let mockedValue): return mockedValue
                case .useActual: return (status.or(self.status))
            }
        }()
        let finalAccessExpiryTimestampSeconds: UInt64? = {
            let mockedValue: TimeInterval = dependencies[feature: .mockCurrentUserAccessExpiryTimestamp]
            
            guard mockedValue > 0 else { return accessExpiryTimestampSeconds.or(self.accessExpiryTimestampSeconds) }
            
            return UInt64(mockedValue)
        }()
        let finalLatestPaymentItem: Network.SessionPro.PaymentItem? = latestPaymentItem.or(self.latestPaymentItem)
        let finalOriginatingPlatform: SessionProUI.ClientPlatform = {
            switch dependencies[feature: .mockCurrentUserSessionProOriginatingPlatform] {
                case .simulate(let mockedValue): return mockedValue
                case .useActual: return SessionProUI.ClientPlatform(finalLatestPaymentItem?.paymentProvider)
            }
        }()
        let finalEntitledTransactions: [Transaction] = entitledTransactions.or(self.entitledTransactions)
        let finalOriginatingAccount: SessionPro.OriginatingAccount = {
            switch dependencies[feature: .mockCurrentUserOriginatingAccount] {
                case .simulate(let mockedValue): return mockedValue
                case .useActual:
                    guard let lastPaymentItemAppleTransactionId: String = finalLatestPaymentItem?.appleTransactionId else {
                        return .nonOriginatingAccount
                    }
                    
                    let transactionIds: Set<String> = Set(finalEntitledTransactions.map { "\($0.id)" })
                    
                    return (transactionIds.contains(lastPaymentItemAppleTransactionId) ?
                        .originatingAccount :
                        .nonOriginatingAccount
                    )
            }
        }()
        
        /// A forced `success` loading state asserts that a fetch confirmed, so it has to say so here too.
        ///
        /// Without this the mock only half-applied: the screen showed a settled state while everything
        /// gating on `hasConfirmedStatusFetch` still read false, which is why the cancel action stayed
        /// unreachable from a mocked fixture. One fact, one lever - rather than a second mock for the
        /// timestamp that could then disagree with the loading state beside it.
        let finalLastConfirmedStatusFetchSeconds: UInt64 = {
            let existing: UInt64 = lastConfirmedStatusFetchSeconds.or(self.lastConfirmedStatusFetchSeconds)

            guard
                existing == 0,
                case .simulate(.success) = dependencies[feature: .mockCurrentUserSessionProLoadingState]
            else { return existing }

            return UInt64(dependencies.dateNow.timeIntervalSince1970)
        }()
        let finalAutoRenewing: Bool = {
            switch dependencies[feature: .mockCurrentUserSessionProAutoRenewing] {
                case .simulate(let mockedValue): return (mockedValue == .autoRenewing)
                case .useActual: return autoRenewing.or(self.autoRenewing)
            }
        }()
        let finalAutoRenewingInConfig: Bool = {
            switch dependencies[feature: .mockCurrentUserSessionProAutoRenewing] {
                case .simulate(let mockedValue): return (mockedValue == .autoRenewing)
                case .useActual: return autoRenewingInConfig.or(self.autoRenewingInConfig)
            }
        }()
        let finalRefundRequestedTimestampSeconds: UInt64 = refundRequestedTimestampSeconds.or(self.refundRequestedTimestampSeconds)
        let finalRefundingStatus: SessionPro.RefundingStatus = {
            switch dependencies[feature: .mockCurrentUserSessionProRefundingStatus] {
                case .simulate(let mockedValue): return mockedValue
                case .useActual:
                    /// Refund-pending is config-synced state now (not a per-payment backend field); the
                    /// manager reads `user_profile_get_refund_requested` into `refundRequestedTimestampSeconds`.
                    ///
                    /// Only Apple's refund sheet sets the flag, and it is one per account rather than per payment, so
                    /// it is honoured only while the latest payment is Apple's. Once another provider's payment is
                    /// the latest, the pending refund is not for the plan on screen. No payment item yet counts as
                    /// Apple's, as it does for the platform everywhere else.
                    return SessionPro.RefundingStatus(
                        finalStatus == .active &&
                        finalRefundRequestedTimestampSeconds > 0 &&
                        finalOriginatingPlatform == .iOS
                    )
            }
        }()
        
        return SessionPro.State(
            sessionProEnabled: dependencies[feature: .sessionProEnabled],
            buildVariant: finalBuildVariant,
            products: products.or(self.products),
            plans: plans.or(self.plans),
            entitledTransactions: finalEntitledTransactions,
            loadingState: finalLoadingState,
            status: finalStatus,
            proof: proof.or(self.proof),
            profileFeatures: profileFeatures.or(self.profileFeatures),
            autoRenewing: finalAutoRenewing,
            autoRenewingInConfig: finalAutoRenewingInConfig,
            accessExpiryTimestampSeconds: finalAccessExpiryTimestampSeconds,
            gracePeriodSeconds: gracePeriodSeconds.or(self.gracePeriodSeconds),
            refundRequestedTimestampSeconds: finalRefundRequestedTimestampSeconds,
            latestPaymentItem: finalLatestPaymentItem,
            originatingPlatform: finalOriginatingPlatform,
            originatingAccount: finalOriginatingAccount,
            refundingStatus: finalRefundingStatus,
            lastConfirmedStatusFetchSeconds: finalLastConfirmedStatusFetchSeconds
        )
    }
}

// MARK: - Convenience

extension SessionProUI.ClientPlatform {
    /// The originating platform the latest payment came from.
    ///
    /// **Note:** A provider with no store behind it — the Foundation's out-of-band grant, and any slug this
    /// build does not recognise — maps to `.nonStore` rather than to the running device. Attributing such a
    /// grant to Apple is worse than showing nothing: it reads as correct and sends the user to manage a
    /// subscription Apple never sold.
    ///
    /// `.none` deliberately still maps to `.iOS`. That case is the absence of a payment item rather than a
    /// known store-less provider, so the old fall-back-to-this-device behaviour is still the best guess and
    /// moving it would blank copy in states where nothing has been purchased yet.
    init(_ provider: Network.SessionPro.PaymentProvider?) {
        switch provider {
            case .playStore: self = .android
            case .stf: self = .nonStore(slug: Network.SessionPro.PaymentProvider.stf.code)
            case .other(let slug): self = .nonStore(slug: slug)
            case .appStore, .none: self = .iOS
        }
    }
}

// MARK: - SessionPro.MockState

internal extension SessionPro {
    struct MockState: ObservableKeyProvider {
        struct Info: Sendable, Equatable {
            let sessionProEnabled: Bool
            let mockBuildVariant: MockableFeature<BuildVariant>
            let mockProLoadingState: MockableFeature<SessionPro.LoadingState>
            let mockProBackendStatus: MockableFeature<Network.SessionPro.BackendUserProStatus>
            let mockAccessExpiryTimestamp: TimeInterval
            let mockOriginatingPlatform: MockableFeature<SessionProUI.ClientPlatform>
            let mockOriginatingAccount: MockableFeature<SessionPro.OriginatingAccount>
            let mockRefundingStatus: MockableFeature<SessionPro.RefundingStatus>
            let mockAutoRenewing: MockableFeature<SessionPro.MockAutoRenewing>
        }
        
        let previousInfo: Info?
        let info: Info
        
        var needsRefresh: Bool {
            guard let previousInfo else { return false }
            
            func changedToUseActual<T>(
                _ keyPath: KeyPath<Info, MockableFeature<T>>
            ) -> Bool {
                switch (previousInfo[keyPath: keyPath], self.info[keyPath: keyPath]) {
                    case (.simulate, .useActual): return true
                    default: return false
                }
            }
            
            return (
                (info.sessionProEnabled && !previousInfo.sessionProEnabled) ||
                changedToUseActual(\.mockBuildVariant) ||
                changedToUseActual(\.mockProLoadingState) ||
                changedToUseActual(\.mockProBackendStatus) ||
                changedToUseActual(\.mockOriginatingPlatform) ||
                changedToUseActual(\.mockOriginatingAccount) ||
                changedToUseActual(\.mockRefundingStatus) ||
                changedToUseActual(\.mockAutoRenewing) ||
                (previousInfo.mockAccessExpiryTimestamp > 0 && info.mockAccessExpiryTimestamp == 0)
            )
        }
        
        let observedKeys: Set<ObservableKey> = [
            .feature(.sessionProEnabled),
            .feature(.mockCurrentUserSessionProBuildVariant),
            .feature(.mockCurrentUserSessionProLoadingState),
            .feature(.mockCurrentUserSessionProBackendStatus),
            .feature(.mockCurrentUserAccessExpiryTimestamp),
            .feature(.mockCurrentUserSessionProOriginatingPlatform),
            .feature(.mockCurrentUserOriginatingAccount),
            .feature(.mockCurrentUserSessionProRefundingStatus),
            .feature(.mockCurrentUserSessionProAutoRenewing)
        ]
        
        init(previousInfo: Info? = nil, using dependencies: Dependencies) {
            self.previousInfo = previousInfo
            self.info = Info(
                sessionProEnabled: dependencies[feature: .sessionProEnabled],
                mockBuildVariant: dependencies[feature: .mockCurrentUserSessionProBuildVariant],
                mockProLoadingState: dependencies[feature: .mockCurrentUserSessionProLoadingState],
                mockProBackendStatus: dependencies[feature: .mockCurrentUserSessionProBackendStatus],
                mockAccessExpiryTimestamp: dependencies[feature: .mockCurrentUserAccessExpiryTimestamp],
                mockOriginatingPlatform: dependencies[feature: .mockCurrentUserSessionProOriginatingPlatform],
                mockOriginatingAccount: dependencies[feature: .mockCurrentUserOriginatingAccount],
                mockRefundingStatus: dependencies[feature: .mockCurrentUserSessionProRefundingStatus],
                mockAutoRenewing: dependencies[feature: .mockCurrentUserSessionProAutoRenewing]
            )
        }
    }
}


// MARK: - SessionPro.LoadingState

public extension FeatureStorage {
    static let mockCurrentUserSessionProLoadingState: FeatureConfig<MockableFeature<SessionPro.LoadingState>> = Dependencies.create(
        identifier: "mockCurrentUserSessionProLoadingState"
    )
}

extension SessionPro.LoadingState: MockableFeatureValue {
    public var rawValue: Int {
        switch self {
            case .loading: return 1
            case .error: return 2
            case .success: return 3
        }
    }

    public init?(rawValue: Int) {
        switch rawValue {
            case 1: self = .loading
            case 2: self = .error
            case 3: self = .success
            default: return nil
        }
    }

    public var title: String { "\(self)" }

    public var subtitle: String {
        switch self {
            case .loading: return "The UI state while we are waiting on the network response."
            case .error: return "The UI state when there was an error retrieving the users Pro status."
            case .success: return "The UI state once we have successfully retrieved the users Pro status."
        }
    }
}

// MARK: - SessionPro.MockProofValidity

public extension FeatureStorage {
    /// Mocks the **access** half of Pro - whether this device holds a usable proof - independently of
    /// `mockCurrentUserSessionProBackendStatus`, which mocks the **display** half.
    ///
    /// The two are separate levers on purpose. A mocked run holds no real proof, so before this existed the status
    /// mock was the only thing a test could set and it necessarily had to grant both - which made
    /// display-Active-without-access, the state the message-truncation bug lives in, unreachable by mock.
    static let mockCurrentUserSessionProProof: FeatureConfig<MockableFeature<SessionPro.MockProofValidity>> = Dependencies.create(
        identifier: "mockCurrentUserSessionProProof"
    )
}

public extension SessionPro {
    /// **Note:** Deliberately not an expiry or a revocation state - it answers only "does a valid proof exist", which is
    /// the whole of what the access check asks. Extend it rather than overloading `none` if a test ever needs to
    /// distinguish *why* a proof is unusable
    enum MockProofValidity: Sendable, Hashable, CaseIterable {
        case valid
        case none
    }
}

extension SessionPro.MockProofValidity: MockableFeatureValue {
    public var rawValue: Int {
        switch self {
            case .valid: return 1
            case .none: return 2
        }
    }

    public init?(rawValue: Int) {
        switch rawValue {
            case 1: self = .valid
            case 2: self = .none
            default: return nil
        }
    }

    public var title: String { "\(self)" }

    public var subtitle: String {
        switch self {
            case .valid: return "Behave as though a valid, unrevoked proof is held (grants Pro features)."
            case .none: return "Behave as though no usable proof is held (Pro features are withheld)."
        }
    }
}

// MARK: - Network.SessionPro.BackendUserProStatus

public extension FeatureStorage {
    static let mockCurrentUserSessionProBackendStatus: FeatureConfig<MockableFeature<Network.SessionPro.BackendUserProStatus>> = Dependencies.create(
        identifier: "mockCurrentUserSessionProBackendStatus"
    )
}

extension Network.SessionPro.BackendUserProStatus: @retroactive MockableFeatureValue {
    /// `.unknown` is a real-backend value deliberately excluded from `allCases`, so it isn't a mock-picker
    /// option and maps to `0` (no corresponding raw index); `init?(rawValue:)` only ever reconstructs the
    /// known `allCases` entries.
    public var rawValue: Int {
        switch self {
            case .never: return 1
            case .active: return 2
            case .expired: return 3
            case .unknown: return 0
        }
    }

    public init?(rawValue: Int) {
        switch rawValue {
            case 1: self = .never
            case 2: self = .active
            case 3: self = .expired
            default: return nil
        }
    }

    public var title: String { "\(self)" }

    public var subtitle: String {
        switch self {
            case .never: return "The user has never had Session Pro before."
            case .active: return "The user has an active Session Pro subscription."
            case .expired: return "The user's Session Pro subscription has expired."
            case .unknown(let code): return "Unrecognised backend status '\(code)' (treated as not-Pro)."
        }
    }
}

// MARK: - Access Expiry Timestamp

public extension FeatureStorage {
    static let mockCurrentUserAccessExpiryTimestamp: FeatureConfig<TimeInterval> = Dependencies.create(
        identifier: "mockCurrentUserAccessExpiryTimestamp"
    )
}

// MARK: - SessionProUI.ClientPlatform

public extension FeatureStorage {
    static let mockCurrentUserSessionProOriginatingPlatform: FeatureConfig<MockableFeature<SessionProUI.ClientPlatform>> = Dependencies.create(
        identifier: "mockCurrentUserSessionProOriginatingPlatform"
    )
}

extension SessionProUI.ClientPlatform: @retroactive CustomStringConvertible {
    public var description: String {
        switch self {
            case .iOS: return Constants.PaymentProvider.appStore.device
            case .android: return Constants.PaymentProvider.playStore.device
            case .nonStore(let slug): return Constants.PaymentProvider.nonStore(slug: slug).device
        }
    }
}

extension SessionProUI.ClientPlatform: @retroactive MockableFeatureValue {
    /// Only the Developer Settings mock stores this value, so every slug other than `stf` is stored as the
    /// unknown-provider mock.
    public var rawValue: Int {
        switch self {
            case .iOS: return 1
            case .android: return 2
            case .nonStore(slug: "stf"): return 3
            case .nonStore: return 4
        }
    }

    public init?(rawValue: Int) {
        switch rawValue {
            case 1: self = .iOS
            case 2: self = .android
            case 3: self = .nonStore(slug: "stf")
            case 4: self = .nonStore(slug: "unknown_provider")
            default: return nil
        }
    }

    /// **Note:** `.nonStore` cannot use `description` like the others — that resolves to the provider's
    /// device name, which for a store-less provider is the bare slug and would not say what the mock does.
    /// This is a developer-facing label for the debug menu, not user-facing copy.
    public var title: String {
        switch self {
            case .iOS, .android: return "\(self)"
            case .nonStore(slug: "stf"): return "Non-store"
            case .nonStore: return "Unknown provider"
        }
    }

    public var subtitle: String {
        switch self {
            case .iOS: return "The Session Pro subscription was originally purchased on an iOS device."
            case .android: return "The Session Pro subscription was originally purchased on an Android device."
            case .nonStore(slug: "stf"): return "Pro access was granted out-of-band with no store behind it (e.g. a Foundation grant), so there is no store to manage or refund it through."
            case .nonStore: return "Pro access came from a provider this build does not recognise, so every provider field shows its raw slug."
        }
    }
}

// MARK: - OriginatingAccount.OriginatingAccount

public extension FeatureStorage {
    static let mockCurrentUserOriginatingAccount: FeatureConfig<MockableFeature<SessionPro.OriginatingAccount>> = Dependencies.create(
        identifier: "mockCurrentUserOriginatingAccount"
    )
}

extension SessionPro.OriginatingAccount: MockableFeatureValue {
    public var rawValue: Int {
        switch self {
            case .originatingAccount: return 1
            case .nonOriginatingAccount: return 2
        }
    }

    public init?(rawValue: Int) {
        switch rawValue {
            case 1: self = .originatingAccount
            case 2: self = .nonOriginatingAccount
            default: return nil
        }
    }

    public var title: String { "\(self)" }

    public var subtitle: String {
        switch self {
            case .originatingAccount: return "The Session Pro subscription was originally purchased on the account currently logged in."
            case .nonOriginatingAccount: return "The Session Pro subscription was originally purchased on a different account."
        }
    }
}

// MARK: - BuildVariant

public extension FeatureStorage {
    static let mockCurrentUserSessionProBuildVariant: FeatureConfig<MockableFeature<BuildVariant>> = Dependencies.create(
        identifier: "mockCurrentUserSessionProBuildVariant"
    )
}

extension BuildVariant: @retroactive MockableFeatureValue {
    public var rawValue: Int {
        switch self {
            case .appStore: return 1
            case .development: return 2
            case .testFlight: return 3
            case .ipa: return 4
            case .apk: return 5
            case .fDroid: return 6
            case .huawei: return 7
        }
    }

    public init?(rawValue: Int) {
        switch rawValue {
            case 1: self = .appStore
            case 2: self = .development
            case 3: self = .testFlight
            case 4: self = .ipa
            case 5: self = .apk
            case 6: self = .fDroid
            case 7: self = .huawei
            default: return nil
        }
    }

    public var title: String { "\(self)" }

    public var subtitle: String {
        switch self {
            case .appStore: return "The app was installed via the App Store."
            case .development: return "The app is a development build."
            case .testFlight: return "The app was installed via TestFlight."
            case .ipa: return "The app was installed direcrtly as an IPA."

            case .apk: return "The app was installed directly as an APK."
            case .fDroid: return "The app was installed via fDroid."
            case .huawei: return "The app is a Huawei build."
        }
    }
}

// MARK: - SessionPro.MockQuickRefundWindow

public extension FeatureStorage {
    static let mockCurrentUserSessionProQuickRefundWindow: FeatureConfig<MockableFeature<SessionPro.MockQuickRefundWindow>> = Dependencies.create(
        identifier: "mockCurrentUserSessionProQuickRefundWindow"
    )
}

public extension SessionPro {
    /// Whether the store's own quick-refund window is still open, which is what decides between the
    /// <48h and >48h refund screens.
    ///
    /// **This only changes anything for a plan bought on Google Play.** The window is a Play concept - the
    /// backend gives a Play payment a 48 hour `platform_refund_expiry_ts`, whereas an App Store payment
    /// gets its own subscription expiry, so an Apple-originated plan's window is open for as long as the
    /// plan is. This client reads it because it has to render plans bought on Android, and the refund
    /// screen's copy switch short-circuits on `(.iOS, nonOriginatingAccount, _)` before the window is
    /// consulted at all.
    ///
    /// **Note:** Needed because the window is a property of the payment (`platformRefundExpiryTimestampSeconds`
    /// on the latest payment item) and a mocked run has no payment item, so it is always closed. That makes
    /// the >48h screens reachable by default and the <48h ones unreachable without this.
    enum MockQuickRefundWindow: Sendable, Hashable, CaseIterable {
        case open
        case closed
    }
}

extension SessionPro.MockQuickRefundWindow: MockableFeatureValue {
    public var rawValue: Int {
        switch self {
            case .open: return 1
            case .closed: return 2
        }
    }

    public init?(rawValue: Int) {
        switch rawValue {
            case 1: self = .open
            case 2: self = .closed
            default: return nil
        }
    }

    public var title: String { "\(self)" }

    public var subtitle: String {
        switch self {
            case .open: return "The store's quick-refund window is still open (the <48h refund screens)."
            case .closed: return "The quick-refund window has passed (the >48h refund screens)."
        }
    }
}

// MARK: - SessionPro.MockAutoRenewing

public extension FeatureStorage {
    static let mockCurrentUserSessionProAutoRenewing: FeatureConfig<MockableFeature<SessionPro.MockAutoRenewing>> = Dependencies.create(
        identifier: "mockCurrentUserSessionProAutoRenewing"
    )
}

public extension SessionPro {
    /// Whether the plan renews itself, which is the flag the "Pro auto-renewing in {time}" line, the
    /// renewal-unsuccessful state and the Cancel Pro Access action all read.
    ///
    /// **Note:** Its own mock rather than part of the backend-status mock, because the same status is
    /// both renewing and expiring depending on this - and because `autoRenewing` is otherwise only ever
    /// written by a `get_pro_status` response, which a mocked run never receives.
    enum MockAutoRenewing: Sendable, Hashable, CaseIterable {
        case autoRenewing
        case notAutoRenewing
    }
}

extension SessionPro.MockAutoRenewing: MockableFeatureValue {
    public var rawValue: Int {
        switch self {
            case .autoRenewing: return 1
            case .notAutoRenewing: return 2
        }
    }

    public init?(rawValue: Int) {
        switch rawValue {
            case 1: self = .autoRenewing
            case 2: self = .notAutoRenewing
            default: return nil
        }
    }

    public var title: String { "\(self)" }

    public var subtitle: String {
        switch self {
            case .autoRenewing: return "The plan renews itself; Cancel Pro Access is offered."
            case .notAutoRenewing: return "The plan runs to its end date; no cancel action is offered."
        }
    }
}

// MARK: - SessionPro.RefundingStatus

public extension FeatureStorage {
    static let mockCurrentUserSessionProRefundingStatus: FeatureConfig<MockableFeature<SessionPro.RefundingStatus>> = Dependencies.create(
        identifier: "mockCurrentUserSessionProRefundingStatus"
    )
}

extension SessionPro.RefundingStatus: MockableFeatureValue {
    public var rawValue: Int {
        switch self {
            case .notRefunding: return 1
            case .refunding: return 2
        }
    }

    public init?(rawValue: Int) {
        switch rawValue {
            case 1: self = .notRefunding
            case 2: self = .refunding
            default: return nil
        }
    }

    public var title: String { "\(self)" }

    public var subtitle: String {
        switch self {
            case .notRefunding: return "The Session Pro subscription does not currently have a pending refund."
            case .refunding: return "The Session Pro subscription currently has a pending refund."
        }
    }
}
