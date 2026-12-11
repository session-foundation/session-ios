// Copyright © 2026 Session Technology Foundation. All rights reserved.

import UIKit
import Quick
import Nimble

@testable import SessionUIKit

class QRCodeSpec: QuickSpec {
    override class func spec() {
        // MARK: - a QRCode
        describe("a QRCode") {
            // MARK: -- only generates an image once for the same input
            it("only generates an image once for the same input") {
                let accountId: String = "05\(String(repeating: "a", count: 64))"
                let start: CFTimeInterval = CACurrentMediaTime()
                let first: UIImage? = QRCode.generate(for: accountId, hasBackground: false, iconName: "SessionWhite40")
                let firstDuration: CFTimeInterval = (CACurrentMediaTime() - start)
                let images: [UIImage?] = (0..<20).map { _ in
                    QRCode.generate(for: accountId, hasBackground: false, iconName: "SessionWhite40")
                }
                let repeatDuration: CFTimeInterval = (CACurrentMediaTime() - start - firstDuration)
                print("[QRCodeSpec] first generate \(Int(firstDuration * 1000))ms, 20 more \(Int(repeatDuration * 1000))ms")
                
                expect(first).toNot(beNil())
                expect(images.allSatisfy { $0 === first }).to(beTrue())
            }
            
            // MARK: -- creates a QRCodeView without generating on the calling thread
            it("creates a QRCodeView without generating on the calling thread") {
                /// `QRCodeView` is created inside its parent's `body`, so generating there blocks the main thread
                let start: CFTimeInterval = CACurrentMediaTime()
                let view: QRCodeView = QRCodeView(
                    string: "05\(String(repeating: "d", count: 64))",
                    hasBackground: false,
                    logo: "SessionWhite40",
                    themeStyle: .dark
                )
                let duration: CFTimeInterval = (CACurrentMediaTime() - start)
                print("[QRCodeSpec] QRCodeView init \(Int(duration * 1000))ms")
                
                expect(duration).to(beLessThan(0.01))
                expect(view.themeStyle).to(equal(.dark))
            }
            
            // MARK: -- generates a different image for different input
            it("generates a different image for different input") {
                let first: UIImage? = QRCode.generate(for: "05\(String(repeating: "b", count: 64))", hasBackground: false, iconName: nil)
                let second: UIImage? = QRCode.generate(for: "05\(String(repeating: "c", count: 64))", hasBackground: false, iconName: nil)
                let third: UIImage? = QRCode.generate(for: "05\(String(repeating: "b", count: 64))", hasBackground: true, iconName: nil)
                
                expect(first).toNot(beNil())
                expect(first).toNot(beIdenticalTo(second))
                expect(first).toNot(beIdenticalTo(third))
            }
            
            // MARK: -- does not keep an image generated with shouldCache false
            it("does not keep an image generated with shouldCache false") {
                let recoveryPassword: String = String(repeating: "e", count: 64)
                let image: UIImage? = QRCode.generate(for: recoveryPassword, hasBackground: false, iconName: nil, shouldCache: false)
                
                expect(image?.size.width).to(beGreaterThan(0))
                expect(QRCode.cachedImage(for: recoveryPassword, hasBackground: false, iconName: nil)).to(beNil())
            }
            
            // MARK: -- does not keep every image it generates
            it("does not keep every image it generates") {
                let accountIds: [String] = (0..<12).map { "05\(String(format: "%064lx", 0x5eed00 + $0))" }
                accountIds.forEach { _ = QRCode.generate(for: $0, hasBackground: false, iconName: "SessionWhite40") }
                let cachedCount: Int = accountIds
                    .filter { QRCode.cachedImage(for: $0, hasBackground: false, iconName: "SessionWhite40") != nil }
                    .count
                print("[QRCodeSpec] \(cachedCount) of \(accountIds.count) generated images still cached")
                
                expect(cachedCount).to(beLessThan(accountIds.count))
                expect(QRCode.cachedImage(for: accountIds.last!, hasBackground: false, iconName: "SessionWhite40")).toNot(beNil())
            }
            
            // MARK: -- returns nil when the bitmap can't be created
            it("returns nil when the bitmap can't be created") {
                /// `UIGraphicsBeginImageContextWithOptions` used to crash here when memory was low
                let image: UIImage? = QRCode.createImage(
                    for: "05\(String(repeating: "f", count: 64))",
                    hasBackground: false,
                    iconName: "SessionWhite40",
                    createContext: { _, _ in nil }
                )
                
                expect(image).to(beNil())
            }
            
            // MARK: -- draws the same image as UIKit's image context did
            it("draws the same image as UIKit's image context did") {
                let accountId: String = "05\(String(repeating: "1", count: 64))"
                
                for hasBackground in [false, true] {
                    let image: UIImage? = QRCode.createImage(for: accountId, hasBackground: hasBackground, iconName: "SessionWhite40")
                    let reference: UIImage? = referenceImage(for: accountId, hasBackground: hasBackground, iconName: "SessionWhite40")
                    
                    expect(image).toNot(beNil())
                    expect(image?.size).to(equal(reference?.size))
                    expect(image?.scale).to(equal(reference?.scale))
                    expect(maxChannelDifference(image?.cgImage, reference?.cgImage)).to(beLessThanOrEqualTo(2))
                }
            }
        }
    }
}

// MARK: - Test Helpers

/// The drawing `QRCode.createImage` did before it created its own bitmap context
private func referenceImage(for string: String, hasBackground: Bool, iconName: String?) -> UIImage? {
    guard
        let data: Data = string.data(using: .utf8),
        let qrFilter: CIFilter = CIFilter(name: "CIQRCodeGenerator")
    else { return nil }
    
    qrFilter.setValue(data, forKey: "inputMessage")
    qrFilter.setValue("H", forKey: "inputCorrectionLevel")
    
    guard var qrCIImage: CIImage = qrFilter.outputImage else { return nil }
    
    if hasBackground {
        if let colorFilter: CIFilter = CIFilter(name: "CIFalseColor") {
            colorFilter.setValue(qrCIImage, forKey: "inputImage")
            colorFilter.setValue(CIColor(color: .black), forKey: "inputColor0")
            colorFilter.setValue(CIColor(color: .white), forKey: "inputColor1")
            qrCIImage = colorFilter.outputImage ?? qrCIImage
        }
    } else if
        let invertFilter: CIFilter = CIFilter(name: "CIColorInvert"),
        let maskFilter: CIFilter = CIFilter(name: "CIMaskToAlpha")
    {
        invertFilter.setValue(qrCIImage, forKey: "inputImage")
        maskFilter.setValue(invertFilter.outputImage, forKey: "inputImage")
        qrCIImage = maskFilter.outputImage ?? qrCIImage
    }
    
    let qrUIImage: UIImage = UIImage(ciImage: qrCIImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10)))
    let size: CGSize = qrUIImage.size
    UIGraphicsBeginImageContextWithOptions(size, false, 0.0)
    defer { UIGraphicsEndImageContext() }
    qrUIImage.draw(in: CGRect(origin: .zero, size: size))
    
    if let iconName: String = iconName, let icon: UIImage = UIImage(named: iconName) {
        let iconSize: CGSize = CGSize(
            width: size.width * 0.2,
            height: icon.size.height * (size.width * 0.2) / icon.size.width
        )
        let iconRect: CGRect = CGRect(
            x: (size.width - iconSize.width) / 2,
            y: (size.height - iconSize.height) / 2,
            width: iconSize.width,
            height: iconSize.height
        )
        UIGraphicsGetCurrentContext()?.clear(iconRect)
        icon.draw(in: iconRect)
    }
    
    return UIGraphicsGetImageFromCurrentImageContext()
}

/// The largest difference in any channel of any pixel, after drawing both images into the same RGBA format (`Int.max` if they
/// can't be compared)
private func maxChannelDifference(_ lhs: CGImage?, _ rhs: CGImage?) -> Int {
    guard let lhs: CGImage = lhs, let rhs: CGImage = rhs, lhs.width == rhs.width, lhs.height == rhs.height else {
        return Int.max
    }
    
    func pixels(_ image: CGImage) -> [UInt8] {
        var result: [UInt8] = [UInt8](repeating: 0, count: (image.width * image.height * 4))
        result.withUnsafeMutableBytes { buffer in
            let context: CGContext? = CGContext(
                data: buffer.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: (image.width * 4),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        
        return result
    }
    
    return zip(pixels(lhs), pixels(rhs)).reduce(0) { result, pair in max(result, abs(Int(pair.0) - Int(pair.1))) }
}
