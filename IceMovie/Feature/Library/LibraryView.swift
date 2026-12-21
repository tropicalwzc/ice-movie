import DemuxKit
import IceCore
import MediaLibraryKit
import Observation
import PersistenceKit
import RenderKit
import SubtitleKit
import SwiftData
import SwiftUI
import UIKit

/// 点击后立即出现、但引擎尚未就绪的播放页状态。
/// 它只持有占位图与取消标记，真正的 SMB/解封装工作由 `preparePlayback` 异步完成。
@MainActor
@Observable
final class PendingPlayback: Identifiable {
    let id = UUID()
    let entry: MediaEntry
    let label: String
    let poster: UIImage?
    let requestedAt: Double
    var presentedAt: Double?
    var failure: PlaybackFailure?
    var cancelled = false

    init(entry: MediaEntry, label: String, poster: UIImage?, requestedAt: Double) {
        self.entry = entry
        self.label = label
        self.poster = poster
        self.requestedAt = requestedAt
    }

    var presentedMilliseconds: Int {
        let end = presentedAt ?? ProcessInfo.processInfo.systemUptime
        return max(0, Int((end - requestedAt) * 1000))
    }
}

/// 播放页准备态：占位图 + 加载指示；失败时就地展示错误与返回入口。
struct PendingPlayerScreen: View {
    let pending: PendingPlayback
    let isFullscreen: Bool
    let onClose: () -> Void
    let onPresented: () -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let poster = pending.poster {
                Image(uiImage: poster)
                    .resizable()
                    .scaledToFit()
                    .opacity(pending.failure == nil ? 0.55 : 0.25)
                    .blur(radius: pending.failure == nil ? 1.5 : 4)
            }
            VStack(spacing: 14) {
                if let failure = pending.failure {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(failure.title)
                        .font(.headline)
                    Text(failure.message)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(maxWidth: 420)
                    Button("返回媒体库", action: onClose)
                        .buttonStyle(.borderedProminent)
                        .padding(.top, 4)
                } else {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                    Text(pending.label)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    Text("正在准备播放…")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.65))
                }
            }
            .padding(24)
        }
        .overlay(alignment: .topLeading) {
            if isFullscreen {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .padding(10)
                        .background(.black.opacity(0.45), in: Circle())
                }
                .tint(.white)
                .padding(.top, 12)
                .padding(.leading, 16)
                .accessibilityLabel("关闭播放")
                .accessibilityIdentifier("pending.close")
            }
        }
        .onAppear {
            if pending.presentedAt == nil {
                pending.presentedAt = ProcessInfo.processInfo.systemUptime
            }
            onPresented()
        }
    }
}

/// 内封轨在前、外挂轨在后，按 id 去重；位图字幕没有文本渲染路径，始终排除。
func mergedSubtitleTracks(
    existing: [SubtitleTrack],
    incoming: [SubtitleTrack]
) -> [SubtitleTrack] {
    var ids = Set(existing.map(\.id))
    var result = existing
    for track in incoming where track.format != .bitmap {
        guard !ids.contains(track.id) else { continue }
        ids.insert(track.id)
        result.append(track)
    }
    return result
}

enum SubtitleSeekRefreshPolicy {
    /// 目标时刻没有可见字幕就立即刷新；附近存在未来 cue 不能填上当前空档。
    static func shouldRefresh(
        timeline: SubtitleTimeline?,
        at position: Double
    ) -> Bool {
        guard let timeline else { return true }
        return timeline.active(at: position).isEmpty
    }
}

@MainActor
@Observable
final class LibraryPlaybackSession: Identifiable {
    let id = UUID()
    deinit {
        // 压测切文件时核对会话是否按时释放（泄漏会连带引擎与预读缓冲）。
        Log.info(.app, "播放会话释放 id=\(id.uuidString.prefix(8))")
    }
    let engine: PlaybackEngine
    let renderer: VideoRenderer
    let label: String
    let entry: MediaEntry
    private(set) var tracks: [SubtitleTrack]
    /// 从点击到容器探测、字幕发现和引擎创建完成的时间。
    let prepareMilliseconds: Int
    let sourceOpenMilliseconds: Int
    let probeMilliseconds: Int
    let subtitleMilliseconds: Int
    let engineMilliseconds: Int
    let openInputMilliseconds: Int
    let streamInfoMilliseconds: Int
    var startup: StartupDiagnostics
    var selectedTrack: SubtitleTrack?
    var timeline: SubtitleTimeline?
    var subtitleScript: String?
    var subtitleFonts: [SubtitleFont] = []
    var subtitleError: String?
    var subtitleLoading = false
    /// 从开始加载字幕到第一条 cue 可显示的时间；用于定位“字幕很久不出来”。
    var subtitleFirstCueMilliseconds = 0
    private var subtitleStartedAt: Double = 0
    var fontSize: Double = SubtitlePreferences.fontSize
    var bottomPadding: Double = SubtitlePreferences.bottomPadding
    var subtitleOffset: Double = SubtitlePreferences.offset
    var progressKey: String {
        PlaybackProgressPolicy.key(path: entry.path, size: entry.size, modified: entry.modified)
    }
    private let loader: SubtitleLoader
    private let source: any LibrarySource
    private var subtitleTask: Task<Void, Never>?
    private var shardedLoader: ShardedSubtitleLoader?
    private var collectedCues: [String: SubtitleCue] = [:]
    private var sawSubtitlePackets = false

    init(
        engine: PlaybackEngine,
        renderer: VideoRenderer,
        label: String,
        entry: MediaEntry,
        tracks: [SubtitleTrack],
        prepareMilliseconds: Int,
        sourceOpenMilliseconds: Int,
        probeMilliseconds: Int,
        subtitleMilliseconds: Int,
        engineMilliseconds: Int,
        openInputMilliseconds: Int,
        streamInfoMilliseconds: Int,
        startup: StartupDiagnostics,
        selectedTrack: SubtitleTrack?,
        timeline: SubtitleTimeline?,
        loader: SubtitleLoader
    ) {
        self.engine = engine
        self.renderer = renderer
        self.label = label
        self.entry = entry
        self.tracks = tracks
        self.prepareMilliseconds = prepareMilliseconds
        self.sourceOpenMilliseconds = sourceOpenMilliseconds
        self.probeMilliseconds = probeMilliseconds
        self.subtitleMilliseconds = subtitleMilliseconds
        self.engineMilliseconds = engineMilliseconds
        self.openInputMilliseconds = openInputMilliseconds
        self.streamInfoMilliseconds = streamInfoMilliseconds
        self.startup = startup
        self.selectedTrack = selectedTrack
        self.timeline = timeline
        self.loader = loader
        self.source = loader.source
    }

    private var subtitlesStarted = false
    private var subtitleSeekFallbackTask: Task<Void, Never>?
    private var externalTracksTask: Task<[SubtitleTrack], Never>?
    private var externalMergeTask: Task<Void, Never>?

    /// 外挂字幕后台扫描完成后合并；只捕获外部任务句柄与弱会话，
    /// 关闭播放时可立即取消且不因 PreparedPlayback 被整体强持有。
    func startExternalTracksScan(_ task: Task<[SubtitleTrack], Never>, startedAt: Double) {
        externalTracksTask?.cancel()
        externalTracksTask = task
        externalMergeTask?.cancel()
        externalMergeTask = Task { @MainActor [weak self, task] in
            let external = await task.value
            guard !Task.isCancelled, let self else { return }
            self.startup.subtitleScanMilliseconds = Int(
                (ProcessInfo.processInfo.systemUptime - startedAt) * 1000
            )
            self.externalTracksTask = nil
            self.externalMergeTask = nil
            self.mergeExternalTracks(external)
        }
    }

    /// 由播放会话在完成续播 seek 后调用，带上真实起播位置：
    /// 分片字幕直接读目标时间附近，不再先扫 0 秒、也不用空等起播稳定。
    func startSubtitles(at position: Double) {
        guard !subtitlesStarted else { return }
        subtitlesStarted = true
        subtitleStartedAt = ProcessInfo.processInfo.systemUptime
        loadInitialSubtitle(startPosition: position)
    }

    private func markSubtitleCue() {
        guard subtitleFirstCueMilliseconds == 0, subtitleStartedAt > 0 else { return }
        subtitleFirstCueMilliseconds = Int(
            (ProcessInfo.processInfo.systemUptime - subtitleStartedAt) * 1000
        )
    }

    /// 外挂字幕在后台扫描完成后合并；不覆盖用户已手动选择的轨道。
    func mergeExternalTracks(_ external: [SubtitleTrack]) {
        let existingCount = tracks.count
        let merged = mergedSubtitleTracks(existing: tracks, incoming: external)
        guard merged.count > existingCount else { return }
        tracks = merged
        Log.info(
            .subtitle,
            "外挂字幕已合并 新增=\(merged.count - existingCount) 总数=\(tracks.count) "
                + "当前选择=\(selectedTrack?.title ?? "无")"
        )
        // 之前没有内封轨、也没被用户手动关字幕时，补上默认外挂轨。
        if selectedTrack == nil, timeline == nil, SubtitlePreferences.enabled {
            loadInitialSubtitle(startPosition: engine.clock.currentTime)
        }
    }

    func loadInitialSubtitle(startPosition: Double = 0) {
        guard timeline == nil, SubtitlePreferences.enabled else { return }
        let candidates = SubtitleDiscovery.ordered(tracks)
        guard !candidates.isEmpty else { return }
        Log.info(
            .subtitle,
            "字幕候选 \(candidates.count) 条 顺序=\(candidates.map(\.language.displayName).joined(separator: " > "))"
        )
        // 大文件 ASS 直接复用播放泵读到的字幕包：必须在 engine.play() 之前同步挂上，
        // 否则第一个 Cluster 的字幕包会被播放泵读掉而错过。
        if let first = candidates.first,
           let index = playbackCollectedIndex(first) {
            selectedTrack = first
            startCollected(
                first,
                streamIndex: index,
                fallbackCandidates: Array(candidates.dropFirst())
            )
            return
        }
        loadCandidates(candidates, startPosition: startPosition)
    }

    /// 按顺序尝试候选轨；分片加载失败时也从这里回退到后续候选。
    private func loadCandidates(
        _ candidates: [SubtitleTrack],
        startPosition: Double? = nil
    ) {
        subtitleTask?.cancel()
        shardedLoader?.stop()
        shardedLoader = nil
        engine.setSubtitleCollector(streamIndex: nil, onEvents: nil)
        collectedCues.removeAll()
        sawSubtitlePackets = false
        let position = startPosition ?? engine.clock.currentTime
        subtitleTask = Task { @MainActor [weak self] in
            await self?.loadCandidatesInOrder(candidates, startPosition: position)
        }
    }

    private func loadCandidatesInOrder(
        _ candidates: [SubtitleTrack],
        startPosition: Double
    ) async {
        for (offset, candidate) in candidates.enumerated() {
            if Task.isCancelled { return }
            if let index = playbackCollectedIndex(candidate) {
                selectedTrack = candidate
                let fallback = Array(candidates.dropFirst(offset + 1))
                startCollected(
                    candidate,
                    streamIndex: index,
                    fallbackCandidates: fallback
                )
                return
            }
            subtitleLoading = true
            do {
                let loaded = try await loader.load(candidate)
                // 取消后仍可能拿到旧任务的结果，不能再覆盖新选择。
                guard !Task.isCancelled else { return }
                guard !loaded.timeline.cues.isEmpty else {
                    subtitleLoading = false
                    continue
                }
                selectedTrack = candidate
                timeline = loaded.timeline
                subtitleScript = loaded.script
                markSubtitleCue()
                subtitleFonts = loaded.fonts
                subtitleError = nil
                subtitleLoading = false
                Log.info(
                    .subtitle,
                    "默认字幕就绪 \(candidate.title) 语言=\(candidate.language.displayName) "
                        + "条目=\(loaded.timeline.cues.count) 渲染=\(loaded.script == nil ? "系统文字" : "libass")"
                )
                return
            } catch {
                guard !Task.isCancelled else { return }
                subtitleLoading = false
                subtitleError = "\(candidate.title)：\(error.localizedDescription)"
                Log.error(.subtitle, "默认字幕加载失败 \(candidate.title)：\(error.localizedDescription)")
            }
        }
        subtitleLoading = false
    }

    func select(_ track: SubtitleTrack?) {
        if let track, track.format == .bitmap {
            subtitleError = "\(track.title)：位图字幕暂不支持"
            Log.info(.subtitle, "忽略位图字幕选择 \(track.title)")
            return
        }
        subtitleTask?.cancel()
        shardedLoader?.stop()
        shardedLoader = nil
        engine.setSubtitleCollector(streamIndex: nil, onEvents: nil)
        collectedCues.removeAll()
        sawSubtitlePackets = false
        subtitleError = nil
        selectedTrack = track
        SubtitlePreferences.enabled = track != nil
        if let track {
            SubtitlePreferences.lastLanguage = track.language
        }
        guard let track else {
            subtitleTask?.cancel()
            subtitleTask = nil
            subtitleLoading = false
            timeline = nil
            subtitleScript = nil
            subtitleFonts = []
            Log.info(.subtitle, "字幕已关闭")
            return
        }
        if let index = playbackCollectedIndex(track) {
            startCollected(track, streamIndex: index)
            return
        }
        subtitleLoading = true
        let loader = self.loader
        subtitleTask = Task { @MainActor [weak self] in
            do {
                let began = ProcessInfo.processInfo.systemUptime
                let loaded = try await loader.load(track)
                // 用户可能已经切到另一条字幕：旧结果必须丢弃。
                guard !Task.isCancelled, let self else { return }
                self.timeline = loaded.timeline
                self.subtitleScript = loaded.script
                self.markSubtitleCue()
                self.subtitleFonts = loaded.fonts
                self.subtitleError = nil
                self.subtitleLoading = false
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
                Log.info(
                    .subtitle,
                    "切换字幕 \(track.title) 语言=\(track.language.displayName) "
                        + "条目=\(loaded.timeline.cues.count) 耗时=\(elapsed)ms "
                        + "渲染=\(loaded.script == nil ? "系统文字" : "libass")"
                )
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.subtitleLoading = false
                self.subtitleError = "\(track.title)：\(error.localizedDescription)"
                Log.error(.subtitle, "切换字幕失败 \(track.title)：\(error.localizedDescription)")
            }
        }
    }

    /// 内封文本字幕一律复用播放泵：字幕尽快出现优先于 libass 样式。
    /// 小文件 ASS 也不再做全片扫描——SMB 上 300–800MB 的 ASS 全扫可达数分钟，
    /// 远慢于一条 1–2 分钟的验收样本。
    private func playbackCollectedIndex(_ track: SubtitleTrack) -> Int? {
        guard case .embedded(let index) = track.source,
              track.format != .bitmap else { return nil }
        return index
    }

    /// 直接复用播放泵已读到的字幕包，不再为字幕单独扫 SMB。
    private func startCollected(
        _ track: SubtitleTrack,
        streamIndex: Int,
        fallbackCandidates: [SubtitleTrack] = []
    ) {
        clearSubtitleSeekRecovery()
        shardedLoader?.stop()
        shardedLoader = nil
        subtitleTask?.cancel()
        timeline = nil
        subtitleScript = nil
        subtitleFonts = []
        subtitleError = nil
        subtitleLoading = false
        collectedCues.removeAll()
        sawSubtitlePackets = false
        engine.setSubtitleCollector(streamIndex: streamIndex) { [weak self] events in
            Task { @MainActor [weak self] in
                self?.appendCollected(events)
            }
        }
        engine.setSeekObserver { [weak self] target in
            Task { @MainActor [weak self] in
                self?.scheduleSeekSubtitleRecovery(
                    track: track,
                    streamIndex: streamIndex,
                    target: target,
                    fallbackCandidates: fallbackCandidates
                )
            }
        }
        Log.info(
            .subtitle,
            "字幕随播放流采集 \(track.title) stream=\(streamIndex) "
                + "文件大小=\(entry.size / 1024 / 1024)MB"
        )
        // 实时采集在 seek 后可能只留下开场少量包，不能一直等到用户暂停才刷新。
        // 连续 8 秒没有当前可见 cue，且累计 cue 仍很少时，提前回退到目标位置分片加载。
        subtitleTask = Task { @MainActor [weak self] in
            let began = ProcessInfo.processInfo.systemUptime
            var inactiveSeconds = 0
            while !Task.isCancelled,
                  ProcessInfo.processInfo.systemUptime - began < 45 {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                if self.collectedCues.count >= 20 { return }
                let now = self.engine.clock.currentTime
                let activeCues = self.timeline?.active(at: now).count ?? 0
                if activeCues == 0 {
                    inactiveSeconds += 1
                } else {
                    inactiveSeconds = 0
                }
                guard inactiveSeconds >= 8 || self.collectedCues.isEmpty && inactiveSeconds >= 4 else {
                    continue
                }
                Log.notice(
                    .subtitle,
                    "播放流字幕覆盖不足，回退分片加载 条目=\(self.collectedCues.count) "
                        + "位置=\(String(format: "%.1f", now))s"
                )
                self.engine.setSubtitleCollector(streamIndex: nil, onEvents: nil)
                self.startSharded(
                    track,
                    streamIndex: streamIndex,
                    startPosition: now,
                    fallbackCandidates: fallbackCandidates
                )
                return
            }
        }
    }

    private func scheduleSeekSubtitleRecovery(
        track: SubtitleTrack,
        streamIndex: Int,
        target: Double,
        fallbackCandidates: [SubtitleTrack]
    ) {
        guard shardedLoader == nil, selectedTrack?.id == track.id else { return }
        subtitleSeekFallbackTask?.cancel()
        subtitleSeekFallbackTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.shardedLoader == nil,
                  self.selectedTrack?.id == track.id,
                  SubtitleSeekRefreshPolicy.shouldRefresh(
                      timeline: self.timeline,
                      at: target
                  ) else {
                return
            }
            self.subtitleSeekFallbackTask = nil
            Log.info(
                .subtitle,
                "seek 后字幕时间线未覆盖目标，立即分片加载 "
                    + "位置=\(String(format: "%.1f", target))s"
            )
            self.startSharded(
                track,
                streamIndex: streamIndex,
                startPosition: target,
                fallbackCandidates: fallbackCandidates
            )
        }
    }

    private func clearSubtitleSeekRecovery() {
        subtitleSeekFallbackTask?.cancel()
        subtitleSeekFallbackTask = nil
        engine.setSeekObserver(nil)
    }

    private func appendCollected(_ events: [SubtitlePacketEvent]) {
        sawSubtitlePackets = true
        var changed = false
        for event in events {
            guard let cue = ShardedSubtitleLoader.makeCue(event) else { continue }
            let key = "\(cue.start)|\(cue.end)|\(cue.text)"
            if collectedCues[key] == nil {
                collectedCues[key] = cue
                changed = true
            }
        }
        guard changed else { return }
        let cues = collectedCues.values.sorted {
            $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start
        }
        timeline = SubtitleTimeline(cues: cues)
        subtitleLoading = false
        markSubtitleCue()
        if collectedCues.count == 1 || collectedCues.count % 100 == 0 {
            let now = engine.clock.currentTime
            let active = timeline?.active(at: now).count ?? 0
            Log.info(
                .subtitle,
                "字幕采集进度 条目=\(collectedCues.count) 位置=\(String(format: "%.1f", now))s "
                    + "当前可见=\(active)"
            )
        }
    }

    private func startSharded(
        _ track: SubtitleTrack,
        streamIndex: Int,
        startPosition: Double,
        fallbackCandidates: [SubtitleTrack] = []
    ) {
        clearSubtitleSeekRecovery()
        subtitleTask?.cancel()
        subtitleTask = nil
        engine.setSubtitleCollector(streamIndex: nil, onEvents: nil)
        collectedCues.removeAll()
        sawSubtitlePackets = false
        shardedLoader?.stop()
        timeline = nil
        subtitleScript = nil
        subtitleFonts = []
        subtitleError = nil
        let loader = ShardedSubtitleLoader(
            engine: engine,
            source: source,
            entry: entry,
            streamIndex: streamIndex
        )
        loader.onCues = { [weak self] cues in
            self?.timeline = SubtitleTimeline(cues: cues)
        }
        loader.onLoadingChange = { [weak self] loading in
            self?.subtitleLoading = loading
        }
        loader.onError = { [weak self] message in
            guard let self else { return }
            self.subtitleError = message.map { "\(track.title)：\($0)" }
            guard let message else { return }
            Log.error(.subtitle, "分片字幕错误：\(message)")
            self.subtitleLoading = false
            guard !fallbackCandidates.isEmpty else { return }
            Log.info(
                .subtitle,
                "分片字幕失败，回退后续候选 \(fallbackCandidates.count) 条 "
                    + "顺序=\(fallbackCandidates.map(\.language.displayName).joined(separator: " > "))"
            )
            self.selectedTrack = nil
            self.loadCandidates(fallbackCandidates)
        }
        shardedLoader = loader
        engine.setSeekObserver { [weak self, weak loader] target in
            Task { @MainActor [weak self, weak loader] in
                guard let self,
                      let loader,
                      self.shardedLoader === loader,
                      self.selectedTrack?.id == track.id else {
                    return
                }
                Log.info(
                    .subtitle,
                    "分片字幕随 seek 重置 "
                        + "位置=\(String(format: "%.1f", target))s"
                )
                self.subtitleLoading = true
                self.timeline = nil
                loader.rebase(to: target)
            }
        }
        subtitleLoading = true
        Log.info(
            .subtitle,
            "分片字幕开始 \(track.title) stream=\(streamIndex) 文件大小=\(entry.size / 1024 / 1024)MB "
                + "起播=\(String(format: "%.1f", startPosition))s"
        )
        loader.start(at: startPosition)
    }

    /// “从头开始”时旧位置的字幕时间线和采集包都不能继续使用。
    func prepareForRestartFromBeginning() {
        guard let selectedTrack, playbackCollectedIndex(selectedTrack) != nil else {
            return
        }
        subtitleTask?.cancel()
        subtitleTask = nil
        engine.setSubtitleCollector(streamIndex: nil, onEvents: nil)
        timeline = nil
        subtitleScript = nil
        subtitleFonts = []
        subtitleError = nil
        subtitleLoading = true
    }

    func stopSubtitles() {
        clearSubtitleSeekRecovery()
        subtitleTask?.cancel()
        subtitleTask = nil
        externalTracksTask?.cancel()
        externalTracksTask = nil
        externalMergeTask?.cancel()
        externalMergeTask = nil
        shardedLoader?.stop()
        shardedLoader = nil
        engine.setSubtitleCollector(streamIndex: nil, onEvents: nil)
        engine.setSeekObserver(nil)
        collectedCues.removeAll()
        sawSubtitlePackets = false
        subtitleLoading = false
    }

    func adjustFontSize(_ delta: Double) {
        fontSize = SubtitlePreferences.clamp(fontSize + delta, 14, 36)
        SubtitlePreferences.fontSize = fontSize
        Log.info(.subtitle, "字幕字号=\(Int(fontSize))")
    }

    func adjustBottomPadding(_ delta: Double) {
        bottomPadding = SubtitlePreferences.clamp(bottomPadding + delta, 60, 260)
        SubtitlePreferences.bottomPadding = bottomPadding
        Log.info(.subtitle, "字幕底部距离=\(Int(bottomPadding))")
    }

    func adjustSubtitleOffset(_ delta: Double) {
        subtitleOffset = SubtitlePreferences.clamp(subtitleOffset + delta, -10, 10)
        SubtitlePreferences.offset = subtitleOffset
        Log.info(.subtitle, "字幕偏移=\(String(format: "%+.1f", subtitleOffset))s")
    }
}

/// 媒体库入口：按实际可用宽度选择单栈或分栏外壳。
/// 两种外壳共享同一个 `LibraryStore`，切换时不重建目录与滚动状态。
struct LibraryView: View {
    @Bindable var store: LibraryStore
    @Bindable var photoSync: PhotoSyncModel
    var onDisconnect: (() -> Void)?
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @State private var showDiagnostics = ProcessInfo.processInfo.arguments.contains("-diagnostics")
    @State private var appliedLaunchSearch = false
    @State private var appliedLaunchPlayback = false
    @State private var appliedLaunchSeek = false
    @State private var appliedLaunchClose = false
    @State private var playback: LibraryPlaybackSession?
    /// 点击后立即出现的准备态；与 `playback` 互斥，失败时保留并就地展示错误。
    @State private var pendingPlayback: PendingPlayback?
    @State private var imageGallery: ImageGallerySession?
    @State private var isPlayerFullscreen = false
    @State private var inlineGeneration = 0
    @State private var currentShell: LibraryShell = .compact
    @State private var playbackTask: Task<Void, Never>?
    @State private var progressTask: Task<Void, Never>?
    @State private var throughputTask: Task<Void, Never>?
    @State private var autoAdvanceTask: Task<Void, Never>?
    @State private var resumeNotice: String?
    @State private var resumeNoticeTask: Task<Void, Never>?
    @State private var stressTask: Task<Void, Never>?
    @State private var documentSelfTestStarted = false

    var body: some View {
        ZStack {
            GeometryReader { proxy in
                let shell = forcedShell
                    ?? (proxy.size.width >= LibraryBreakpoint.regularWidth ? .split : .compact)

                Group {
                    if shell == .split {
                        splitShell
                    } else {
                        compactShell
                    }
                }
                .task(id: shell) {
                    currentShell = shell
                    store.updateShell(shell)
                }
                .task {
                    store.onPlaybackRequested = { entry in
                        openPlayback(entry)
                    }
                    store.onImageGalleryRequested = { session in
                        presentImageGallery(session)
                    }
                    store.onShareWillChange = {
                        imageGallery = nil
                        closePlayback(restoreOrientation: false)
                    }
                    applyLaunchSearchIfNeeded()
                    openLaunchPlaybackIfNeeded()
                    startStressTestIfRequested()
                    startDocumentSelfTestIfRequested()
                }
            }

            // iPhone / 紧凑布局直接用根视图内的全屏层，不经过 fullScreenCover：
            // 系统弹层的视图控制器只报告竖屏，会拒绝 requestGeometryUpdate 的横屏请求。
            if currentShell == .compact,
               playback != nil || pendingPlayback != nil,
               isPlayerFullscreen {
                fullscreenPlayer
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .zIndex(10)
            }

            if let imageGallery {
                ImageGalleryView(session: imageGallery, onClose: closeImageGallery)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .zIndex(20)
                    .transition(.opacity)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .environment(store)
        .environment(photoSync)
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsView()
        }
        .onChange(of: scenePhase) { _, phase in
            // 前后台切换立即落盘心跳；挂起后被系统回收的退出没有崩溃日志，
            // 「最后心跳 ↔ 下次冷启动」的间隔是判定回收时间的唯一证据。
            LifecycleHeartbeat.markAliveNow()
            // 退到后台或切换应用时立即落盘，避免依赖下一次防抖/轮询。
            if phase != .active {
                saveProgress()
                store.persistAspectRatiosIfNeeded()
            }
            photoSync.handleScenePhase(phase)
        }
        .alert(
            store.playbackFailure?.title ?? "无法播放",
            isPresented: Binding(
                get: { store.playbackFailure != nil && pendingPlayback == nil },
                set: { if !$0 { store.dismissPlaybackFailure() } }
            ),
            presenting: store.playbackFailure
        ) { _ in
            Button("返回媒体库", role: .cancel) {
                store.dismissPlaybackFailure()
            }
        } message: { failure in
            Text(failure.message)
        }
        .fullScreenCover(
            isPresented: Binding(
                get: { isPlayerFullscreen && currentShell != .compact },
                set: { isPlayerFullscreen = $0 }
            ),
            onDismiss: {
                // 全屏覆盖层持有过渲染器的弱引用；退出后重建内联画面并重新 bind。
                inlineGeneration += 1
            }
        ) {
            fullscreenPlayer
                .onAppear { Log.debug(.app, "全屏播放器已出现") }
                .onDisappear { Log.debug(.app, "全屏播放器已消失") }
        }
        .onChange(of: isPlayerFullscreen) { _, value in
            Log.debug(.app, "全屏状态变化=\(value) 会话=\(playback != nil)")
        }
    }

    @ViewBuilder
    private var fullscreenPlayer: some View {
        if let playback {
            PlayerScreen(
                engine: playback.engine,
                renderer: playback.renderer,
                label: playback.label,
                subtitle: playback.timeline,
                isFullscreen: true,
                onToggleFullscreen: {
                    Log.info(.app, "退出全屏请求，返回内联")
                    if currentShell == .compact {
                        closePlayback()
                    } else {
                        isPlayerFullscreen = false
                    }
                },
                onClose: { closePlayback() },
                subtitleTracks: playback.tracks,
                selectedSubtitle: playback.selectedTrack,
                subtitleScript: playback.subtitleScript,
                subtitleFonts: playback.subtitleFonts,
                subtitleLoading: playback.subtitleLoading,
                subtitleError: playback.subtitleError,
                subtitleFontSize: playback.fontSize,
                subtitleBottomPadding: playback.bottomPadding,
                subtitleOffset: playback.subtitleOffset,
                onSelectSubtitle: { playback.select($0) },
                onAdjustFontSize: { playback.adjustFontSize($0) },
                onAdjustBottomPadding: { playback.adjustBottomPadding($0) },
                onAdjustOffset: { playback.adjustSubtitleOffset($0) },
                resumeNotice: resumeNotice,
                onRestartFromBeginning: { restartPlayback() },
                onNextEpisode: nextPlayableEntry(for: playback.entry) == nil
                    ? nil
                    : { playNextEpisode() },
                onPreviousEpisode: previousPlayableEntry(for: playback.entry) == nil
                    ? nil
                    : { playPreviousEpisode() }
            )
        } else if let pendingPlayback {
            PendingPlayerScreen(
                pending: pendingPlayback,
                isFullscreen: true,
                onClose: { closePlayback() },
                onPresented: {
                    Log.info(.app, "播放页已出现（准备态） \(pendingPlayback.presentedMilliseconds)ms")
                    resumeNotice = nil
                }
            )
        } else {
            Color.black
                .ignoresSafeArea()
                .onAppear {
                    Log.notice(.app, "全屏内容没有播放会话，关闭全屏")
                    isPlayerFullscreen = false
                }
        }
    }

    private var compactShell: some View {
        NavigationStack {
            LibraryContentPage(
                store: store,
                showDiagnostics: $showDiagnostics,
                onDisconnect: disconnectAction
            )
            .id(store.currentPath)
        }
    }

    private var splitShell: some View {
        GeometryReader { proxy in
            let sidebarWidth = min(340, max(260, proxy.size.width * 0.28))
            HStack(spacing: 0) {
                LibrarySidebar()
                    .frame(width: sidebarWidth)
                    .background(Color(uiColor: .secondarySystemBackground))

                Divider()

                VStack(spacing: 0) {
                    if let playback, !isPlayerFullscreen {
                        inlinePlayerBar(playback)
                        PlayerScreen(
                            engine: playback.engine,
                            renderer: playback.renderer,
                            label: playback.label,
                            subtitle: playback.timeline,
                            isFullscreen: false,
                            onToggleFullscreen: nil,
                            onClose: nil,
                            subtitleTracks: playback.tracks,
                            selectedSubtitle: playback.selectedTrack,
                            subtitleScript: playback.subtitleScript,
                            subtitleFonts: playback.subtitleFonts,
                            subtitleLoading: playback.subtitleLoading,
                            subtitleError: playback.subtitleError,
                            subtitleFontSize: playback.fontSize,
                            subtitleBottomPadding: playback.bottomPadding,
                            subtitleOffset: playback.subtitleOffset,
                            onSelectSubtitle: { playback.select($0) },
                            onAdjustFontSize: { playback.adjustFontSize($0) },
                            onAdjustBottomPadding: { playback.adjustBottomPadding($0) },
                            onAdjustOffset: { playback.adjustSubtitleOffset($0) },
                            resumeNotice: resumeNotice,
                            onRestartFromBeginning: { restartPlayback() },
                            onNextEpisode: nextPlayableEntry(for: playback.entry) == nil
                                ? nil
                                : { playNextEpisode() },
                            onPreviousEpisode: previousPlayableEntry(for: playback.entry) == nil
                                ? nil
                                : { playPreviousEpisode() }
                        )
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .background(Color.black)
                        .clipped()
                        .id("\(playback.id)-\(inlineGeneration)")
                    } else if let pendingPlayback, !isPlayerFullscreen {
                        HStack(spacing: 10) {
                            Image(systemName: "player.fill")
                                .foregroundStyle(.secondary)
                            Text(pendingPlayback.label)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Spacer()
                            Button("取消") { closePlayback() }
                                .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .background(Color(uiColor: .secondarySystemBackground))
                        PendingPlayerScreen(
                            pending: pendingPlayback,
                            isFullscreen: false,
                            onClose: { closePlayback() },
                            onPresented: {
                                Log.info(
                                    .app,
                                    "内联播放页已出现（准备态） \(pendingPlayback.presentedMilliseconds)ms"
                                )
                            }
                        )
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .background(Color.black)
                        .clipped()
                    }

                    NavigationStack {
                        LibraryContentPage(
                            store: store,
                            showDiagnostics: $showDiagnostics,
                            onDisconnect: disconnectAction
                        )
                        .id(store.currentPath)
                    }
                }
            }
        }
    }

    private func inlinePlayerBar(_ playback: LibraryPlaybackSession) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "play.rectangle.fill")
                .foregroundStyle(Color.accentColor)
            Text(playback.label)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.head)
            Text("\(playback.engine.videoCodecName) / \(playback.engine.audioCodecName)")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button {
                Log.info(.app, "内联请求全屏")
                isPlayerFullscreen = true
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 34, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("全屏")
            .accessibilityIdentifier("inline.fullscreen")

            Button {
                closePlayback()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 34, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭播放")
            .accessibilityIdentifier("inline.close")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private var disconnectAction: (() -> Void)? {
        guard let onDisconnect else { return nil }
        return {
            imageGallery = nil
            closePlayback()
            photoSync.cancelForDisconnect()
            store.prepareForDisconnect()
            Task { await store.finishDisconnect() }
            onDisconnect()
        }
    }

    /// 仅用于截图与自检：不改变按宽度分叉的产品逻辑。
    private var forcedShell: LibraryShell? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-libraryShell"),
              arguments.indices.contains(index + 1) else { return nil }
        return LibraryShell(rawValue: arguments[index + 1])
    }

    private func openPlayback(_ entry: MediaEntry, fullscreen: Bool? = nil) {
        let wantsFullscreen = fullscreen
            ?? !ProcessInfo.processInfo.arguments.contains("-libraryInlinePlayback")
        if let playback {
            writeAcceptanceReport(playback, reason: "replaced")
        }
        // 从搜索框直接点视频时键盘仍在退场，iPhone 上全屏覆盖层可能被系统丢弃，
        // 表现为只有声音、没有播放器界面；先把第一响应者收起来。
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
        saveProgress()
        playbackTask?.cancel()
        progressTask?.cancel()
        throughputTask?.cancel()
        autoAdvanceTask?.cancel()
        resumeNoticeTask?.cancel()
        resumeNotice = nil
        // 旧会话立即停止，避免它的预读与准备中的新文件抢 SMB 带宽。
        if let old = playback {
            old.stopSubtitles()
            NowPlayingCenter.shared.detachAll(engine: old.engine)
            PlayerCommands.shared.detach(engine: old.engine)
            PictureInPictureCoordinator.teardownAll(for: old.engine)
            old.engine.stop()
        }
        playback = nil
        store.dismissPlaybackFailure()

        let label = store.playbackTitle(for: entry)
        let pending = PendingPlayback(
            entry: entry,
            label: label,
            poster: store.cachedThumbnail(for: entry),
            requestedAt: ProcessInfo.processInfo.systemUptime
        )
        pendingPlayback = pending
        isPlayerFullscreen = wantsFullscreen
        if wantsFullscreen {
            // 旋转与 I/O 并行；不再等 prepare 完成后才请求横屏。
            AppOrientation.request(.landscape, delay: .milliseconds(50))
        }

        let progress = PlaybackProgressStore(context: modelContext)
        let resume = progress.resumePosition(
            for: PlaybackProgressPolicy.key(
                path: entry.path,
                size: entry.size,
                modified: entry.modified
            )
        )
        let requestedAt = pending.requestedAt

        playbackTask = Task { @MainActor in
            guard let prepared = await store.preparePlayback(entry, startAt: resume) else {
                if pending.cancelled || Task.isCancelled {
                    Log.info(.app, "播放准备已取消 \(Log.shortPath(entry.path))")
                    return
                }
                let failure = store.playbackFailure
                    ?? PlaybackFailure.interrupted("播放准备未完成")
                store.dismissPlaybackFailure()
                pending.failure = failure
                Log.notice(
                    .app,
                    "播放准备失败（准备态保留） \(Log.shortPath(entry.path)) "
                        + failure.title
                )
                return
            }
            guard let renderer = prepared.engine.videoRenderer else {
                prepared.externalTracksTask.cancel()
                prepared.engine.stop()
                let failure = PlaybackFailure.interrupted("播放器渲染层未就绪")
                store.dismissPlaybackFailure()
                pending.failure = failure
                Log.error(
                    .app,
                    "播放准备缺少渲染层 \(Log.shortPath(entry.path))"
                )
                return
            }
            if pending.cancelled || Task.isCancelled {
                prepared.externalTracksTask.cancel()
                prepared.engine.stop()
                Log.info(.app, "播放准备完成后取消 \(Log.shortPath(entry.path))")
                return
            }
            let prepareMilliseconds = Int(
                (ProcessInfo.processInfo.systemUptime - requestedAt) * 1000
            )
            var startup = prepared.startup
            startup.playerPresentedMilliseconds = pending.presentedMilliseconds
            let session = LibraryPlaybackSession(
                engine: prepared.engine,
                renderer: renderer,
                label: label,
                entry: entry,
                tracks: prepared.tracks,
                prepareMilliseconds: prepareMilliseconds,
                sourceOpenMilliseconds: prepared.sourceOpenMilliseconds,
                probeMilliseconds: prepared.probeMilliseconds,
                subtitleMilliseconds: prepared.subtitleMilliseconds,
                engineMilliseconds: prepared.engineMilliseconds,
                openInputMilliseconds: prepared.openInputMilliseconds,
                streamInfoMilliseconds: prepared.streamInfoMilliseconds,
                startup: startup,
                selectedTrack: prepared.selectedTrack,
                timeline: prepared.timeline,
                loader: prepared.loader
            )
            pendingPlayback = nil
            playback = session
            Log.debug(
                .app,
                "播放会话已建立 请求全屏=\(wantsFullscreen) 当前全屏状态=\(isPlayerFullscreen) "
                    + "播放页出现=\(startup.playerPresentedMilliseconds)ms "
                    + "会话=\(playback != nil)"
            )
            NowPlayingCenter.shared.attach(engine: prepared.engine, title: session.label)
            // 先挂字幕采集/分片读取，再起播：大文件 ASS 才能接住第一个 Cluster 的字幕包。
            session.startSubtitles(at: resume ?? 0)
            prepared.engine.play()
            let scanBegan = ProcessInfo.processInfo.systemUptime
            session.startExternalTracksScan(prepared.externalTracksTask, startedAt: scanBegan)
            if let resume {
                if prepared.startup.resumeLocated {
                    showResumeNotice(position: resume)
                } else {
                    resumeNotice = "续播定位失败，已从头播放"
                    resumeNoticeTask?.cancel()
                    resumeNoticeTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(8))
                        guard !Task.isCancelled else { return }
                        resumeNotice = nil
                    }
                    Log.notice(
                        .app,
                        "续播定位失败，已从头播放 \(Log.shortPath(entry.path))"
                    )
                }
            }
            scheduleLaunchRewindIfNeeded(session)
            startProgressTimer()
            startThroughputReportIfRequested()
            applyLaunchSeekIfNeeded()
            startAutoAdvanceMonitor()
            scheduleLaunchCloseIfNeeded()
            applyLaunchPlaybackRateIfNeeded()

            Log.info(
                .app,
                "\(wantsFullscreen ? "全屏" : "内联")播放开始 \(Log.shortPath(entry.path)) "
                    + "音频=\(prepared.engine.audioCodecName) "
                    + "视频=\(prepared.engine.videoCodecName) 字幕=\(prepared.selectedTrack?.title ?? "无")"
            )
        }
    }

    private func nextPlayableEntry(for entry: MediaEntry) -> MediaEntry? {
        let entries = store.entriesByPath[entry.directoryPath] ?? store.currentEntries
        return PlaybackQueue.next(after: entry, in: entries)
    }

    private func previousPlayableEntry(for entry: MediaEntry) -> MediaEntry? {
        let entries = store.entriesByPath[entry.directoryPath] ?? store.currentEntries
        return PlaybackQueue.previous(before: entry, in: entries)
    }

    /// 播放页“>>”按钮：跳到同目录下一个视频。
    private func playNextEpisode() {
        guard let playback, let next = nextPlayableEntry(for: playback.entry) else { return }
        Log.info(
            .app,
            "手动下一集 \(Log.shortPath(playback.entry.path)) → \(Log.shortPath(next.path))"
        )
        openPlayback(next, fullscreen: isPlayerFullscreen)
    }

    /// 播放页“<<”按钮：跳到同目录上一个视频。
    private func playPreviousEpisode() {
        guard let playback, let previous = previousPlayableEntry(for: playback.entry) else {
            return
        }
        Log.info(
            .app,
            "手动上一集 \(Log.shortPath(playback.entry.path)) → \(Log.shortPath(previous.path))"
        )
        openPlayback(previous, fullscreen: isPlayerFullscreen)
    }

    /// 播放自然结束后自动播放同目录的下一个视频；没有下一个则退回媒体库。
    private func startAutoAdvanceMonitor() {
        autoAdvanceTask?.cancel()
        Log.info(.app, "自动连播监视开始")
        autoAdvanceTask = Task { @MainActor in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let playback else {
                    Log.notice(.app, "自动连播监视退出：播放会话已释放")
                    return
                }
                tick += 1
                if tick % 20 == 0 {
                    let stats = playback.engine.statistics
                    Log.debug(
                        .app,
                        "自动连播监视 位置=\(String(format: "%.1f", playback.engine.clock.currentTime))s "
                            + "drained=\(stats.drained) 失败=\(stats.failure ?? "无")"
                    )
                }
                guard playback.engine.statistics.drained else { continue }
                let finished = playback.entry
                let entries = store.entriesByPath[finished.directoryPath]
                    ?? store.currentEntries
                Log.notice(
                    .app,
                    "检测到播放结束，查找下一集 目录=\(finished.directoryPath) "
                        + "候选=\(entries.count) 当前=\(Log.shortPath(finished.path))"
                )
                guard let next = PlaybackQueue.next(after: finished, in: entries) else {
                    Log.info(.app, "播放结束，没有下一个视频，返回媒体库")
                    closePlayback()
                    return
                }
                Log.notice(
                    .app,
                    "播放结束，自动播放下一集 \(Log.shortPath(next.path))"
                )
                openPlayback(next, fullscreen: isPlayerFullscreen)
                return
            }
        }
    }

    private func startProgressTimer() {
        progressTask?.cancel()
        progressTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                saveProgress()
            }
        }
    }

    private func saveProgress() {
        guard let playback else { return }
        let position = playback.engine.clock.currentTime
        PlaybackProgressStore(context: modelContext).record(
            key: playback.progressKey,
            path: playback.entry.path,
            position: position,
            duration: playback.engine.duration
        )
    }

    private func showResumeNotice(position: Double) {
        resumeNotice = "已续播至 \(formatTime(position))"
        resumeNoticeTask?.cancel()
        resumeNoticeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            resumeNotice = nil
        }
        Log.info(
            .app,
            "续播 \(Log.shortPath(playback?.entry.path ?? "")) 位置=\(String(format: "%.1f", position))s"
        )
    }

    private func restartPlayback() {
        guard let playback else { return }
        PlaybackProgressStore(context: modelContext).clear(key: playback.progressKey)
        playback.prepareForRestartFromBeginning()
        playback.engine.seek(to: 0)
        resumeNotice = nil
        resumeNoticeTask?.cancel()
        Log.info(.app, "续播提示：从头播放 \(Log.shortPath(playback.entry.path))")
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%02d:%02d", m, s)
    }

    /// 真机吞吐验收：`-throughputReport <秒>` 在播放若干秒后写一份 JSON 到 Documents。
    private func startThroughputReportIfRequested() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-throughputReport"),
              arguments.indices.contains(index + 1),
              let seconds = Double(arguments[index + 1]),
              seconds > 0 else { return }
        throughputTask?.cancel()
        throughputTask = Task { @MainActor in
            let began = Date()
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let playback else { return }
            let elapsed = max(0.001, Date().timeIntervalSince(began))
            let stats = playback.engine.statistics
            let size = playback.entry.size
            let duration = playback.engine.duration
            let readMBps = Double(stats.bytesRead) / elapsed / 1_000_000
            let bitrate = size > 0 && duration > 0
                ? Double(size) * 8 / duration / 1_000_000
                : 0
            let report: [String: Any] = [
                "path": playback.entry.path,
                "fileSizeBytes": size,
                "durationSeconds": duration,
                "sampleSeconds": elapsed,
                "positionSeconds": playback.engine.clock.currentTime,
                "bytesRead": stats.bytesRead,
                "readMBps": readMBps,
                "averageBitrateMbps": bitrate,
                "underruns": stats.underruns,
                "bufferStalls": stats.bufferStalls,
                "bufferSeconds": stats.bufferSeconds,
                "maxBufferStallsPerMinute": stats.maxBufferStallsPerMinute,
                "droppedSeeks": stats.droppedSeeks,
                "seekCount": stats.seekCount,
                "lastSeekLatencyMilliseconds": stats.lastSeekLatencyMilliseconds,
                "lastSeekPrerollFrames": stats.lastSeekPrerollFrames,
                "lastSeekDrift": stats.lastSeekDrift,
                "maxDrift": stats.maxDrift,
                "maxVideoOffset": stats.maxVideoOffset,
                "failure": stats.failure ?? "",
                "videoCodec": playback.engine.videoCodecName,
                "audioCodec": playback.engine.audioCodecName,
                "subtitleTrack": playback.selectedTrack?.title ?? "",
                "subtitleTracks": playback.tracks.map { "\($0.language.displayName):\($0.title)" },
                "subtitleCues": playback.timeline?.cues.count ?? 0,
                "subtitleRender": playback.subtitleScript == nil ? "text" : "libass",
                "subtitleError": playback.subtitleError ?? "",
                "capturedAt": ISO8601DateFormatter().string(from: Date()),
            ]
            do {
                let url = FileManager.default.urls(
                    for: .documentDirectory,
                    in: .userDomainMask
                )[0].appendingPathComponent("ice-throughput.json")
                let data = try JSONSerialization.data(
                    withJSONObject: report,
                    options: [.prettyPrinted, .sortedKeys]
                )
                try data.write(to: url, options: .atomic)
                Log.info(
                    .app,
                    "吞吐报告已写入 Documents/ice-throughput.json "
                        + "读取=\(String(format: "%.2f", readMBps))MB/s "
                        + "平均码率=\(String(format: "%.2f", bitrate))Mbps "
                        + "欠载=\(stats.underruns) 失败=\(stats.failure ?? "无")"
                )
            } catch {
                Log.error(.app, "吞吐报告写入失败：\(error.localizedDescription)")
            }
        }
    }

    /// 真机跳转验收：`-librarySeekTo <秒>` 在起播 3 秒后执行一次 seek。
    private func applyLaunchSeekIfNeeded() {
        guard !appliedLaunchSeek else { return }
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-librarySeekTo"),
              arguments.indices.contains(index + 1),
              let target = Double(arguments[index + 1]) else { return }
        appliedLaunchSeek = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard let playback else { return }
            let began = ProcessInfo.processInfo.systemUptime
            playback.engine.seek(to: target, requestedAt: began)
            try? await Task.sleep(for: .seconds(2))
            let stats = playback.engine.statistics
            Log.info(
                .app,
                "真机 seek 目标=\(String(format: "%.1f", target))s "
                    + "落点=\(String(format: "%.1f", playback.engine.clock.currentTime))s "
                    + "首包=\(stats.lastSeekLatencyMilliseconds)ms "
                    + "预滚帧=\(stats.lastSeekPrerollFrames) "
                    + "偏差=\(String(format: "%.2f", stats.lastSeekDrift))s"
            )

            if let backIndex = arguments.firstIndex(of: "-librarySeekBackTo"),
               arguments.indices.contains(backIndex + 1),
               let back = Double(arguments[backIndex + 1]) {
                try? await Task.sleep(for: .seconds(3))
                let id = playback.engine.seek(to: back)
                try? await Task.sleep(for: .seconds(3))
                let after = playback.engine.statistics
                Log.info(
                    .app,
                    "回跳 id=\(id) 目标=\(String(format: "%.1f", back))s "
                        + "落点=\(String(format: "%.1f", playback.engine.clock.currentTime))s "
                        + "音频偏差=\(String(format: "%.3f", after.maxDrift))s "
                        + "显示偏差=\(String(format: "%.3f", after.maxVideoOffset))s "
                        + "欠载=\(after.underruns) 丢弃=\(after.droppedSeeks)"
                )
            }

            if arguments.contains("-libraryRestartFromBeginning") {
                try? await Task.sleep(for: .seconds(3))
                restartPlayback()
                try? await Task.sleep(for: .seconds(3))
                let after = playback.engine.statistics
                Log.info(
                    .app,
                    "从头开始验收 "
                        + "落点=\(String(format: "%.1f", playback.engine.clock.currentTime))s "
                        + "字幕=\(playback.selectedTrack?.title ?? "无") "
                        + "字幕条数=\(playback.timeline?.cues.count ?? 0) "
                        + "音频偏差=\(String(format: "%.3f", after.lastSeekDrift))s "
                        + "显示偏差=\(String(format: "%.3f", after.maxVideoOffset))s "
                        + "欠载=\(after.underruns) 失败=\(after.failure ?? "无")"
                )
            }
        }
    }

    /// 验收脚本：`-playbackRate <倍速>` 用于加速长片回归。
    private func applyLaunchPlaybackRateIfNeeded() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-playbackRate"),
              arguments.indices.contains(index + 1),
              let rate = Float(arguments[index + 1]) else { return }
        playback?.engine.setRate(rate)
    }

    /// 文档验收：递归遍历当前共享/目录中的 Markdown 与 PDF，
    /// 逐个渲染、检查表格/代码块并把结果写入 Documents。
    private func startDocumentSelfTestIfRequested() {
        let arguments = ProcessInfo.processInfo.arguments
        guard !documentSelfTestStarted, arguments.contains("-documentSelfTest") else { return }
        documentSelfTestStarted = true
        let root = argumentValue("-documentSelfTestRoot") ?? store.currentPath
        let limit = argumentValue("-documentSelfTestLimit").flatMap(Int.init)
        Task { @MainActor in
            let runner = DocumentSelfTestRunner(
                source: store.source,
                root: root,
                limit: limit
            )
            await runner.run()
        }
    }

    /// 随机抽样压力测试：从共享根目录递归抽取视频，每条约 1 分钟起播，
    /// 起播 4 秒后立刻 seek 到 50%，记录黑屏/解码恢复/缓冲/字幕指标。
    /// 发现严重问题或达到时间上限自动停止。
    private func startStressTestIfRequested() {
        let arguments = ProcessInfo.processInfo.arguments
        stressLog("进入 startStressTestIfRequested args=\(arguments.joined(separator: " "))")
        guard arguments.contains("-stressRandom") else { return }
        stressLog("已确认 -stressRandom")
        stressTask?.cancel()
        stressTask = Task { @MainActor in
            let root = argumentValue("-stressRootPath") ?? ""
            let count = Int(argumentValue("-stressCount") ?? "16") ?? 16
            let playSeconds = Double(argumentValue("-stressPlaySeconds") ?? "60") ?? 60
            let seekAfter = Double(argumentValue("-stressSeekAfter") ?? "4") ?? 4
            let seekFraction = Double(argumentValue("-stressSeekFraction") ?? "0.5") ?? 0.5
            let seekBackFraction = Double(argumentValue("-stressSeekBackFraction") ?? "") ?? -1
            let seekBackSeconds = Double(argumentValue("-stressSeekBackSeconds") ?? "") ?? 0
            let seekBackRepeats = max(1, Int(argumentValue("-stressSeekBackRepeats") ?? "1") ?? 1)
            let seekForwardSeconds = Double(argumentValue("-stressSeekForwardSeconds") ?? "") ?? 0
            let timeLimit = Double(argumentValue("-stressTimeLimit") ?? "1800") ?? 1800
            let hdFirst = arguments.contains("-stressHDFirst")
            let tolerateBuffer = arguments.contains("-stressTolerateBufferStalls")
            let rootFolders = max(0, Int(argumentValue("-stressRootFolders") ?? "0") ?? 0)
            let perDirectoryLimit = max(1, Int(argumentValue("-stressPerDirectoryLimit") ?? "3") ?? 3)
            let tolerateFileErrors = arguments.contains("-stressTolerateFileErrors")
            // 长跑/随机验收：每条播放时长和 seek 位置都随机，而不是整轮固定。
            let randomize = arguments.contains("-stressRandomize")
            let playSecondsMin = max(10, Double(argumentValue("-stressPlaySecondsMin") ?? "45") ?? 45)
            let playSecondsMax = max(
                playSecondsMin + 10,
                Double(argumentValue("-stressPlaySecondsMax") ?? "150") ?? 150
            )
            let seekAfterMin = max(0, Double(argumentValue("-stressSeekAfterMin") ?? "3") ?? 3)
            let seekAfterMax = max(
                seekAfterMin,
                Double(argumentValue("-stressSeekAfterMax") ?? "12") ?? 12
            )
            let seekFractionMin = min(
                max(0.02, Double(argumentValue("-stressSeekFractionMin") ?? "0.10") ?? 0.10),
                0.95
            )
            let seekFractionMax = min(
                max(seekFractionMin, Double(argumentValue("-stressSeekFractionMax") ?? "0.85") ?? 0.85),
                0.98
            )
            // 定向复现：按 -stressPaths 给定顺序整组播放，不做随机抽样，
            // 用于复现“连续播放若干文件后切到某个文件才出问题”的跨会话缺陷。
            let orderedSequence = arguments.contains("-stressSequence")
            let began = ProcessInfo.processInfo.systemUptime

            var waited = 0.0
            while store.isLoading && waited < 20 {
                try? await Task.sleep(for: .milliseconds(500))
                waited += 0.5
            }
            stressLog("开始抽样")
            let all: [MediaEntry]
            let picks: [MediaEntry]
            if orderedSequence {
                picks = await collectOrderedStressEntries()
                all = picks
                stressLog("序列模式 按给定顺序播放 \(picks.count) 条")
            } else {
                all = await collectStressVideos(root: root, rootFolders: rootFolders)
                picks = selectStressVideos(
                    all,
                    count: count,
                    hdFirst: hdFirst,
                    perDirectoryLimit: perDirectoryLimit
                )
            }
            stressLog("抽样完成 候选=\(all.count) 选中=\(picks.count)")
            for pick in picks.prefix(20) {
                stressLog("样本 \(pick.path) size=\(pick.size)")
            }
            let cadence = randomize
                ? "每条=随机 \(Int(playSecondsMin))-\(Int(playSecondsMax))s "
                    + "中间点=随机 \(Int(seekFractionMin * 100))-\(Int(seekFractionMax * 100))%"
                : "每条=\(Int(playSeconds))s 中间点=\(Int(seekFraction * 100))%"
            Log.notice(
                .app,
                "压力测试开始 共享文件=\(all.count) 选中=\(picks.count) " + cadence
            )
            guard !picks.isEmpty else {
                Log.error(.app, "压力测试没有找到视频")
                writeStressPlan(all: all, picks: picks)
                writeStressSummary(completed: 0, serious: false, reason: "no-videos")
                return
            }
            writeStressPlan(all: all, picks: picks)

            var completed = 0
            var foundSerious = false
            var stopReason = "completed"
            var bufferExceptions = 0
            var syncIssues = 0
            var fileExceptions = 0
            var subtitleFirstCues: [Int] = []
            var subtitleItems = 0
            var subtitleMissing = 0
            var cpuItemAverages: [Double] = []
            var cpuItemPeaks: [Double] = []
            var cpuEndHighItems = 0
            for (index, entry) in picks.enumerated() {
                if Task.isCancelled { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - began
                if elapsed >= timeLimit {
                    Log.notice(.app, "压力测试达到时间上限 \(Int(timeLimit))s，停止")
                    stopReason = "time-limit"
                    break
                }

                let key = PlaybackProgressPolicy.key(
                    path: entry.path,
                    size: entry.size,
                    modified: entry.modified
                )
                PlaybackProgressStore(context: modelContext).clear(key: key)
                openPlayback(entry, fullscreen: true)

                stressLog("打开 \(entry.path)")
                let readyDeadline = Date().addingTimeInterval(90)
                while playback?.entry.id != entry.id,
                      pendingPlayback?.failure == nil,
                      Date() < readyDeadline {
                    try? await Task.sleep(for: .milliseconds(200))
                }
                guard let session = playback, session.entry.id == entry.id else {
                    let failure = pendingPlayback?.failure ?? store.playbackFailure
                    stressLog("打开失败 \(entry.path)")
                    Log.error(
                        .app,
                        "压力测试打开失败 \(Log.shortPath(entry.path)) "
                            + "原因=\(failure?.message ?? "无")"
                    )
                    try? appendAcceptanceReport([
                        "reason": "stress-open-failed",
                        "stressIndex": index + 1,
                        "path": entry.path,
                        "fileSizeBytes": entry.size,
                        "failure": failure?.message ?? "",
                        "failureKind": failure?.kind.rawValue ?? "",
                        "capturedAt": ISO8601DateFormatter().string(from: Date()),
                    ])
                    closePlayback(report: false)
                    continue
                }

                // 每个会话从同一基线起算：起始内存若逐个文件抬高，就是上一个
                // 会话没释放干净（跨会话泄漏），比播放指标更早暴露问题。
                MemoryFootprint.resetPeak()
                let sessionStartMB = MemoryFootprint.currentMB
                var cpuSamples: [Double] = []
                var cpuPeak = 0.0
                stressLog(
                    "会话就绪 \(entry.path) 起始内存=\(String(format: "%.0f", sessionStartMB))MB"
                )
                Log.notice(
                    .app,
                    "压力测试 [\(index + 1)/\(picks.count)] \(Log.shortPath(entry.path)) "
                        + "大小=\(entry.size / 1024 / 1024)MB"
                )
                let itemSeekAfter: Double
                let itemPlaySeconds: Double
                let itemSeekFraction: Double
                if randomize {
                    let maxSeekAfter = min(seekAfterMax, max(1, playSecondsMin - 10))
                    itemSeekAfter = Double.random(
                        in: seekAfterMin...max(seekAfterMin, maxSeekAfter)
                    )
                    let sampledPlay = Double.random(in: playSecondsMin...playSecondsMax)
                    let duration = session.engine.duration
                    let durationCap = duration > 1
                        ? max(itemSeekAfter + 2, duration - 0.5)
                        : playSecondsMax
                    itemPlaySeconds = max(
                        itemSeekAfter + 1,
                        min(sampledPlay, durationCap)
                    )
                    itemSeekFraction = Double.random(
                        in: seekFractionMin...seekFractionMax
                    )
                    stressLog(
                        "本条目 计划=\(String(format: "%.1f", itemPlaySeconds))s "
                            + "seekAfter=\(String(format: "%.1f", itemSeekAfter))s "
                            + "fraction=\(String(format: "%.2f", itemSeekFraction))"
                    )
                } else {
                    itemSeekAfter = seekAfter
                    itemPlaySeconds = playSeconds
                    itemSeekFraction = seekFraction
                }
                try? await Task.sleep(for: .seconds(itemSeekAfter))
                let preSeek = session.engine.statistics
                let target = min(
                    session.engine.duration * itemSeekFraction,
                    max(0, session.engine.duration - 1)
                )
                session.engine.seek(to: target)
                Log.notice(
                    .app,
                    "压力测试 seek 目标=\(String(format: "%.1f", target))s "
                        + "比例=\(String(format: "%.0f", itemSeekFraction * 100))% "
                        + "每条=\(String(format: "%.0f", itemPlaySeconds))s"
                )
                let remain = max(1, itemPlaySeconds - itemSeekAfter)
                let until = Date().addingTimeInterval(remain)
                var tick = 0
                while Date() < until, !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    tick += 1
                    let backStep = tick - 4
                    if backStep >= 0, backStep % 2 == 0, backStep / 2 < seekBackRepeats,
                       seekBackFraction >= 0 || seekBackSeconds > 0 {
                        let backTarget = seekBackSeconds > 0
                            ? max(0, session.engine.clock.currentTime - seekBackSeconds)
                            : session.engine.duration * seekBackFraction
                        session.engine.seek(to: backTarget)
                        stressLog("连续 seek 回退 第\(backStep / 2 + 1)次 目标=\(String(format: "%.1f", backTarget))s")
                    }
                    if tick == 8, seekForwardSeconds > 0 {
                        let forwardTarget = session.engine.clock.currentTime + seekForwardSeconds
                        session.engine.seek(to: forwardTarget)
                        stressLog("二次 seek 前进 \(Int(seekForwardSeconds))s 目标=\(String(format: "%.1f", forwardTarget))s")
                    }
                    let cpu = max(0, CPUUsage.currentPercent())
                    cpuSamples.append(cpu)
                    cpuPeak = max(cpuPeak, cpu)
                    let s = session.engine.statistics
                    stressLog(
                        "采样 t=\(tick * 5)s 位置=\(String(format: "%.1f", session.engine.clock.currentTime))s "
                            + "内存=\(String(format: "%.0f", MemoryFootprint.currentMB))MB "
                            + "峰值=\(String(format: "%.0f", MemoryFootprint.peakMB))MB "
                            + "CPU=\(String(format: "%.0f", cpu))% "
                            + "下载=\(String(format: "%.1f", session.engine.downloadBytesPerSecond / 1_048_576))MB/s "
                            + "预读=\(String(format: "%.1f", session.engine.bufferedAheadSeconds))s "
                            + "音频领先=\(String(format: "%.1f", session.engine.bufferedAhead))s "
                            + "视频领先=\(String(format: "%.1f", session.renderer.bufferedAhead))s "
                            + "待消费=\(session.renderer.metrics.pendingDispatch) "
                            + "队列=\(s.videoQueueDepth)/丢\(s.videoQueueDropped)/\(s.videoQueueBytes / 1024 / 1024)MB "
                            + "包=\(s.packetsRead)/\(s.packetsDecoded) 视频包=\(s.videoPackets) 解码=\(String(format: "%.1f", s.decodedSeconds))s "
                            + "音频排入=\(session.engine.audioOutputMetrics?.scheduledBuffers ?? 0)/\(session.engine.audioOutputMetrics?.playedBuffers ?? 0) "
                            + "断层=\(session.engine.audioOutputMetrics?.contentGaps ?? 0) 滞后=\(session.engine.audioOutputMetrics?.lateSchedules ?? 0) "
                            + "字节头=\(session.engine.sourcePlayheadByteOffset)/\(session.engine.sourceReadHeadByteOffset)/\(session.engine.sourcePrefetchHeadByteOffset) "
                            + "缓冲=\(s.bufferStalls)次/\(String(format: "%.1f", s.bufferSeconds))s "
                            + "帧=\(session.renderer.metrics.enqueued) "
                            + "reset=\(session.engine.ringResetCount) "
                            + "命中=\(session.engine.lastSeekCacheHit) "
                            + "seek=\(s.lastSeekLatencyMilliseconds)ms"
                    )
                }

                let stats = session.engine.statistics
                let video = session.renderer.metrics
                let postSeekBufferStalls = max(0, stats.bufferStalls - preSeek.bufferStalls)
                let postSeekBufferSeconds = max(0, stats.bufferSeconds - preSeek.bufferSeconds)
                let syncOK = PlaybackEngine.isAcceptanceSyncOK(
                    maxDrift: stats.maxDrift,
                    clockJumpCount: stats.clockJumpCount,
                    lastSeekDrift: stats.lastSeekDrift,
                    maxSeekTimebaseOffset: stats.maxSeekTimebaseOffset,
                    seekTimebaseJumpCount: stats.seekTimebaseJumpCount
                )
                let syncIssue = !syncOK
                if syncIssue { syncIssues += 1 }
                let endMemoryMB = MemoryFootprint.currentMB
                let cpuEnd = max(0, CPUUsage.currentPercent())
                cpuSamples.append(cpuEnd)
                cpuPeak = max(cpuPeak, cpuEnd)
                let cpuAvg = cpuSamples.isEmpty
                    ? 0
                    : cpuSamples.reduce(0, +) / Double(cpuSamples.count)
                stressLog(
                    "结果 首帧=\(stats.firstVideoMilliseconds)ms 视频=\(video.enqueued) "
                        + "恢复=\(video.recoveries) 缓冲=\(stats.bufferStalls)/\(stats.maxBufferStallsPerMinute) "
                        + "内存=\(String(format: "%.0f", endMemoryMB))MB "
                        + "峰值=\(String(format: "%.0f", MemoryFootprint.peakMB))MB "
                        + "CPU=\(String(format: "%.0f", cpuAvg))/\(String(format: "%.0f", cpuPeak))% "
                        + "起始=\(String(format: "%.0f", sessionStartMB))MB "
                        + "本会话增=\(String(format: "%+.0f", endMemoryMB - sessionStartMB))MB "
                        + "状态=\(session.renderer.statusDescription)"
                )
                let noVideo = stats.firstVideoMilliseconds == 0 || video.enqueued == 0
                let decodeFault = video.recoveries > 0
                let buffering = stats.maxBufferStallsPerMinute >= 6
                    || stats.bufferStalls >= 6
                let failed = stats.failure != nil
                let statusFailed = session.renderer.statusDescription.contains("failed")
                // 过热/服务器掉速只记录，不当作代码严重问题中断整轮验收。
                let bufferException = buffering && tolerateBuffer
                let fileFault = noVideo || decodeFault || failed || statusFailed
                let fileException = fileFault && tolerateFileErrors
                let serious = (fileFault && !tolerateFileErrors)
                    || (buffering && !tolerateBuffer)
                if bufferException { bufferExceptions += 1 }
                if fileException { fileExceptions += 1 }

                var reasons: [String] = []
                if noVideo {
                    reasons.append(fileException ? "无视频帧（内容异常，已记录）" : "无视频帧")
                }
                if decodeFault {
                    reasons.append(
                        fileException
                            ? "显示层恢复\(video.recoveries)次（内容异常，已记录）"
                            : "显示层恢复\(video.recoveries)次"
                    )
                }
                if buffering {
                    reasons.append(
                        bufferException
                            ? "缓冲\(stats.bufferStalls)次/峰值\(stats.maxBufferStallsPerMinute)（环境掉速，已记录）"
                            : "缓冲\(stats.bufferStalls)次/峰值\(stats.maxBufferStallsPerMinute)"
                    )
                }
                if failed {
                    reasons.append(fileException ? "失败:\(stats.failure ?? "")（已记录）" : "失败:\(stats.failure ?? "")")
                }
                if statusFailed {
                    reasons.append(fileException ? "层状态:\(session.renderer.statusDescription)（已记录）" : "层状态:\(session.renderer.statusDescription)")
                }
                if syncIssue {
                    reasons.append(
                        "音画偏差 max=\(String(format: "%.2f", stats.maxDrift))s "
                            + "seek=\(String(format: "%.2f", stats.lastSeekDrift))s "
                            + "跳变=\(stats.clockJumpCount) "
                            + "时间基=\(String(format: "%.2f", stats.maxSeekTimebaseOffset))s/"
                            + "\(stats.seekTimebaseJumpCount)次"
                    )
                }
                let reason = reasons.isEmpty ? "正常" : reasons.joined(separator: "；")

                Log.notice(
                    .app,
                    "压力测试结果 严重=\(serious) 原因=\(reason) "
                        + "首帧=\(stats.firstVideoMilliseconds)ms "
                        + "视频帧=\(video.enqueued) 缓冲=\(stats.bufferStalls)次 "
                        + "seek=\(stats.lastSeekLatencyMilliseconds)ms/\(String(format: "%.2f", stats.lastSeekDrift))s"
                )

                writeAcceptanceReport(
                    session,
                    reason: "stress",
                    extraReportFields: [
                        "stressIndex": index + 1,
                        "stressTotal": picks.count,
                        "stressSeriousBug": serious,
                        "stressBufferException": bufferException,
                        "stressFileException": fileException,
                        "stressSyncOK": syncOK,
                        "preSeekBufferStalls": preSeek.bufferStalls,
                        "preSeekBufferSeconds": preSeek.bufferSeconds,
                        "postSeekBufferStalls": postSeekBufferStalls,
                        "postSeekBufferSeconds": postSeekBufferSeconds,
                        "stressReason": reason,
                        "stressSeekTarget": target,
                        "stressPlaySeconds": itemPlaySeconds,
                        "stressSeekAfter": itemSeekAfter,
                        "stressSeekFraction": itemSeekFraction,
                        "cpuAvgPercent": cpuAvg,
                        "cpuMaxPercent": cpuPeak,
                        "cpuEndPercent": cpuEnd,
                    ]
                )
                let subtitleCueCount = session.timeline?.cues.count ?? 0
                let subtitleFirstCue = session.subtitleFirstCueMilliseconds
                if subtitleCueCount > 0 {
                    subtitleItems += 1
                    if subtitleFirstCue > 0 {
                        subtitleFirstCues.append(subtitleFirstCue)
                    }
                } else {
                    subtitleMissing += 1
                }
                cpuItemAverages.append(cpuAvg)
                cpuItemPeaks.append(cpuPeak)
                if cpuEnd >= 80 { cpuEndHighItems += 1 }
                closePlayback(report: false)
                completed += 1
                if serious {
                    foundSerious = true
                    stopReason = "serious-bug"
                    Log.error(.app, "压力测试发现严重问题，自动停止：\(reason)")
                    break
                }
                try? await Task.sleep(for: .seconds(1))
            }
            writeStressSummary(
                completed: completed,
                serious: foundSerious,
                reason: stopReason,
                bufferExceptions: bufferExceptions,
                syncIssues: syncIssues,
                fileExceptions: fileExceptions,
                subtitleItems: subtitleItems,
                subtitleFirstCues: subtitleFirstCues,
                subtitleMissing: subtitleMissing,
                cpuItemAverages: cpuItemAverages,
                cpuItemPeaks: cpuItemPeaks,
                cpuEndHighItems: cpuEndHighItems
            )
            Log.notice(.app, "压力测试结束 完成=\(completed) 条")
        }
    }

    /// 压力测试文件日志：真机没有可用的系统日志通道，写到 Documents 便于回传。
    private func stressLog(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(stamp)] \(message)\n"
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ice-stress.log")
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size > 4 * 1024 * 1024 {
            try? FileManager.default.removeItem(at: url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url, options: .atomic)
        }
    }

    private func writeStressPlan(all: [MediaEntry], picks: [MediaEntry]) {
        guard ProcessInfo.processInfo.arguments.contains("-acceptanceReport") else { return }
        try? appendAcceptanceReport([
            "reason": "stress-plan",
            "stressAllCount": all.count,
            "stressPickCount": picks.count,
            "stressPicks": picks.map { ["path": $0.path, "size": $0.size] },
            "capturedAt": ISO8601DateFormatter().string(from: Date()),
        ])
    }

    /// -stressSequence 模式：把 -stressPaths 里列出的文件按给定顺序
    /// 解析成播放列表（“|”分隔，每项必须是共享内的完整文件路径）。
    private func collectOrderedStressEntries() async -> [MediaEntry] {
        let paths = (argumentValue("-stressPaths") ?? "")
            .split(separator: "|")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var result: [MediaEntry] = []
        for path in paths {
            // 起播前 SMB 可能还没连好，列目录会瞬时返回空；重试几次再放弃。
            var entries: [MediaEntry] = []
            for attempt in 0..<4 {
                entries = (try? await store.source.listAllEntries(path: path)) ?? []
                if entries.contains(where: { $0.path == path }) { break }
                // listAllEntries 只接受目录；文件路径改为列父目录后精确匹配。
                let parent = (path as NSString).deletingLastPathComponent
                if !parent.isEmpty {
                    entries = (try? await store.source.listAllEntries(path: parent)) ?? []
                }
                if entries.contains(where: { $0.path == path }) { break }
                if attempt < 3 {
                    stressLog("序列路径未就绪，重试 \(attempt + 1) \(path)")
                    try? await Task.sleep(for: .seconds(3))
                }
            }
            if let entry = entries.first(where: { !$0.isDirectory && $0.path == path }) {
                result.append(entry)
            } else {
                stressLog("序列路径未命中 \(path) 列出=\(entries.count)")
            }
        }
        return result
    }

    private func collectStressVideos(
        root: String,
        rootFolders: Int = 0
    ) async -> [MediaEntry] {
        var result: [MediaEntry] = []
        var seen = Set<String>()
        func add(_ entry: MediaEntry) {
            // 过滤网站广告占位文件（几百 KB，伪装成 MP4/MKV）和花絮小片段。
            guard entry.isPlayableMedia, entry.size >= 100_000_000,
                  seen.insert(entry.id).inserted else { return }
            result.append(entry)
        }
        for entry in stressEntriesFromHistory() { add(entry) }
        let historyCount = result.count
        for entry in store.currentEntries { add(entry) }
        let currentCount = result.count - historyCount

        // 共享接近 10TB，绝不递归；只列指定起始目录、根目录关键词命中和启动参数目录。
        let deadline = Date().addingTimeInterval(rootFolders > 0 ? 45 : 20)
        let startRoot = root.trimmingCharacters(in: .whitespacesAndNewlines)
        if !startRoot.isEmpty {
            let startEntries = (try? await store.source.listAllEntries(path: startRoot)) ?? []
            for entry in startEntries { add(entry) }
            var listedStartDirs = 0
            for directory in startEntries.filter(\.isDirectory).prefix(8) {
                if Task.isCancelled || Date() > deadline { break }
                let entries = (try? await store.source.listAllEntries(path: directory.path)) ?? []
                if !entries.isEmpty { listedStartDirs += 1 }
                for entry in entries { add(entry) }
            }
            stressLog("起始目录 \(startRoot) 条目=\(startEntries.count) 子目录=\(listedStartDirs)")
        }
        var listed = 0
        var paths = (argumentValue("-stressPaths") ?? "")
            .split(separator: "|")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let keywords = ["Solo Leveling", "Transformers", "变形金刚", "American", "无职转生", "K-ON", "KON"]
        var rootEntries = store.currentEntries
        if rootFolders > 0 || !rootEntries.contains(where: \.isDirectory) {
            rootEntries = (try? await store.source.listAllEntries(path: "")) ?? rootEntries
        }
        stressLog("根目录 \(rootEntries.count) 条：" + rootEntries.prefix(40).map(\.name).joined(separator: " / "))
        for entry in rootEntries where entry.isDirectory {
            if keywords.contains(where: { entry.name.localizedCaseInsensitiveContains($0) }) {
                paths.append(entry.path)
            }
        }
        // 根目录里已经带 4K/UHD 标记的电影目录，最多再列 4 个，避免扫全盘。
        let hdMarkers = ["2160p", "4k", "uhd", "hdr"]
        let hdDirectories = rootEntries.filter { entry in
            entry.isDirectory && hdMarkers.contains { marker in
                entry.name.lowercased().contains(marker)
            }
        }.shuffled().prefix(4)
        for directory in hdDirectories {
            paths.append(directory.path)
        }
        var seenPaths = Set<String>()
        paths = paths.filter { seenPaths.insert($0).inserted }
        for path in paths.prefix(12) {
            if Task.isCancelled || Date() > deadline { break }
            let entries = (try? await store.source.listAllEntries(path: path)) ?? []
            if !entries.isEmpty { listed += 1 }
            for entry in entries { add(entry) }
        }
        var randomRootListed = 0
        if rootFolders > 0 {
            let directories = rootEntries.filter(\.isDirectory).shuffled().prefix(rootFolders)
            for directory in directories {
                if Task.isCancelled || Date() > deadline { break }
                let entries = (try? await store.source.listAllEntries(path: directory.path)) ?? []
                randomRootListed += 1
                for entry in entries { add(entry) }
                for sub in entries.filter(\.isDirectory).prefix(3) {
                    if Task.isCancelled || Date() > deadline { break }
                    let children = (try? await store.source.listAllEntries(path: sub.path)) ?? []
                    for entry in children { add(entry) }
                }
            }
            stressLog("随机根目录 请求=\(rootFolders) 实际=\(randomRootListed) 候选=\(result.count)")
        }
        let excludes = (argumentValue("-stressExclude") ?? "")
            .split(separator: "|")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !excludes.isEmpty {
            result = result.filter { entry in
                !excludes.contains { entry.path.localizedCaseInsensitiveContains($0) }
            }
        }
        if let filter = argumentValue("-stressFilter"), !filter.isEmpty {
            result = result.filter { $0.path.localizedCaseInsensitiveContains(filter) }
        }
        Log.notice(
            .app,
            "压力测试抽样 历史=\(historyCount) 当前目录=\(currentCount) "
                + "指定目录=\(listed)/\(paths.count) 合计=\(result.count)"
        )
        stressLog("抽样明细 历史=\(historyCount) 当前=\(currentCount) 指定=\(listed)/\(paths.count) 合计=\(result.count)")
        return result
    }

    /// 从 SwiftData 续播历史构造样本：共享近 10TB，绝不能靠枚举，
    /// 历史里已有播放过的 1080p / 4K / 长片，直接复用路径和大小。
    private func stressEntriesFromHistory() -> [MediaEntry] {
        var descriptor = FetchDescriptor<PlaybackProgressRecord>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 40
        let records = (try? modelContext.fetch(descriptor)) ?? []
        return records.compactMap { record in
            let parts = record.key.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count >= 3 else { return nil }
            let size = Int64(parts[parts.count - 2]) ?? 0
            guard size > 0 else { return nil }
            let stamp = Int64(parts[parts.count - 1]) ?? 0
            let modified = stamp > 0 ? Date(timeIntervalSince1970: TimeInterval(stamp)) : nil
            let name = (record.path as NSString).lastPathComponent
            guard !name.isEmpty else { return nil }
            return MediaEntry(
                path: record.path,
                name: name,
                isDirectory: false,
                size: size,
                modified: modified
            )
        }
    }

    private func selectStressVideos(
        _ videos: [MediaEntry],
        count: Int,
        hdFirst: Bool,
        perDirectoryLimit: Int = 3
    ) -> [MediaEntry] {
        var picks: [MediaEntry] = []
        var used = Set<String>()
        var perDirectory: [String: Int] = [:]
        let maxPerDirectory = max(1, perDirectoryLimit)
        func add(_ entry: MediaEntry?) {
            guard picks.count < count, let entry, used.insert(entry.id).inserted else { return }
            let directory = entry.directoryPath
            guard (perDirectory[directory] ?? 0) < maxPerDirectory else { return }
            perDirectory[directory, default: 0] += 1
            picks.append(entry)
        }
        let lower: (MediaEntry) -> String = { $0.path.lowercased() }
        let is4K: (MediaEntry) -> Bool = {
            $0.fileExtension == "mkv"
                && (lower($0).contains("2160p") || lower($0).contains("4k"))
        }
        // 第一条小 MP4 让画面尽快出来；随后保证 1080p、4K、长片都有覆盖。
        add(videos.filter { $0.fileExtension == "mp4" && $0.size < 1_500_000_000 }.randomElement())
        if hdFirst {
            // 验收用：最大 4K HDR 优先，避免服务器连续读大文件后冷读掉速影响判定。
            for entry in videos.filter(is4K).sorted(by: { $0.size > $1.size }).prefix(3) {
                add(entry)
            }
        } else {
            add(videos.filter {
                $0.fileExtension == "mkv"
                    && !lower($0).contains("2160p")
                    && !lower($0).contains("4k")
            }.randomElement())
            add(videos.filter(is4K).randomElement())
            add(videos.filter(is4K).randomElement())
            add(videos.filter(is4K).randomElement())
        }
        add(videos.filter { $0.size > 5_000_000_000 }.randomElement())
        add(videos.filter { $0.size > 2_000_000_000 }.randomElement())
        add(videos.filter { $0.fileExtension == "mp4" }.randomElement())
        for entry in videos.shuffled() where picks.count < count {
            add(entry)
        }
        return picks
    }

    private func argumentValue(_ flag: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: flag),
              arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    /// 验收脚本：每集播到 `-libraryRewindAt` 后回退到 `-libraryRewindTo`，用于长片压力验收。
    private func scheduleLaunchRewindIfNeeded(_ session: LibraryPlaybackSession) {
        let arguments = ProcessInfo.processInfo.arguments
        guard let atIndex = arguments.firstIndex(of: "-libraryRewindAt"),
              arguments.indices.contains(atIndex + 1),
              let at = Double(arguments[atIndex + 1]),
              let toIndex = arguments.firstIndex(of: "-libraryRewindTo"),
              arguments.indices.contains(toIndex + 1),
              let target = Double(arguments[toIndex + 1]),
              at > target, target >= 0 else { return }
        Task { @MainActor [weak session] in
            guard let session else { return }
            while !Task.isCancelled {
                guard playback === session else { return }
                if session.engine.clock.currentTime >= at {
                    session.engine.seek(to: target)
                    Log.notice(
                        .app,
                        "验收脚本：回退 \(String(format: "%.0f", at))s → "
                            + "\(String(format: "%.0f", target))s"
                    )
                    return
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    /// 验收脚本：`-acceptanceReport` 时把每集结束时的缓冲/字幕指标追加到 Documents/ice-acceptance.json。
    private func writeAcceptanceReport(
        _ session: LibraryPlaybackSession,
        reason: String,
        extraReportFields: [String: Any]? = nil
    ) {
        guard ProcessInfo.processInfo.arguments.contains("-acceptanceReport") else { return }
        let stats = session.engine.statistics
        let size = session.entry.size
        let duration = session.engine.duration
        let bitrate = size > 0 && duration > 0
            ? Double(size) * 8 / duration / 1_000_000
            : 0
        let video = session.renderer.metrics
        var report: [String: Any] = [
            "path": session.entry.path,
            "reason": reason,
            "fileSizeBytes": size,
            "durationSeconds": duration,
            "audioCodec": session.engine.audioCodecName,
            "videoCodec": session.engine.videoCodecName,
            "prepareMilliseconds": session.prepareMilliseconds,
            "sourceOpenMilliseconds": session.sourceOpenMilliseconds,
            "probeMilliseconds": session.probeMilliseconds,
            "subtitleMilliseconds": session.subtitleMilliseconds,
            "engineMilliseconds": session.engineMilliseconds,
            "openInputMilliseconds": session.openInputMilliseconds,
            "streamInfoMilliseconds": session.streamInfoMilliseconds,
            "playerPresentedMilliseconds": session.startup.playerPresentedMilliseconds,
            "openBytesRead": session.startup.openBytesRead,
            "openReadCount": session.startup.openReadCount,
            "avioFillCount": session.startup.avioFillCount,
            "attachmentBytes": session.startup.attachmentBytes,
            "attachmentFontBytes": session.startup.attachmentFontBytes,
            "skippedFontCount": session.startup.skippedFontCount,
            "headerCacheHitBytes": session.startup.headerCacheHitBytes,
            "headerCacheHitRatio": session.startup.headerCacheHitRatio,
            "subtitleScanMilliseconds": session.startup.subtitleScanMilliseconds,
            "startupPrerollMode": stats.startupPrerollMode,
            "startupBufferStalls": stats.startupBufferStalls,
            "resumeLocated": session.startup.resumeLocated,
            "clickToFirstVideoMilliseconds": session.prepareMilliseconds + stats.firstVideoMilliseconds,
            "averageBitrateMbps": bitrate,
            "positionSeconds": session.engine.clock.currentTime,
            "startupMilliseconds": stats.startupMilliseconds,
            "firstVideoMilliseconds": stats.firstVideoMilliseconds,
            "videoEnqueued": video.enqueued,
            "videoPendingDropped": video.pendingDropped,
            "videoPendingWaits": video.pendingWaits,
            "videoPendingMax": video.pendingMax,
            "videoRecoveries": video.recoveries,
            "videoLastRecovery": video.lastRecoveryReason ?? "",
            "videoDroppedWhileUnbound": video.droppedWhileUnbound,
            "videoRecentRestarts": video.recentRestarts,
            "videoBufferedAhead": session.renderer.bufferedAhead,
            "videoStatus": session.renderer.statusDescription,
            "videoQueueDepth": stats.videoQueueDepth,
            "videoQueueDropped": stats.videoQueueDropped,
            "videoQueueBytes": stats.videoQueueBytes,
            "audioLateSchedules": session.engine.audioOutputMetrics?.lateSchedules ?? 0,
            "audioDroppedForAheadLimit": session.engine.audioOutputMetrics?.droppedForAheadLimit ?? 0,
            "audioContentGaps": session.engine.audioOutputMetrics?.contentGaps ?? 0,
            "downloadBytesPerSecond": session.engine.downloadBytesPerSecond,
            "memoryFootprintMB": MemoryFootprint.currentMB,
            "memoryPeakMB": MemoryFootprint.peakMB,
            "bufferedAheadSeconds": session.engine.bufferedAheadSeconds,
            "seekCacheHit": session.engine.lastSeekCacheHit,
            "seekCacheHits": session.engine.seekCacheHits,
            "seekCacheMisses": session.engine.seekCacheMisses,
            "ringResetCount": session.engine.ringResetCount,
            "bytesRead": stats.bytesRead,
            "packetsRead": stats.packetsRead,
            "bufferStalls": stats.bufferStalls,
            "bufferSeconds": stats.bufferSeconds,
            "maxBufferStallsPerMinute": stats.maxBufferStallsPerMinute,
            "underruns": stats.underruns,
            "maxDrift": stats.maxDrift,
            "maxDriftPosition": stats.maxDriftPosition,
            "maxDriftAudioTime": stats.maxDriftAudioTime,
            "maxDriftClockTime": stats.maxDriftClockTime,
            "clockJumpCount": stats.clockJumpCount,
            "maxVideoOffset": stats.maxVideoOffset,
            "seekCount": stats.seekCount,
            "lastSeekLatencyMilliseconds": stats.lastSeekLatencyMilliseconds,
            "lastSeekDrift": stats.lastSeekDrift,
            "lastSeekTimebaseOffset": stats.lastSeekTimebaseOffset,
            "maxSeekTimebaseOffset": stats.maxSeekTimebaseOffset,
            "seekTimebaseJumpCount": stats.seekTimebaseJumpCount,
            "lastSeekPrerollFrames": stats.lastSeekPrerollFrames,
            "subtitleTrack": session.selectedTrack?.title ?? "",
            "subtitleCues": session.timeline?.cues.count ?? 0,
            "subtitleFirstCueMilliseconds": session.subtitleFirstCueMilliseconds,
            "subtitleError": session.subtitleError ?? "",
            "capturedAt": ISO8601DateFormatter().string(from: Date()),
        ]
        if let extra = extraReportFields {
            report.merge(extra) { _, new in new }
        }
        do {
            try appendAcceptanceReport(report)
            Log.notice(
                .app,
                "验收报告已追加 \(Log.shortPath(session.entry.path)) "
                    + "缓冲=\(stats.bufferStalls)次/\(String(format: "%.1f", stats.bufferSeconds))s "
                    + "峰值=\(stats.maxBufferStallsPerMinute)/min "
                    + "字幕=\(session.timeline?.cues.count ?? 0)条"
            )
        } catch {
            Log.error(.app, "验收报告写入失败：\(error.localizedDescription)")
        }
    }

    private func appendAcceptanceReport(_ report: [String: Any]) throws {
        let url = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        )[0].appendingPathComponent("ice-acceptance.json")
        var items: [[String: Any]] = []
        if let data = try? Data(contentsOf: url),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            items = existing
        }
        items.append(report)
        let data = try JSONSerialization.data(
            withJSONObject: items,
            options: [.prettyPrinted, .sortedKeys]
        )
        try data.write(to: url, options: .atomic)
    }

    private func writeStressSummary(
        completed: Int,
        serious: Bool,
        reason: String,
        bufferExceptions: Int = 0,
        syncIssues: Int = 0,
        fileExceptions: Int = 0,
        subtitleItems: Int = 0,
        subtitleFirstCues: [Int] = [],
        subtitleMissing: Int = 0,
        cpuItemAverages: [Double] = [],
        cpuItemPeaks: [Double] = [],
        cpuEndHighItems: Int = 0
    ) {
        guard ProcessInfo.processInfo.arguments.contains("-acceptanceReport") else { return }
        let sortedCues = subtitleFirstCues.sorted()
        let subtitleP90 = sortedCues.isEmpty
            ? 0
            : sortedCues[min(sortedCues.count - 1, Int(Double(sortedCues.count) * 0.9))]
        let subtitleAvg = sortedCues.isEmpty
            ? 0
            : sortedCues.reduce(0, +) / sortedCues.count
        let cpuAvg = cpuItemAverages.isEmpty
            ? 0
            : cpuItemAverages.reduce(0, +) / Double(cpuItemAverages.count)
        let cpuPeak = cpuItemPeaks.max() ?? 0
        let summary: [String: Any] = [
            "reason": "stress-summary",
            "stressDone": true,
            "stressCompleted": completed,
            "stressSeriousFound": serious,
            "stressBufferExceptions": bufferExceptions,
            "stressSyncIssues": syncIssues,
            "stressFileExceptions": fileExceptions,
            "stressStopReason": reason,
            "stressSubtitleItems": subtitleItems,
            "stressSubtitleTimedItems": sortedCues.count,
            "stressSubtitleMissing": subtitleMissing,
            "stressSubtitleFirstCueMin": sortedCues.first ?? 0,
            "stressSubtitleFirstCueAvg": subtitleAvg,
            "stressSubtitleFirstCueP90": subtitleP90,
            "stressSubtitleFirstCueMax": sortedCues.last ?? 0,
            "stressCPUAvg": cpuAvg,
            "stressCPUPeak": cpuPeak,
            "stressCPUEndHighItems": cpuEndHighItems,
            "capturedAt": ISO8601DateFormatter().string(from: Date()),
        ]
        do {
            try appendAcceptanceReport(summary)
            Log.notice(
                .app,
                "压力测试总结已写入 完成=\(completed) 严重=\(serious) 原因=\(reason) "
                    + "字幕=\(sortedCues.count)条/无字幕=\(subtitleMissing) "
                    + "首条=\(subtitleAvg)ms/p90=\(subtitleP90)ms "
                    + "CPU=\(Int(cpuAvg))/\(Int(cpuPeak))% 结束高=\(cpuEndHighItems)"
            )
        } catch {
            Log.error(.app, "压力测试总结写入失败：\(error.localizedDescription)")
        }
    }

    /// 验收脚本：`-libraryCloseAfter <秒>` 在起播后若干秒关闭播放，用于验证续播。
    private func scheduleLaunchCloseIfNeeded() {
        guard !appliedLaunchClose else { return }
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-libraryCloseAfter"),
              arguments.indices.contains(index + 1),
              let seconds = Double(arguments[index + 1]) else { return }
        appliedLaunchClose = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            Log.notice(.app, "验收脚本：关闭播放以保存续播位置")
            closePlayback()
        }
    }

    private func closePlayback(report: Bool = true, restoreOrientation: Bool = true) {
        if report, let playback {
            writeAcceptanceReport(playback, reason: "closed")
        }
        playbackTask?.cancel()
        progressTask?.cancel()
        throughputTask?.cancel()
        autoAdvanceTask?.cancel()
        resumeNoticeTask?.cancel()
        saveProgress()
        if let playback {
            playback.stopSubtitles()
            NowPlayingCenter.shared.detachAll(engine: playback.engine)
            PlayerCommands.shared.detach(engine: playback.engine)
            PictureInPictureCoordinator.teardownAll(for: playback.engine)
            playback.engine.stop()
        }
        pendingPlayback?.cancelled = true
        pendingPlayback = nil
        playback = nil
        isPlayerFullscreen = false
        resumeNotice = nil
        if restoreOrientation {
            AppOrientation.request(.portrait, delay: .milliseconds(900))
        }
        Log.info(.app, "播放已关闭，返回媒体库")
    }

    private func presentImageGallery(_ session: ImageGallerySession) {
        // 相册是独立的全屏浏览态：先停掉内联视频，避免图片读取和播放读取争用同一共享。
        closePlayback(restoreOrientation: false)
        // 目录预热仍在后台打 SMB，会和相册首图读取抢带宽；先暂停，关闭相册再继续。
        store.suspendThumbnailPrewarmForOverlay()
        store.cancelThumbnailPrefetches()
        imageGallery = session
        AppOrientation.request(.allButUpsideDown, delay: .milliseconds(50))
        Log.info(
            .app,
            "打开图片相册 \(Log.shortPath(session.initialEntry?.path ?? "")) "
                + "共\(session.entries.count)张 起始=\(session.initialIndex)"
        )
    }

    private func closeImageGallery() {
        guard imageGallery != nil else { return }
        imageGallery = nil
        store.resumeThumbnailPrewarmAfterOverlay()
        AppOrientation.request(.portrait, delay: .milliseconds(500))
        Log.info(.app, "关闭图片相册")
    }

    private func applyLaunchSearchIfNeeded() {
        guard !appliedLaunchSearch else { return }
        appliedLaunchSearch = true
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-librarySearch"),
              arguments.indices.contains(index + 1) else { return }
        store.applySearch(arguments[index + 1])
    }

    /// 自动化验收：等待当前目录加载后，按名称直接打开一个视频，
    /// 走与点击条目完全一致的播放路径（内联/全屏、字幕、续播、吞吐报告）。
    private func openLaunchPlaybackIfNeeded() {
        let arguments = ProcessInfo.processInfo.arguments
        guard !appliedLaunchPlayback, arguments.contains("-libraryOpenFirst") else { return }
        appliedLaunchPlayback = true
        let preferred = arguments.firstIndex(of: "-libraryOpenName").flatMap { index in
            arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
        }
        Task { @MainActor in
            for _ in 0..<40 where !store.currentEntries.contains(where: { $0.kind == .video }) {
                try? await Task.sleep(for: .milliseconds(500))
            }
            let entry = LibraryPlaybackSelection.firstVideo(
                in: store.currentEntries,
                preferredName: preferred
            )
            guard let entry else {
                Log.notice(.app, "自动打开跳过：当前目录没有视频")
                return
            }
            Log.notice(.app, "自动打开 \(Log.shortPath(entry.path))")
            openPlayback(entry)
        }
    }
}

struct LibraryContentPage: View {
    @Bindable var store: LibraryStore
    @Environment(PhotoSyncModel.self) private var photoSync
    @Binding var showDiagnostics: Bool
    var onDisconnect: (() -> Void)?
    @State private var showSettings = false

    private var isSearching: Bool {
        !store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                if !isSearching,
                   !store.favoritesOnly,
                   store.mediaFilterIsApplicable
                    || store.hasPhotoCalendar
                    || store.isCurrentDirectoryPhotoLibraryTarget {
                    LibraryMediaFilterBar(store: store)
                }

                if !isSearching, let prewarm = store.prewarmController {
                    ThumbnailPrewarmBanner(controller: prewarm)
                }

                Group {
                    if isSearching {
                        LibrarySearchResultsView()
                    } else {
                        LibraryGridView()
                    }
                }
            }

            if photoSync.isStatusStripVisible {
                PhotoSyncStatusBar()
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .animation(.easeOut(duration: 0.15), value: photoSync.isStatusStripVisible)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(store.currentTitle)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: Binding(
                get: { store.searchText },
                set: { store.applySearch($0) }
            ),
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索标题或目录"
        )
        .navigationDestination(
            item: Binding(
                get: { store.pendingSearchDocument },
                set: { if $0 == nil { store.consumePendingSearchDocument() } }
            )
        ) { entry in
            DocumentReaderView(entry: entry)
        }
        .toolbar {
            // 与右侧“更多”对称的左侧返回按钮；系统会自动套用玻璃按钮样式。
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    if store.favoritesOnly {
                        store.toggleFavoritesOnly()
                    } else {
                        store.goBack()
                    }
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!store.favoritesOnly && !store.canGoBack)
                .accessibilityLabel(store.favoritesOnly ? "退出收藏夹" : "返回上一级")
            }

            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    if !store.searchText.isEmpty {
                        store.applySearch("")
                    }
                    store.toggleFavoritesOnly()
                } label: {
                    Image(systemName: store.favoritesOnly ? "heart.fill" : "heart")
                        .foregroundStyle(
                            store.favoritesOnly ? Color.accentColor : Color.primary
                        )
                }
                .accessibilityIdentifier("library.favorites")
                .accessibilityLabel(store.favoritesOnly ? "退出收藏夹" : "收藏夹")
            }

            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }

                    Button {
                        store.move(to: "")
                    } label: {
                        Label("回到共享根", systemImage: "house")
                    }
                    .disabled(store.currentPath.isEmpty)

                    Divider()

                    Button {
                        showSettings = true
                    } label: {
                        Label("设置", systemImage: "gearshape")
                    }

                    Button {
                        showDiagnostics = true
                    } label: {
                        Label("诊断日志", systemImage: "stethoscope")
                    }

                    Button {
                        Task { await store.clearCaches() }
                    } label: {
                        Label("清空缓存", systemImage: "trash")
                    }

                    Divider()

                    if photoSync.isTarget(path: store.currentPath) {
                        Button(role: .destructive) {
                            photoSync.unmarkCurrentDirectory()
                        } label: {
                            Label("取消照片库标记", systemImage: "photo.stack")
                        }
                        .accessibilityIdentifier("photoSync.menu.unmark")
                    } else {
                        Button {
                            photoSync.requestMarkCurrentDirectory()
                        } label: {
                            Label(
                                photoSync.target == nil ? "设为照片库路径" : "改设为照片库路径",
                                systemImage: "photo.stack"
                            )
                        }
                        .accessibilityIdentifier("photoSync.menu.mark")
                    }

                    if let onDisconnect {
                        Divider()
                        Button(role: .destructive) {
                            onDisconnect()
                        } label: {
                            Label("断开并返回连接页", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }

                    if store.availableShares.count > 1 {
                        Divider()
                        Section("切换共享") {
                            ForEach(store.availableShares, id: \.self) { share in
                                Button {
                                    Task { await store.switchShare(share) }
                                } label: {
                                    Label(
                                        share,
                                        systemImage: share == store.source.shareName
                                            ? "checkmark.circle.fill"
                                            : "externaldrive"
                                    )
                                }
                                .disabled(store.isSwitchingShare)
                            }
                        }
                    }

                    if let target = photoSync.target {
                        Divider()
                        Button {
                            store.move(to: target.path)
                        } label: {
                            Label(
                                store.currentPath == target.path
                                    ? "当前照片库路径"
                                    : "前往照片库路径",
                                systemImage: store.currentPath == target.path
                                    ? "checkmark.circle.fill"
                                    : "photo.stack"
                            )
                        }
                        .disabled(store.currentPath == target.path)
                        .accessibilityIdentifier("photoSync.menu.open")
                        .accessibilityValue(Text(target.displayPath))
                    }

                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("更多")
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .sheet(
            isPresented: Binding(
                get: { photoSync.isSheetPresented },
                set: { photoSync.isSheetPresented = $0 }
            )
        ) {
            PhotoSyncSheetView()
                .environment(photoSync)
        }
        .alert(
            item: Binding(
                get: { photoSync.alert },
                set: { photoSync.alert = $0 }
            )
        ) { alert in
            if alert.showsSettings {
                return Alert(
                    title: Text(alert.title),
                    message: Text(alert.message),
                    primaryButton: .default(Text("去设置")) {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    },
                    secondaryButton: .cancel(Text("取消"))
                )
            }
            return Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text("好"))
            )
        }
        .confirmationDialog(
            "替换照片库路径？",
            isPresented: Binding(
                get: { photoSync.isReplaceConfirmationPresented },
                set: { photoSync.isReplaceConfirmationPresented = $0 }
            ),
            titleVisibility: .visible
        ) {
            Button("替换", role: .destructive) {
                photoSync.confirmReplaceTarget()
            }
            .accessibilityIdentifier("photoSync.replace.confirm")
            Button("取消", role: .cancel) {
                photoSync.cancelReplaceTarget()
            }
        } message: {
            Text("同一共享只保留一个照片库路径；替换后旧路径的标记会移除，已上传照片不会删除。")
        }
        .task(id: store.currentPath) {
            await store.loadCurrent()
        }
        .task {
            if store.availableShares.isEmpty {
                await store.refreshShares()
            }
        }
        .refreshable {
            await store.refresh()
        }
    }
}


/// 播放相关设置。键值集中在这里，设置页和播放器共用。
enum PlaybackPreferences {
    static let pictureInPictureEnabledKey = "playback.pictureInPictureEnabled"
}

/// 设置页：目前只有画中画开关，默认关闭。
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(PlaybackPreferences.pictureInPictureEnabledKey) private var pipEnabled = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("画中画", isOn: $pipEnabled)
                        .accessibilityIdentifier("settings.pictureInPicture")
                } footer: {
                    Text("默认关闭。开启后，离开 App 时可将正在播放的视频切到画中画；关闭会立即退出已开启的画中画。")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
