# Proposal

## Why

iPad 上存在稳定的复现路径：播放视频 → 退出到媒体库 → 按 Home 进入后台数小时 → 回前台后应用立即消失，设备上却没有 IceMovie 的 `.ips` 崩溃日志或 Jetsam 记录；若播放页仍保持活动，则还可能表现为黑屏但音频继续、随后内存持续上涨。

代码审计确认这不是单点问题，而是长后台回前台链路上的多处缺陷叠加：libsmb2 裸 socket 未处理 `SIGPIPE` 会静默终止进程；AMSMB2 仍有跨线程未加锁的 context/文件句柄/目录句柄访问和重连后 UAF；心跳重连与请求级重连可能双飞并互相断开刚恢复的连接；后台恢复的视频 generation 与失败 seek 可能失配，导致视频全部丢弃、音频无上限排入；关闭播放后仍有任务强持有引擎，回前台释放时可能阻塞在 SMB 锁或主线程 watch wait 上；音频会话从未停用，长后台生命周期诊断也因心跳记录被提前覆盖而失效。

现在需要按依赖顺序系统修复这些根因，再进行统一真机复测，避免继续只修单个表面症状。

## What Changes

1. **SMB socket 信号安全（最高优先级）**
   - App 启动阶段忽略 `SIGPIPE`，让对端关闭/重置的 socket 写入返回可处理的 `EPIPE`。
   - libsmb2 创建客户端/服务端 socket 时统一设置 `SO_NOSIGPIPE`，通过新增的 `Vendor/AMSMB2-patches` 补丁固化。
2. **AMSMB2 与 SMB 读取层并发完整性**
   - `SMB2FileHandle` 的全部读写、元数据、锁与关闭操作统一接受 context 锁与句柄代次校验；句柄创建与代次记录必须在同一临界区完成。
   - `SMB2Directory` 迭代、析构与目录释放受 context 锁与代次保护。
   - `SMB2Client` 的 context 属性读取、error 获取、销毁顺序加锁，禁止并发读写已释放 context；同步 `smb2_close` 改为可失败退出且不残留引用已释放回调数据的 PDU。
   - `SMBClient` 将心跳、退避重连、请求级重连统一为单飞状态，所有跨 `await` 的写/覆盖/元数据操作使用当前 manager，失败的旧 manager 不得被当成已连接。
   - 读调度 worker 可真实终止，取消/关闭只在该源的在途 `pread` 退出后释放句柄；断线、取消、短读返回明确错误而非被上层当成 EOF。
3. **播放后台/前台恢复正确性**
   - 后台挂起、画中画、回前台 seek 任一阶段都必须保持视频管线与渲染器 generation 一致；seek 失败时不得留下“全视频被拒绝、音频无限读入”的状态。
   - `VideoRenderer` 投递到主队列的待消费样本有界；`AudioOutput` 的播放/暂停/重置/排入串行化，处理媒体服务重置/丢失并恢复引擎。
   - 后台新建的播放引擎继承当前后台状态；`PlaybackEngine.stop()` 幂等，对泵线程汇合设置超时与诊断，停止时一并清理渲染缓存、读缓存和音频资源。
4. **关闭播放后的生命周期清理**
   - 字幕加载、外挂扫描、分片加载等任务不得跨会话强持有 `PlaybackEngine`/`LibraryPlaybackSession`；关闭播放和退后台时及时取消或释放。
   - 解除 SwiftUI 视图与 `LibraryStore` 回调之间的强引用循环；断开媒体库时取消预热、移除通知观察者并显式释放 SMB 会话，避免旧 store 与其心跳/预热在后续回前台时被唤醒。
   - 无活动播放时停用 `PlaybackAudioSession`，`AudioOutput` 提供显式停止释放路径，`PlayerCommands`/Now Playing/PiP 在页面消失时可靠解绑。
   - 回前台和关闭播放路径不得在主线程等待 SMB 锁或同步网络操作；后台预热任务过期或完成时必须清理过期回调，不能误暂停后续新会话的预热。
   - 照片同步切后台时同时取消扫描与上传，完成/中断路径必须恢复 idle timer 并避免过期刷新覆盖当前共享。
5. **缩略图侧车与列表切换竞态**
   - 共享侧车切换前等待正在进行的索引 flush 完成；后台恢复的预热/同步结果不得覆盖已切换的新共享状态；目录/封面刷新使用代次校验。
6. **诊断正确性**
   - `LifecycleHeartbeat` 保留“上次心跳 → 本次冷启动”的真实间隔写入 `ice-launch.json`，供后续区分后台被回收与前台崩溃；会话标识、前后台事件与冷启动日志必须在文件日志启用后仍可追溯，并避免 30 秒后台循环唤醒覆盖关键时刻心跳。
   - 保留关键路径的超时、取消、重连与恢复日志，但不引入长期开启的高频诊断开销。

## Capabilities

### New Capabilities

- `app-lifecycle-resilience`: 应用长时间后台、回前台、关闭播放后的资源释放、音频会话生命周期与冷启动诊断行为。

### Modified Capabilities

- `smb-connection`: 长后台断线恢复、socket 写入失败、重连单飞、句柄/目录/context 并发安全与失败后恢复语义。
- `smb-read-cache`: 取消、断线、短读与句柄关闭的读取语义，确保错误不被误判为干净 EOF。
- `playback-supply`: 后台/前台恢复时的视频 generation 一致性、主队列样本积压有界与音频供给上限。
- `video-playback`: 后台音频与播放恢复连续性，禁止回前台出现黑屏但音频持续的状态。
- `thumbnail-cache`: 侧车索引 flush 与共享切换的先后顺序，以及后台恢复预热不污染当前共享。

## Impact

- **App 生命周期与诊断**：`AppDelegate.swift`、`IceMovieApp.swift`、`RootView.swift`、`LifecycleHeartbeat.swift`、`PlaybackAudioSession.swift`。
- **SMB/AMSMB2**：`Vendor/AMSMB2/AMSMB2/{Context,FileHandle,Directory,AMSMB2,Extensions}.swift`、libsmb2 `socket.c`（通过新的 `Vendor/AMSMB2-patches/0005-*.patch`）、`IceMovie/Core/SMBSession/{SMBClient,SMBFileByteSource,SMBReadScheduler}.swift`。
- **播放与渲染**：`PlaybackEngine.swift`、`VideoRenderer.swift`、`AudioOutput.swift`、`PictureInPictureCoordinator.swift`、`NowPlayingCoordinator.swift`、`PlayerCommands.swift`。
- **媒体库与缩略图**：`LibraryView.swift`、`LibraryStore.swift`、`ThumbnailPrewarmController.swift`、`ThumbnailPrewarmBackground.swift`、`SharedThumbnailCache.swift`、`ThumbnailSidecar.swift`、`ThumbnailKit.swift`、`PhotoSyncModel.swift`。
- **兼容性**：不改变用户可见功能入口、共享格式或缓存目录约定；既有 `SMBReadScheduler`/句柄补丁语义向后兼容，新增 AMSMB2 补丁需保持 `Vendor/setup.sh` 幂等可应用。
- **验证**：需要真机长后台回归、SMB 主动掉线/半开连接模拟、画中画开关、退后台播放与关闭播放两条路径，以及单元/构建回归。
