// Copyright © 2026 Session Technology Foundation. All rights reserved.

import AVFoundation
import Quick
import Nimble

@testable import Session

class PhotoCaptureOutputSpec: AsyncSpec {
    override class func spec() {
        // MARK: - a PhotoCaptureOutputAdaptee
        describe("a PhotoCaptureOutputAdaptee") {
            // MARK: -- reports a failure instead of capturing without an active video connection
            it("reports a failure instead of capturing without an active video connection") {
                /// The output isn't attached to a session so has no video connection, which is the same state `capturePhoto`
                /// sees when the camera is interrupted (it would throw an Objective-C exception in that case)
                let output: PhotoCaptureOutputAdaptee = PhotoCaptureOutputAdaptee()
                let delegate: MockCaptureOutputDelegate = MockCaptureOutputDelegate()
                output.flashMode = .auto

                delegate.sessionQueue.sync {
                    output.takePhoto(delegate: delegate)
                }

                await expect(delegate.results.count).toEventually(equal(1), timeout: .seconds(2))
                expect(delegate.results.first?.photoData).to(beNil())
                
                guard case .captureFailed = delegate.results.first?.error as? PhotoCaptureError else {
                    return fail("Expected a captureFailed error, got \(String(describing: delegate.results.first?.error))")
                }
            }
        }
    }
}

// MARK: - Test Types

private class MockCaptureOutputDelegate: NSObject, CaptureOutputDelegate {
    let sessionQueue: DispatchQueue = DispatchQueue(label: "PhotoCaptureOutputSpec.session", qos: .userInitiated)
    let session: AVCaptureSession = AVCaptureSession()
    let captureOrientation: AVCaptureVideoOrientation = .portrait
    var results: [(photoData: Data?, error: Error?)] = []

    func assertIsOnSessionQueue() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
    }

    func captureOutputDidFinishProcessing(photoData: Data?, error: Error?) {
        results.append((photoData, error))
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: Error?) {}
}
