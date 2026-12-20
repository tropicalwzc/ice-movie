import XCTest
@testable import RenderKit

/// 预读水位回归：音频和视频都要补到 15 秒高水位才停止读包，避免网络抖动直接进入“缓冲中”。
final class PlaybackReadPolicyTests: XCTestCase {
    func testAudioStarvationOverridesVideoBackpressure() {
        XCTAssertFalse(
            PlaybackEngine.isReadAheadEnough(audioAhead: 0.05, videoAhead: 15.1),
            "音频接近欠载时不能因为视频领先而停止读包，否则缓冲永远无法恢复"
        )
    }

    func testAudioBelowTargetKeepsReading() {
        XCTAssertFalse(PlaybackEngine.isReadAheadEnough(audioAhead: 0.6, videoAhead: 15.1))
        XCTAssertFalse(PlaybackEngine.isReadAheadEnough(audioAhead: 14.9, videoAhead: 15.1))
    }

    func testVideoBelowTargetKeepsReadingEvenWhenAudioHealthy() {
        XCTAssertFalse(
            PlaybackEngine.isReadAheadEnough(audioAhead: 15.2, videoAhead: 2.0),
            "音频已够但视频不足时仍要继续读，提前把视频缓冲垫高"
        )
    }

    func testBothBuffersHealthyStopsReading() {
        XCTAssertTrue(PlaybackEngine.isReadAheadEnough(audioAhead: 15.2, videoAhead: 15.2))
    }

    func testAudioOnlyUsesAudioTarget() {
        XCTAssertFalse(PlaybackEngine.isReadAheadEnough(audioAhead: 14.9, videoAhead: nil))
        XCTAssertTrue(PlaybackEngine.isReadAheadEnough(audioAhead: 15.1, videoAhead: nil))
    }

    func testDelayedRefreshRequiresPendingKeyframeAndCurrentGeneration() {
        XCTAssertTrue(
            VideoRenderer.shouldPerformDelayedRefresh(
                needsKeyframe: true,
                currentGeneration: 3,
                capturedGeneration: 3
            )
        )
        XCTAssertFalse(
            VideoRenderer.shouldPerformDelayedRefresh(
                needsKeyframe: false,
                currentGeneration: 3,
                capturedGeneration: 3
            )
        )
        XCTAssertFalse(
            VideoRenderer.shouldPerformDelayedRefresh(
                needsKeyframe: true,
                currentGeneration: 4,
                capturedGeneration: 3
            )
        )
    }

    func testAudioClockSubtractsPostSeekSampleBaseline() {
        // 节点 sampleTime 从 26s 继续，不能把 26s 加到锚点上。
        XCTAssertEqual(
            AudioOutput.playedTime(
                anchor: 100,
                sampleTime: 1_296_000,
                baseline: 1_248_000,
                sampleRate: 48_000
            ),
            101,
            accuracy: 0.0001
        )
    }

    func testAudioClockBaselineStartsAtZero() {
        XCTAssertEqual(
            AudioOutput.playedTime(
                anchor: 200,
                sampleTime: 48_000,
                baseline: 0,
                sampleRate: 48_000
            ),
            201,
            accuracy: 0.0001
        )
    }

    func testAudioClockClampsBeforeBaseline() {
        XCTAssertEqual(
            AudioOutput.playedTime(
                anchor: 300,
                sampleTime: 100,
                baseline: 200,
                sampleRate: 48_000
            ),
            300,
            accuracy: 0.0001
        )
    }

    func testPureVideoUsesVideoTarget() {
        XCTAssertFalse(PlaybackEngine.isReadAheadEnough(audioAhead: nil, videoAhead: 14.9))
        XCTAssertTrue(PlaybackEngine.isReadAheadEnough(audioAhead: nil, videoAhead: 15.1))
    }

    func testAudioSessionActivityCountsLastPlaybackAndLivePhoto() {
        // 只验证纯计数状态机：不触发真实 AVAudioSession.setActive，
        // 避免单测宿主 App 的音频会话被激活/停用而产生副作用。
        var counter = PlaybackAudioSessionActivityCounter()
        XCTAssertEqual(counter.activeCount, 0)
        let first = counter.begin()
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(first.activated)
        let second = counter.begin()
        XCTAssertEqual(second.count, 2)
        XCTAssertFalse(second.activated)
        XCTAssertEqual(counter.activeCount, 2)
        let firstEnd = counter.end()
        XCTAssertEqual(firstEnd.count, 1)
        XCTAssertFalse(firstEnd.deactivated)
        let lastEnd = counter.end()
        XCTAssertEqual(lastEnd.count, 0)
        XCTAssertTrue(lastEnd.deactivated)
        XCTAssertEqual(counter.activeCount, 0)
        let extraEnd = counter.end()
        XCTAssertEqual(extraEnd.count, 0)
        XCTAssertTrue(extraEnd.deactivated)
        XCTAssertEqual(counter.activeCount, 0)
        _ = counter.begin()
        XCTAssertTrue(counter.reset())
        XCTAssertEqual(counter.activeCount, 0)
        XCTAssertFalse(counter.reset())
    }

    func testAudioOutputBufferedAheadHardLimit() {
        XCTAssertEqual(AudioOutput.maxBufferedAheadSeconds, 15.0)
    }
}
