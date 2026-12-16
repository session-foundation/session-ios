// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import Quick
import Nimble

@testable import Session

class AnimatedDisplayPictureGateSpec: QuickSpec {
    override class func spec() {
        func canSave(isSessionProEnabled: Bool = true, planIsActive: Bool, hasProAccess: Bool) -> Bool {
            return SettingsViewModel.canSaveAnimatedDisplayPicture(
                isSessionProEnabled: isSessionProEnabled,
                planIsActive: planIsActive,
                hasProAccess: hasProAccess
            )
        }

        // MARK: - the animated display picture gate
        describe("the animated display picture gate") {
            // MARK: -- allows a user whose plan reads active and who holds a usable proof
            it("allows a user whose plan reads active and who holds a usable proof") {
                expect(canSave(planIsActive: true, hasProAccess: true)).to(beTrue())
            }

            // MARK: -- allows a user whose plan reads active before their proof arrives
            it("allows a user whose plan reads active before their proof arrives") {
                expect(canSave(planIsActive: true, hasProAccess: false)).to(beTrue())
            }

            // MARK: -- allows a user whose plan reads expired while their proof is still usable
            it("allows a user whose plan reads expired while their proof is still usable") {
                expect(canSave(planIsActive: false, hasProAccess: true)).to(beTrue())
            }

            // MARK: -- refuses a user with neither an active plan nor a usable proof
            it("refuses a user with neither an active plan nor a usable proof") {
                expect(canSave(planIsActive: false, hasProAccess: false)).to(beFalse())
            }

            // MARK: -- allows anyone when Session Pro is disabled
            it("allows anyone when Session Pro is disabled") {
                expect(canSave(isSessionProEnabled: false, planIsActive: false, hasProAccess: false)).to(beTrue())
            }
        }
    }
}
