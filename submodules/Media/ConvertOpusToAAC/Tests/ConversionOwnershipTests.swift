import AVFoundation
import Foundation
import SwiftSignalKit
import XCTest
import ConvertOpusToAAC

final class ConversionOwnershipTests: XCTestCase {
    private final class Output {
        let url: URL
        private let released: XCTestExpectation

        init(_ url: URL, released: XCTestExpectation) {
            self.url = url
            self.released = released
        }

        deinit {
            try? FileManager.default.removeItem(at: self.url)
            self.released.fulfill()
        }
    }

    private func writeVoice(to url: URL) throws {
        // Real Ogg Opus, 4,800 decoded mono frames. No encoder or audio device
        // is needed to prepare the input. FFmpeg arguments
        // -f lavfi -i sine=frequency=400:sample_rate=48000:duration=0.1 -c:a libopus
        // -b:a 16k -vbr off -application voip -ac 1 -map_metadata -1 -fflags +bitexact -flags:a +bitexact -f ogg
        let input = try XCTUnwrap(Data(base64Encoded:
            "T2dnUwACAAAAAAAAAAAuZ5AcAAAAAOOvOAABE09wdXNIZWFkAQE4AYC7AAAAAABPZ2dTAAAAAAAAAAAAAC5nkBwB" +
            "AAAAhbF2dQEuT3B1c1RhZ3MGAAAAZmZtcGVnAQAAABQAAABlbmNvZGVyPUxhdmMgbGlib3B1c09nZ1MABPgTAAAA" +
            "AAAALmeQHAIAAAAGuRh/BigoKCgoKHiCAoM17RGuCpBjWFtXnCHCRgG3VGR5ti5TX9JfCM59Qjg84Qtlxsx4qMvv" +
            "tdo15PcG23AFZG0RiUVghXsuq20trpUC6SPmP82RjRPsV0CieJxO+tr3CAKMPXm9TGqCHjgm8UxslmDz277nfd6s" +
            "yJ4PA78RdyiBsXij4cxET4DuU9sCmj60KrCCeKX2OXNw9T5vF39bGwBz/Zgci498mYN4o+HMRC20SOy3vh0DYxlX" +
            "g+Yjz7n63gZyJjlLwPbGwXf2zA9NinuDeAXcsdknyEbI3jBHsvoZeozHca9N4qumjrSkmhHmt1QNN3Pgj32fAg=="
        ))
        try input.write(to: url, options: .withoutOverwriting)
    }

    func testWriterHandsOffAReadableFileAndReleasesAfterTheReader() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.ogg")
        let destination = root.appendingPathComponent("output.m4a")
        try self.writeVoice(to: source)
        let completed = self.expectation(description: "writer completed")
        let released = self.expectation(description: "last reader released")
        let result: Signal<Output?, NoError> = convertOpusToAAC(sourcePath: source.path, allocateOutput: {
            return (destination.path, Output(destination, released: released))
        })
        var held: Output?
        let disposable = (result |> deliverOnMainQueue).start(next: { owner in
            held = owner
        }, completed: {
            completed.fulfill()
        })
        defer { disposable.dispose() }
        self.wait(for: [completed], timeout: 15)
        XCTAssertEqual(held?.url, destination)
        XCTAssertGreaterThan(try AVAudioFile(forReading: destination).length, 0)
        held = nil
        self.wait(for: [released], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testFrameLimitStopsBeforeCommitAndReleasesUnfinishedFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.ogg")
        let destination = root.appendingPathComponent("output.m4a")
        try self.writeVoice(to: source)
        let released = self.expectation(description: "partial output released")
        let stopped = self.expectation(description: "reported excess decoded frames")
        let result = convertOpusToAAC(sourcePath: source.path, maximumDuration: 0.01, allocateOutput: {
            return (destination.path, Output(destination, released: released))
        })
        let request = (result |> deliverOnMainQueue).start(next: { _ in
            XCTFail("No partial file or generic failure")
        }, error: { error in
            XCTAssertEqual(error, .tooLong)
            stopped.fulfill()
        }, completed: {
            XCTFail("Excess frames must end with tooLong")
        })
        defer { request.dispose() }
        self.wait(for: [stopped, released], timeout: 10)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testWriterFailurePublishesOneFailureAndReleasesUnfinishedOutput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.ogg")
        let destination = source.appendingPathComponent("output.m4a")
        try self.writeVoice(to: source)
        let released = self.expectation(description: "unfinished output released")
        let completed = self.expectation(description: "conversion stopped")
        let result: Signal<Output?, NoError> = convertOpusToAAC(sourcePath: source.path, allocateOutput: {
            return (destination.path, Output(destination, released: released))
        })
        var values = 0
        let request = (result |> deliverOnMainQueue).start(next: { owner in
            XCTAssertNil(owner)
            values += 1
        }, completed: { completed.fulfill() })
        defer { request.dispose() }
        self.wait(for: [completed, released], timeout: 10)
        XCTAssertEqual(values, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testNoStreamDoesNotAllocateOutputOrPublishAPath() {
        let done = self.expectation(description: "no source")
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let job: Signal<String?, NoError> = convertOpusToAAC(sourcePath: missing.path, allocateOutput: {
            XCTFail("Output requested without a stream")
            return ("", "")
        })
        let disposable = job.start(next: { value in
            XCTAssertNil(value)
            done.fulfill()
        })
        self.wait(for: [done], timeout: 5)
        disposable.dispose()
    }

    func testDisposalWhileAllocatingDoesNotStartTheWriter() throws {
        final class PendingOutput {
            let released: () -> Void
            init(_ released: @escaping () -> Void) { self.released = released }
            deinit { self.released() }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.ogg")
        let destination = root.appendingPathComponent("output.m4a")
        try self.writeVoice(to: source)
        let entered = self.expectation(description: "source ready")
        let released = self.expectation(description: "cancelled owner released")
        let resume = DispatchSemaphore(value: 0)
        let result: Signal<PendingOutput?, NoError> = convertOpusToAAC(sourcePath: source.path, allocateOutput: {
            let output = PendingOutput { released.fulfill() }
            entered.fulfill()
            XCTAssertEqual(resume.wait(timeout: .now() + 10), .success)
            return (destination.path, output)
        })
        let request = result.start(next: { _ in XCTFail("Published after disposal") })
        self.wait(for: [entered], timeout: 5)
        request.dispose()
        resume.signal()
        self.wait(for: [released], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }
}
