// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.

import UIKit

public enum QRCode {
    /// Generating a code takes up to a second on older devices, so keep the results for screens that show the same code again
    ///
    /// **Note:** Each image is several MB (an account ID's is about 1350px square at @3x), so the cache is bounded by size
    private static let cache: NSCache<NSString, UIImage> = {
        let cache: NSCache<NSString, UIImage> = NSCache()
        cache.totalCostLimit = (32 * 1024 * 1024)
        
        return cache
    }()
    
    /// Returns the previously generated image for these inputs, if there is one, without generating it
    public static func cachedImage(for string: String, hasBackground: Bool, iconName: String?) -> UIImage? {
        return cache.object(forKey: cacheKey(for: string, hasBackground: hasBackground, iconName: iconName))
    }
    
    /// Generates a QRCode with a logo in the middle for the give string
    ///
    /// Pass `shouldCache: false` for sensitive values (eg. the recovery password) so neither the value nor its image outlive the
    /// screen showing them
    ///
    /// **Note:** If the `hasBackground` value is true then the QRCode will be black and white and
    /// the `withRenderingMode(.alwaysTemplate)` won't work correctly on some iOS versions (eg. iOS 16)
    public static func generate(for string: String, hasBackground: Bool, iconName: String?, shouldCache: Bool = true) -> UIImage {
        guard shouldCache else { return createImage(for: string, hasBackground: hasBackground, iconName: iconName) }
        
        let key: NSString = cacheKey(for: string, hasBackground: hasBackground, iconName: iconName)
        
        if let cachedImage: UIImage = cache.object(forKey: key) {
            return cachedImage
        }
        
        let image: UIImage = createImage(for: string, hasBackground: hasBackground, iconName: iconName)
        
        /// Don't cache an image that failed to render (eg. because memory was low) or it would be shown even once memory recovers
        guard let cgImage: CGImage = image.cgImage else { return image }
        
        cache.setObject(image, forKey: key, cost: (cgImage.bytesPerRow * cgImage.height))
        
        return image
    }
    
    // stringlint:ignore_contents
    private static func cacheKey(for string: String, hasBackground: Bool, iconName: String?) -> NSString {
        return "\(string)|\(hasBackground)|\(iconName ?? "")" as NSString
    }
    
    // stringlint:ignore_contents
    internal static func createImage(
        for string: String,
        hasBackground: Bool,
        iconName: String?,
        createContext: (_ pixelWidth: Int, _ pixelHeight: Int) -> CGContext? = createBitmapContext
    ) -> UIImage {
        // 1. Create QR code data
        guard let data = string.data(using: .utf8),
              let qrFilter = CIFilter(name: "CIQRCodeGenerator") else {
            return UIImage()
        }

        qrFilter.setValue(data, forKey: "inputMessage")
        qrFilter.setValue("H", forKey: "inputCorrectionLevel") // High error correction for embedded icon
        guard var qrCIImage = qrFilter.outputImage else { return UIImage() }

        // 2. Optional coloring
        if hasBackground {
            if let colorFilter = CIFilter(name: "CIFalseColor") {
                colorFilter.setValue(qrCIImage, forKey: "inputImage")
                colorFilter.setValue(CIColor(color: .black), forKey: "inputColor0")
                colorFilter.setValue(CIColor(color: .white), forKey: "inputColor1")
                qrCIImage = colorFilter.outputImage ?? qrCIImage
            }
        } else {
            if let invertFilter = CIFilter(name: "CIColorInvert"),
               let maskFilter = CIFilter(name: "CIMaskToAlpha") {
                invertFilter.setValue(qrCIImage, forKey: "inputImage")
                maskFilter.setValue(invertFilter.outputImage, forKey: "inputImage")
                qrCIImage = maskFilter.outputImage ?? qrCIImage
            }
        }

        // 3. Scale CIImage to high resolution
        let scaleX: CGFloat = 10.0
        let scaleTransform = CGAffineTransform(scaleX: scaleX, y: scaleX)
        let scaledCIImage = qrCIImage.transformed(by: scaleTransform)
        let qrUIImage = UIImage(ciImage: scaledCIImage)

        // 4. Draw final image
        //
        // We create the bitmap context ourselves because `UIGraphicsBeginImageContextWithOptions` crashes (with an assertion)
        // when it can't allocate the bitmap, which happens when memory is low, whereas we can return an empty image instead
        let size = qrUIImage.size
        let scale: CGFloat = UIGraphicsImageRendererFormat.preferred().scale
        let pixelWidth: Int = Int(ceil(size.width * scale))
        let pixelHeight: Int = Int(ceil(size.height * scale))
        
        guard
            pixelWidth > 0,
            pixelHeight > 0,
            let context: CGContext = createContext(pixelWidth, pixelHeight)
        else { return UIImage() }
        
        // Match UIKit's drawing coordinates (origin at the top left, measured in points)
        context.translateBy(x: 0, y: CGFloat(pixelHeight))
        context.scaleBy(x: scale, y: -scale)
        UIGraphicsPushContext(context)
        qrUIImage.draw(in: CGRect(origin: .zero, size: size))

        // 5. Add icon with white background + 4pt padding
        if
            let iconName = iconName,
            let icon: UIImage = UIImage(named: iconName)
        {
            let iconPercent: CGFloat = 0.2
            let iconSize: CGSize = CGSize(
                width: size.width * iconPercent,
                height: icon.size.height * (size.width * iconPercent) / icon.size.width
            )
            let iconRect = CGRect(
                x: (size.width - iconSize.width) / 2,
                y: (size.height - iconSize.height) / 2,
                width: iconSize.width,
                height: iconSize.height
            )

            // Clear the area under the icon
            if let ctx = UIGraphicsGetCurrentContext() {
                ctx.clear(iconRect)
            }

            // Draw the icon over the transparent hole
            icon.draw(in: iconRect)
        }

        UIGraphicsPopContext()

        guard let finalImage: CGImage = context.makeImage() else { return UIImage() }
        
        return UIImage(cgImage: finalImage, scale: scale, orientation: .up)
    }
    
    internal static func createBitmapContext(pixelWidth: Int, pixelHeight: Int) -> CGContext? {
        return CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: (CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        )
    }
    
    public static func qrCodeImageWithBackground(
        image: UIImage,
        size: CGSize? = nil,
        insets: UIEdgeInsets = .zero
    ) -> UIImage {
        let backgroundColor: UIColor = .white
        let tintColor: UIColor = .classicDark1
        
        let outputSize = size ?? image.size
        let renderer = UIGraphicsImageRenderer(size: outputSize)

        return renderer.image { context in
            // Fill background
            backgroundColor.setFill()
            context.fill(CGRect(origin: .zero, size: outputSize))

            // Apply tint using template rendering
            tintColor.setFill()
            let templateImage = image.withRenderingMode(.alwaysTemplate)

            let imageRect = CGRect(
                x: insets.left,
                y: insets.top,
                width: outputSize.width - insets.left - insets.right,
                height: outputSize.height - insets.top - insets.bottom
            )

            templateImage.draw(in: imageRect)
        }
    }
}
