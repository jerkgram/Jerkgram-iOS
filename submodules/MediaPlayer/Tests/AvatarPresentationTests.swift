import AVFoundation
import SwiftSignalKit
import XCTest
@testable import UniversalMediaPlayer

final class AvatarPresentationTests: XCTestCase {
    // MediaPlayerNode installs its layer on its video queue and main.
    // Wait on the same queues, including their inline main-thread path.
    private func readyNode(protected: Bool = false) throws -> MediaPlayerNode {
        let node = MediaPlayerNode(captureProtected: protected)
        let ready = expectation(description: "Native video layer")
        Queue.mainQueue().async {
            Queue.mainQueue().async { ready.fulfill() }
        }
        wait(for: [ready], timeout: 5.0)
        _ = try XCTUnwrap(node.videoLayer)
        return node
    }

    private func drainRemoval() {
        let finished = expectation(description: "Avatar output removed")
        Queue.mainQueue().async { finished.fulfill() }
        wait(for: [finished], timeout: 5.0)
    }

    func testCompactAvatarAndBackgroundHaveIndependentLifetimes() throws {
        let node = try readyNode()
        let primary = try XCTUnwrap(node.videoLayer)
        var clock: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &clock)
        XCTAssertEqual(status, noErr)
        let timebase = try XCTUnwrap(clock)
        primary.controlTimebase = timebase
        let circle = AVSampleBufferDisplayLayer()
        let background = AVSampleBufferDisplayLayer()
        let first = try XCTUnwrap(node.attachAvatarOutput(circle))
        defer { first.dispose() }
        let second = try XCTUnwrap(node.attachAvatarOutput(background))
        defer { second.dispose() }
        XCTAssertTrue(circle.controlTimebase === timebase)
        XCTAssertTrue(background.controlTimebase === timebase)
        first.dispose()
        let replacement = AVSampleBufferDisplayLayer()
        let third = try XCTUnwrap(node.attachAvatarOutput(replacement))
        defer { third.dispose() }
        drainRemoval()
        XCTAssertNil(circle.controlTimebase)
        XCTAssertTrue(background.controlTimebase === timebase)
        XCTAssertTrue(replacement.controlTimebase === timebase)
        node.detachAvatarOutput()
        XCTAssertNil(background.controlTimebase)
        XCTAssertNil(replacement.controlTimebase)
        XCTAssertTrue(primary.controlTimebase === timebase)
    }

    func testProtectedPrimaryAndDuplicateLayersAreRejected() throws {
        let protected = try readyNode(protected: true)
        XCTAssertNil(protected.attachAvatarOutput(AVSampleBufferDisplayLayer()))
        let node = try readyNode()
        let primary = try XCTUnwrap(node.videoLayer)
        XCTAssertNil(node.attachAvatarOutput(primary))
        let layer = AVSampleBufferDisplayLayer()
        let first = try XCTUnwrap(node.attachAvatarOutput(layer))
        defer { first.dispose() }
        XCTAssertNil(node.attachAvatarOutput(layer))
        primary.preventsCapture = true
        XCTAssertNil(node.attachAvatarOutput(AVSampleBufferDisplayLayer()))
    }
}
