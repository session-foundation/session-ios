// Copyright © 2026 Session Technology Foundation. All rights reserved.

import UIKit
import Quick
import Nimble
import SessionUIKit
import SessionUtilitiesKit
import TestUtilities

@testable import Session

class SessionCellAccessoryViewSpec: AsyncSpec {
    override class func spec() {
        // MARK: Configuration

        @TestState var dependencies: TestDependencies! = TestDependencies()

        /// This lays out a row like the Edit Group row for a member who has not yet accepted their invite, which shows
        /// a "Resend" label beside the selection radio, and returns the cell along with the label and radio views
        @MainActor func resendAndRadioViews(
            width: CGFloat,
            labelAccessibility: Accessibility? = nil,
            radioAccessibility: Accessibility? = nil
        ) -> (cell: SessionCell, label: UIView, radio: UIView)? {
            let cell: SessionCell = SessionCell(style: .default, reuseIdentifier: nil)
            cell.frame = CGRect(x: 0, y: 0, width: width, height: 100)
            cell.update(
                with: SessionCell.Info(
                    id: EditGroupViewModel.TableItem.member("05\(TestConstants.publicKey)"),
                    title: SessionCell.TextInfo("TestUser", font: .title),
                    trailingAccessory: .highlightingBackgroundLabelAndRadio(
                        title: "resend".localized(),
                        isSelected: false,
                        labelAccessibility: labelAccessibility,
                        radioAccessibility: radioAccessibility
                    )
                ),
                tableSize: CGSize(width: width, height: 800),
                using: dependencies
            )
            cell.setNeedsLayout()
            cell.layoutIfNeeded()

            guard
                let container: UIView = cell.trailingAccessoryView.subviews.first,
                let label: SessionHighlightingBackgroundLabel = container.subviews.first as? SessionHighlightingBackgroundLabel,
                let radio: UIView = container.subviews.last
            else { return nil }

            return (cell, label, radio)
        }

        // MARK: - a SessionCell with a label and radio trailing accessory
        describe("a SessionCell with a label and radio trailing accessory") {
            // MARK: -- places the label before the radio without overlapping it
            it("places the label before the radio without overlapping it") {
                let frames: (label: CGRect, radio: CGRect)? = await MainActor.run {
                    guard let views = resendAndRadioViews(width: 390) else { return nil }

                    return (
                        label: views.label.convert(views.label.bounds, to: views.cell),
                        radio: views.radio.convert(views.radio.bounds, to: views.cell)
                    )
                }

                expect(frames?.label.width).to(beGreaterThan(0))
                expect(frames?.radio.width).to(beGreaterThan(0))
                expect(frames?.label.intersects(frames?.radio ?? .zero)).to(beFalse())
                expect(frames?.label.maxX).to(beLessThanOrEqualTo(frames?.radio.minX ?? 0))
            }

            // MARK: -- gives the label and the radio their own accessibility
            it("gives the label and the radio their own accessibility") {
                let values: [String?]? = await MainActor.run {
                    guard
                        let views = resendAndRadioViews(
                            width: 390,
                            labelAccessibility: Accessibility(identifier: "Label id", label: "Label text"),
                            radioAccessibility: Accessibility(identifier: "Radio id", label: "Radio text")
                        )
                    else { return nil }

                    return [
                        views.label.accessibilityIdentifier,
                        views.label.accessibilityLabel,
                        views.radio.accessibilityIdentifier,
                        views.radio.accessibilityLabel
                    ]
                }

                expect(values).to(equal(["Label id", "Label text", "Radio id", "Radio text"]))
            }
        }
    }
}
