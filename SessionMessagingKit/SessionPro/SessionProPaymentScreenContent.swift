// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import SwiftUI
import SessionUIKit
import SessionUtilitiesKit

extension SessionProPaymentScreenContent {
    public class ViewModel: ObservableObject, ViewModelType {
        @Published public var dataModel: DataModel
        public var dateNow: Date { dependencies.dateNow }
        public var errorString: String?
        public var isFromBottomSheet: Bool
        
        private var dependencies: Dependencies
        
        public init(dataModel: DataModel, isFromBottomSheet: Bool, using dependencies: Dependencies) {
            self.dependencies = dependencies
            self.dataModel = dataModel
            self.isFromBottomSheet = isFromBottomSheet
        }
        
        @MainActor public func purchase(planInfo: SessionProPlanInfo) async throws -> PaymentStatus {
            do {
                try await Task.detached(priority: .userInitiated) { [dependencies] in
                    try await dependencies[singleton: .sessionProManager].purchasePro(
                        productId: planInfo.id
                    )
                }.value
                
                guard !dependencies[feature: .fakeAppleSubscriptionForDev] else { return .dev }
                return .success(expirationTimestampSeconds: dependencies[singleton: .sessionProManager].currentUserCurrentProState.accessExpiryTimestampSeconds)
            } catch {
                switch error {
                    case SessionProError.purchasePending: return .pending
                    case SessionProError.purchaseCancelled: return .cancelled
                    case SessionProError.purchaseBelongsToAnotherAccount: return .belongsToAnotherAccount
                    default: throw error
                }
            }
        }
        
        @MainActor public func cancelPro(scene: UIWindowScene?) async throws {
            guard let scene else {
                Log.error(.sessionPro, "Failed to being refund request: Unable to get UIWindowScene")
                throw SessionProError.windowSceneRequired
            }
            
            try await dependencies[singleton: .sessionProManager].cancelPro(scene: scene)
        }
        
        @MainActor public func requestRefund(scene: UIWindowScene?) async throws {
            guard let scene else {
                Log.error(.sessionPro, "Failed to being refund request: Unable to get UIWindowScene")
                throw SessionProError.windowSceneRequired
            }
            
            /// Dismissing Apple's refund sheet is the user's choice rather than a failure, so the screen is left as it was
            /// and no error is shown.
            do {
                try await dependencies[singleton: .sessionProManager].requestRefund(scene: scene)
            }
            catch SessionProError.refundCancelled { return }
            
            let updatedProState: SessionPro.State = dependencies[singleton: .sessionProManager].currentUserCurrentProState
            let nowMs: UInt64 = await dependencies.networkOffsetTimestampMs()
            self.dataModel = DataModel(
                flow: .init(
                    state: updatedProState,
                    nowSeconds: (nowMs / 1000),
                    using: dependencies
                ),
                plans: updatedProState.plans.map { SessionProPlanInfo(plan: $0) }
            )
        }
        
        public func openURL(_ url: URL) {
            dependencies[singleton: .appContext].openUrl(url)
        }
    }
}
