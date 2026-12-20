import DemuxKit
import Foundation
import IceCore
import MediaLibraryKit
import Observation
import PersistenceKit
import RenderKit
import SubtitleKit
import ThumbnailKit
import UIKit

struct StartupDiagnostics: Sendable {
    var playerPresentedMilliseconds = 0
    var openBytesRead: Int64 = 0
    var openReadCount = 0
    var avioFillCount = 0
    var attachmentBytes = 0
    var attachmentFontBytes = 0
    var skippedFontCount = 0
    var headerCacheHitBytes: Int64 = 0
    var headerCacheHitRatio: Double = 0
    var subtitleScanMilliseconds = 0
    var startupPrerollMode = "fast"
    var startupBufferStalls = 0
    var resumeLocated = true
}

/// 目录封面上次选中的内部视频。持久化后，启动时可直接计算缓存键并读本地封面，
/// 不必先枚举目录和子目录，避免“命中缓存但仍像在现生成”。
private struct FolderCoverSelection: Codable, Sendable {
    var videoPath: String
    var videoName: String
    var size: Int64
    var modified: TimeInterval
    var resolvedAt: TimeInterval

    init(video: MediaEntry, resolvedAt: Date = Date()) {
        self.videoPath = video.path
        self.videoName = video.name
        self.size = video.size
        self.modified = video.modified?.timeIntervalSince1970 ?? 0
        self.resolvedAt = resolvedAt.timeIntervalSince1970
    }

    var isFresh: Bool {
        Date().timeIntervalSince1970 - resolvedAt < 24 * 60 * 60
    }

    var mediaEntry: MediaEntry {
        MediaEntry(
            path: videoPath,
            name: videoName,
            isDirectory: false,
            size: size,
            modified: modified > 0 ? Date(timeIntervalSince1970: modified) : nil
        )
    }
}

struct PreparedPlayback {
    let engine: PlaybackEngine
    let tracks: [SubtitleTrack]
    let selectedTrack: SubtitleTrack?
    let timeline: SubtitleTimeline?
    let loader: SubtitleLoader
    let sourceOpenMilliseconds: Int
    let probeMilliseconds: Int
    let subtitleMilliseconds: Int
    let engineMilliseconds: Int
    let openInputMilliseconds: Int
    let streamInfoMilliseconds: Int
    var startup = StartupDiagnostics()
    /// 外挂字幕的后台扫描；不阻塞起播，完成后由播放会话合并。
    let externalTracksTask: Task<[SubtitleTrack], Never>
}

/// 一次尚未交付给播放会话的准备过程。取消动作按注册逆序执行，
/// 保证先停 engine，再关 reader，最后关字节源。
private final class PlaybackPreparationCancellation: @unchecked Sendable {
    private typealias Action = @Sendable () -> Void

    private let lock = NSLock()
    private var cancelled = false
    private var committed = false
    private var actions: [Action] = []

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func checkCancellation() throws {
        if isCancelled { throw CancellationError() }
    }

    func register(_ action: @escaping @Sendable () -> Void) {
        let runImmediately = lock.withLock { () -> Bool in
            guard !committed else { return false }
            if cancelled { return true }
            actions.append(action)
            return false
        }
        if runImmediately {
            action()
        }
    }

    /// engine 创建与取消标记在同一临界区，避免取消线程先关闭 reader，
    /// 而准备线程仍在其上初始化解码器。
    func makeEngine(reader: MediaReader) throws -> PlaybackEngine {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, !committed else { throw CancellationError() }
        let engine = try PlaybackEngine(reader: reader)
        actions.append { engine.stop() }
        return engine
    }

    func commit() {
        lock.withLock {
            guard !cancelled else { return }
            committed = true
            actions.removeAll()
        }
    }

    func cancel() {
        let pending: [Action] = lock.withLock {
            guard !cancelled, !committed else { return [] }
            cancelled = true
            let pending = Array(actions.reversed())
            actions.removeAll()
            return pending
        }
        for action in pending {
            action()
        }
    }
}

/// 媒体库视图模型。
///
/// 目录导航、条目缓存、检索索引与缩略图都放在这里，两种宽度外壳只是它的投影；
/// 切换外壳或重新创建视图不会重建状态（design.md D12）。
@MainActor
@Observable
final class LibraryStore {
    enum PhotoCalendarJump: Equatable {
        case day(PhotoDay)
        case month(year: Int, month: Int)

        var title: String {
            switch self {
            case .day(let day):
                day.title
            case .month(let year, let month):
                "\(year)年\(month)月"
            }
        }

        var compactTitle: String {
            switch self {
            case .day(let day):
                "\(day.month)月\(day.day)日"
            case .month(_, let month):
                "\(month)月"
            }
        }
    }

    let source: any LibrarySource
    private(set) var thumbnailSidecarCache: SharedThumbnailCache?

    private(set) var presentation: LibraryPresentation
    private(set) var entriesByPath: [String: [MediaEntry]] = [:]
    private(set) var currentEntries: [MediaEntry] = []
    private(set) var photoCalendar = PhotoCalendarIndex()
    private(set) var photoCalendarJump: PhotoCalendarJump?
    private(set) var pendingScrollTarget: String?
    private let favoriteProvider: (any FavoritePhotoProviding)?
    private(set) var favoritesOnly = false
    private(set) var favoritePaths: Set<String> = []
    private(set) var favoriteEntries: [MediaEntry] = []
    private(set) var isLoading = true
    private(set) var errorMessage: String?
    private(set) var playbackFailure: PlaybackFailure?
    private(set) var lastUpdated: Date?
    /// 正在准备起播的条目。对应的媒体库单元格据此显示加载态，
    /// 让用户知道点击已经生效、播放器正在拉起。
    private(set) var preparingPlaybackID: String?

    var searchText = ""
    /// 目录网格的媒体类型过滤。默认都选中；只在同时含视频和图片的目录生效。
    var showsVideos = true
    var showsImages = true
    private(set) var searchHits: [LibrarySearchHit] = []
    private(set) var pendingSearchDocument: MediaEntry?
    private(set) var isIndexing = false
    private(set) var indexedDirectoryCount = 0
    private(set) var indexedShareCount = 0
    private(set) var indexTruncated = false
    /// 目录成功加载后回调，用于把最近路径写回 SwiftData。
    var onPathChanged: ((String) -> Void)?
    /// 切换共享前回调，用于停止仍在使用旧共享的播放会话。
    var onShareWillChange: (() -> Void)?
    /// 共享切换完成后回调，用于刷新照片同步目标。
    var onShareChanged: (() -> Void)?
    /// 当前 host + share 的照片库目标路径；nil 表示未标记。
    private(set) var photoLibraryTargetPath: String?
    private(set) var availableShares: [String] = []
    private(set) var isSwitchingShare = false
    @ObservationIgnored private var shareRefreshTask: Task<[String], Error>?
    @ObservationIgnored private var shareRefreshToken: UUID?

    private let thumbnails: ThumbnailService
    /// 目录封面独立单并发，避免读取内部视频时挤占可见视频封面的并发槽。
    private let folderCoverThumbnails: ThumbnailService
    /// 512px 覆盖 3x iPhone 两列（约 520px）的单元格宽度；再大对 iPad 预热带宽收益很小。
    private static let thumbnailMaxWidth = SharedThumbnailCache.maxPixelSize
    /// 缩略图生成逻辑版本；变化时换命名空间并清掉旧文件。
    /// p5：本地缓存改为 512px JPEG（并避免预热冲刷可见封面）。
    private static let thumbnailVariant = "thumb\(thumbnailMaxWidth)p5"
    /// 缩略图分辨率/生成逻辑变化后必须换缓存命名空间，避免继续命中旧文件。
    private var thumbnailNamespace: String {
        "\(source.cacheNamespace)|\(Self.thumbnailVariant)"
    }

    private let imageCache = NSCache<NSString, UIImage>()
    /// 退后台/内存警告的收缩订阅；`deinit` 里移除。
    /// `nonisolated(unsafe)`：`deinit` 不是主 actor 隔离的，不能直接读隔离存储属性。
    @ObservationIgnored nonisolated(unsafe) private var memoryTrimObserver: NSObjectProtocol?
    /// 回前台订阅；与上面的收缩订阅成对。
    @ObservationIgnored nonisolated(unsafe) private var foregroundObserver: NSObjectProtocol?
    /// 退后台时是否由收缩逻辑暂停了预热；只用来区分「后台暂停」与「用户手动暂停」。
    @ObservationIgnored private var prewarmPausedForBackground = false
    @ObservationIgnored private var inBackgroundForPrewarm = false
    @ObservationIgnored private var isReleasingForDisconnect = false
    @ObservationIgnored private var didFinishDisconnect = false
    /// 图片宽高比（宽/高），用于瀑布流单元格高度；按共享命名空间 + 路径缓存。
    @ObservationIgnored private var aspectRatios: [String: CGFloat] = [:]
    @ObservationIgnored private var aspectRatiosDirty = false
    @ObservationIgnored private var aspectPersistTask: Task<Void, Never>?
    /// 空闲时向前预取瀑布流封面；滑动开始会取消，避免和可见单元格抢并发槽。
    @ObservationIgnored private var prefetchTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var prefetchingIDs: Set<String> = []
    /// 目录封面：进行中请求、候选缓存、目录枚举缓存与上次选中的内部视频。
    @ObservationIgnored private var folderCoverTasks: [String: Task<UIImage?, Never>] = [:]
    @ObservationIgnored private var folderCoverTaskTokens: [String: UUID] = [:]
    @ObservationIgnored private var folderCoverCandidatesByPath: [String: [MediaEntry]] = [:]
    @ObservationIgnored private var folderCoverCandidateTimestamps: [String: Date] = [:]
    @ObservationIgnored private var folderCoverSelections: [String: FolderCoverSelection] = [:]
    @ObservationIgnored private var folderCoverSelectionPersistTask: Task<Void, Never>?
    @ObservationIgnored private var folderCoverDirectoryCache: [String: [MediaEntry]] = [:]
    @ObservationIgnored private var folderCoverDirectoryTimestamps: [String: Date] = [:]
    @ObservationIgnored private var folderCoverPrefetchTask: Task<Void, Never>?
    @ObservationIgnored private var gridIsScrolling = false
    /// 当前目录的全量预热；仅在有共享侧车且存在缺失缩略图时创建。
    private(set) var prewarmController: ThumbnailPrewarmController?
    @ObservationIgnored private var prewarmTask: Task<Void, Never>?
    /// 相册/播放等独占浏览态会暂停预热；即使预热还处在启动延迟里也要生效。
    @ObservationIgnored private var prewarmSuspended = false
    @ObservationIgnored private var prewarmWasPausedBeforeSuspend = false
    @ObservationIgnored private var prewarmDeferred = false
    private var loadGeneration = 0
    private var indexTask: Task<Void, Never>?
    private var indexGeneration = 0
    /// 本轮搜索已经尝试过的共享，避免每次输入都反复扫描不可达的共享。
    private var attemptedSearchShares: Set<String> = []
    private var playbackTask: Task<Void, Never>?
    private var preparationGeneration = 0

    var currentPath: String { presentation.navigation.currentPath }
    var canGoBack: Bool { presentation.navigation.canGoBack }
    var breadcrumb: [(name: String, path: String)] { presentation.navigation.breadcrumb }
    var subdirectories: [MediaEntry] { currentEntries.filter(\.isDirectory) }
    /// 当前目录的分区结果：视频/图片网格 + 文档列表。
    var contentSections: LibraryContentSectioning {
        LibraryContentSectioning(entries: favoritesOnly ? favoriteEntries : currentEntries)
    }

    /// 过滤器只在视频与图片同时存在时有意义；单类型目录忽略过滤状态。
    var mediaFilterIsApplicable: Bool {
        let section = contentSections
        return section.hasVideos && section.hasImages
    }

    var hasPhotoCalendar: Bool {
        photoCalendar.hasDates
    }

    /// 当前目录是否是照片库目标。
    var isCurrentDirectoryPhotoLibraryTarget: Bool {
        photoLibraryTargetPath == currentPath
    }

    func isPhotoLibraryTarget(path: String) -> Bool {
        photoLibraryTargetPath == path
    }

    /// 由 PhotoSyncModel 在启动、切换共享、标记或取消标记后写回。
    func setPhotoLibraryTargetPath(_ path: String?) {
        guard photoLibraryTargetPath != path else { return }
        photoLibraryTargetPath = path
        Log.info(
            .app,
            "照片库目标状态更新 host=\(source.hostName) share=\(source.shareName) "
                + "路径=\(path.map { $0.isEmpty ? "/" : Log.shortPath($0) } ?? "无")"
        )
    }

    /// 当前网格真正显示的条目：目录始终保留，视频/图片按过滤状态裁剪。
    var visibleGridItems: [MediaEntry] {
        let items = contentSections.gridItems
        if favoritesOnly { return items }
        guard mediaFilterIsApplicable else { return items }
        return items.filter { entry in
            if entry.isDirectory { return true }
            if entry.kind == .video { return showsVideos }
            if entry.kind == .image { return showsImages }
            return false
        }
    }

    func resetMediaFilter() {
        showsVideos = true
        showsImages = true
    }

    /// 从本机收藏记录重建当前共享的收藏路径与全局收藏夹条目。
    func reloadFavorites() {
        let records = favoriteProvider?.snapshots(
            host: source.hostName,
            share: source.shareName
        ) ?? []
        favoritePaths = Set(records.map(\.path))
        favoriteEntries = MediaOrdering.sorted(
            records.map {
                MediaEntry(
                    path: $0.path,
                    name: $0.name,
                    isDirectory: false,
                    size: $0.size,
                    modified: $0.modified
                )
            }
        )
    }

    func toggleFavoritesOnly() {
        favoritesOnly.toggle()
        if favoritesOnly {
            reloadFavorites()
            pendingScrollTarget = nil
        }
        Log.info(
            .app,
            favoritesOnly
                ? "进入收藏夹 数量=\(favoriteEntries.count)"
                : "退出收藏夹"
        )
    }

    func isFavorite(_ entry: MediaEntry) -> Bool {
        favoritePaths.contains(entry.path)
    }

    func toggleFavorite(_ entry: MediaEntry) {
        guard let favoriteProvider else { return }
        favoriteProvider.toggle(
            host: source.hostName,
            share: source.shareName,
            path: entry.path,
            name: entry.name,
            size: entry.size,
            modified: entry.modified
        )
        reloadFavorites()
        Log.info(
            .app,
            "\(isFavorite(entry) ? "收藏" : "取消收藏")照片 \(Log.shortPath(entry.path))"
        )
    }

    /// 删除 SMB 原文件；成功后刷新目录、检索索引与收藏夹。
    func delete(entry: MediaEntry) async throws {
        let shareNamespace = source.cacheNamespace
        try await source.deleteFile(path: entry.path)
        guard shareNamespace == source.cacheNamespace else {
            Log.notice(.app, "删除完成但共享已切换，丢弃旧目录刷新 \(Log.shortPath(entry.path))")
            return
        }
        favoriteProvider?.remove(
            host: source.hostName,
            share: source.shareName,
            path: entry.path
        )
        let directory = entry.directoryPath
        if let cached = entriesByPath[directory] {
            entriesByPath[directory] = cached.filter { $0.path != entry.path }
        }
        if directory == currentPath {
            currentEntries.removeAll { $0.path == entry.path }
            rebuildPhotoCalendar()
            updateIndex(directoryPath: directory, entries: currentEntries)
        }
        loadGeneration += 1
        await reloadDirectoryIfNeeded(
            path: directory,
            generation: loadGeneration,
            expectedNamespace: shareNamespace
        )
        reloadFavorites()
        Log.info(.app, "照片已删除 \(Log.shortPath(entry.path))")
    }

    private func rebuildPhotoCalendar() {
        photoCalendar = PhotoCalendarIndex(entries: currentEntries)
    }

    /// 从日历跳到某一天的第一张照片；若图片被过滤则先恢复图片类型。
    func requestPhotoJump(to day: PhotoDay) {
        guard let entry = photoCalendar.firstEntry(for: day) else { return }
        if !showsImages {
            showsImages = true
        }
        photoCalendarJump = .day(day)
        pendingScrollTarget = entry.id
        Log.info(
            .app,
            "照片日历跳转 \(day.title) → \(Log.shortPath(entry.path))"
        )
    }

    /// 从日历跳到某个月的最新一张照片。
    func requestPhotoJump(toYear year: Int, month: Int) {
        guard let entry = photoCalendar.firstEntry(in: year, month: month) else { return }
        if !showsImages {
            showsImages = true
        }
        photoCalendarJump = .month(year: year, month: month)
        pendingScrollTarget = entry.id
        Log.info(
            .app,
            "照片日历整月跳转 \(year)年\(month)月 → \(Log.shortPath(entry.path))"
        )
    }

    /// 取消日历日期选择，恢复图片显示并滚回网格顶部（全部照片）。
    func clearPhotoCalendarJump() {
        photoCalendarJump = nil
        if !showsImages {
            showsImages = true
        }
        pendingScrollTarget = visibleGridItems.first?.id
        Log.info(
            .app,
            "照片日历跳转已清除，回到全部照片"
        )
    }

    func consumePendingScrollTarget() {
        pendingScrollTarget = nil
    }
    var currentTitle: String {
        if favoritesOnly { return "收藏夹" }
        guard let last = presentation.navigation.stack.last else {
            return presentation.navigation.share
        }
        return MediaTitleParser.directoryDisplayName(last)
    }

    var displayBreadcrumb: [(name: String, path: String)] {
        breadcrumb.map {
            (name: MediaTitleParser.directoryDisplayName($0.name), path: $0.path)
        }
    }

    var searchScopeNote: String? {
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if indexedDirectoryCount == 0 {
            return "正在建立索引，结果会随扫描补全"
        }
        let scope = "\(indexedShareCount) 个共享 / \(indexedDirectoryCount) 个目录"
        if isIndexing {
            return "已覆盖 \(scope)，后台正在补全"
        }
        if indexTruncated {
            return "已覆盖 \(scope)（部分共享达到扫描上限）"
        }
        return "已覆盖 \(scope)"
    }

    init(
        source: any LibrarySource,
        initialPath: String = "",
        cacheCapacityBytes: Int64 = ThumbnailStore.maximumDiskBytes,
        favoriteProvider: (any FavoritePhotoProviding)? = nil
    ) throws {
        self.source = source
        self.favoriteProvider = favoriteProvider
        let components = initialPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        self.presentation = LibraryPresentation(
            shell: .compact,
            navigation: LibraryNavigationState(
                host: source.hostName,
                share: source.shareName,
                stack: components
            )
        )
        let thumbnailStore = try ThumbnailStore(capacityBytes: cacheCapacityBytes)
        // 之前 NSCache 按压缩数据计费导致批量预热 OOM；修复计费后，
        // iPhone 可以恢复到 3 并发，兼顾首屏加载速度与内存峰值。
        let thumbnailConcurrency = 3
        let thumbnails = ThumbnailService(
            store: thumbnailStore,
            maxWidth: Self.thumbnailMaxWidth,
            maxConcurrent: thumbnailConcurrency
        )
        self.thumbnails = thumbnails
        // 目录封面单独占 16MB：视频预热持续写入 64MB 主缓存时，
        // 不会把目录封面当成旧条目淘汰掉。
        let folderCoverStore = try ThumbnailStore(
            directory: ThumbnailStore.folderCoverDirectory(),
            capacityBytes: ThumbnailStore.folderCoverCapacityBytes
        )
        self.folderCoverThumbnails = ThumbnailService(
            store: folderCoverStore,
            maxWidth: Self.thumbnailMaxWidth,
            maxConcurrent: 1
        )
        self.thumbnailSidecarCache = source.thumbnailSidecar.map {
            SharedThumbnailCache(provider: $0)
        }
        Task { await thumbnails.trimToCapacity() }
        Task { await folderCoverThumbnails.trimToCapacity() }
        if ProcessInfo.processInfo.arguments.contains("-clearLocalThumbnailCache") {
            Task {
                await thumbnails.removeAll()
                await folderCoverThumbnails.removeAll()
                Log.info(.thumbnail, "诊断：本地缩略图缓存已清空")
            }
        }
        imageCache.totalCostLimit = 64 * 1024 * 1024
        // 再设数量上限，防止大量极小缩略图让 NSCache 延迟淘汰、内存短时膨胀。
        imageCache.countLimit = 128
        aspectRatios = Self.loadAspectRatios()
        folderCoverSelections = Self.loadFolderCoverSelections()
        Self.purgeThumbnailsIfVariantChanged(stores: [thumbnailStore, folderCoverStore])
        reloadFavorites()
        ThumbnailPrewarmBackground.attach(self)
        memoryTrimObserver = NotificationCenter.default.addObserver(
            forName: .iceMemoryTrim,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // `Notification` 不是 Sendable，先在隔离区外取出原因再进主 actor。
            let reason = MemoryTrim.reason(from: notification)
            // queue 指定 .main，AppDelegate 的广播也来自主线程，这里必然在主 actor 上。
            MainActor.assumeIsolated {
                guard let self, let reason else { return }
                self.trimMemoryCaches(reason: reason)
            }
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resumeThumbnailPrewarmAfterBackground()
            }
        }
    }

    deinit {
        if let memoryTrimObserver {
            NotificationCenter.default.removeObserver(memoryTrimObserver)
        }
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
    }

    /// 解除 LibraryView 回调闭包对视图/Store 的强引用环；断开连接与视图消失时调用。
    func clearViewCallbacks() {
        onPathChanged = nil
        onShareWillChange = nil
        onShareChanged = nil
        onPlaybackRequested = nil
        onImageGalleryRequested = nil
    }

    /// 断开连接时同步停止所有任务、取消预热、移除通知观察者并解除回调环。
    /// 异步的 SMB 断开与侧车收尾在 `finishDisconnect()` 中完成。
    func prepareForDisconnect() {
        guard !isReleasingForDisconnect else { return }
        isReleasingForDisconnect = true
        loadGeneration += 1
        indexGeneration &+= 1
        preparationGeneration += 1
        preparingPlaybackID = nil

        clearViewCallbacks()
        cancelThumbnailPrewarm()
        cancelThumbnailPrefetches()
        folderCoverTasks.values.forEach { $0.cancel() }
        folderCoverTasks.removeAll()
        folderCoverTaskTokens.removeAll()
        prefetchTasks.values.forEach { $0.cancel() }
        prefetchTasks.removeAll()
        prefetchingIDs.removeAll()
        shareRefreshTask?.cancel()
        shareRefreshTask = nil
        shareRefreshToken = nil
        indexTask?.cancel()
        indexTask = nil
        playbackTask?.cancel()
        playbackTask = nil
        aspectPersistTask?.cancel()
        aspectPersistTask = nil
        folderCoverSelectionPersistTask?.cancel()
        folderCoverSelectionPersistTask = nil
        ThumbnailPrewarmBackground.detach(self)

        if let memoryTrimObserver {
            NotificationCenter.default.removeObserver(memoryTrimObserver)
            self.memoryTrimObserver = nil
        }
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
            self.foregroundObserver = nil
        }
        imageCache.removeAllObjects()
        folderCoverCandidatesByPath.removeAll()
        folderCoverCandidateTimestamps.removeAll()
        folderCoverDirectoryCache.removeAll()
        folderCoverDirectoryTimestamps.removeAll()
        entriesByPath.removeAll()
        currentEntries = []
        searchHits = []
        Log.info(.app, "媒体库会话开始断开 host=\(source.hostName) share=\(source.shareName)")
    }

    /// 后台任务收尾用：有界等待侧车 flush，超时后继续完成 BGTask，不阻塞系统回收。
    func flushThumbnailPrewarmBounded(timeout: TimeInterval = 2.0) async {
        guard let sidecar = thumbnailSidecarCache else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let box = OneShotContinuation(continuation)
            Task.detached(priority: .utility) {
                await sidecar.flush()
                box.finish()
            }
            Task.detached(priority: .utility) {
                try? await Task.sleep(for: .seconds(timeout))
                box.finish()
            }
        }
    }

    /// 完成断开：取消缩略图读取、刷出并停用侧车、断开 SMB 会话，随后释放侧车引用。
    func finishDisconnect() async {
        if didFinishDisconnect { return }
        didFinishDisconnect = true
        await thumbnails.cancelAll()
        await folderCoverThumbnails.cancelAll()
        await thumbnailSidecarCache?.deactivateAndFlush()
        thumbnailSidecarCache = nil
        await source.disconnect()
        await source.trimMemoryCaches()
        Log.info(.app, "媒体库会话已断开 host=\(source.hostName) share=\(source.shareName)")
    }

    /// 缩略图算法/尺寸升级后旧文件可能包含半截图或旧分辨率，首次启动直接清空。
    private static func purgeThumbnailsIfVariantChanged(stores: [ThumbnailStore]) {
        let url = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        )[0].appendingPathComponent("ThumbnailVariant.txt")
        let stored = try? String(contentsOf: url, encoding: .utf8)
        guard stored != thumbnailVariant else { return }
        Log.info(.thumbnail, "缩略图版本变化，清空旧缓存 variant=\(thumbnailVariant)")
        Task {
            for store in stores {
                await store.removeAll()
            }
            try? thumbnailVariant.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - 导航

    /// 枚举当前主机上的共享。失败时至少保留当前共享，不影响播放与浏览。
    /// 侧栏和后台索引可能同时请求，必须单飞，避免两个临时 SMB manager 互相抢占。
    func refreshShares() async {
        if let shareRefreshTask {
            do {
                applyShares(try await shareRefreshTask.value)
            } catch {
                applyShareRefreshFailure(error)
            }
            return
        }

        let token = UUID()
        let task = Task { [source] in
            try await source.availableShares()
        }
        shareRefreshTask = task
        shareRefreshToken = token
        defer {
            if shareRefreshToken == token {
                shareRefreshTask = nil
                shareRefreshToken = nil
            }
        }
        do {
            applyShares(try await task.value)
        } catch {
            applyShareRefreshFailure(error)
        }
    }

    private func applyShares(_ names: [String]) {
        availableShares = names.contains(source.shareName)
            ? names
            : [source.shareName] + names
        Log.info(.app, "可用共享 host=\(source.hostName) 数量=\(availableShares.count)")
    }

    private func applyShareRefreshFailure(_ error: Error) {
        availableShares = [source.shareName]
        Log.notice(.app, "共享枚举不可用，仅保留当前共享：\(error.localizedDescription)")
    }

    /// 在同一主机内切换共享：复用凭据，清空旧共享的目录/封面缓存后回到新共享根。
    /// 检索索引按共享分键保存，跨共享结果不会因为切换而丢失。
    @discardableResult
    func switchShare(_ share: String) async -> Bool {
        let target = share.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, target != source.shareName else { return true }
        guard !isSwitchingShare else { return false }
        isSwitchingShare = true
        defer { isSwitchingShare = false }
        loadGeneration += 1
        onShareWillChange?()
        // 旧共享的侧车索引/缩略图写入必须先停干净，再切 SMB 会话；
        // 否则切换瞬间仍在飞的写入会落到新共享，造成“索引有记录但文件不在”。
        cancelThumbnailPrewarm()
        cancelThumbnailPrefetches()
        folderCoverTasks.values.forEach { $0.cancel() }
        folderCoverTasks.removeAll()
        folderCoverTaskTokens.removeAll()
        folderCoverCandidatesByPath.removeAll()
        folderCoverCandidateTimestamps.removeAll()
        folderCoverDirectoryCache.removeAll()
        folderCoverDirectoryTimestamps.removeAll()
        imageCache.removeAllObjects()
        await thumbnails.cancelAll()
        await folderCoverThumbnails.cancelAll()
        await thumbnailSidecarCache?.deactivateAndFlush()
        do {
            try await source.changeShare(target)
            // 侧车按共享隔离：必须换一个实例重新读取新共享的 index.json，
            // 不能沿用旧共享已经加载到内存的索引。
            thumbnailSidecarCache = source.thumbnailSidecar.map {
                SharedThumbnailCache(provider: $0)
            }
            presentation.navigation.changeShare(target)
            indexTask?.cancel()
            indexTask = nil
            indexGeneration &+= 1
            isIndexing = false
            entriesByPath.removeAll()
            currentEntries = []
            photoCalendar = PhotoCalendarIndex()
            photoCalendarJump = nil
            pendingScrollTarget = nil
            errorMessage = nil
            lastUpdated = nil
            searchText = ""
            searchHits = []
            pendingSearchDocument = nil
            resetMediaFilter()
            photoLibraryTargetPath = nil
            favoritesOnly = false
            reloadFavorites()
            imageCache.removeAllObjects()
            onPathChanged?("")
            onShareChanged?()
            Log.info(.app, "已切换共享 host=\(source.hostName) share=\(target)")
            await loadCurrent(force: true)
            return true
        } catch {
            // 切换失败时 SMB 会回到旧共享；恢复一个可用的侧车实例继续浏览。
            thumbnailSidecarCache = source.thumbnailSidecar.map {
                SharedThumbnailCache(provider: $0)
            }
            startThumbnailPrewarmIfNeeded()
            errorMessage = error.localizedDescription
            Log.error(.app, "切换共享失败 share=\(target) \(error.localizedDescription)")
            return false
        }
    }

    func updateShell(_ shell: LibraryShell) {
        guard presentation.shell != shell else { return }
        presentation.switchShell(to: shell)
        Log.info(
            .app,
            "媒体库外壳切换 shell=\(shell.rawValue) 目录=\(Log.shortPath(currentPath.isEmpty ? "/" : currentPath))"
        )
    }

    func loadCurrent(force: Bool = false) async {
        let requestedPath = currentPath
        loadGeneration += 1
        let generation = loadGeneration

        if let cached = entriesByPath[requestedPath] {
            await mergeSidecarAspects()
            guard generation == loadGeneration, requestedPath == currentPath else { return }
            currentEntries = cached
            rebuildPhotoCalendar()
            startThumbnailPrewarmIfNeeded()
            isLoading = false
            updateIndex(directoryPath: requestedPath, entries: cached)
            if !force { return }
        } else {
            currentEntries = []
            photoCalendar = PhotoCalendarIndex()
            isLoading = true
        }
        errorMessage = nil

        do {
            let entries = try await source.listDirectory(path: requestedPath)
            guard generation == loadGeneration, requestedPath == currentPath else { return }
            await mergeSidecarAspects()
            guard generation == loadGeneration, requestedPath == currentPath else { return }
            entriesByPath[requestedPath] = entries
            currentEntries = entries
            rebuildPhotoCalendar()
            startThumbnailPrewarmIfNeeded()
            isLoading = false
            lastUpdated = Date()
            updateIndex(directoryPath: requestedPath, entries: entries)
            onPathChanged?(requestedPath)
            Log.info(
                .app,
                "媒体库目录 \(requestedPath.isEmpty ? "/" : Log.shortPath(requestedPath)) "
                    + "条目=\(entries.count) 目录=\(entries.filter(\.isDirectory).count)"
            )
        } catch {
            guard generation == loadGeneration, requestedPath == currentPath else { return }
            isLoading = false
            if currentEntries.isEmpty {
                errorMessage = error.localizedDescription
            }
            Log.error(
                .app,
                "媒体库目录加载失败 \(Log.shortPath(requestedPath.isEmpty ? "/" : requestedPath)) "
                    + "\(error.localizedDescription)"
            )
        }
    }

    func refresh() async {
        // 下拉刷新/重试通常意味着网络已恢复；清掉上一轮的超时失败，
        // 让“无预览”的条目有机会重新生成。
        attemptedSearchShares.removeAll()
        await thumbnails.clearFailures()
        await folderCoverThumbnails.clearFailures()
        await loadCurrent(force: true)
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            startIndexingIfNeeded()
        }
    }

    /// 覆盖远端图片后更新本地列表与检索索引。
    func overwriteImage(path: String, data: Data, modified: Date?) async throws {
        let shareNamespace = source.cacheNamespace
        try await source.overwriteImage(path: path, data: data, modified: modified)
        guard shareNamespace == source.cacheNamespace else {
            Log.notice(.app, "覆盖写入完成但共享已切换，丢弃旧目录刷新 \(Log.shortPath(path))")
            return
        }
        loadGeneration += 1
        await reloadDirectoryIfNeeded(
            path: (path as NSString).deletingLastPathComponent,
            generation: loadGeneration,
            expectedNamespace: shareNamespace
        )
    }

    /// 同步完成、取消或中断后刷新目标目录缓存；当前就在目标目录时网格与日历会就地更新。
    func refreshDirectoryAfterPhotoSync(path: String) async {
        // 让仍在飞的目录加载失效，避免它用同步前的空列表覆盖刚上传的结果。
        loadGeneration += 1
        let generation = loadGeneration
        let expectedNamespace = source.cacheNamespace
        entriesByPath.removeValue(forKey: path)
        await reloadDirectoryIfNeeded(
            path: path,
            generation: generation,
            expectedNamespace: expectedNamespace
        )
    }

    private func reloadDirectoryIfNeeded(
        path: String,
        generation: Int,
        expectedNamespace: String
    ) async {
        guard generation == loadGeneration, expectedNamespace == source.cacheNamespace else { return }
        do {
            let entries = try await source.listDirectory(path: path)
            guard generation == loadGeneration,
                  expectedNamespace == source.cacheNamespace,
                  !isReleasingForDisconnect else { return }
            entriesByPath[path] = entries
            if path == currentPath {
                await mergeSidecarAspects()
                guard generation == loadGeneration, expectedNamespace == source.cacheNamespace else { return }
                currentEntries = entries
                rebuildPhotoCalendar()
                startThumbnailPrewarmIfNeeded()
            }
            updateIndex(directoryPath: path, entries: entries)
        } catch {
            guard generation == loadGeneration, expectedNamespace == source.cacheNamespace else { return }
            Log.error(
                .app,
                "刷新覆盖后的目录失败 \(Log.shortPath(path.isEmpty ? "/" : path)) \(error.localizedDescription)"
            )
        }
    }

    func enter(_ entry: MediaEntry) {
        guard entry.isDirectory else { return }
        presentation.navigation.enter(entry.name)
        prepareForPathChange()
    }

    func goBack() {
        guard presentation.navigation.goBack() else { return }
        prepareForPathChange()
    }

    func move(to path: String) {
        presentation.navigation.move(to: path)
        prepareForPathChange()
    }

    private func prepareForPathChange() {
        errorMessage = nil
        pendingScrollTarget = nil
        photoCalendarJump = nil
        favoritesOnly = false
        folderCoverPrefetchTask?.cancel()
        folderCoverPrefetchTask = nil
        if let cached = entriesByPath[currentPath] {
            currentEntries = cached
            rebuildPhotoCalendar()
            startThumbnailPrewarmIfNeeded()
            isLoading = false
        } else {
            currentEntries = []
            photoCalendar = PhotoCalendarIndex()
            isLoading = true
        }
    }

    func activate(_ entry: MediaEntry) {
        if entry.isDirectory {
            enter(entry)
        } else if entry.isDocument {
            // 文档由文档列表的 NavigationLink 打开，不能落入视频播放路径。
            Log.debug(.app, "忽略通过播放入口打开文档 \(Log.shortPath(entry.path))")
        } else if entry.isImage {
            requestImageGallery(startingAt: entry)
        } else if preparingPlaybackID == entry.id {
            // 起播准备中，忽略同一个条目的重复点按，避免重复打开 SMB 文件。
            Log.debug(.app, "起播准备中，忽略重复点按 \(Log.shortPath(entry.path))")
        } else if let onPlaybackRequested {
            onPlaybackRequested(entry)
        } else {
            play(entry)
        }
    }

    /// 从搜索结果打开图片相册；命中其他共享时先切到对应共享。
    @discardableResult
    func openImageGallery(for hit: LibrarySearchHit) async -> Bool {
        let hitShare = hit.share.isEmpty ? source.shareName : hit.share
        if hitShare != source.shareName {
            guard await switchShare(hitShare) else { return false }
        }
        let directory = hit.entry.directoryPath
        let entries: [MediaEntry]
        if let cached = entriesByPath[directory] {
            entries = cached
        } else {
            do {
                entries = try await source.listDirectory(path: directory)
                entriesByPath[directory] = entries
                updateIndex(directoryPath: directory, entries: entries)
            } catch {
                errorMessage = error.localizedDescription
                Log.error(
                    .app,
                    "打开图片搜索结果失败 \(Log.shortPath(hit.entry.path)) \(error.localizedDescription)"
                )
                return false
            }
        }

        let images = entries.filter { $0.kind == .image }
        guard !images.isEmpty else { return false }
        // 搜索索引是累积的，命中项可能已被删除或改名；此时不能退回到第一张图。
        guard let index = images.firstIndex(where: { $0.path == hit.entry.path }) else {
            errorMessage = "这张图片已不在目录中"
            Log.info(
                .app,
                "搜索图片已失效 \(Log.shortPath(hit.entry.path))"
            )
            return false
        }
        let session = ImageGallerySession(
            entries: images,
            initialIndex: index,
            source: source,
            title: displayTitle(for: hit.entry)
        )
        guard let onImageGalleryRequested else { return false }
        onImageGalleryRequested(session)
        return true
    }

    private func requestImageGallery(startingAt entry: MediaEntry) {
        let images = contentSections.gridItems.filter { $0.kind == .image }
        let entries = images.isEmpty ? [entry] : images
        let index = entries.firstIndex(where: { $0.path == entry.path }) ?? 0
        let session = ImageGallerySession(
            entries: entries,
            initialIndex: index,
            source: source,
            title: displayTitle(for: entry)
        )
        onImageGalleryRequested?(session)
    }

    func setScrollAnchor(_ entryID: String?) {
        presentation.navigation.setScrollAnchor(entryID, for: currentPath)
    }

    func scrollAnchor(for path: String) -> String? {
        presentation.navigation.scrollAnchor(for: path)
    }

    // MARK: - 检索

    func applySearch(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if favoritesOnly, !trimmed.isEmpty {
            favoritesOnly = false
        }
        searchText = text
        guard !trimmed.isEmpty else {
            searchHits = []
            return
        }
        searchHits = searchIndex.search(trimmed, preferredShare: source.shareName)
        startIndexingIfNeeded()
    }

    private var searchIndex = LibrarySearchIndex()

    private func updateIndex(
        directoryPath: String,
        entries: [MediaEntry],
        share: String? = nil
    ) {
        searchIndex.index(
            directoryPath: directoryPath,
            entries: entries,
            share: share ?? source.shareName
        )
        indexedDirectoryCount = searchIndex.indexedDirectoryCount
        indexedShareCount = searchIndex.indexedShareCount
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            searchHits = searchIndex.search(trimmed, preferredShare: source.shareName)
        }
    }

    /// 检索时在后台补全索引。先遍历当前共享，再按共享逐个补全其他共享。
    /// 只追加，不清空已有结果。
    private func startIndexingIfNeeded() {
        guard indexTask == nil else { return }
        indexGeneration &+= 1
        let generation = indexGeneration
        isIndexing = true
        indexTask = Task { [weak self] in
            await self?.indexSharesInBackground(generation: generation)
        }
    }

    private static let maxIndexedDirectoriesPerShare = 600

    private func indexSharesInBackground(generation: Int) async {
        defer {
            if generation == indexGeneration {
                isIndexing = false
                indexTask = nil
            }
        }
        if availableShares.isEmpty {
            await refreshShares()
        }
        let currentShare = source.shareName
        var shares = [currentShare]
        for share in availableShares
        where share.caseInsensitiveCompare(currentShare) != .orderedSame {
            shares.append(share)
        }

        for share in shares {
            guard !Task.isCancelled, generation == indexGeneration,
                  source.shareName == currentShare else { return }
            guard !attemptedSearchShares.contains(share) else { continue }

            let result: (completed: Bool, truncated: Bool)
            if share == source.shareName {
                result = await indexCurrentShare()
            } else {
                guard let indexSource = try? await source.makeSearchIndexSource(share: share) else {
                    Log.notice(.app, "搜索索引跳过共享 share=\(share) 缺少可复用凭据")
                    continue
                }
                result = await indexRemoteShare(share, source: indexSource)
                await indexSource.disconnect()
            }
            guard !Task.isCancelled, generation == indexGeneration,
                  source.shareName == currentShare else { return }

            if result.truncated {
                indexTruncated = true
            }
            if !Task.isCancelled {
                attemptedSearchShares.insert(share)
            }
            indexedDirectoryCount = searchIndex.indexedDirectoryCount
            indexedShareCount = searchIndex.indexedShareCount
            Log.info(
                .app,
                "共享索引完成 share=\(share) 目录=\(indexedDirectoryCount) "
                    + "共享数=\(indexedShareCount) 完成=\(result.completed) "
                    + "截断=\(result.truncated)"
            )
        }
        Log.info(
            .app,
            "媒体库索引结束 共享=\(indexedShareCount) 目录=\(indexedDirectoryCount) "
                + "条目=\(searchIndex.indexedEntryCount) 截断=\(indexTruncated)"
        )
    }

    /// 当前共享优先使用内存里的目录缓存，避免重复走 SMB。
    private func indexCurrentShare() async -> (completed: Bool, truncated: Bool) {
        let share = source.shareName
        var queue: [String] = [""]
        var visited: Set<String> = []
        var succeededDirectories = 0

        while !queue.isEmpty, !Task.isCancelled {
            let path = queue.removeFirst()
            guard visited.insert(path).inserted else { continue }
            guard visited.count <= Self.maxIndexedDirectoriesPerShare else {
                Log.notice(
                    .app,
                    "共享索引达到扫描上限 share=\(share) 目录数=\(visited.count)"
                )
                return (true, true)
            }

            let entries: [MediaEntry]
            if let cached = entriesByPath[path] {
                entries = cached
            } else {
                do {
                    entries = try await source.listDirectory(path: path)
                    // 用户可能在等待目录返回期间切换共享；旧队列不能写进新共享。
                    guard !Task.isCancelled, source.shareName == share else {
                        return (false, false)
                    }
                    entriesByPath[path] = entries
                } catch {
                    Log.error(
                        .app,
                        "索引目录失败 \(Log.shortPath(path.isEmpty ? "/" : path)) "
                            + error.localizedDescription
                    )
                    continue
                }
            }

            updateIndex(directoryPath: path, entries: entries, share: share)
            succeededDirectories += 1
            queue.append(contentsOf: entries.filter(\.isDirectory).map(\.path))
            await Task.yield()
        }
        return (!Task.isCancelled && succeededDirectories > 0, false)
    }

    /// 其他共享使用临时会话遍历；结束后由调用方断开，不影响当前浏览会话。
    private func indexRemoteShare(
        _ share: String,
        source indexSource: any LibrarySource
    ) async -> (completed: Bool, truncated: Bool) {
        var queue: [String] = [""]
        var visited: Set<String> = []
        var succeededDirectories = 0

        while !queue.isEmpty, !Task.isCancelled {
            let path = queue.removeFirst()
            guard visited.insert(path).inserted else { continue }
            guard visited.count <= Self.maxIndexedDirectoriesPerShare else {
                Log.notice(
                    .app,
                    "共享索引达到扫描上限 share=\(share) 目录数=\(visited.count)"
                )
                return (true, true)
            }

            do {
                let entries = try await indexSource.listDirectory(path: path)
                guard !Task.isCancelled else { return (false, false) }
                updateIndex(directoryPath: path, entries: entries, share: share)
                succeededDirectories += 1
                queue.append(contentsOf: entries.filter(\.isDirectory).map(\.path))
            } catch {
                Log.error(
                    .app,
                    "索引共享目录失败 share=\(share) "
                        + "\(Log.shortPath(path.isEmpty ? "/" : path)) "
                        + error.localizedDescription
                )
            }
            await Task.yield()
        }
        return (!Task.isCancelled && succeededDirectories > 0, false)
    }

    func reveal(_ hit: LibrarySearchHit) {
        let hitShare = hit.share.isEmpty ? source.shareName : hit.share
        if hitShare == source.shareName {
            revealInCurrentShare(hit)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard await switchShare(hitShare) else { return }
            self.revealInCurrentShare(hit)
        }
    }

    private func revealInCurrentShare(_ hit: LibrarySearchHit) {
        if hit.entry.kind == .video, mediaFilterIsApplicable, !showsVideos {
            // 搜索结果不受目录过滤影响；定位被隐藏的视频时自动恢复该类型。
            showsVideos = true
        }
        let directory = hit.entry.directoryPath
        presentation.navigation.move(to: directory)
        presentation.navigation.setScrollAnchor(hit.entry.id, for: directory)
        prepareForPathChange()
        searchText = ""
        searchHits = []
    }

    /// 搜索结果打开前的共享准备；文档由稳定的页面级 navigationDestination 承接，
    /// 因此切换共享时搜索页可以正常退出。
    func prepareSearchHit(_ hit: LibrarySearchHit) async -> Bool {
        let hitShare = hit.share.isEmpty ? source.shareName : hit.share
        guard hitShare != source.shareName else { return true }
        return await switchShare(hitShare)
    }

    /// 文档结果可能在另一个共享；先切换共享，再由页面级 destination 打开阅读器。
    @discardableResult
    func openDocumentFromSearch(_ hit: LibrarySearchHit) async -> Bool {
        guard await prepareSearchHit(hit) else { return false }
        pendingSearchDocument = hit.entry
        Log.info(
            .app,
            "打开搜索文档 share=\(hit.share) \(Log.shortPath(hit.entry.path))"
        )
        return true
    }

    func consumePendingSearchDocument() {
        pendingSearchDocument = nil
    }

    // MARK: - 缩略图

    /// 只读内存里已经加载过的缩略图，供播放页/相册占位使用；绝不触发新的读取。
    func cachedThumbnail(for entry: MediaEntry) -> UIImage? {
        guard entry.kind == .video || entry.kind == .image else { return nil }
        return imageCache.object(forKey: thumbnailCacheKey(for: entry))
    }

    private func thumbnailCacheKey(for entry: MediaEntry) -> NSString {
        ThumbnailCacheKey.make(
            path: entry.path,
            size: entry.size,
            modified: entry.modified,
            namespace: thumbnailNamespace
        ) as NSString
    }

    /// 图片宽高比；未知时返回 nil，由单元格缩略图加载后回填。
    func aspectRatio(for entry: MediaEntry) -> CGFloat? {
        guard entry.kind == .image else { return nil }
        return aspectRatios[aspectKey(for: entry)]
    }

    func rememberAspectRatio(_ ratio: CGFloat, for entry: MediaEntry) {
        guard entry.kind == .image, ratio.isFinite, ratio > 0 else { return }
        let clamped = min(2.5, max(0.4, ratio))
        let key = aspectKey(for: entry)
        if let existing = aspectRatios[key], abs(existing - clamped) < 0.01 {
            return
        }
        aspectRatios[key] = clamped
        aspectRatiosDirty = true
        aspectPersistTask?.cancel()
        aspectPersistTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.persistAspectRatiosIfNeeded()
        }
    }

    private func aspectKey(for entry: MediaEntry) -> String {
        aspectKey(path: entry.path)
    }

    private func aspectKey(path: String) -> String {
        // 缩略图版本变化时旧的宽高比可能来自半截图，必须一起失效。
        "\(source.cacheNamespace)|a3|\(path)"
    }

    /// 侧车索引已预热过的照片可以直接拿到宽高比，首屏不再按 2:3 占位后再改。
    private func mergeSidecarAspects() async {
        guard let sidecar = thumbnailSidecarCache else { return }
        let aspects = await sidecar.aspectRatios()
        guard !aspects.isEmpty else { return }
        Log.debug(.thumbnail, "侧车宽高比合并 数量=\(aspects.count)")
        for (path, ratio) in aspects {
            let key = aspectKey(path: path)
            if aspectRatios[key] == nil {
                aspectRatios[key] = min(2.5, max(0.4, ratio))
            }
        }
    }

    func persistAspectRatiosIfNeeded() {
        guard aspectRatiosDirty else { return }
        aspectRatiosDirty = false
        guard let data = try? JSONEncoder().encode(aspectRatios) else { return }
        try? data.write(to: Self.aspectCacheURL, options: .atomic)
    }

    private static var folderCoverSelectionsURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FolderCoverSelections.json")
    }

    private static func loadFolderCoverSelections() -> [String: FolderCoverSelection] {
        guard let data = try? Data(contentsOf: folderCoverSelectionsURL),
              let decoded = try? JSONDecoder().decode(
                [String: FolderCoverSelection].self,
                from: data
              ) else {
            return [:]
        }
        return decoded
    }

    private func persistFolderCoverSelectionsIfNeeded() {
        guard let data = try? JSONEncoder().encode(folderCoverSelections) else { return }
        try? data.write(to: Self.folderCoverSelectionsURL, options: .atomic)
    }

    private static var aspectCacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ThumbnailAspects.json")
    }

    private static func loadAspectRatios() -> [String: CGFloat] {
        guard let data = try? Data(contentsOf: aspectCacheURL),
              let decoded = try? JSONDecoder().decode([String: CGFloat].self, from: data) else {
            return [:]
        }
        return decoded
    }

    /// 已知失败条目不需要再等 400ms 重试；刷新/重连会清空失败集合。
    func isKnownThumbnailFailure(for entry: MediaEntry) async -> Bool {
        guard entry.kind == .video || entry.kind == .image else { return false }
        return await thumbnails.isKnownFailure(
            path: entry.path,
            size: entry.size,
            modified: entry.modified,
            namespace: thumbnailNamespace
        )
    }

    func thumbnail(
        for entry: MediaEntry,
        ensureSidecar: Bool = false,
        cacheInMemory: Bool = true,
        persistLocalCache: Bool = true
    ) async -> UIImage? {
        guard entry.kind == .video || entry.kind == .image else { return nil }
        let generation = loadGeneration
        let namespace = thumbnailNamespace
        let key = thumbnailCacheKey(for: entry)
        if let cached = imageCache.object(forKey: key) {
            if ensureSidecar, let sidecar = thumbnailSidecarCache {
                await storeSidecarIfNeeded(image: cached, entry: entry, sidecar: sidecar)
                guard generation == loadGeneration, namespace == thumbnailNamespace else { return nil }
            }
            return cached
        }
        let contentKind: ThumbnailContentKind
        if entry.isLivePhoto {
            contentKind = .livePhoto
        } else if entry.isImage {
            contentKind = .image
        } else {
            contentKind = .video
        }
        let outcome = await withTaskCancellationHandler {
            await thumbnails.thumbnail(
                path: entry.path,
                size: entry.size,
                modified: entry.modified,
                namespace: namespace,
                contentKind: contentKind,
                sidecar: thumbnailSidecarCache,
                provider: source,
                persistLocalCache: persistLocalCache
            )
        } onCancel: {
            // 单元格快速滑出屏幕时，别让这次 SMB 读取继续占用缩略图并发槽。
            Task {
                await thumbnails.cancel(
                    path: entry.path,
                    size: entry.size,
                    modified: entry.modified,
                    namespace: namespace
                )
            }
        }
        guard let outcome else {
            return nil
        }
        guard generation == loadGeneration,
              namespace == thumbnailNamespace,
              !isReleasingForDisconnect else { return nil }
        // 图片头解析与 JPEG/HEIC 预解码放到后台，避免滚动时多个封面在主线程解码造成卡顿。
        let data = outcome.data
        let decoded = await Task.detached(priority: .userInitiated) {
            DecodedThumbnail(data: data)
        }.value
        guard generation == loadGeneration,
              namespace == thumbnailNamespace,
              !isReleasingForDisconnect,
              let image = decoded.image else { return nil }
        if cacheInMemory {
            imageCache.setObject(image, forKey: key, cost: Self.decodedImageCost(image, fallback: outcome.data.count))
        }
        if ensureSidecar, let sidecar = thumbnailSidecarCache {
            // 本地磁盘缓存命中时 ThumbnailService 不会再写侧车；这里补一次。
            await storeSidecarIfNeeded(image: image, entry: entry, sidecar: sidecar)
            guard generation == loadGeneration, namespace == thumbnailNamespace else { return nil }
        }
        return image
    }

    /// NSCache 的 cost 必须按解码后的像素内存计算，不能按压缩数据大小：
    /// 512px 缩略图压缩后只有几十 KB，但 RGBA 解码后约 0.5–1MB。
    /// 按压缩大小计费会让缓存实际占用远超 64MB，iPhone 批量预热时容易被 jetsam。
    private static func decodedImageCost(_ image: UIImage, fallback: Int) -> Int {
        if let cgImage = image.cgImage, cgImage.bytesPerRow > 0, cgImage.height > 0 {
            return max(fallback, cgImage.bytesPerRow * cgImage.height)
        }
        return max(1, fallback)
    }

    // MARK: - 目录封面

    /// 进入目录后提前生成可见子目录的封面，第二次进入时首屏直接命中缓存。
    private func scheduleFolderCoverPrefetch() {
        folderCoverPrefetchTask?.cancel()
        guard !inBackgroundForPrewarm else {
            folderCoverPrefetchTask = nil
            return
        }
        let directories = Array(currentEntries.filter(\.isDirectory).prefix(12))
        guard !directories.isEmpty else {
            folderCoverPrefetchTask = nil
            return
        }
        let generation = loadGeneration
        let namespace = source.cacheNamespace
        folderCoverPrefetchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self,
                  generation == self.loadGeneration,
                  namespace == self.source.cacheNamespace,
                  !self.inBackgroundForPrewarm else { return }
            for directory in directories {
                if Task.isCancelled { return }
                guard generation == self.loadGeneration,
                      namespace == self.source.cacheNamespace,
                      !self.inBackgroundForPrewarm else { return }
                // 滚动时让路，停止后继续，避免目录封面和可见视频抢带宽。
                while self.gridIsScrolling, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                if Task.isCancelled { return }
                _ = await self.folderCover(for: directory)
            }
        }
    }

    /// 目录封面：取内部视频的中间帧。无视频或全部失败时返回 nil，由界面回退文件夹图标。
    func folderCover(for entry: MediaEntry) async -> UIImage? {
        guard entry.isDirectory else { return nil }
        let generation = loadGeneration
        let sourceNamespace = source.cacheNamespace
        let folderPath = entry.path
        // 跨启动快速路径：上次选中的内部视频已持久化，直接计算缓存键读本地封面，
        // 完全不枚举 SMB 目录；只有缓存文件被淘汰时才重新解析候选。
        if let selection = folderCoverSelections[folderPath], selection.isFresh {
            let selected = selection.mediaEntry
            let key = folderCoverCacheKey(folderPath: folderPath, video: selected)
            if let cached = imageCache.object(forKey: key) {
                return cached
            }
            let namespace = folderCoverNamespace(folderPath: folderPath)
            if let data = await folderCoverThumbnails.cachedData(
                path: selected.path,
                size: selected.size,
                modified: selected.modified,
                namespace: namespace
            ) {
                guard generation == loadGeneration, sourceNamespace == source.cacheNamespace else { return nil }
                let decoded = await Task.detached(priority: .utility) {
                    DecodedThumbnail(data: data)
                }.value
                guard !Task.isCancelled, generation == loadGeneration,
                      sourceNamespace == source.cacheNamespace else { return nil }
                if let image = decoded.image {
                    imageCache.setObject(image, forKey: key, cost: Self.decodedImageCost(image, fallback: data.count))
                    Log.debug(
                        .thumbnail,
                        "目录封面缓存命中（免枚举） \(Log.shortPath(folderPath))"
                    )
                    return image
                }
            }
        }
        if let running = folderCoverTasks[folderPath] {
            return await withTaskCancellationHandler {
                await running.value
            } onCancel: {
                running.cancel()
            }
        }

        let task = Task<UIImage?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            // 先让可见视频封面和首屏布局稳定，再读目录内部视频。
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return nil }
            return await self.generateFolderCover(for: entry)
        }
        let token = UUID()
        folderCoverTasks[folderPath] = task
        folderCoverTaskTokens[folderPath] = token
        let image = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if folderCoverTaskTokens[folderPath] == token {
            folderCoverTasks[folderPath] = nil
            folderCoverTaskTokens[folderPath] = nil
        }
        guard generation == loadGeneration, sourceNamespace == source.cacheNamespace else { return nil }
        return image
    }

    private func generateFolderCover(for entry: MediaEntry) async -> UIImage? {
        let folderPath = entry.path
        let generation = loadGeneration
        let sourceNamespace = source.cacheNamespace
        let candidates = await folderCoverCandidates(for: folderPath)
        guard !Task.isCancelled, generation == loadGeneration,
              sourceNamespace == source.cacheNamespace else { return nil }
        guard !candidates.isEmpty else {
            Log.debug(.thumbnail, "目录封面跳过：没有内部视频 \(Log.shortPath(folderPath))")
            return nil
        }

        let namespace = folderCoverNamespace(folderPath: folderPath)
        let service = folderCoverThumbnails
        for candidate in candidates {
            if Task.isCancelled { return nil }
            let key = folderCoverCacheKey(folderPath: folderPath, video: candidate)
            if let cached = imageCache.object(forKey: key) {
                return cached
            }

            let outcome = await withTaskCancellationHandler {
                await service.thumbnail(
                    path: candidate.path,
                    size: candidate.size,
                    modified: candidate.modified,
                    namespace: namespace,
                    contentKind: .video,
                    sidecar: nil,
                    positionFraction: 0.5,
                    provider: source
                )
            } onCancel: {
                Task {
                    await service.cancel(
                        path: candidate.path,
                        size: candidate.size,
                        modified: candidate.modified,
                        namespace: namespace
                    )
                }
            }
            guard !Task.isCancelled, generation == loadGeneration,
                  sourceNamespace == source.cacheNamespace else { return nil }
            guard let outcome else { continue }

            let decoded = await Task.detached(priority: .utility) {
                DecodedThumbnail(data: outcome.data)
            }.value
            guard !Task.isCancelled, generation == loadGeneration,
                  sourceNamespace == source.cacheNamespace,
                  let image = decoded.image else { continue }
            imageCache.setObject(image, forKey: key, cost: Self.decodedImageCost(image, fallback: outcome.data.count))
            Log.debug(
                .thumbnail,
                outcome.fromCache
                    ? "目录封面缓存命中 \(Log.shortPath(folderPath))"
                    : "目录封面生成 \(Log.shortPath(folderPath)) <- \(Log.shortPath(candidate.path))"
            )
            return image
        }
        return nil
    }

    /// 直接子视频优先；没有时最多向下两层、扫描 4 个子目录，每个目录最多 3 个候选。
    /// 候选缓存 30 秒，过期后重新枚举以发现内部视频变化。
    private func folderCoverCandidates(for folderPath: String) async -> [MediaEntry] {
        let generation = loadGeneration
        let namespace = source.cacheNamespace
        if let cached = folderCoverCandidatesByPath[folderPath],
           let resolvedAt = folderCoverCandidateTimestamps[folderPath],
           Date().timeIntervalSince(resolvedAt) < 30 {
            return cached
        }
        let entries = await folderCoverEntries(for: folderPath)
        guard generation == loadGeneration, namespace == source.cacheNamespace else { return [] }
        var candidates = sortedVideos(in: entries)

        if candidates.isEmpty {
            let subdirectories = entries
                .filter(\.isDirectory)
                .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                .prefix(4)
            for subdirectory in subdirectories {
                if Task.isCancelled { return [] }
                let subEntries = await folderCoverEntries(for: subdirectory.path)
                guard generation == loadGeneration, namespace == source.cacheNamespace else { return [] }
                if let first = sortedVideos(in: subEntries).first {
                    candidates.append(first)
                }
                if candidates.count >= 3 { break }
            }
        }

        let limited = Array(candidates.prefix(3))
        guard generation == loadGeneration, namespace == source.cacheNamespace else { return [] }
        folderCoverCandidatesByPath[folderPath] = limited
        folderCoverCandidateTimestamps[folderPath] = Date()
        rememberFolderCoverSelection(folderPath: folderPath, video: limited.first)
        return limited
    }

    private func rememberFolderCoverSelection(folderPath: String, video: MediaEntry?) {
        if let video {
            folderCoverSelections[folderPath] = FolderCoverSelection(video: video)
        } else {
            folderCoverSelections[folderPath] = nil
        }
        folderCoverSelectionPersistTask?.cancel()
        folderCoverSelectionPersistTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.persistFolderCoverSelectionsIfNeeded()
        }
    }

    /// 候选顺序必须跨启动稳定，否则同一目录每次可能选中不同视频，
    /// 缓存键随之变化，看起来就像“每次都在现生成”。
    private func sortedVideos(in entries: [MediaEntry]) -> [MediaEntry] {
        entries
            .filter { $0.kind == .video }
            .sorted { lhs, rhs in
                if MediaOrdering.areInIncreasingOrder(lhs, rhs) { return true }
                if MediaOrdering.areInIncreasingOrder(rhs, lhs) { return false }
                return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
            }
    }

    private func folderCoverEntries(for path: String) async -> [MediaEntry] {
        if let cached = folderCoverDirectoryCache[path],
           let resolvedAt = folderCoverDirectoryTimestamps[path],
           Date().timeIntervalSince(resolvedAt) < 30 {
            return cached
        }
        // 已浏览过的目录优先复用主列表；它会在目录重新加载时更新。
        if let cached = entriesByPath[path] {
            folderCoverDirectoryCache[path] = cached
            folderCoverDirectoryTimestamps[path] = Date()
            return cached
        }
        let generation = loadGeneration
        let namespace = source.cacheNamespace
        do {
            Log.debug(.thumbnail, "目录封面枚举 \(Log.shortPath(path))")
            let entries = try await source.listDirectory(path: path)
            guard generation == loadGeneration, namespace == source.cacheNamespace else { return [] }
            folderCoverDirectoryCache[path] = entries
            folderCoverDirectoryTimestamps[path] = Date()
            return entries
        } catch {
            Log.debug(
                .thumbnail,
                "目录封面枚举失败 \(Log.shortPath(path)) \(error.localizedDescription)"
            )
            guard generation == loadGeneration, namespace == source.cacheNamespace else { return [] }
            folderCoverDirectoryCache[path] = []
            folderCoverDirectoryTimestamps[path] = Date()
            return []
        }
    }

    func folderCoverCacheKey(folderPath: String, video: MediaEntry) -> NSString {
        ThumbnailCacheKey.make(
            path: video.path,
            size: video.size,
            modified: video.modified,
            namespace: folderCoverNamespace(folderPath: folderPath)
        ) as NSString
    }

    private func folderCoverNamespace(folderPath: String) -> String {
        "\(thumbnailNamespace)|foldercover1|\(folderPath)"
    }

    /// 空闲时预取即将进入视口的封面：网络生成和 PNG 解码都在后台完成，
    /// 真正滚到该条目时直接命中内存缓存。
    func prefetchThumbnails(for entries: [MediaEntry], limit: Int = 8) {
        guard !entries.isEmpty else { return }
        // 全局限流：预取只能占少量后台任务，不能淹没可见单元格或主线程。
        let available = max(0, 12 - prefetchTasks.count)
        guard available > 0 else { return }
        var scheduled = 0
        for entry in entries {
            guard scheduled < min(limit, available) else { break }
            guard entry.kind == .image || entry.kind == .video else { continue }
            if imageCache.object(forKey: thumbnailCacheKey(for: entry)) != nil {
                continue
            }
            if prefetchingIDs.contains(entry.id) { continue }

            prefetchingIDs.insert(entry.id)
            scheduled += 1
            let generation = loadGeneration
            let namespace = thumbnailNamespace
            let task = Task { [weak self] in
                // 先让可见单元格进入缩略图并发队列，再启动预取。
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self,
                      generation == self.loadGeneration,
                      namespace == self.thumbnailNamespace,
                      !self.inBackgroundForPrewarm else {
                    self?.prefetchingIDs.remove(entry.id)
                    self?.prefetchTasks[entry.id] = nil
                    return
                }
                _ = await self.thumbnail(for: entry)
                self.prefetchingIDs.remove(entry.id)
                self.prefetchTasks[entry.id] = nil
            }
            prefetchTasks[entry.id] = task
        }
        if scheduled > 0 {
            Log.debug(
                .thumbnail,
                "缩略图预取 新增=\(scheduled) 队列=\(prefetchTasks.count)"
            )
        }
    }

    func cancelThumbnailPrefetches() {
        guard !prefetchTasks.isEmpty else { return }
        let count = prefetchTasks.count
        for task in prefetchTasks.values {
            task.cancel()
        }
        prefetchTasks.removeAll()
        prefetchingIDs.removeAll()
        Log.debug(.thumbnail, "缩略图预取 已取消 数量=\(count)")
    }

    private func storeSidecarIfNeeded(
        image: UIImage,
        entry: MediaEntry,
        sidecar: SharedThumbnailCache
    ) async {
        let generation = loadGeneration
        let namespace = thumbnailNamespace
        let exists = await sidecar.hasThumbnail(
            path: entry.path,
            size: entry.size,
            modified: entry.modified
        )
        guard generation == loadGeneration, namespace == thumbnailNamespace else { return }
        if exists { return }
        let width = Int(image.size.width * image.scale)
        let height = Int(image.size.height * image.scale)
        guard width > 0, height > 0 else { return }
        // 本地缓存回填侧车时也要在后台做 JPEG 编码，避免预热拖慢主线程。
        let encoded = await Task.detached(priority: .utility) {
            SidecarJPEG(image: image)
        }.value
        guard generation == loadGeneration,
              namespace == thumbnailNamespace,
              !isReleasingForDisconnect,
              let data = encoded.data else { return }
        await sidecar.store(
            thumbnailData: data,
            width: width,
            height: height,
            path: entry.path,
            size: entry.size,
            modified: entry.modified
        )
    }

    // MARK: - 全量预热

    func setGridScrolling(_ scrolling: Bool) {
        gridIsScrolling = scrolling
        prewarmController?.setScrolling(scrolling)
    }

    func noteVisibleGridEntry(_ id: String) {
        prewarmController?.prioritize([id])
    }

    func pauseThumbnailPrewarm() {
        prewarmController?.pause()
    }

    func resumeThumbnailPrewarm() {
        prewarmController?.resume()
    }

    /// 全屏相册/播放等独占浏览态：暂停预热，关闭后只恢复本态打开前正在运行的任务，
    /// 不覆盖用户手动点下的“暂停”。
    func suspendThumbnailPrewarmForOverlay() {
        guard !prewarmSuspended else { return }
        prewarmSuspended = true
        prewarmWasPausedBeforeSuspend = prewarmController?.isPaused ?? false
        prewarmController?.pause()
    }

    func resumeThumbnailPrewarmAfterOverlay() {
        guard prewarmSuspended else { return }
        prewarmSuspended = false
        if !prewarmWasPausedBeforeSuspend {
            prewarmController?.resume()
        }
        prewarmWasPausedBeforeSuspend = false
        if prewarmDeferred {
            prewarmDeferred = false
            startThumbnailPrewarmIfNeeded()
        }
    }

    /// 侧车索引路径的直接父目录；根目录返回空串。
    private static func sidecarParentPath(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    func cancelThumbnailPrewarm() {
        prewarmTask?.cancel()
        prewarmTask = nil
        prewarmDeferred = false
        prewarmController?.cancel()
        prewarmController = nil
        folderCoverPrefetchTask?.cancel()
        folderCoverPrefetchTask = nil
    }

    func startThumbnailPrewarmIfNeeded() {
        guard !prewarmSuspended, !inBackgroundForPrewarm, !isReleasingForDisconnect else {
            prewarmDeferred = true
            return
        }
        scheduleFolderCoverPrefetch()
        guard let sidecar = thumbnailSidecarCache else {
            Log.debug(.thumbnail, "缩略图预热跳过：数据源没有共享侧车")
            return
        }
        prewarmTask?.cancel()
        let generation = loadGeneration
        let namespace = source.cacheNamespace
        let directoryPath = currentPath
        prewarmTask = Task { [weak self] in
            // 先让首屏可见封面抢到 SMB，再开始全量队列。
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            guard generation == self.loadGeneration,
                  namespace == self.source.cacheNamespace,
                  self.currentPath == directoryPath,
                  !self.isReleasingForDisconnect else { return }
            guard !self.prewarmSuspended, !self.inBackgroundForPrewarm else {
                self.prewarmDeferred = true
                return
            }
            let available = await sidecar.isAvailable
            let writable = await sidecar.isWritable
            guard generation == self.loadGeneration,
                  namespace == self.source.cacheNamespace,
                  self.currentPath == directoryPath,
                  !self.prewarmSuspended,
                  !self.inBackgroundForPrewarm else {
                return
            }
            guard available, writable else {
                Log.debug(
                    .thumbnail,
                    "缩略图预热跳过：available=\(available) writable=\(writable)"
                )
                return
            }

            let entries = self.currentEntries.filter {
                $0.kind == .image || $0.kind == .video
            }

            // 只清理当前目录第一层的失效条目，不碰子目录里仍可能有效的封面。
            // 旧实现按路径前缀删，进入根目录时会把所有子目录的侧车索引一起清掉。
            // 即使当前目录没有图片/视频，也要清理，才能修复历史版本串共享留下的索引。
            let known = await sidecar.entries()
            guard generation == self.loadGeneration,
                  namespace == self.source.cacheNamespace,
                  self.currentPath == directoryPath,
                  !self.inBackgroundForPrewarm else { return }
            let currentPaths = Set(entries.map(\.path))
            let stalePaths = known.keys
                .filter {
                    Self.sidecarParentPath(of: $0) == directoryPath
                        && !currentPaths.contains($0)
                }
                .sorted()
            if !stalePaths.isEmpty {
                Log.debug(
                    .thumbnail,
                    "侧车清理失效条目 数量=\(stalePaths.count) "
                        + "目录=\(Log.shortPath(directoryPath))"
                )
                await sidecar.remove(paths: stalePaths)
                guard generation == self.loadGeneration,
                      namespace == self.source.cacheNamespace,
                      self.currentPath == directoryPath,
                      !self.inBackgroundForPrewarm else { return }
            }

            guard !entries.isEmpty else { return }

            var missing: [MediaEntry] = []
            missing.reserveCapacity(entries.count)
            for entry in entries {
                let exists = await sidecar.hasThumbnail(
                    path: entry.path,
                    size: entry.size,
                    modified: entry.modified
                )
                if !exists {
                    missing.append(entry)
                }
            }

            guard !Task.isCancelled,
                  generation == self.loadGeneration,
                  namespace == self.source.cacheNamespace,
                  self.currentPath == directoryPath,
                  !self.inBackgroundForPrewarm else {
                return
            }
            guard !missing.isEmpty else {
                Log.debug(.thumbnail, "缩略图预热跳过：当前目录没有缺失封面")
                self.prewarmController?.cancel()
                self.prewarmController = nil
                self.prewarmTask = nil
                return
            }
            Log.info(
                .thumbnail,
                "缩略图预热启动 缺失=\(missing.count) 目录=\(Log.shortPath(directoryPath))"
            )

            self.prewarmController?.cancel()
            let testDelay = ProcessInfo.processInfo.arguments
                .firstIndex(of: "-prewarmTestDelayMs")
                .flatMap { index -> Int? in
                    let next = ProcessInfo.processInfo.arguments.index(after: index)
                    guard next < ProcessInfo.processInfo.arguments.endIndex else { return nil }
                    return Int(ProcessInfo.processInfo.arguments[next])
                } ?? 0
            let controller = ThumbnailPrewarmController(
                entries: missing,
                onFlush: { await sidecar.flush() }
            ) { [weak self] entry in
                guard let self else { return false }
                if testDelay > 0 {
                    try? await Task.sleep(for: .milliseconds(testDelay))
                }
                return await self.thumbnail(
                    for: entry,
                    ensureSidecar: true,
                    // 全量预热只负责写磁盘/共享侧车；不要把 3000 张解码图留在前台内存缓存里。
                    cacheInMemory: false,
                    // 预热也不能填满 64MB 本地缓存把首屏可见封面挤出去，
                    // 否则下次进入同一目录仍会大面积 miss。
                    persistLocalCache: false
                ) != nil
            }
            self.prewarmController = controller
            controller.start()
            ThumbnailPrewarmBackground.schedule()
        }
    }

    private struct SidecarJPEG: @unchecked Sendable {
        let data: Data?

        init(image: UIImage) {
            data = image.jpegData(compressionQuality: 0.8)
        }
    }

    private struct DecodedThumbnail: @unchecked Sendable {
        let image: UIImage?

        init(data: Data) {
            guard let image = UIImage(data: data) else {
                self.image = nil
                return
            }
            // PNG 调用 preparingForDisplay() 时 ImageIO 会误报
            // “Error -17102 decompressing image -- possibly corrupt”（Apple 已知日志噪音），
            // 但 PNG 缩略图本身很小，直接懒解码即可；JPEG/HEIC 仍预解码避免滚动卡顿。
            if Self.isPNG(data) {
                self.image = image
            } else {
                self.image = image.preparingForDisplay() ?? image
            }
        }

        private static func isPNG(_ data: Data) -> Bool {
            guard data.count >= 8 else { return false }
            return data.prefix(8).elementsEqual([
                0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            ])
        }
    }

    // MARK: - 播放

    /// 视图层决定内联还是全屏；未设置时回落到全屏自检播放。
    var onPlaybackRequested: ((MediaEntry) -> Void)?
    /// 图片点击进入相册；由 LibraryView 绑定全屏覆盖层。
    var onImageGalleryRequested: ((ImageGallerySession) -> Void)?

    /// 为媒体库内联播放创建引擎，并完成字幕轨发现与默认轨加载。
    func preparePlayback(_ entry: MediaEntry, startAt: Double? = nil) async -> PreparedPlayback? {
        guard entry.kind == .video else {
            Log.debug(.app, "拒绝为非视频条目准备播放 \(Log.shortPath(entry.path))")
            return nil
        }
        preparationGeneration += 1
        let generation = preparationGeneration
        preparingPlaybackID = entry.id
        defer {
            // 连续切换条目时，先结束的旧请求不能清掉新条目的加载态。
            if generation == preparationGeneration {
                preparingPlaybackID = nil
            }
        }
        let cancellation = PlaybackPreparationCancellation()
        let prepared = await withTaskCancellationHandler {
            await preparePlaybackOperation(
                entry,
                startAt: startAt,
                cancellation: cancellation
            )
        } onCancel: {
            cancellation.cancel()
        }
        if prepared == nil {
            cancellation.cancel()
        }
        return prepared
    }

    private func preparePlaybackOperation(
        _ entry: MediaEntry,
        startAt: Double?,
        cancellation: PlaybackPreparationCancellation
    ) async -> PreparedPlayback? {
        do {
            let source = self.source
            let path = entry.path
            let began = ProcessInfo.processInfo.systemUptime
            let baseSource = try await source.openByteSource(path: path)
            cancellation.register {
                (baseSource as? ReadCancelling)?.cancelReads()
                Task(priority: .userInitiated) {
                    await baseSource.close()
                }
            }
            try cancellation.checkCancellation()
            let byteSource: any ByteSource
            if let cache = ContainerHeaderCache.shared {
                let cached = CachedByteSource(
                    base: baseSource,
                    cache: cache,
                    namespace: source.cacheNamespace,
                    path: entry.path,
                    size: entry.size,
                    modified: entry.modified
                )
                await cached.prepare()
                byteSource = cached
            } else {
                byteSource = baseSource
            }
            cancellation.register {
                (byteSource as? ReadCancelling)?.cancelReads()
                Task(priority: .userInitiated) {
                    await byteSource.close()
                }
            }
            try cancellation.checkCancellation()
            let sourceOpenMilliseconds = Int(
                (ProcessInfo.processInfo.systemUptime - began) * 1000
            )
            // FFmpeg 的自定义 AVIO 读回调会同步等待 SMB 网络读取（每次预读 4MB），
            // 而等待期间它还要把真正的读操作投递到 Swift 并发池。这里必须用独立线程：
            // 如果占着并发池线程等信号量，读任务可能抢不到线程，大文件时容易卡住。
            let probeBegan = ProcessInfo.processInfo.systemUptime
            let opened = try await Self.openReader(
                byteSource: byteSource,
                path: path,
                fastProbe: true,
                cancellation: cancellation
            )
            do {
                try cancellation.checkCancellation()
            } catch {
                opened.reader.close()
                throw error
            }
            cancellation.register {
                opened.reader.close()
            }
            let probeMilliseconds = Int(
                (ProcessInfo.processInfo.systemUptime - probeBegan) * 1000
            )
            let openMilliseconds = Int(
                (ProcessInfo.processInfo.systemUptime - began) * 1000
            )
            Log.info(
                .app,
                "播放容器就绪 \(Log.shortPath(entry.path)) 打开探测耗时=\(openMilliseconds)ms "
                    + "SMB打开=\(sourceOpenMilliseconds)ms 探测=\(probeMilliseconds)ms "
                    + "流=\(opened.streams.count)"
            )
            guard !Task.isCancelled else { return nil }

            let embedded = SubtitleDiscovery.embedded(
                opened.streams
                    .filter { $0.kind == .subtitle }
                    .map {
                        SubtitleDiscovery.EmbeddedSource(
                            streamIndex: $0.index,
                            codec: $0.codec,
                            languageTag: $0.language,
                            title: $0.title
                        )
                    }
            )
            let subtitleBegan = ProcessInfo.processInfo.systemUptime
            // 外挂字幕扫描移到起播之后：内封轨先可用，播放不等目录枚举。
            let externalTracksTask = Task { [weak self] in
                await self?.discoverExternalSubtitles(for: entry) ?? []
            }
            cancellation.register {
                externalTracksTask.cancel()
            }
            let discovered = embedded
            let tracks = discovered.filter { $0.format != .bitmap }
            if tracks.count != discovered.count {
                Log.info(
                    .subtitle,
                    "忽略位图字幕 \(discovered.count - tracks.count) 条（暂不支持）"
                )
            }

            let loader = SubtitleLoader(source: source, entry: entry)
            let candidates = tracks
                .filter { !$0.isForced }
                .sorted { SubtitleDiscovery.order($0.language) < SubtitleDiscovery.order($1.language) }
            Log.info(
                .subtitle,
                "播放字幕发现 文件=\(Log.shortPath(entry.path)) 轨道=\(tracks.count) "
                    + "首选=\(candidates.first?.title ?? "无")（异步加载）"
            )

            let subtitleMilliseconds = Int(
                (ProcessInfo.processInfo.systemUptime - subtitleBegan) * 1000
            )
            // 引擎仍在主线程创建，保持 AVAudioEngine/渲染器的原有线程语义。
            let engineBegan = ProcessInfo.processInfo.systemUptime
            let engine = try cancellation.makeEngine(reader: opened.reader)
            let openSeconds = Double(
                opened.reader.openInputMilliseconds + opened.reader.streamInfoMilliseconds
            ) / 1000
            // 容器头命中或只读了很小一段时，openBytes/耗时不能代表链路速度；
            // 这时保持“未知”，让引擎用快速档，避免热打开被误判成慢链路。
            let measuredThroughput: Double
            if opened.reader.headerCacheHitRatio > 0.5
                || opened.reader.openBytesRead < 512 * 1024
                || openSeconds <= 0 {
                measuredThroughput = 0
            } else {
                measuredThroughput = Double(opened.reader.openBytesRead) / openSeconds
            }
            if measuredThroughput > 0 {
                engine.setStartupThroughput(bytesPerSecond: measuredThroughput)
            }
            var resumeLocated = true
            if let startAt, startAt > 0 {
                resumeLocated = await engine.prepareSeek(to: startAt)
                try cancellation.checkCancellation()
                Log.info(
                    .app,
                    "续播定位 \(resumeLocated ? "成功" : "失败") "
                        + "目标=\(String(format: "%.1f", startAt))s "
                        + "文件=\(Log.shortPath(entry.path))"
                )
            }
            let engineMilliseconds = Int(
                (ProcessInfo.processInfo.systemUptime - engineBegan) * 1000
            )
            Log.info(
                .app,
                "播放准备拆分 \(Log.shortPath(entry.path)) "
                    + "SMB=\(sourceOpenMilliseconds)ms 探测=\(probeMilliseconds)ms "
                    + "字幕=\(subtitleMilliseconds)ms 引擎=\(engineMilliseconds)ms "
                    + "读取=\(opened.reader.openBytesRead)B/\(opened.reader.openReadCount)次 "
                    + "AVIO填充=\(opened.reader.avioFillCount) "
                    + "附件=\(opened.reader.attachmentBytes)B 字体=\(opened.reader.attachmentFontBytes)B"
            )
            var startup = StartupDiagnostics()
            startup.openBytesRead = opened.reader.openBytesRead
            startup.openReadCount = opened.reader.openReadCount
            startup.avioFillCount = opened.reader.avioFillCount
            startup.attachmentBytes = opened.reader.attachmentBytes
            startup.attachmentFontBytes = opened.reader.attachmentFontBytes
            startup.skippedFontCount = opened.reader.skippedFontCount
            startup.headerCacheHitBytes = opened.reader.headerCacheHitBytes
            startup.headerCacheHitRatio = opened.reader.headerCacheHitRatio
            startup.subtitleScanMilliseconds = subtitleMilliseconds
            // 档位在 play() 时才真正决定；这里先解析，保证验收快照记录的是实际档位。
            engine.resolveStartupPrerollMode()
            startup.startupPrerollMode = engine.startupPrerollMode
            startup.resumeLocated = resumeLocated
            try cancellation.checkCancellation()
            cancellation.commit()
            return PreparedPlayback(
                engine: engine,
                tracks: tracks,
                selectedTrack: nil,
                timeline: nil,
                loader: loader,
                sourceOpenMilliseconds: sourceOpenMilliseconds,
                probeMilliseconds: probeMilliseconds,
                subtitleMilliseconds: subtitleMilliseconds,
                engineMilliseconds: engineMilliseconds,
                openInputMilliseconds: opened.reader.openInputMilliseconds,
                streamInfoMilliseconds: opened.reader.streamInfoMilliseconds,
                startup: startup,
                externalTracksTask: externalTracksTask
            )
        } catch {
            if cancellation.isCancelled || error is CancellationError {
                Log.info(.app, "播放准备已取消 \(Log.shortPath(entry.path))")
                return nil
            }
            playbackFailure = PlaybackFailure.classify(error)
            Log.error(
                .app,
                "打开视频失败 \(Log.shortPath(entry.path)) 类型=\(playbackFailure?.kind.rawValue ?? "other") "
                    + error.localizedDescription
            )
            return nil
        }
    }

    private struct OpenedMediaReader: Sendable {
        let reader: MediaReader
        let streams: [MediaStreamInfo]
    }

    /// 在独立线程上打开容器并读取流信息。
    ///
    /// `MediaReader.open` 是同步调用，内部的 `AVIOBridge` 会用信号量等待 SMB 读结果；
    /// 等待期间读任务本身还要投递到 Swift 并发池。若打开动作直接跑在 `Task.detached`
    /// 上，就会占住并发池线程和读任务抢线程，大文件偶尔会长时间卡住甚至死等。
    /// 因此和播放泵一样，给这段同步阻塞准备一条专用线程。
    private nonisolated static func openReader(
        byteSource: any ByteSource,
        path: String,
        fastProbe: Bool,
        cancellation: PlaybackPreparationCancellation
    ) async throws -> OpenedMediaReader {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread {
                autoreleasepool {
                    do {
                        try cancellation.checkCancellation()
                        let reader = try MediaReader.open(
                            source: byteSource,
                            label: path,
                            fastProbe: fastProbe
                        )
                        do {
                            try cancellation.checkCancellation()
                        } catch {
                            reader.close()
                            throw error
                        }
                        continuation.resume(
                            returning: OpenedMediaReader(
                                reader: reader,
                                streams: reader.info.streams
                            )
                        )
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            thread.name = "icemovie.library.open"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    func dismissPlaybackFailure() {
        playbackFailure = nil
    }

    private func discoverExternalSubtitles(for entry: MediaEntry) async -> [SubtitleTrack] {
        let generation = loadGeneration
        let namespace = source.cacheNamespace
        do {
            let all = try await source.listAllEntries(path: entry.directoryPath)
            guard !Task.isCancelled, generation == loadGeneration,
                  namespace == source.cacheNamespace else { return [] }
            var filesByDirectory: [String: [String]] = [
                "": all.filter { !$0.isDirectory }.map(\.name)
            ]
            for directory in all where directory.isDirectory
                && SubtitleDiscovery.isSubtitleDirectory(directory.name) {
                guard !Task.isCancelled, generation == loadGeneration,
                      namespace == source.cacheNamespace else { return [] }
                let children = try await source.listAllEntries(path: directory.path)
                guard !Task.isCancelled, generation == loadGeneration,
                      namespace == source.cacheNamespace else { return [] }
                filesByDirectory[directory.name] = children
                    .filter { !$0.isDirectory }
                    .map(\.name)
            }
            let tracks = SubtitleDiscovery.external(
                videoFileName: entry.name,
                filesByDirectory: filesByDirectory
            )
            // 诊断：外挂字幕没匹配上时，先看目录里到底有哪些字幕候选文件。
            let candidates = filesByDirectory.flatMap { directory, names in
                names
                    .filter { ["ass", "ssa", "srt", "vtt", "sup", "sub"]
                        .contains(($0 as NSString).pathExtension.lowercased()) }
                    .map { directory.isEmpty ? $0 : "\(directory)/\($0)" }
            }
            Log.debug(
                .subtitle,
                "外挂字幕扫描 目录条目=\(all.count) 候选=\(candidates.count) "
                    + "文件=\(candidates.prefix(12).joined(separator: " / "))"
            )
            for track in tracks {
                Log.info(
                    .subtitle,
                    "外挂匹配 语言=\(track.language.displayName) 文件=\(track.title) 强制=\(track.isForced ? "是" : "否")"
                )
            }
            return tracks
        } catch {
            Log.error(.subtitle, "外挂字幕扫描失败 \(error.localizedDescription)")
            return []
        }
    }

    func play(_ entry: MediaEntry) {
        guard entry.kind == .video else {
            Log.debug(.app, "拒绝播放非视频条目 \(Log.shortPath(entry.path))")
            return
        }
        playbackTask?.cancel()
        playbackTask = Task { [weak self] in
            guard let self else { return }
            guard let prepared = await self.preparePlayback(entry) else { return }
            await MainActor.run {
                VideoTestSession.shared.label = MediaTitleParser.parse(entry.name).title
                VideoTestSession.shared.subtitle = prepared.timeline
                VideoTestSession.shared.engine = prepared.engine
            }
            try? await Task.sleep(for: .milliseconds(600))
            prepared.engine.play()
        }
    }

    func clearCaches() async {
        cancelThumbnailPrewarm()
        imageCache.removeAllObjects()
        aspectRatios.removeAll()
        aspectRatiosDirty = false
        aspectPersistTask?.cancel()
        try? FileManager.default.removeItem(at: Self.aspectCacheURL)
        await thumbnails.removeAll()
        await folderCoverThumbnails.removeAll()
        folderCoverSelections.removeAll()
        folderCoverSelectionPersistTask?.cancel()
        try? FileManager.default.removeItem(at: Self.folderCoverSelectionsURL)
        SubtitleScriptCache.removeAll()
        await ContainerHeaderCache.shared?.clear()
        Log.info(.app, "本地缓存已清空（缩略图 + 目录封面 + 宽高比 + 字幕脚本 + 容器头）")
    }

    /// 退后台/内存警告时只释放内存缓存，**不删除任何落盘数据**。
    ///
    /// 与 `clearCaches()` 的区别：后者是设置页的「清空缓存」，会连磁盘一起删；
    /// 这里必须保留磁盘缓存，否则每次切后台都会把用户的缩略图重新生成一遍。
    /// 保留的项都是删掉会直接改变行为的：`searchIndex`（清了搜索结果会消失）、
    /// `aspectRatios` / `folderCoverSelections`（已持久化且布局依赖）。
    func trimMemoryCaches(reason: MemoryTrimReason) {
        cancelThumbnailPrefetches()
        // 后台继续预热只会把刚清掉的封面缓存重新填满；回前台时由
        // `resumeThumbnailPrewarmAfterBackground()` 恢复，BGTask 也会自行 resume。
        if reason == .didEnterBackground {
            inBackgroundForPrewarm = true
            prewarmPausedForBackground = prewarmController?.isPaused == false
            pauseThumbnailPrewarm()
            if prewarmController == nil, let pending = prewarmTask {
                pending.cancel()
                prewarmTask = nil
                prewarmDeferred = true
            }
        }
        imageCache.removeAllObjects()
        folderCoverTasks.values.forEach { $0.cancel() }
        folderCoverTasks.removeAll()
        folderCoverTaskTokens.removeAll()
        folderCoverCandidatesByPath.removeAll()
        folderCoverCandidateTimestamps.removeAll()
        folderCoverDirectoryCache.removeAll()
        folderCoverDirectoryTimestamps.removeAll()
        folderCoverPrefetchTask?.cancel()
        folderCoverPrefetchTask = nil
        // 当前目录的条目留着，否则回前台首屏要重新枚举 SMB；其余目录全部释放。
        let keep = currentPath
        entriesByPath = entriesByPath.filter { $0.key == keep }
        let source = self.source
        Task { await source.trimMemoryCaches() }
        Log.info(
            .app,
            "媒体库内存缓存已收缩 原因=\(reason.rawValue) "
                + "内存=\(MemoryFootprint.label(MemoryFootprint.currentMB))"
        )
    }

    /// 回前台时把退后台期间暂停的预热恢复起来；用户手动暂停的状态不受影响。
    private func resumeThumbnailPrewarmAfterBackground() {
        inBackgroundForPrewarm = false
        let shouldResumeController = prewarmPausedForBackground
        prewarmPausedForBackground = false
        if shouldResumeController {
            resumeThumbnailPrewarm()
        }
        if prewarmDeferred {
            prewarmDeferred = false
            startThumbnailPrewarmIfNeeded()
        }
    }

    func displayTitle(for entry: MediaEntry) -> String {
        if let image = ImageMetadata(entry: entry) {
            return image.title
        }
        if let document = DocumentMetadata(entry: entry) {
            return document.title
        }
        return entry.isDirectory
            ? MediaTitleParser.directoryDisplayName(entry.name)
            : MediaTitleParser.parse(entry.name).title
    }

    /// 播放页标题：文件条目保留集数并放在末尾，方便长标题从头部截断。
    func playbackTitle(for entry: MediaEntry) -> String {
        if entry.isDocument || entry.isImage { return displayTitle(for: entry) }
        return entry.isDirectory
            ? displayTitle(for: entry)
            : MediaTitleParser.playbackTitle(for: entry.name)
    }

    func subtitle(for entry: MediaEntry) -> String {
        if let image = ImageMetadata(entry: entry) {
            var parts = [image.sizeText]
            // 优先使用文件名里的拍摄时间；文件修改时间只是同步/复制时间，
            // 直接展示会让整批照片都变成同一天。
            if let timestamp = entry.captureTimestamp {
                parts.append(timestamp.displayDay)
            } else if let modified = image.modified {
                parts.append(modified.formatted(.dateTime.year().month().day()))
            }
            return parts.joined(separator: " · ")
        }
        if let document = DocumentMetadata(entry: entry) {
            var parts = [document.typeLabel, document.sizeText]
            if let modified = document.modified {
                parts.append(modified.formatted(.dateTime.year().month().day()))
            }
            return parts.joined(separator: " · ")
        }
        if entry.isDirectory {
            if isPhotoLibraryTarget(path: entry.path) {
                return "照片库路径"
            }
            return "文件夹"
        }
        let size = ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)
        if let episode = MediaTitleParser.parse(entry.name).episode {
            let formatted = episode.rounded() == episode
                ? String(Int(episode))
                : String(format: "%.1f", episode)
            return "第 \(formatted) 集 · \(size)"
        }
        return size
    }
}

/// 多次触发只 resume 一次的 continuation 盒（BGTask 有界 flush 用）。
private final class OneShotContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func finish() {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }
}
