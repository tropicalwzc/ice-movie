import CFFmpeg
import Foundation
import XCTest
@testable import RenderKit

/// 回放缓存的准入判定。
///
/// 背景：缓存窗口满了如果按「删掉关键帧后的第 1 帧」方式缩容，`recent[0]`
/// 仍然是关键帧，但段内会出现越来越大的缺口。回放这种序列会让显示层因
/// 参考帧缺失解码失败，反而触发一次恢复 + seek。这里用帧序号把缺口挡在
/// 回放之前。
final class VideoRendererReplayTests: XCTestCase {

    func testSingleKeyframeIsReplayable() {
        XCTAssertTrue(VideoRenderer.isReplayable(firstIsKeyframe: true, sequences: [7]))
    }

    func testEmptySnapshotIsNotReplayable() {
        XCTAssertFalse(VideoRenderer.isReplayable(firstIsKeyframe: false, sequences: []))
    }

    func testNonKeyframeHeadIsNotReplayable() {
        // 起播前绑定：缓存从非关键帧开始，无法作为解码起点。
        XCTAssertFalse(VideoRenderer.isReplayable(firstIsKeyframe: false, sequences: [1, 2, 3]))
    }

    func testContiguousSnapshotIsReplayable() {
        XCTAssertTrue(
            VideoRenderer.isReplayable(firstIsKeyframe: true, sequences: [10, 11, 12, 13])
        )
    }

    /// 旧裁剪逻辑的产物：关键帧 + 跳过了若干帧的尾部。
    func testSnapshotWithGapIsNotReplayable() {
        XCTAssertFalse(
            VideoRenderer.isReplayable(firstIsKeyframe: true, sequences: [10, 11, 40, 41])
        )
    }

    /// 恢复清空后重新缓存时也会出现跳号（中间帧被丢给了旧层）。
    func testSnapshotWithSingleMissingFrameIsNotReplayable() {
        XCTAssertFalse(
            VideoRenderer.isReplayable(firstIsKeyframe: true, sequences: [10, 12, 13])
        )
    }

    func testNonMonotonicSequenceIsNotReplayable() {
        XCTAssertFalse(
            VideoRenderer.isReplayable(firstIsKeyframe: true, sequences: [10, 11, 10])
        )
    }

    func testOldPlaybackGenerationIsRejectedEvenForKeyframe() {
        XCTAssertFalse(
            VideoRenderer.shouldAcceptPlaybackSample(sampleGeneration: 7, currentGeneration: 8)
        )
        XCTAssertTrue(
            VideoRenderer.shouldAcceptPlaybackSample(sampleGeneration: 8, currentGeneration: 8)
        )
    }

    func testPacketOverflowDropsOldestNonKeyframeAndAcceptsNextKeyframe() async {
        let gate = DispatchSemaphore(value: 0)
        let started = expectation(description: "首个视频包进入 handler")
        let overflow = LockedCounter()
        let pipeline = VideoPacketPipeline(maxPackets: 1, maxBytes: 1024) { _, _ in
            started.fulfill()
            gate.wait()
        }
        pipeline.onOverflow = { _ in overflow.increment() }

        enqueuePacket(to: pipeline, pts: 0, keyframe: true)
        await fulfillment(of: [started], timeout: 1)
        enqueuePacket(to: pipeline, pts: 1, keyframe: false)
        enqueuePacket(to: pipeline, pts: 2, keyframe: false)
        enqueuePacket(to: pipeline, pts: 3, keyframe: true)

        let metrics = pipeline.metrics
        XCTAssertEqual(overflow.value, 1)
        XCTAssertEqual(metrics.dropped, 2, "应淘汰最老非关键帧，并丢弃溢出后的非关键帧")
        XCTAssertEqual(metrics.queueDepth, 1, "下一个关键帧应能直接恢复队列")
        XCTAssertEqual(pipeline.currentGeneration, 1)

        pipeline.stop()
        gate.signal()
    }

    private func enqueuePacket(
        to pipeline: VideoPacketPipeline,
        pts: Int64,
        keyframe: Bool
    ) {
        let packet = av_packet_alloc()!
        packet.pointee.pts = pts
        packet.pointee.flags = keyframe ? AV_PKT_FLAG_KEY : 0
        pipeline.enqueue(packet)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int { lock.withLock { storage } }

    func increment() {
        lock.withLock { storage += 1 }
    }
}
