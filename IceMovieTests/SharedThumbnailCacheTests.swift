import Foundation
import ThumbnailKit
import XCTest

final class SharedThumbnailCacheTests: XCTestCase {
    func testCacheKeyChangesWithPathSizeAndModified() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let base = SharedThumbnailKey.hash(path: "A.jpg", size: 10, modified: date)
        XCTAssertEqual(
            base,
            SharedThumbnailKey.hash(path: "A.jpg", size: 10, modified: date)
        )
        XCTAssertNotEqual(
            base,
            SharedThumbnailKey.hash(path: "A.jpg", size: 11, modified: date)
        )
        XCTAssertNotEqual(
            base,
            SharedThumbnailKey.hash(
                path: "A.jpg",
                size: 10,
                modified: date.addingTimeInterval(1)
            )
        )
        let relative = SharedThumbnailKey.relativePath(
            path: "A.jpg",
            size: 10,
            modified: date
        )
        XCTAssertTrue(relative.hasPrefix("thumbs/\(base.prefix(2))/"))
        XCTAssertTrue(relative.hasSuffix(".jpg"))
    }

    func testIndexRoundTrip() throws {
        let index = SharedThumbnailIndex(entries: [
            "A.jpg": .init(
                thumb: "thumbs/ab/hash.jpg",
                width: 320,
                height: 240,
                size: 10,
                modified: 100
            ),
        ])
        let data = try JSONEncoder().encode(index)
        let decoded = try JSONDecoder().decode(SharedThumbnailIndex.self, from: data)
        XCTAssertEqual(decoded, index)
    }

    func testStoreThenReadFromSidecar() async {
        let provider = FakeSidecarProvider()
        let cache = SharedThumbnailCache(provider: provider)
        let date = Date(timeIntervalSince1970: 100)
        let data = Data([1, 2, 3, 4])

        await cache.store(
            thumbnailData: data,
            width: 320,
            height: 240,
            path: "A.jpg",
            size: 10,
            modified: date
        )

        let hit = await cache.thumbnail(path: "A.jpg", size: 10, modified: date)
        XCTAssertEqual(hit, data)
        let has = await cache.hasThumbnail(path: "A.jpg", size: 10, modified: date)
        XCTAssertTrue(has)
        let changed = await cache.thumbnail(
            path: "A.jpg",
            size: 11,
            modified: date
        )
        XCTAssertNil(changed, "大小变化后旧缩略图不得命中")
    }

    func testIndexFlushesInBatches() async {
        let provider = FakeSidecarProvider()
        let cache = SharedThumbnailCache(provider: provider)
        let date = Date(timeIntervalSince1970: 100)

        for index in 0..<20 {
            await cache.store(
                thumbnailData: Data([UInt8(index)]),
                width: 320,
                height: 240,
                path: "P\(index).jpg",
                size: Int64(index + 1),
                modified: date
            )
        }

        let writes = await provider.indexWriteCount
        XCTAssertGreaterThanOrEqual(writes, 1)
        let indexData = await provider.indexData
        let index = try? JSONDecoder().decode(
            SharedThumbnailIndex.self,
            from: indexData ?? Data()
        )
        XCTAssertEqual(index?.entries.count, 20)
    }

    func testWriteFailureDowngradesWithoutBreakingReads() async {
        let provider = FakeSidecarProvider()
        let cache = SharedThumbnailCache(provider: provider)
        let date = Date(timeIntervalSince1970: 100)

        await cache.store(
            thumbnailData: Data([1]),
            width: 10,
            height: 10,
            path: "A.jpg",
            size: 1,
            modified: date
        )
        await provider.setWritable(false)
        await cache.store(
            thumbnailData: Data([2]),
            width: 10,
            height: 10,
            path: "B.jpg",
            size: 1,
            modified: date
        )

        let writable = await cache.isWritable
        XCTAssertFalse(writable)
        let hit = await cache.thumbnail(path: "A.jpg", size: 1, modified: date)
        XCTAssertEqual(hit, Data([1]), "写入失败不应影响已有侧车读取")
    }

    func testCorruptIndexRebuilds() async {
        let provider = FakeSidecarProvider()
        await provider.setIndexData(Data("not json".utf8))
        let cache = SharedThumbnailCache(provider: provider)
        let date = Date(timeIntervalSince1970: 100)

        let miss = await cache.thumbnail(path: "A.jpg", size: 1, modified: date)
        XCTAssertNil(miss)

        await cache.store(
            thumbnailData: Data([9]),
            width: 10,
            height: 10,
            path: "A.jpg",
            size: 1,
            modified: date
        )
        let hit = await cache.thumbnail(path: "A.jpg", size: 1, modified: date)
        XCTAssertEqual(hit, Data([9]))
    }

    func testMissingThumbnailFileInvalidatesStaleIndexEntry() async throws {
        let provider = FakeSidecarProvider()
        let cache = SharedThumbnailCache(provider: provider)
        let date = Date(timeIntervalSince1970: 100)

        await cache.store(
            thumbnailData: Data([1, 2, 3]),
            width: 10,
            height: 10,
            path: "A.jpg",
            size: 1,
            modified: date
        )
        let relativePath = SharedThumbnailKey.relativePath(
            path: "A.jpg",
            size: 1,
            modified: date
        )
        // 模拟共享侧文件被外部清理：索引仍在，但缩略图文件已丢失。
        try await provider.removeThumbnail(relativePath: relativePath)

        let miss = await cache.thumbnail(path: "A.jpg", size: 1, modified: date)
        XCTAssertNil(miss)
        let has = await cache.hasThumbnail(path: "A.jpg", size: 1, modified: date)
        XCTAssertFalse(has, "缺文件的索引条目必须失效，否则预热会一直跳过")

        await cache.flush()
        let rawData = await provider.indexData
        let data = try XCTUnwrap(rawData)
        let index = try JSONDecoder().decode(SharedThumbnailIndex.self, from: data)
        XCTAssertNil(index.entries["A.jpg"], "失效条目应在合并 flush 后落盘")
    }

    func testDeactivateStopsNewWritesAndReads() async throws {
        let provider = FakeSidecarProvider()
        let cache = SharedThumbnailCache(provider: provider)
        let date = Date(timeIntervalSince1970: 100)

        await cache.store(
            thumbnailData: Data([1]),
            width: 10,
            height: 10,
            path: "A.jpg",
            size: 1,
            modified: date
        )
        await cache.flush()
        await cache.deactivateAndFlush()

        let writable = await cache.isWritable
        XCTAssertFalse(writable)
        let has = await cache.hasThumbnail(path: "A.jpg", size: 1, modified: date)
        XCTAssertFalse(has, "停用后的旧侧车不应再参与命中")

        await cache.store(
            thumbnailData: Data([2]),
            width: 10,
            height: 10,
            path: "B.jpg",
            size: 2,
            modified: date
        )
        let thumbnailCount = await provider.thumbnailCount
        XCTAssertEqual(thumbnailCount, 1, "停用后不得再写入新共享")

        let rawData = await provider.indexData
        let data = try XCTUnwrap(rawData)
        let index = try JSONDecoder().decode(SharedThumbnailIndex.self, from: data)
        XCTAssertEqual(Set(index.entries.keys), ["A.jpg"], "最终索引必须停在旧共享的内容")
    }

    func testRemoveDeletesEntryAndThumbnail() async {
        let provider = FakeSidecarProvider()
        let cache = SharedThumbnailCache(provider: provider)
        let date = Date(timeIntervalSince1970: 100)

        await cache.store(
            thumbnailData: Data([1]),
            width: 10,
            height: 10,
            path: "A.jpg",
            size: 1,
            modified: date
        )
        await cache.remove(path: "A.jpg")

        let hit = await cache.thumbnail(path: "A.jpg", size: 1, modified: date)
        XCTAssertNil(hit)
        let thumbCount = await provider.thumbnailCount
        XCTAssertEqual(thumbCount, 0)
    }

    func testFlushKeepsEntriesStoredWhileIndexWriteIsInFlight() async throws {
        let provider = GatedSidecarProvider()
        let cache = SharedThumbnailCache(provider: provider)
        let date = Date(timeIntervalSince1970: 100)

        await cache.store(
            thumbnailData: Data([1]),
            width: 10,
            height: 10,
            path: "A.jpg",
            size: 1,
            modified: date
        )
        let flush = Task { await cache.flush() }
        await provider.waitForFirstIndexWrite()

        // 模拟 flush 正在写 SMB 时，缩略图预热任务又存了一张。
        await cache.store(
            thumbnailData: Data([2]),
            width: 10,
            height: 10,
            path: "B.jpg",
            size: 2,
            modified: date
        )
        await provider.releaseFirstIndexWrite()
        await flush.value

        let rawData = await provider.indexData
        let data = try XCTUnwrap(rawData)
        let index = try JSONDecoder().decode(SharedThumbnailIndex.self, from: data)
        XCTAssertEqual(Set(index.entries.keys), ["A.jpg", "B.jpg"], "flush 不得覆盖等待期间的新条目")
    }

    func testRemoveAllWaitsForInFlightIndexWrite() async throws {
        let provider = GatedSidecarProvider()
        let cache = SharedThumbnailCache(provider: provider)
        let date = Date(timeIntervalSince1970: 100)

        await cache.store(
            thumbnailData: Data([1]),
            width: 10,
            height: 10,
            path: "A.jpg",
            size: 1,
            modified: date
        )
        let flush = Task { await cache.flush() }
        await provider.waitForFirstIndexWrite()

        let removeAll = Task { await cache.removeAll() }
        await provider.releaseFirstIndexWrite()
        await flush.value
        await removeAll.value

        let finalIndex = await provider.indexData
        XCTAssertNil(finalIndex, "removeAll 之后旧 flush 不得把索引写回")
    }

    func testDeactivateWaitsForInFlightFlushAndRejectsLaterStores() async throws {
        let provider = GatedSidecarProvider()
        let cache = SharedThumbnailCache(provider: provider)
        let date = Date(timeIntervalSince1970: 100)
        await cache.store(
            thumbnailData: Data([1]),
            width: 10,
            height: 10,
            path: "A.jpg",
            size: 1,
            modified: date
        )
        let flush = Task { await cache.flush() }
        await provider.waitForFirstIndexWrite()

        let deactivate = Task { await cache.deactivateAndFlush() }
        // 等待 deactivate 进入 acceptingStores=false，再验证旧共享的新写入被拒绝且不会提前返回。
        for _ in 0..<200 {
            if !(await cache.isWritable) { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let earlyWritable = await cache.isWritable
        XCTAssertFalse(earlyWritable, "停用开始后必须立即拒绝新写入")
        await cache.store(
            thumbnailData: Data([2]),
            width: 10,
            height: 10,
            path: "B.jpg",
            size: 2,
            modified: date
        )

        await provider.releaseFirstIndexWrite()
        await flush.value
        await deactivate.value

        let rawData = await provider.indexData
        let data = try XCTUnwrap(rawData)
        let index = try JSONDecoder().decode(SharedThumbnailIndex.self, from: data)
        XCTAssertEqual(Set(index.entries.keys), ["A.jpg"], "最终索引只应包含停用前已开始的写入")

        await cache.store(
            thumbnailData: Data([3]),
            width: 10,
            height: 10,
            path: "C.jpg",
            size: 3,
            modified: date
        )
        let thumbCount = await provider.thumbnailCount
        XCTAssertEqual(thumbCount, 1, "停用后不得再写入任何缩略图")
        let hit = await cache.thumbnail(path: "A.jpg", size: 1, modified: date)
        XCTAssertNil(hit, "停用后旧侧车不应再命中")
    }

    func testDeactivateFinalFlushRetriesTransientIndexFailure() async throws {
        let provider = FakeSidecarProvider()
        let cache = SharedThumbnailCache(provider: provider)
        let date = Date(timeIntervalSince1970: 100)

        await cache.store(
            thumbnailData: Data([5]),
            width: 10,
            height: 10,
            path: "A.jpg",
            size: 1,
            modified: date
        )
        await provider.failOnceForIndexWrite()
        await cache.deactivateAndFlush()

        let attempts = await provider.indexWriteAttempts
        XCTAssertEqual(attempts, 2, "停用前的最终 flush 仍应重试一次瞬时索引写入失败")
        let rawData = await provider.indexData
        let data = try XCTUnwrap(rawData)
        let index = try JSONDecoder().decode(SharedThumbnailIndex.self, from: data)
        XCTAssertEqual(Set(index.entries.keys), ["A.jpg"])
    }

    func testThumbnailStoreRetriesOnceThenSucceeds() async {
        let provider = FakeSidecarProvider()
        let cache = SharedThumbnailCache(provider: provider)
        let date = Date(timeIntervalSince1970: 100)
        await provider.failOnceForThumbnailWrite()
        await cache.store(
            thumbnailData: Data([7]),
            width: 10,
            height: 10,
            path: "A.jpg",
            size: 1,
            modified: date
        )
        let attempts = await provider.storeThumbnailAttempts
        XCTAssertEqual(attempts, 2, "侧车写入失败只允许一次受限重试")
        let hit = await cache.thumbnail(path: "A.jpg", size: 1, modified: date)
        XCTAssertEqual(hit, Data([7]))
        let writable = await cache.isWritable
        XCTAssertTrue(writable)
    }
}

private actor FakeSidecarProvider: ThumbnailSidecarProviding {
    private(set) var indexData: Data?
    private(set) var indexWriteCount = 0
    private(set) var indexWriteAttempts = 0
    private(set) var thumbnailCount = 0
    private var thumbs: [String: Data] = [:]
    private var writable = true
    private var thumbnailWrites = 0
    private var failNextThumbnailWrite = false
    private var failNextIndexWrite = false

    func setWritable(_ writable: Bool) { self.writable = writable }
    func failOnceForThumbnailWrite() { failNextThumbnailWrite = true }
    func failOnceForIndexWrite() { failNextIndexWrite = true }
    var storeThumbnailAttempts: Int { thumbnailWrites }
    func setIndexData(_ data: Data?) { indexData = data }

    func prepare() async throws {}

    func loadIndex() async throws -> Data? { indexData }

    func storeIndex(_ data: Data) async throws {
        indexWriteAttempts += 1
        guard writable else { throw FakeError.readOnly }
        if failNextIndexWrite {
            failNextIndexWrite = false
            throw FakeError.readOnly
        }
        indexData = data
        indexWriteCount += 1
    }

    func loadThumbnail(relativePath: String) async throws -> Data? {
        thumbs[relativePath]
    }

    func storeThumbnail(_ data: Data, relativePath: String) async throws {
        thumbnailWrites += 1
        guard writable else { throw FakeError.readOnly }
        if failNextThumbnailWrite {
            failNextThumbnailWrite = false
            throw FakeError.readOnly
        }
        thumbs[relativePath] = data
        thumbnailCount = thumbs.count
    }

    func removeThumbnail(relativePath: String) async throws {
        thumbs[relativePath] = nil
        thumbnailCount = thumbs.count
    }

    func removeAll() async throws {
        indexData = nil
        thumbs.removeAll()
        thumbnailCount = 0
    }
}

private enum FakeError: Error {
    case readOnly
}

/// 首次 storeIndex 会阻塞，用于复现 flush 等待 SMB 写盘期间的并发 store/removeAll。
private actor GatedSidecarProvider: ThumbnailSidecarProviding {
    private(set) var indexData: Data?
    private(set) var thumbnailCount = 0
    private var thumbs: [String: Data] = [:]
    private var firstWriteStarted = false
    private var firstWriteWaiter: CheckedContinuation<Void, Never>?
    private var firstWriteRelease: CheckedContinuation<Void, Never>?

    func waitForFirstIndexWrite() async {
        if firstWriteStarted { return }
        await withCheckedContinuation { firstWriteWaiter = $0 }
    }

    func releaseFirstIndexWrite() {
        firstWriteRelease?.resume()
        firstWriteRelease = nil
    }

    func prepare() async throws {}

    func loadIndex() async throws -> Data? { indexData }

    func storeIndex(_ data: Data) async throws {
        if !firstWriteStarted {
            firstWriteStarted = true
            firstWriteWaiter?.resume()
            firstWriteWaiter = nil
            await withCheckedContinuation { firstWriteRelease = $0 }
        }
        indexData = data
    }

    func loadThumbnail(relativePath: String) async throws -> Data? {
        thumbs[relativePath]
    }

    func storeThumbnail(_ data: Data, relativePath: String) async throws {
        thumbs[relativePath] = data
        thumbnailCount = thumbs.count
    }

    func removeThumbnail(relativePath: String) async throws {
        thumbs[relativePath] = nil
        thumbnailCount = thumbs.count
    }

    func removeAll() async throws {
        indexData = nil
        thumbs.removeAll()
        thumbnailCount = 0
    }
}
