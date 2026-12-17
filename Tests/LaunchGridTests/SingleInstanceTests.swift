import Dispatch
import Foundation
import XCTest
@testable import LaunchGrid

final class SingleInstanceTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("LaunchGrid-instance-\(UUID().uuidString)", isDirectory: true)
    private var directory: URL { root.appendingPathComponent("state", isDirectory: true) }
    private var lockFile: URL { directory.appendingPathComponent("instance.lock") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    @MainActor
    func testReopenCoalescesRequestsDuringStartupAndForwardsLaterRequests() async {
        let requests = ReopenRequests()
        var opens = 0
        requests.request()
        requests.request()
        requests.connect { opens += 1 }
        XCTAssertEqual(opens, 1)
        requests.request()
        XCTAssertEqual(opens, 2)
    }

    @MainActor
    func testColdStartWithoutReopenStaysInMenuBar() async {
        let requests = ReopenRequests()
        requests.connect { XCTFail("A single launch should not open a panel") }
    }

    func testFirstLaunchCreatesDirectoryAndRejectsFurtherOwners() throws {
        let owner = try XCTUnwrap(SingleInstanceLock.acquire(in: directory))
        try withExtendedLifetime(owner) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: lockFile.path))
            XCTAssertNil(try SingleInstanceLock.acquire(in: directory))
            XCTAssertNil(try SingleInstanceLock.acquire(in: directory))
        }
    }

    func testDifferentDirectoriesAreIndependent() throws {
        let other = root.appendingPathComponent("other", isDirectory: true)
        let first = try XCTUnwrap(SingleInstanceLock.acquire(in: directory))
        let second = try XCTUnwrap(SingleInstanceLock.acquire(in: other))
        try withExtendedLifetime((first, second)) {
            XCTAssertNil(try SingleInstanceLock.acquire(in: directory))
            XCTAssertNil(try SingleInstanceLock.acquire(in: other))
        }
    }

    func testReleaseLeavesSameFileAvailableForRelaunch() throws {
        func inode() throws -> NSNumber {
            let attributes = try FileManager.default.attributesOfItem(atPath: lockFile.path)
            return try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber)
        }
        let original: NSNumber
        do {
            let owner = try XCTUnwrap(SingleInstanceLock.acquire(in: directory))
            original = try withExtendedLifetime(owner) { try inode() }
        }
        XCTAssertEqual(try inode(), original)
        let next = try XCTUnwrap(SingleInstanceLock.acquire(in: directory))
        try withExtendedLifetime(next) {
            XCTAssertEqual(try inode(), original)
            XCTAssertNil(try SingleInstanceLock.acquire(in: directory))
        }
    }

    func testConcurrentColdLaunchHasExactlyOneOwner() {
        // Retain every winner until all contenders finish, without serializing acquisition.
        final class Winners: @unchecked Sendable {
            private let mutex = NSLock()
            private var owners: [SingleInstanceLock] = []
            func record(_ owner: SingleInstanceLock) { mutex.withLock { owners.append(owner) } }
            var count: Int { mutex.withLock { owners.count } }
        }
        let winners = Winners()
        let path = directory
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            do {
                if let owner = try SingleInstanceLock.acquire(in: path) { winners.record(owner) }
            } catch {
                XCTFail("Concurrent launch threw instead of acquiring or reporting busy: \(error)")
            }
        }
        XCTAssertEqual(winners.count, 1)
    }

    func testRejectsSymbolicLinkWithoutModifyingTarget() throws {
        let target = root.appendingPathComponent("untouched")
        let original = Data("preserve me".utf8)
        try original.write(to: target)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: lockFile, withDestinationURL: target)
        XCTAssertThrowsError(try SingleInstanceLock.acquire(in: directory))
        XCTAssertEqual(try Data(contentsOf: target), original)
    }

    func testDirectoryCreationFailureIsNotReportedAsAnotherInstance() throws {
        try Data().write(to: root.appendingPathComponent("state"))
        XCTAssertThrowsError(try SingleInstanceLock.acquire(in: directory))
    }
}
