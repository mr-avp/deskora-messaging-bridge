import Foundation
import XCTest
@testable import TelegramAccountCore

final class ManagedMediaCacheTests: XCTestCase {
    func testQuotaReserveAndLeaseSurviveClearAndQuotaReduction() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = try ManagedMediaCache(root: root, quota: 100, ttl: 30, reserve: 10, freeSpace: { 110 })
        let first = try cache.acquire(bytes: 60, filename: "../report.pdf")
        let path = try XCTUnwrap(first.url)
        XCTAssertEqual(path.lastPathComponent, "report.pdf")
        try Data(repeating: 1, count: 40).write(to: path)
        XCTAssertEqual(try cache.usage(), 40)
        XCTAssertThrowsError(try cache.acquire(bytes: 1))
        try cache.configure(quota: 20, ttl: 30)
        try cache.clearLocal()
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
        first.release()
        XCTAssertEqual(try cache.usage(), 0)
        XCTAssertThrowsError(try cache.acquire(bytes: 21))
        let second = try cache.acquire(bytes: 20)
        second.release()
        XCTAssertThrowsError(try ManagedMediaCache(root: root, quota: 100, ttl: 30))
    }

    func testStartupAndTTLCountTDLibFilesAndLeaveOtherDataAlone() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appendingPathComponent("media")
        let unrelated = parent.appendingPathComponent("td.binlog")
        var cache: ManagedMediaCache? = try ManagedMediaCache(root: root, quota: 100, ttl: 30, reserve: 10, freeSpace: { 15 })
        try Data([1]).write(to: unrelated)
        let td = try XCTUnwrap(cache?.tdlibURL)
        let documents = td.appendingPathComponent("documents")
        let temp = td.appendingPathComponent("temp")
        for dir in [documents, temp] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        }
        let expired = documents.appendingPathComponent("old")
        let fresh = documents.appendingPathComponent("new")
        try FileManager.default.createSymbolicLink(at: documents.appendingPathComponent("external"), withDestinationURL: unrelated)
        try Data(repeating: 0, count: 20).write(to: expired)
        try Data(repeating: 0, count: 4).write(to: fresh)
        try Data([1]).write(to: temp.appendingPathComponent("unfinished"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -90)], ofItemAtPath: expired.path)
        XCTAssertEqual(try cache?.usage(), 25)
        XCTAssertThrowsError(try cache?.acquire(bytes: 6))
        cache = nil

        cache = try ManagedMediaCache(root: root, quota: 100, ttl: 30, reserve: 10, freeSpace: { 110 })
        XCTAssertEqual(try cache?.usage(), 4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        try cache?.clearLocal()
        XCTAssertEqual(try cache?.usage(), 0)
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([1]))
    }
}
