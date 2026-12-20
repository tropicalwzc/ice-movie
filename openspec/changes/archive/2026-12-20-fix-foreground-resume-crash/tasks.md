# Tasks

## 1. SIGPIPE 防护与 socket 补丁

- [x] 1.1 在 App 最早启动路径（`AppDelegate.didFinishLaunching` 或 `IceMovieApp.init` 只保留一处）设置 `signal(SIGPIPE, SIG_IGN)`，并添加注释说明与 libsmb2 裸 socket 的关系；验证：Release/Debug 产物导入符号包含 `_signal`，模拟向已重置 socket 写入后进程不退出
- [x] 1.2 在 libsmb2 全部 `socket(...)` 创建点成功后设置 `SO_NOSIGPIPE = 1`（客户端 `connect_async_ai`、服务端绑定监听路径），并确保失败时继续检查 socket 创建错误；验证：新增的 AMSMB2 patch 源码中每个 socket 创建点都有设置，`writev` 返回 `EPIPE` 而非信号
- [x] 1.3 重新生成 `Vendor/AMSMB2-patches/0005-*.patch`，在 `Vendor/AMSMB2` 状态与 0004 之后验证 `git apply --check` 通过，`Vendor/setup.sh` 可重复执行；验证：在临时同提交浏览器/目录中按 setup 流程应用补丁成功且无冲突
- [x] 1.4 为 SIGPIPE 处理路径补充可自动化验证（例如启动参数或测试辅助触发对关闭 socket 的 SMB 写并观察错误回收/reconnect 状态）；验证：测试中旧会话以可恢复连接错误结束，进程存活

## 2. AMSMB2 上下文、句柄与目录生命周期安全

- [x] 2.1 为 `SMB2Client` 的 `context` 相关 getter（`fileDescriptor`、`error`、`ntError`、`errno`、`maximumTransactionSize` 等）统一加 `_context_lock` 快照读取，`service`/`abandonConnection` 在锁内先置空并递增代次再销毁上下文；验证：并发读写/销毁测试（TSan/压力）无悬空指针访问，错误路径不再读取已销毁 context
- [x] 2.2 将 `SMB2FileHandle` 所有方法（`fileId/setInfo/set/ftruncate/lseek/write/pwrite/fsync/flock/changeNotify/fcntl` 等）统一改成接受上下文锁与 generation 校验的入口；验证：单元测试模拟 disconnect 后调用每个旧方法均返回 `ENOTCONN` 且不进入 libsmb2
- [x] 2.3 修复文件句柄创建与 generation 记录的竞态：句柄由 `open/create` 获取到转换为 `smb2fh`、记录 generation 在同一临界区完成；验证：注入创建与断开交错仍不会产生“旧句柄 + 新代次”，压力测试无 UAF
- [x] 2.4 为 `SMB2Directory` 增加所属 client/代次和锁保护，迭代、计数、下标、析构均不得在上下文销毁/目录释放后访问裸 dir handle；验证：并发目录枚举与 disconnect/reconnect 压力测试无崩溃或双重释放
- [x] 2.5 周期性/同步 `smb2_close` 改为不会阻塞持有上下文锁的路径（显式关闭走可超时异步关闭；deinit 仅投递后台清理），并修补 libsmb2 sync close 失败时残留 PDU 引用已释放 `cb_data` 的问题；验证：在失效 socket 上关闭句柄后继续 `service`/`destroy_context` 不触发 UAF，不阻塞主线程超过有界时间
- [x] 2.6 同步 `SMB2Manager.client` 的读写与 `disconnectShare`/`connectShare` 的生命周期，避免并发 ARC 读写与“disconnect 抛错后 client 未清空”；验证：并发 connect/disconnect/operation 压力测试无数据竞争，失败断开后状态可重建
- [x] 2.7 重新生成/验证 AMSMB2 patch（含 0004 之后全部改动）并补充 AMSMB2 层回归测试；验证：`Vendor/setup.sh` 幂等、现有 SMB 测试与新增并发用例通过

## 3. SMBClient 重连单飞与会话状态

- [x] 3.1 将心跳重连、请求级重连和共享切换统一到单一状态机/单飞任务：同一时间最多一个重连任务，记录会话 epoch 与明确状态（无/连接中/活跃/失败）；验证：并发触发两次重连时只安装一个 manager，测试断言 manager 只创建一个
- [x] 3.2 `installReconnectedManager` 安装前检查 epoch 与现有健康状态，过期的重连结果丢弃；旧 manager 的 disconnect 只在后台执行，不得断开新会话；验证：模拟旧退避循环晚到后新会话仍保持活跃且心跳未取消
- [x] 3.3 清理 `reconnectNow`/`ensureManager` 中“`manager != nil` 即已连接”的判断，重连失败后明确置失败状态；`SMBLibrarySource` 的 `connected` 状态与客户端会话状态同步，共享切换失败后可恢复；验证：断线后管理引用非空但状态失败时请求会触发重连并给出可感知错误，切换共享回退失败后可手动重连
- [x] 3.4 为 `performCreate`/`performOverwrite`/`readFile` 等复合操作在每个 `await` 后校验当前 manager/epoch；会话改变时整段重做或安全失败，不继续操作旧 manager 或跨共享误写；验证：注入 await 期间重连/切换共享，写入不会落到旧 manager/新共享错误路径
- [x] 3.5 为 SMBClient 状态机补充单元测试或最小可测策略测试（重连单飞、epoch、失败状态），验证：`IceMovieTests` 新增用例通过

## 4. SMB 读取层非阻塞化与调度器资源回收

- [x] 4.1 将 `SMBClient.openSource`/`reopenHandle` 等会同步阻塞 actor 的 libsmb2 调用移到专用阻塞执行队列/线程，actor 只维护状态与转交结果；验证：模拟 25 秒同步 open 时 actor 仍能响应心跳状态查询和取消，不阻塞主线程
- [x] 4.2 优化 `SMBFileByteSource` 句柄有效性校验：正常路径先做本地 client/代次校验，仅在失败/重连广播时请求重开，取消每块读的 actor 往返；验证：正常播放读路径不再每块进入 `isCurrent` actor 调用，断线后句柄失效仍能触发重开
- [x] 4.3 明确区分 EOF、短读、取消与连接错误：连接错误不返回空数据；短读不误标 EOF；`cancelReads` 等正在执行的 `pread` 退出后再关闭句柄；取消期间若 `refreshedBox` 并发重开得到新句柄必须立即关闭并纳入同一清理事务；验证：新增单元测试覆盖上述四类返回值、取消/重开并发句柄不泄漏以及取消后迟到提交被拒绝
- [x] 4.4 修复 `SMBReadScheduler` 生命周期：提供显式关闭/会话释放路径使 worker 线程真正退出，`cancelledOwners` 不再无界累积，取消/超时计时器不残留运行；验证：反复创建/断开临时客户端后线程数有界，调度器测试通过
- [x] 4.5 验证长时间后台断线场景下读取层：模拟连接失效后读取返回连接错误并触发一次重连重试；验证：主动掉线/半开连接测试中播放不将错误当作正常 EOF，重连成功后继续读取

## 5. 播放恢复的 generation、队列与音频安全

- [x] 5.1 在 `PlaybackEngine` 中收敛后台挂起/画中画/回前台的 video pipeline 与 renderer generation 更新为同一恢复 helper；任何 `videoPipeline.flush()` 必须同步标记显示层需要重建/重置；验证：代码审查确认全部 flush 调用点经过该 helper，单元/集成测试中 generation 始终匹配
- [x] 5.2 实现回前台恢复状态机：仅当 `performSeek` 成功后才清除视频挂起并恢复视频包接收；seek 失败保持视频挂起、记录错误并指数退避重试，期间音频排入受上限约束；验证：注入前台 seek 失败后视频不被全部丢弃、不会无限排入音频，恢复后画面重新出帧
- [x] 5.3 修正 `VideoRenderer` 主队列投递上限：限制待消费样本数量/字节，超限丢弃过期样本并请求关键帧恢复；`bufferedAhead` 反映待消费量或配合背压；验证：模拟主线程阻塞时待分发样本有界、内存不增长，恢复后从关键帧继续
- [x] 5.4 为 `AudioOutput` 增加串行化保护与显式 `stop()`/可重建引擎：覆盖 `play/pause/reset/enqueue/stop` 及 engine start/stop，监听并处理音频媒体服务重置/丢失通知；验证：并发起播/暂停压力测试无并发引擎调用，媒体服务重置后能重建并继续播放
- [x] 5.5 增加音频已排入领先量上限并与播放泵供给协调：超限停止读包/解码，低于恢复水位后继续；验证：在视频挂起且音频持续的测试中，音频缓冲时长和进程内存保持在设定上限内
- [x] 5.6 后台新建播放继承后台状态：`PlaybackEngine` 初始化/`play()` 读取当前应用前后台状态并初始化 `videoSuspendedForBackground`；后台自动连播不编码/投递视频帧，回前台恢复正常；验证：模拟后台连播后回前台，后台期间无视频样本消费、回前台首帧恢复

## 6. 关闭播放后的资源释放与生命周期清理

- [x] 6.1 解除关闭播放后的强引用链：字幕加载/分片加载/外挂字幕合并任务改为弱持有 session 或捕获显式任务句柄，`closePlayback` 时取消外部扫描与字幕任务；验证：退出播放后控制器/引擎释放日志在短时间出现，不再等到回前台
- [x] 6.2 为外部字幕整文件读取与内封字幕扫描增加大小上限、循环内取消检查，并在分片字幕取消时取消底层字节源读取；验证：取消在途字幕加载能在有界时间内退出，超大外挂字幕不会无限占用内存
- [x] 6.3 使 `PlaybackEngine.stop()` 幂等：锁内复制并清空 observers、只执行一次清理；有界等待泵线程退出（超时记录诊断并走安全脱离路径）；清理 renderer recent、SMB 小读/头区间/读环、reader 关闭与音频引擎；验证：重复/并发 stop 不崩溃；blocked SMB read 时主线程等待有界
- [x] 6.4 在 `closePlayback`/`openPlayback`/全屏消失路径显式解绑 `NowPlayingCenter`、`PlayerCommands`、`PictureInPictureCoordinator` 和音频输出，避免全屏覆盖层 dismissal 延迟导致旧视图强持有引擎；验证：关闭播放后立即 Home，残留任务不再持有引擎/显示层
- [x] 6.5 修正 PiP 协调器：`bind(layer:)` 替换显示层时清理旧控制器/ContentSource，`teardown()` 覆盖 `.starting` 等非 active 状态并清 delegate，回调避免在非 main-actor 上下文使用 `MainActor.assumeIsolated`；验证：切换视频/旋转/关闭播放后旧 layer 不滞留，PiP 开关关闭时无自动进入
- [x] 6.6 `PlaybackAudioSession` 增加活动会话计数/显式停用：最后一个播放或 Live Photo 结束时后台停用音频会话，重新播放时激活，断开连接时清理；验证：关闭播放后音频会话处于非活动，无残留 `AVAudioEngine` 运行
- [x] 6.7 修复 PhotoSync 后台切换：`handleScenePhase` 对 `.scanning` 与 `.uploading` 均取消任务，扫描/上传/导出被取消时有界收尾；所有结束/中断路径恢复 idle timer，前台刷新按代次丢弃过期结果；验证：后台中断扫描与上传测试中任务有界退出、idle timer 复位、不覆盖当前共享/目录
- [x] 6.8 在 `LibraryView`/`RootView` 断开连接时显式释放当前媒体库会话：解除回调闭包强引用环、停止预热、移除通知观察者并断开 `SMBClient`；验证：断开后旧 store/source/心跳不再响应通知，Weak 引用测试确认 store 可释放

## 7. 共享侧车、后台预热与列表代次一致性

- [x] 7.1 修正 `SharedThumbnailCache`：`deactivateAndFlush()` 等待在途 store 与正在执行的 flush 完成（或超时降级），flush 之间串行并拒绝旧共享后续写入；验证：模拟 flush 挂起时切换共享，旧索引不会写入新共享，切换后新共享可正常读写
- [x] 7.2 为 `LibraryStore.reloadDirectoryIfNeeded`、封面缓存、`overwriteImage`/删除、后台索引与 PhotoSync 刷新加 `loadGeneration`/当前共享校验，过期结果丢弃；验证：后台挂起的同步完成后切共享，不覆盖新共享目录状态
- [x] 7.3 将取消/暂停传递到 `ThumbnailService`/`DemuxProbe`/预热任务：退后台暂停预热并停止发起新读取，取消的在途任务在有限时间释放并发槽；回前台只恢复当前目录有效任务；验证：模拟后台恢复后重复预热/切换目录，不出现并发槽被旧任务长期占满
- [x] 7.4 侧车写入遇到 SMB 断线/取消安全降级并只做受限重试，不阻塞网格显示；验证：回前台首次侧车读取/写入失败后本地缓存可用、会话可重连
- [x] 7.5 修正后台预热任务生命周期：BGProcessingTask 过期时立即置位并停止/收尾，`setTaskCompleted` 前完成有界 flush 并清理 expirationHandler；过期回调晚到不得通过全局静态 store 暂停新会话，旧会话在断开/切换后不再被后台预热持有；验证：模拟过期回调晚到/新 store 已创建时新预热不被暂停，旧 store 可释放
- [x] 7.6 修正预热启动延迟任务：退后台、断开连接或切换共享时取消/重新校验状态，避免后台绕过内存限制启动预热；回前台只恢复当前共享/当前目录有效预热；验证：在预热 600ms 延迟期间切后台/共享后回前台，不出现旧预热与当前预热并存

## 8. 生命周期诊断与日志

- [x] 8.1 修复 `LifecycleHeartbeat`：冷启动先保存上次心跳时间与真实间隔，再重置心跳；`writeLaunchSnapshot` 使用保存的快照写入 `lastAliveAt`/`lastAliveGapSeconds`，并记录进程会话标识/boot uptime；验证：单元测试模拟数小时后冷启动，快照间隔接近真实差值，正常短切换不产生虚假间隔
- [x] 8.2 将前后台生命周期心跳提升到 App 级场景观察（覆盖媒体库、播放页、连接页与自测路径），初始终止/挂起事件落盘且 30 秒存活循环不覆盖关键回前台记录；冷启动心跳日志先于/独立于调试文件日志初始化，或单独持久化启动记录；验证：在任意页面切后台/回前台均有记录，模拟回前台后立刻终止时下次启动仍能得到旧心跳间隔
- [x] 8.3 为新增恢复/取消/超时/重连状态补充低噪声诊断日志，禁用或移除排查用临时高频日志；验证：默认日志级别不输出每帧/每块噪音，关键失败可从日志定位

## 9. 构建与单元测试回归

- [x] 9.1 运行 `xcodebuild -project IceMovie.xcodeproj -scheme IceMovie -sdk iphoneos -configuration Debug -destination 'generic/platform=iOS' -derivedDataPath build-device build`；验证：构建成功且无新增编译警告/错误
- [x] 9.2 构建并运行 `IceMovieTests`（含新增 SMB/SIGPIPE/播放 generation/生命周期/缓存测试），必要时执行 `build-for-testing`；验证：新增与既有单元测试全部通过，记录无法在模拟器运行的平台限制
- [x] 9.3 验证 AMSMB2 补丁可从 `Vendor/setup.sh` 重新生成/应用且 `Vendor/AMSMB2` 状态干净；验证：脚本幂等执行两次均成功，补丁文件纳入版本控制

## 10. 真机复测与验收记录

- [x] 10.1 iPad 真机跑“播放视频 → 返回媒体库 → Home 数小时（或夜间实测）→ 回前台”流程，期间确认旧 SMB 连接失效/重连；验证：进程 pid 不变或无崩溃日志，`systemCrashLogs` 无 IceMovie `.ips`/Jetsam，返回媒体库正常
- [x] 10.2 真机跑“内联/全屏播放中退后台数小时或模拟断线后回前台”流程，覆盖画中画关闭与开启、手动/自动下一集；验证：带声音恢复画面，无持续黑屏/冻结，截图帧持续变化，无内存无界增长
- [x] 10.3 真机跑 SMB 主动掉线（`-smbDropAfter`）/半开连接与共享切换场景，覆盖侧车预热写入、PhotoSync、目录枚举并发；验证：仅一次重连/无跨共享写入，错误可感知，进程存活且播放/浏览恢复
- [x] 10.4 验证关闭播放后的清理可观测：日志出现引擎/解封装/渲染器/锁屏/PiP 释放，音频会话非活动，后台/前台内存回落，无主线程 hang/watchdog；验证：真机 `devicectl` 进程存活、内存与线程数有界、无 .ips
- [x] 10.5 更新 `docs/` 验收记录（新增真机复测结果、SIGPIPE 与 SMB 并发修复说明）并在必要时更新 README；验证：文档记录与实测日志/截图/设备日期一致

## Workflow follow-up

- 完成实现与真机验收后，归档本 change 并将 delta 合并到对应主 spec。
- 归档后运行 `openspec validate --specs` 确认主 spec 无 delta 残留。
