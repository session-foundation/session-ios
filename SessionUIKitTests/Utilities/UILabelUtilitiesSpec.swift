// Copyright © 2026 Session Technology Foundation. All rights reserved.

import UIKit

import Quick
import Nimble

@testable import SessionUIKit

class UILabelUtilitiesSpec: QuickSpec {
    override class func spec() {
        // MARK: - a UILabel
        describe("a UILabel") {
            let font: UIFont = .systemFont(ofSize: 16)
            
            func makeAttachment() -> NSAttributedString {
                let attachment: NSTextAttachment = NSTextAttachment(
                    image: UIGraphicsImageRenderer(size: CGSize(width: 40, height: 18)).image { _ in }
                )
                attachment.bounds = CGRect(x: 0, y: 0, width: 40, height: 18)
                
                return NSAttributedString(attachment: attachment)
            }
            
            // MARK: -- finds an attachment in the middle of centred text
            it("finds an attachment in the middle of centred text") {
                let label: UILabel = UILabel(frame: CGRect(x: 0, y: 0, width: 300, height: 60))
                label.textAlignment = .center
                
                let text: NSMutableAttributedString = NSMutableAttributedString(string: "Create ", attributes: [.font: font])
                text.append(makeAttachment())
                text.append(NSAttributedString(string: " Group", attributes: [.font: font]))
                label.attributedText = text
                
                let leadingWidth: CGFloat = ("Create " as NSString).size(withAttributes: [.font: font]).width
                let trailingWidth: CGFloat = (" Group" as NSString).size(withAttributes: [.font: font]).width
                let expectedMinX: CGFloat = ((300 - (leadingWidth + 40 + trailingWidth)) / 2) + leadingWidth
                let frame: CGRect? = label.firstAttachmentFrame()
                
                expect(frame?.minX).to(beCloseTo(expectedMinX, within: 2))
                expect(frame?.width).to(beCloseTo(40, within: 1))
                expect(frame.map { label.bounds.contains($0) }).to(beTrue())
                expect(frame?.midY).to(beCloseTo(30, within: 4))
            }
            
            // MARK: -- finds an attachment after leading-aligned text
            it("finds an attachment after leading-aligned text") {
                let label: UILabel = UILabel(frame: CGRect(x: 0, y: 0, width: 300, height: 30))
                label.textAlignment = .left
                
                let text: NSMutableAttributedString = NSMutableAttributedString(string: "Choir ", attributes: [.font: font])
                text.append(makeAttachment())
                label.attributedText = text
                
                expect(label.firstAttachmentFrame()?.minX).to(beCloseTo(
                    ("Choir " as NSString).size(withAttributes: [.font: font]).width,
                    within: 2
                ))
            }
            
            // MARK: -- has no attachment frame for plain text
            it("has no attachment frame for plain text") {
                let label: UILabel = UILabel(frame: CGRect(x: 0, y: 0, width: 300, height: 30))
                label.text = "Create"
                
                expect(label.firstAttachmentFrame()).to(beNil())
            }
        }
    }
}
