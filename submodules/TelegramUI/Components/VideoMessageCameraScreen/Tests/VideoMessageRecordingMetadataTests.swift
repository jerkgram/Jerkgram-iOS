import XCTest
@testable import VideoMessageCameraScreen

final class VideoMessageRecordingMetadataTests: XCTestCase {
    func testUsesFinalizedSizeAndThePreviewTimeline() throws {
        for side in [400, 480, 720] {
            let metadata = try XCTUnwrap(VideoMessageRecordingMetadata(
                dimensions: CGSize(width: side, height: side), videoDuration: 1.03, duration: 1.04, fileSize: 12345
            ))
            XCTAssertEqual(metadata.side, Int32(side))
            XCTAssertEqual(metadata.duration, 1.04)
            XCTAssertEqual(metadata.fileSize, 12345)
        }
    }

    func testRejectsMissingOrEmptyRecording() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(VideoMessageRecordingMetadata(path: url.path))
        try Data().write(to: url)
        XCTAssertNil(VideoMessageRecordingMetadata(path: url.path))
    }

    func testRejectsInvalidTracksAndAcceptsShortResumedSegments() {
        let square = CGSize(width: 480, height: 480)
        for size in [CGSize.zero, CGSize(width: 720, height: 480), CGSize(width: 1.5, height: 1.5)] {
            XCTAssertNil(VideoMessageRecordingMetadata(dimensions: size, videoDuration: 1, duration: 1, fileSize: 32))
        }
        for time in [0.0, -1.0, .nan, .infinity] {
            XCTAssertNil(VideoMessageRecordingMetadata(dimensions: square, videoDuration: time, duration: 1, fileSize: 32))
            XCTAssertNil(VideoMessageRecordingMetadata(dimensions: square, videoDuration: 1, duration: time, fileSize: 32))
        }
        XCTAssertNotNil(VideoMessageRecordingMetadata(dimensions: square, videoDuration: 0.3, duration: 0.3, fileSize: 32))
    }
}
