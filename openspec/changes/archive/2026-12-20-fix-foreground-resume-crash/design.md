# Design

## Context

针对 proposal.md 的动机，当前代码已在上一轮提交 `cf89ba41` 中修复了部分 SMB 句柄代次、读调度取消、画中画开关和播放数值保护，但审计确认仍有四类未覆盖的根因：

- libsmb2 在 Darwin 上直接创建裸 socket 并用 `writev` 写入，没有 `SIGPIPE` 全局处理或 `SO_NOSIGPIPE`；该信号默认终止进程且不产生普通崩溃报告，和真机“长后台回前台立即消失、无 `.ips`/Jetsam”高度吻合。
- AMSMB2 上下文的读写和文件/目录句柄仍存在未加锁窗口；同步 `smb2_close()` 在 `poll` 出错时会留下引用已释放回调数据的 PDU；`SMBClient` 的心跳重连和请求级重连还没有真正单飞，跨 `await` 的请求也会继续使用旧 manager。
- 播放器只对部分场景同步了 video pipeline 与 renderer 的 generation；`performSeek` 失败或后台/画中画状态切换可能让两者失配，导致视频全部被拒绝、音频无上限排入；音频引擎、主队列样本投递和 `stop()` 也存在并发/无界等待。
- 关闭播放后仍可能有任务、视图状态和控制对象强持有引擎；音频会话从未停用；`LifecycleHeartbeat` 的快照在重置心跳后才读取间隔。

项目使用 local Swift package targets 与 vendored `Vendor/AMSMB2`（通过 `Vendor/AMSMB2-patches` 应用补丁），播放器使用同步 FFmpeg `AVIOBridge` 回调 + Swift actor SMB 读取，媒体库使用 SwiftUI/SwiftData。设计必须保持现有用户功能、SMB 协议行为与缓存目录不变，同时在真机上可观测、可回归。

## Goals / Non-Goals

**Goals:**

- 从进程和 socket 两层消除未处理 `SIGPIPE` 导致的静默退出。
- 让 AMSMB2/SMB 读层在心跳、超时、取消、重连、共享切换并发下不出现 UAF、双重释放或上下文悬空。
- 将 SMB 自动重连收敛为单一状态机；任何请求只使用当前有效会话。
- 保证播放器后台挂起/恢复、画中画切换、seek 失败时视频 generation 一致，并对主队列样本和音频领先量设置上限。
- 关闭播放和进入后台后及时释放引擎/字幕/SMB/音频资源，回前台不阻塞主线程。
- 修好侧车 flush/共享切换、过期预热结果与冷启动心跳诊断。

**Non-Goals:**

- 不替换 AMSMB2/libsmb2，不改造 SMB 协议或后端共享布局。
- 不改变播放页交互、Wi-Fi 环境下首帧/拖动/字幕/画中画等既有产品行为；不新增播放格式或非 SMB 数据源。
- 不在本轮设计新的跨设备同步或后台服务器任务；不保证在测试机上真实等待 10 小时，验证采用加速失效模拟 + 真机夜间长挂起回归。
- 不把临时诊断日志作为长期功能保留。

## Decisions

### 1. `SIGPIPE` 采用进程级忽略 + socket 级 `SO_NOSIGPIPE` 双保险

- **决策**：在 App 最早启动路径设置 `signal(SIGPIPE, SIG_IGN)`（避免任何尚未覆盖的 POSIX/socket 写触发静默终止）；同时新增 AMSMB2/libsmb2 补丁，在 libsmb2 所有 `socket(...)` 创建点（客户端 `connect_async_ai`、服务端绑定监听）成功创建 fd 后立即设置 `SO_NOSIGPIPE = 1`。
- **理由**：只做全局忽略时，`writev` 返回 `EPIPE`，但需要确保 libsmb2/AMSMB2 的 error 路径把 `-1` 转成可恢复连接错误；只做 socket 选项则无法保护其他可能新增的裸 socket。双保险同时把错误归入现有 `service` 失败 → 销毁上下文 → 重连链路。
- **备选**：在每个写调用前 `poll`/捕获信号。成本高、存在竞态（poll 与 write 之间对端关闭）且不能覆盖新调用点，不采用。
- **补丁形态**：新增 `Vendor/AMSMB2-patches/0005-harden-smb-socket-and-lifecycle.patch`（在 0004 之后应用），不改用户持久化配置，不改变 `Vendor/setup.sh` 的幂等逻辑。

### 2. AMSMB2 使用“单上下文锁 + 代次令牌”作为统一生命周期边界

- **决策**：
  - `SMB2Client` 的上下文指针、`error/ntError/fileDescriptor` 等 getter 全部通过 `_context_lock` 快照读取；`service`/`abandonConnection` 在锁内先置 `context = nil`、递增句柄/目录代次，再销毁上下文，保证其他线程无法刚拿到旧指针后调用 C 库。
  - 为 `SMB2FileHandle` 增加统一的“有效句柄执行”入口，覆盖 `fileId`、`setInfo`、`set`、`ftruncate`、`lseek`、`write`、`pwrite`、`fsync`、`flock`、`changeNotify`、`fcntl` 等所有方法；任何未通过代次校验的访问返回 `ENOTCONN`，不进入 libsmb2。
  - 句柄创建（`open/create`、`smb2_fh_from_file_id`）与 generation 记录在同一个 `withThreadSafeContext` 区间完成，避免“先打开、后记录新代次”把已释放句柄标为有效。
  - `SMB2Directory` 使用同样模式：记录所属 client 和 dir 代次，迭代/计数/下标读取都在锁内校验；`disconnect`/销毁上下文前使所有目录失效，禁止 `smb2_free_all_dirs` 与迭代并发。
  - `SMB2Manager.client` 的读写通过 `connectLock`/快照隔离，`disconnectShare` 只在锁内替换并释放，不在并发 `with` 中裸读写。
- **理由**：现有 0004 只覆盖读写热路径，写侧车缩略图、PhotoSync 覆盖写入、共享切换和目录枚举仍绕过保护；统一入口能避免以后新增方法再遗漏。  
- **备选**：仅在 `SMBClient` 层加一把全局串行锁。仍无法阻止 AMSMB2 deinit/disconnect 与单次 `async_await` 之间的内部 UAF，且会把所有 SMB 请求串成单车道，不采用。

### 3. 同步 `smb2_close` 改为可取消/无残留 PDU 的关闭路径

- **决策**：显式关闭句柄不再在持有上下文锁时调用 libsmb2 的同步 `smb2_close`，改为经 AMSMB2 的 `async_await` 发送异步 close 请求并设置超时；对无法等待的 `deinit`，仅将待关闭句柄投递到后台清理队列，不阻塞释放线程。同时在 libsmb2 补丁中修复 `sync.c`：若同步等待失败，必须先安全移除/取消仍在队列中的 PDU 或保证回调数据生命周期覆盖 PDU 释放，不能返回给上层后再被 `smb2_destroy_context` 回调。
- **理由**：同步 close 在死 socket 上会持锁 poll 最长 25 秒，并会留下悬空 PDU 回调；改成异步关闭同时解决主线程/锁阻塞与 UAF。
- **风险控制**：保留一个超时回落：超时后直接标记句柄失效并让上下文按“脏连接”销毁，不在 lock 内等待对端 ACK。

### 4. `SMBClient` 收敛为显式会话状态机与单一重连任务

- **决策**：
  - 维护 `managerState`（无 / 连接中 / 活跃 / 失败）与单调 `sessionEpoch`；`heartbeatTick`、`reconnectNow`、共享切换和 `ensureManager` 都通过同一个 `reconnect()` 单飞入口，已有在途重连时只等待其结果，不再创建第二个 manager。
  - 安装新 manager 前检查 epoch 和当前状态：若已有更新/健康会话，直接丢弃新 manager；旧 manager 的 disconnect 在后台串行执行，且只作用于旧 client，不触碰新会话。
  - 每次 `connect`/`reconnect` 失败后明确清理 manager 引用并进入失败状态；`ensureManager`、`reconnectNow` 不再用“manager 非 nil”判断连接可用。`LibrarySource` 的 connected 状态改为查询 `SMBClient` 当前状态/由会话变化回调同步，共享切换回退失败时回到可手动重连状态。
  - `performCreate`/`performOverwrite`/`readFile` 等复合操作在每个 `await` 后验证 manager/epoch；一旦会话变化，整段操作在新 manager 上重做或返回可恢复错误，不在旧 manager 上继续移动/删除文件。
- **理由**：长后台回前台时心跳与缩略图/目录请求几乎必然同时触发；双飞会造成两个 manager 互相 shutdown，是 UAF 和“重连后又被踢下线”的直接来源。  
- **备选**：简单延长退避或关闭请求级重连。会让用户等待过久且仍无法消除心跳/请求并发，不采用。

### 5. 阻塞型 libsmb2 调用移出 actor 热路径，读取层不再每块回问 actor

- **决策**：
  - `openSource`、`reopenHandle`、同步目录/stat 等可能阻塞的 libsmb2 调用放到专用串行阻塞队列/线程执行，`SMBClient` actor 只维护状态与转交结果；重连退避、DNS 解析不占用调用线程。
  - `SMBFileByteSource` 通过句柄自带的 client/代次本地校验，只在读取失败、句柄失效或重连广播时请求重开；不在每个 chunk 前对 actor 做一次 `isCurrent` 往返。
  - `fetchChunk/fetchExact` 把连接错误、取消、句柄失效与真正的 EOF 严格区分；短读只允许作为数据块返回，连接错误必须向上抛出以触发重开/重试，不得转成空 `Data`。
  - `cancelReads` 保持“立即唤醒调用方 + 等正在执行的同步 `pread` 真正退出后再关句柄”；调度器的关闭由会话显式调用 `shutdown` 并修改 worker 持锁/持引用方式，确保线程退出、`cancelledOwners` 随源清理，不依赖永远到不了的 deinit。
- **理由**：现有 actor 上同步 open 会把整个 `SMBClient` 阻塞几十秒，连 `isCurrent` 都进不去；`PlaybackEngine.stop` 等待则可能把主线程拖入 watchdog。  
- **兼容性**：保留 `ByteSource` 接口和现有读优先级；行为变化仅在外部错误不再伪装为 EOF。

### 6. 播放器以单一 generation 不变量和显式恢复状态机处理后台/前台

- **决策**：
  - 把视频管线与显示层代次收敛到 `PlaybackEngine` 管理的一个状态快照中：后台挂起、画中画暂停/恢复、前台 seek 任一操作通过同一 helper 更新 pipeline generation、renderer 的 `playbackGeneration` 和 `videoSuspendedForBackground`；禁止只 flush pipeline 而不标记显示层需要恢复。
  - 回前台恢复改为显式状态机：只有在成功完成 `reader.seek` 后才清除 `videoSuspendedForBackground` 并恢复视频包接收；seek 失败时保持视频挂起、安排指数退避重试（最多到停止/用户返回），音频供给仍受上限约束，同时显示缓冲/等待状态；重试成功后再统一 `reset(to:generation:)`。
  - `setPictureInPictureActive` 的启动/停止路径复用同一 helper，失败不进入未恢复状态；画中画控制器绑定新 layer 时先替换/清理旧 ContentSource，teardown 覆盖 `.starting` 状态并解除 delegate。
  - `VideoRenderer.enqueue` 不可无界向主队列投递：增加待消费数量/字节上限与过期样本丢弃策略，超限时标记需要关键帧并让 `bufferedAhead` 反映待消费量；`AudioOutput` 增加 `bufferedAhead` 硬上限，播放泵在音频领先超阈值时停止读包（即使视频挂起）。
- **理由**：黑屏+声音继续的直接机制是 generation 失配后视频全部被 renderer 拒绝而 `isReadAheadEnough` 仍要求视频水位；单改 `performSeek` 的一两行无法覆盖画中画和延迟恢复分支。  
- **备选**：在 `VideoRenderer` 中放宽 generation 校验。会导致旧位置视频帧串入新位置，破坏 seek 正确性，不采用。

### 7. 音频输出串行化并支持媒体服务重建

- **决策**：`AudioOutput` 以内部串行锁/专用队列保护 `play/pause/reset/stop/enqueue/scheduleBuffer` 及 engine start/stop；`AVAudioEngine` 和节点可重建（`mediaServicesWereReset`/`Lost` 通知后标记失效，下一次播放重建节点并从主时钟当前位置继续）。增加显式 `stop()`：停止 player、engine，清空排入音频与锚点；`deinit` 不承担长时间阻塞式清理。音频排入上限与播放泵水位协调，避免后台音轨持续解码时内存增长。
- **理由**：目前 `start/stop/player` 从主线程、泵线程和 timer 线程并发调用，且没有媒体服务重置处理；同时 `AVAudioEngine` 只在 deinit 停止导致残留引用一直占用音频资源。

### 8. 关闭播放后彻底解绑，避免跨后台强持有

- **决策**：
  - `PreparedPlayback` 不再被字幕合并 Task 整体捕获；只捕获所需的外部任务句柄、entry 和弱 session；退出播放时 `stopSubtitles()` 取消 loader、主动通知字节源取消，并限制外部/内封字幕读大小与循环取消检查。
  - `PlayerScreen/PlayerSurface` 通过可清空的会话句柄访问引擎，`closePlayback()` 在改变 SwiftUI 状态前显式调用 `NowPlayingCenter.detach`、`PlayerCommands.detach`、`pip.teardown()`、停止音频/引擎并取消相关任务；即使全屏覆盖层 dismissal 被系统延迟，也不再把引擎/显示层/音频强留在旧视图状态中。
  - `PlaybackEngine.stop()` 幂等（原子 stopped 状态、锁内复制并移除 observer），将 renderer recent、读环/小读/头区间缓存、音频排入和 reader 关闭安排在非主线程、有界时间内完成；`waitForPumpExit` 设定超时并记录诊断，超时后走安全脱离路径而非无限阻塞主线程。`PiP/NowPlaying/PlayerCommands` 在关闭时同步解绑。
  - `PlaybackAudioSession` 引入活动会话计数：最后一个播放/Live Photo 结束时 `deactivate`（后台线程调用，避免阻塞主线程）；重新播放时激活；断开连接/应用退出清理。
  - 初始化后台新建的 `PlaybackEngine` 时读取当前应用前后台状态，初始即设置 `videoSuspendedForBackground`（后台只供给音频）；后台自动连播不会解码不可见视频帧。
  - 解除 `LibraryStore` 与 `LibraryView` 的回调强引用环：回调闭包改弱持有视图或由显式 coordinator 转发，`onDisconnect` 显式调用 `store.cancelThumbnailPrewarm()`、移除通知观察者并断开主数据源 SMB 会话；`LibraryStore`/`SMBLibrarySource` 释放时保证心跳、读取调度线程和观察者均停止。
  - BGTask 预热在 `expirationHandler` 只操作本次任务持有的弱引用/会话标识，任务完成前清空 handler；过期回调晚到不得调用全局静态 `store` 去暂停新会话。启动延迟预热任务在退后台/断开连接时取消或重新校验状态。
  - `PhotoSyncModel.handleScenePhase` 对 `.scanning` 与 `.uploading` 都执行取消；`finish`/`cancel` 在所有路径清除 idle timer，过期刷新结果按媒体库代次丢弃，不覆盖当前共享。
- **理由**：强捕获链和视图延迟释放导致“关闭后引擎仍在”，旧 store 生命周期环会让旧 SMB 心跳、预热点和回调在每次回前台时被唤醒；BGTask/PhotoSync 的后台任务如果不及时收尾，会与前台恢复叠加内存/CPU 压力并污染新会话。

### 9. 侧车、共享与后台任务的状态代次校验

- **决策**：
  - `SharedThumbnailCache` 增加 flush 单飞等待契约：`deactivateAndFlush()` 等待所有已开始的 `store`、正在执行的 `flush`（含等待中 flush 任务）完成或超时降级，再允许切换共享；旧共享的写入结果不得进入新共享。
  - `SMBFileByteSource` 将“检查 closed、替换 handle、提交读取”纳入同一事务：取消期间若重开得到新句柄必须立即关闭/纳入取消清理，不留下泄漏句柄；调度器的超时计时器在任务结束/取消时失效，避免回前台瞬间批量过期回调。
  - `LibraryStore` 的目录刷新、封面缓存、共享切换和 PhotoSync 刷新统一携带 `loadGeneration`/当前共享快照；回到前台或共享切换后丢弃旧代次结果，不覆盖当前状态。
  - `ThumbnailService`/`ThumbnailPrewarmController`/`DemuxProbe` 的取消传递到正在进行的读取/解码循环或延迟到下一次安全点；退后台暂停预热、回前台只恢复当前目录的有效任务，避免旧任务堆叠占用并发槽。
  - BGTask 处理器只持有当前任务的强引用与受控的 store 访问；`setTaskCompleted` 前完成有界 flush/清理，过期回调在任务结束后不再影响新的 LibraryStore 实例。
- **理由**：共享切换和后台恢复同时发生时，旧索引写入/旧列表回填会造成跨共享数据污染或被误认为新状态，也是并发 SMB 写请求的放大器；BGTask 与旧 store 泄漏会放大回前台唤醒风暴。

### 10. 心跳诊断先保存再重置并覆盖完整前后台事件

- **决策**：`LifecycleHeartbeat` 在冷启动时先快照上一次 `lastAliveAt` 和间隔，保存到进程内静态值并立即持久化（或先写入 launch snapshot 再重置），`writeLaunchSnapshot` 使用该快照填写 `lastAliveAt`/`lastAliveGapSeconds`；记录进程会话 UUID 与 boot uptime，前后台切换事件不再只依赖 `LibraryView` 的 scenePhase，改由 App 级 scenePhase 观察与启动/断开路径统一记录。30 秒存活循环在回前台时不得早于 scene 状态记录覆盖刚保存的关键心跳。调试文件日志在记录冷启动心跳前初始化或先将冷启动记录落盘到独立快照，避免丢失。
- **理由**：修复当前 `AppDelegate` 在 `RootView` 写快照前已重置 `lastAliveAt` 导致间隔永远为 0 的问题；同时避免崩溃发生在 SwiftUI scenePhase 回调前或关键日志晚于文件日志初始化而无法取证，后续可区分后台被回收与前台崩溃。

## Risks / Trade-offs

- [忽略 `SIGPIPE` 后，原本会立即退出的写错误可能被隐藏为失败路径] → 依赖 libsmb2/AMSMB2 的错误映射与 `SMBClient` 重连测试，确保所有 `writev`/`send` 失败被转为连接错误并显示/重试；日志保留错误码。
- [统一 SMB 上下文锁可能增加串行等待] → 将阻塞操作移出 actor/主线程、异步 close、仅对真正共享同一 `smb2_context` 的调用串行；不全局锁跨 manager 操作，读缓存仍由单调度器批量处理。
- [严格句柄代次校验可能把某些瞬时读失败升级为可见错误] → `SMBFileByteSource` 保留一次重开重试与退避重连；把短读/取消/真 EOF 区分后避免误报正常结束。
- [播放恢复状态机增加复杂度，可能出现长时间缓冲] → 重试有上限和用户可退出路径；恢复成功后只重置一次关键帧；保留验收统计和日志。
- [关闭播放强制异步清理可能改变时序（例如关闭后立刻再次打开同一文件）] → 清理以会话/文件 generation 隔离，旧清理只释放旧句柄和旧缓存，不取消新会话；同一文件重开使用新的 generation。
- [`AudioOutput` 重建引擎会增加切换瞬间的启动耗时] → 仅在媒体服务重置/失效时重建，正常路径保持现有引擎；重建期间显示缓冲状态并恢复主时钟。
- [旧媒体库/后台任务延迟释放可能误作用于新会话] → 后台任务与过期回调必须绑定会话标识/代次，不通过全局静态强引用旧 store；旧会话断开时显式取消并通过测试验证晚到回调不会暂停新会话。
- [无法在本机模拟真实 10 小时后台] → 使用 `simulateDropForTesting`/失效 socket/短后台加速验证 + 真机夜间实际长挂起复测；若设备连接恢复 USB，再拉取 sysdiagnose/crash report 确认。

## Migration Plan

1. 先落 SIGPIPE 与新的 `Vendor/AMSMB2-patches/0005` 补丁，更新 `Vendor/setup.sh` 可复现实验证（patch 可逆、幂等）。
2. 再提交 AMSMB2/SMBClient/read 层并发与重连修复，跑 SMB/播放缓存单测和主动掉线真机回归，确认失败重连、共享切换、侧车写入均正常。
3. 接着落播放 generation/队列/音频/清理生命周期改动，回归关闭播放与活动播放两条后台路径；最后修侧车 flush/列表代次与心跳诊断。
4. 回滚策略：按 patch/模块拆分提交；若 AMSMB2 新锁出现死锁，先回退到单飞重连与异步 close 的最小集合，保留 SIGPIPE 修复（该修复无 API 兼容性影响），再逐步定位锁粒度。不得回退安全生命周期校验到未保护状态后直接发布。
5. 验证完成标准：构建/测试通过；真机长后台 + SMB 断线场景无 `.ips`/Jetsam、进程稳定、回前台画面与音频正常、关闭播放后内存与线程/音频会话释放并在日志中可观测。
