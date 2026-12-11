// Copyright © 2026 Session Technology Foundation. All rights reserved.

import UIKit
import ImageIO
import UniformTypeIdentifiers
import Quick
import Nimble

@testable import SessionUIKit

class ImageDataManagerSpec: AsyncSpec {
    override class func spec() {
        // MARK: Configuration
        
        let frameCount: Int = 20
        let frameSize: Int = 100
        let plentyOfMemory: Int = (1 << 40)
        
        /// A synthetic animated GIF with enough frames for the loader to measure decode time before buffering
        func makeAnimatedSource() -> CGImageSource? {
            return makeAnimatedData(frameCount: frameCount, frameSize: frameSize)
                .map { CGImageSourceCreateWithData($0 as CFData, nil) } ?? nil
        }
        
        func makeAnimatedData(frameCount: Int, frameSize: Int) -> Data? {
            let data: NSMutableData = NSMutableData()
            
            guard
                let destination: CGImageDestination = CGImageDestinationCreateWithData(
                    data as CFMutableData,
                    UTType.gif.identifier as CFString,
                    frameCount,
                    nil
                )
            else { return nil }
            
            for index in 0..<frameCount {
                let context: CGContext? = CGContext(
                    data: nil,
                    width: frameSize,
                    height: frameSize,
                    bitsPerComponent: 8,
                    bytesPerRow: (frameSize * 4),
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
                context?.setFillColor(UIColor(white: (CGFloat(index) / CGFloat(frameCount)), alpha: 1).cgColor)
                context?.fill(CGRect(x: 0, y: 0, width: frameSize, height: frameSize))
                
                guard let frame: CGImage = context?.makeImage() else { return nil }
                
                CGImageDestinationAddImage(
                    destination,
                    frame,
                    [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.05]] as CFDictionary
                )
            }
            
            guard CGImageDestinationFinalize(destination) else { return nil }
            
            return data as Data
        }
        
        /// Reports plenty of memory for the first `count` checks and none after that
        func memoryRunningOut(after count: Int) -> @Sendable () -> Int? {
            let checks: Counter = Counter()
            
            return { (checks.increment() <= count ? plentyOfMemory : 0) }
        }
        
        /// Allows the first `count` allocation checks and refuses the rest
        func allocationsFailing(after count: Int) -> @Sendable (Int) -> Bool {
            let checks: Counter = Counter()
            
            return { _ in (checks.increment() <= count) }
        }
        
        func loadAllFrames(
            availableMemory: @escaping @Sendable () -> Int?,
            canAllocate: @escaping @Sendable (Int) -> Bool = { _ in true }
        ) async -> ImageDataManager.FrameBuffer? {
            guard let source: CGImageSource = makeAnimatedSource() else { return nil }
            
            let buffer: ImageDataManager.FrameBuffer? = await ImageDataManager.createBuffer(
                source,
                orientation: .up,
                sourceWidth: frameSize,
                sourceHeight: frameSize,
                availableMemory: availableMemory,
                canAllocate: canAllocate
            )
            _ = await buffer?.stream.first(where: { $0 == .completed })
            
            return buffer
        }
        
        /// A buffer for a synthetic GIF, which hasn't started loading its other frames yet
        func makeBuffer(frameCount: Int, frameSize: Int) async -> ImageDataManager.FrameBuffer? {
            guard
                let data: Data = makeAnimatedData(frameCount: frameCount, frameSize: frameSize),
                let source: CGImageSource = CGImageSourceCreateWithData(data as CFData, nil)
            else { return nil }
            
            return await ImageDataManager.createBuffer(
                source,
                orientation: .up,
                sourceWidth: frameSize,
                sourceHeight: frameSize,
                availableMemory: { plentyOfMemory }
            )
        }
        
        func loadedFrameIndexes(in buffer: ImageDataManager.FrameBuffer?) -> [Int] {
            guard let buffer: ImageDataManager.FrameBuffer = buffer else { return [] }
            
            return (0..<buffer.frameCount).filter { buffer.getFrame(at: $0) != nil }
        }
        
        // MARK: - an ImageDataManager
        describe("an ImageDataManager") {
            // MARK: -- when checking whether there is memory to decode
            context("when checking whether there is memory to decode") {
                // MARK: ---- assumes there is enough when the available memory is unknown
                it("assumes there is enough when the available memory is unknown") {
                    expect(ImageDataManager.hasMemoryToDecode(sourceWidth: 4000, sourceHeight: 4000, availableMemory: nil))
                        .to(beTrue())
                }
                
                // MARK: ---- requires room for three times the canvas
                it("requires room for three times the canvas") {
                    /// 1000x1000 at 4 bytes per pixel is 4MB, so decoding needs 12MB within 80% of what's available
                    expect(ImageDataManager.hasMemoryToDecode(sourceWidth: 1000, sourceHeight: 1000, availableMemory: 16_000_000))
                        .to(beTrue())
                    expect(ImageDataManager.hasMemoryToDecode(sourceWidth: 1000, sourceHeight: 1000, availableMemory: 15_000_000))
                        .to(beFalse())
                }
            }
            
            // MARK: -- when checking whether a canvas sized block can be allocated
            context("when checking whether a canvas sized block can be allocated") {
                // MARK: ---- succeeds for a block that fits
                it("succeeds for a block that fits") {
                    expect(ImageDataManager.canAllocate(byteCount: (1000 * 1000 * 4))).to(beTrue())
                }
                
                // MARK: ---- fails for a block larger than the address space
                it("fails for a block larger than the address space") {
                    expect(ImageDataManager.canAllocate(byteCount: Int.max)).to(beFalse())
                }
                
                // MARK: ---- treats an empty canvas as allocatable
                it("treats an empty canvas as allocatable") {
                    expect(ImageDataManager.canAllocate(byteCount: 0)).to(beTrue())
                }
            }
            
            // MARK: -- when loading an animated image
            context("when loading an animated image") {
                // MARK: ---- decodes every frame when there is enough memory
                it("decodes every frame when there is enough memory") {
                    let buffer: ImageDataManager.FrameBuffer? = await loadAllFrames(availableMemory: { plentyOfMemory })
                    
                    expect(buffer?.frameCount).to(equal(frameCount))
                    expect(buffer?.isComplete).to(beTrue())
                    expect(loadedFrameIndexes(in: buffer)).to(equal(Array(0..<frameCount)))
                }
                
                // MARK: ---- stops decoding and keeps the loaded frames when memory runs low
                it("stops decoding and keeps the loaded frames when memory runs low") {
                    /// One check for the first frame then one before each of the next four
                    let buffer: ImageDataManager.FrameBuffer? = await loadAllFrames(availableMemory: memoryRunningOut(after: 5))
                    
                    expect(buffer?.frameCount).to(equal(frameCount))
                    expect(buffer?.isComplete).to(beTrue())
                    expect(loadedFrameIndexes(in: buffer)).to(equal([0, 1, 2, 3, 4]))
                }
                
                // MARK: ---- stops decoding when a canvas sized block can't be allocated
                it("stops decoding when a canvas sized block can't be allocated") {
                    /// Plenty of memory below the limit, but the address space has no room after five checks
                    let buffer: ImageDataManager.FrameBuffer? = await loadAllFrames(
                        availableMemory: { plentyOfMemory },
                        canAllocate: allocationsFailing(after: 5)
                    )
                    
                    expect(buffer?.isComplete).to(beTrue())
                    expect(loadedFrameIndexes(in: buffer)).to(equal([0, 1, 2, 3, 4]))
                }
                
                // MARK: ---- decodes no further frames when memory is already low after the first
                it("decodes no further frames when memory is already low after the first") {
                    let buffer: ImageDataManager.FrameBuffer? = await loadAllFrames(availableMemory: memoryRunningOut(after: 1))
                    
                    expect(buffer?.isComplete).to(beTrue())
                    expect(loadedFrameIndexes(in: buffer)).to(equal([0]))
                }
            }
            
            // MARK: -- when a load is cancelled before it completes
            context("when a load is cancelled before it completes") {
                // MARK: ---- loads the missing frames for the next observer
                it("loads the missing frames for the next observer") {
                    guard let source: CGImageSource = makeAnimatedSource() else { return fail("Couldn't create the GIF") }
                    
                    /// Hold the first load part way through the remaining frames (check 1 is the first frame, 2-9 the probe
                    /// frames) until its only observer has gone and the load is cancelled
                    let checks: Counter = Counter()
                    let heldLoad: Flag = Flag()
                    let buffer: ImageDataManager.FrameBuffer? = await ImageDataManager.createBuffer(
                        source,
                        orientation: .up,
                        sourceWidth: frameSize,
                        sourceHeight: frameSize,
                        availableMemory: {
                            if checks.increment() == 12 {
                                heldLoad.set()
                                
                                let deadline: Date = Date().addingTimeInterval(5)
                                while !Task.isCancelled && Date() < deadline { usleep(1000) }
                            }
                            
                            return plentyOfMemory
                        }
                    )
                    
                    let firstObserver: Task<Void, Never> = Task { if let buffer { for await _ in buffer.stream {} } }
                    await expect(heldLoad.isSet).toEventually(beTrue(), timeout: .seconds(5))
                    firstObserver.cancel()
                    
                    /// Observe again straight away, which can be while the cancelled load is still stopping
                    let completed: Flag = Flag()
                    let secondObserver: Task<Void, Never> = Task {
                        _ = await buffer?.stream.first(where: { $0 == .completed })
                        completed.set()
                    }
                    
                    await expect(completed.isSet).toEventually(beTrue(), timeout: .seconds(10))
                    expect(buffer?.isComplete).to(beTrue())
                    expect(loadedFrameIndexes(in: buffer)).to(equal(Array(0..<frameCount)))
                    secondObserver.cancel()
                }
            }
        }
        
        // MARK: - a SessionImageView
        describe("a SessionImageView") {
            // MARK: -- is released once removed from its window while displaying an animation
            it("is released once removed from its window while displaying an animation") {
                guard let buffer: ImageDataManager.FrameBuffer = await makeBuffer(frameCount: frameCount, frameSize: frameSize) else {
                    return fail("Couldn't create the buffer")
                }
                
                let holder: ViewHolder = await ViewHolder(dataManager: StubImageDataManager(buffer: buffer))
                let loaded: Flag = Flag()
                await MainActor.run {
                    holder.view.loadImage(.data("release-test", Data())) { _ in loaded.set() }
                }
                await expect(loaded.isSet).toEventually(beTrue(), timeout: .seconds(5))
                
                /// Let it start observing and animating, then remove it and drop the only other reference
                await expect { await MainActor.run { holder.view.isAnimating() } }.toEventually(beTrue(), timeout: .seconds(5))
                let weakView: WeakBox<SessionImageView> = await MainActor.run {
                    let box: WeakBox<SessionImageView> = WeakBox(holder.view)
                    holder.release()
                    
                    return box
                }
                
                await expect { await MainActor.run { weakView.value == nil } }.toEventually(beTrue(), timeout: .seconds(5))
            }
            
            // MARK: -- lets a large animation release its frames once removed from its window
            it("lets a large animation release its frames once removed from its window") {
                /// 20 frames at 600x600 is ~29MB decoded which is over the limit for keeping every frame cached
                guard let buffer: ImageDataManager.FrameBuffer = await makeBuffer(frameCount: frameCount, frameSize: 600) else {
                    return fail("Couldn't create the buffer")
                }
                
                let holder: ViewHolder = await ViewHolder(dataManager: StubImageDataManager(buffer: buffer))
                await MainActor.run {
                    holder.view.loadImage(.data("purge-test", Data()))
                }
                await expect(buffer.isComplete).toEventually(beTrue(), timeout: .seconds(10))
                expect(buffer.framesPurged).to(beFalse())
                
                await MainActor.run { holder.view.removeFromSuperview() }
                
                await expect(buffer.framesPurged).toEventually(beTrue(), timeout: .seconds(5))
            }
        }
    }
}

// MARK: - Test Helpers

private final class Flag: @unchecked Sendable {
    private let lock: NSLock = NSLock()
    private var value: Bool = false
    
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        
        return value
    }
    
    func set() {
        lock.lock()
        defer { lock.unlock() }
        
        value = true
    }
}

private final class WeakBox<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    
    init(_ value: T) { self.value = value }
}

/// Returns a prepared buffer for any source (real sources need `SNUIKit` to be configured)
private final class StubImageDataManager: ImageDataManagerType, @unchecked Sendable {
    private let buffer: ImageDataManager.FrameBuffer
    
    init(buffer: ImageDataManager.FrameBuffer) { self.buffer = buffer }
    
    func load(_ source: ImageDataManager.DataSource) async -> ImageDataManager.FrameBuffer? { return buffer }
    
    @MainActor
    func load(
        _ source: ImageDataManager.DataSource,
        onComplete: @MainActor @escaping (ImageDataManager.FrameBuffer?) -> Void
    ) {
        onComplete(buffer)
    }
    
    func cachedImage(identifier: String) async -> ImageDataManager.FrameBuffer? { return nil }
    func removeImage(identifier: String) async {}
    func clearCache() async {}
    func isValidImage(at path: String) -> Bool { return true }
}

/// Puts a `SessionImageView` in a window so it behaves as it would on screen
@MainActor
private final class ViewHolder {
    private var window: UIWindow? = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
    private(set) var view: SessionImageView!
    
    init(dataManager: ImageDataManagerType) {
        view = SessionImageView(dataManager: dataManager)
        view.frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        window?.addSubview(view)
    }
    
    func release() {
        view.removeFromSuperview()
        view = nil
        window = nil
    }
}

// MARK: - Counter

private final class Counter: @unchecked Sendable {
    private let lock: NSLock = NSLock()
    private var value: Int = 0
    
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        
        value += 1
        return value
    }
}
