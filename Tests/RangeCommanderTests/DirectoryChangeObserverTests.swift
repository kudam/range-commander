import XCTest
@testable import RangeCommander
import Darwin

final class DirectoryChangeObserverTests: XCTestCase {
    @MainActor
    func testBlockedOpenDoesNotBlockMainAndStaleDescriptorIsClosed() async throws {
        let probe = try DescriptorCloseProbe()
        let readDescriptor = probe.readDescriptor
        defer { probe.closeWriteEnd() }
        let started = expectation(description: "background open started")
        let release = DispatchSemaphore(value: 0)
        let observer = DirectoryChangeObserver { _ in
            started.fulfill()
            release.wait()
            return readDescriptor
        }
        observer.watch(URL(fileURLWithPath: "/")) { XCTFail("Stale observer fired") }
        await fulfillment(of: [started], timeout: 2)
        observer.stop()
        release.signal()
        try await waitUntil("stale descriptor closed") { probe.isReadEndClosed() }
        XCTAssertFalse(observer.isWatching)
    }

    @MainActor
    func testDescriptorOpenedLateIsClosedWhenObservationIsNoLongerCurrent() async throws {
        let endings: [(String, (inout DirectoryChangeObserver?) -> Void)] = [
            ("stopped", { $0?.stop() }),
            ("replaced", { $0?.watch(URL(fileURLWithPath: "/replacement")) {} }),
            ("released", { $0 = nil })
        ]
        for (name, end) in endings {
            let probe = try DescriptorCloseProbe()
            let readDescriptor = probe.readDescriptor
            defer { probe.closeWriteEnd() }
            let gate = SnapshotPreparationGate()
            defer { gate.release() }
            var observer: DirectoryChangeObserver? = DirectoryChangeObserver { directory in
                guard directory.path == "/" else { return -1 }
                gate.prepare()
                return readDescriptor
            }
            observer?.watch(URL(fileURLWithPath: "/")) { XCTFail("\(name) observer fired") }
            let started = await gate.waitUntilStarted()
            XCTAssertTrue(started)
            try await Task.sleep(for: .milliseconds(1_200))

            end(&observer)
            gate.release()

            try await waitUntil("\(name) descriptor closed") { probe.isReadEndClosed() }
            XCTAssertNotEqual(observer?.isWatching, true)
        }
    }
}

/// Tracks whether a pipe's read end has been closed by observing EPIPE on the write end,
/// avoiding races when the OS reuses the closed read descriptor's integer number.
private struct DescriptorCloseProbe {
    let readDescriptor: Int32
    private let writeDescriptor: Int32

    init() throws {
        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let readFD = descriptors[0]
        let writeFD = descriptors[1]

        func fail() -> Error {
            let error = errno
            close(readFD)
            close(writeFD)
            return POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }

        // Set FD_CLOEXEC on both ends so concurrently spawned child processes do not inherit
        // the read end and keep it alive past the observer's close().
        let readFlags = fcntl(readFD, F_GETFD)
        guard readFlags != -1, fcntl(readFD, F_SETFD, readFlags | FD_CLOEXEC) != -1 else { throw fail() }
        let writeFlags = fcntl(writeFD, F_GETFD)
        guard writeFlags != -1, fcntl(writeFD, F_SETFD, writeFlags | FD_CLOEXEC) != -1 else { throw fail() }
        // Prevent SIGPIPE and blocking writes while polling the write end.
        guard fcntl(writeFD, F_SETNOSIGPIPE, 1) != -1 else { throw fail() }
        let writeStatus = fcntl(writeFD, F_GETFL)
        guard writeStatus != -1, fcntl(writeFD, F_SETFL, writeStatus | O_NONBLOCK) != -1 else { throw fail() }

        self.readDescriptor = readFD
        self.writeDescriptor = writeFD
    }

    func closeWriteEnd() {
        close(writeDescriptor)
    }

    func isReadEndClosed() -> Bool {
        var byte: UInt8 = 0
        let result = write(writeDescriptor, &byte, 1)
        let writeError = errno
        return result == -1 && writeError == EPIPE
    }
}
