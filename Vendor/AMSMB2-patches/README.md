# AMSMB2 本地 patch

`Vendor/setup.sh` 会 clone AMSMB2 的 `4.0.3`（`1726aaa`），然后按顺序应用这里的 patch：

1. `0001-expose-smb2client.patch`
   - 把 `SMB2Manager.client` 从 `fileprivate` 放宽到 `internal`，供同模块的 `SMBSession` 复用底层句柄做随机读。
2. `0002-force-smb-dialect.patch`
   - 支持通过 `SMB2_FORCE_VERSION` 环境变量强制 SMB 方言，默认行为不变。
3. `0003-abandon-context-on-wait-failure.patch`
   - 等待超时或 poll 失败时销毁脏 context，避免迟到 SMB 响应访问已释放的栈上回调与读取缓冲区；对应上游 AMSMB2 PR #140 的生命周期修复。
4. `0004-guard-file-handle-lifetime.patch`
   - 增加句柄代次校验与上下文锁保护，断线/重连后旧文件句柄返回 `ENOTCONN`。
5. `0005-harden-smb-socket-and-lifecycle.patch`
   - libsmb2 全部 socket/accept 点设置 `SO_NOSIGPIPE`，避免过期 SMB 连接写入触发 SIGPIPE 静默退出；sync close 失败路径保留回调数据给迟到 PDU 释放；新增 `smb2_close_async_detached` 供不持锁等待的异步关闭使用；close 成功排队后把 `smb2fh` 从 `smb2->fhs` 链表摘除（并禁止重复 close），防止断线时 `smb2_free_all_fhs` 提前释放仍被 close PDU 引用的句柄。
   - AMSMB2 的上下文 getter 全部持锁快照，`SMB2FileHandle` 全方法校验代次，句柄创建与代次记录同临界区完成，`SMB2Directory` 持锁校验，`SMB2Manager.client` 与 connect/disconnect 并发隔离。

不要直接修改 `Vendor/AMSMB2` 里的源码；需要调整时改 patch 或新增 patch，再运行：

```bash
./Vendor/setup.sh
```

升级 AMSMB2 时：

1. 更新 `Vendor/setup.sh` 里的 `AMSMB2_REF` / `AMSMB2_COMMIT`；
2. 重新生成 patch 并确认 `git apply --check` 能通过；
3. 编译通过后提交 patch 与脚本。
