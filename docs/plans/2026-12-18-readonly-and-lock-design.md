# 只读模式与进程目录锁设计

> 状态：**设计稿（未实现）**；日期：2026-12-18。
> 范围：先落 **2.x 线**（badger-cj `master`，当前 2.3.2）；1.x（`release/1.6`）本轮不动，验证后再评估回移。
> 下游接入（bstorm / storm_cli）见 `storm-cj-v2` 的
> [`docs/plans/2026-12-18-readonly-storm-cli-design.md`](../../../storm-cj-v2/docs/plans/2026-12-18-readonly-storm-cli-design.md)。

一句话：给 `Badger` 增加**真正不写盘的只读打开**，并给数据目录加**内核级进程锁**
（写打开独占、只读打开共享）。只读打开不再触发 WAL 重放落盘、VLog 截断、孤儿表清理等任何写操作，
CLI 可以安全地当成纯只读工具使用；进程锁把「两个进程同时打开同一目录」从静默损坏变成明确报错。

## 1. 背景与问题

当前 `Badger.open`（`src/db/badger.cj`）无条件写盘：

| 位置 | 现在的动作 |
|---|---|
| `Badger.open` | 目录不存在时 `Directory.create` |
| `format.cj` `ensureFormat` | `FORMAT` 缺失时 `writeFormat` 补写 |
| `ManifestFile.open` | `File(ReadWrite)` 打开，缺失时创建 |
| `MemTable` 构造 | `WAL.open` 创建/预分配新的 `.mem` 文件 |
| `Badger.open` 恢复段 | 启动即 `flushMemTableSync` 写 `.sst` + MANIFEST，并删 `.mem`；空 WAL 也删 |
| `VLogManager` 构造 | 无段时 `VLogFile.create` 建 `0.vlog`；已有段 `File(ReadWrite)` + 可写 mmap |
| `VLogFile.close` | `f.setLength(writeOffset)` 截断预分配的稀疏空间 |
| `LevelsController.loadTables` | `cleanupStaleTables` 删除 MANIFEST 里不存在的孤儿 `.sst` |
| `Badger.open` 尾部 | 启动 flusher / compactor / 写管道 / VLog GC |
| `Badger.close` | flush memtable、删 WAL、`flushPendingVLogDeletes` |

因此当前 storm_cli 虽然没有任何写命令，底层仍是读写打开：打开/关闭就可能重放 WAL 落盘、
删除 `.mem`、截断预分配的 `.vlog`、删除孤儿 `.sst`。对正在被服务使用的库直接执行会有风险。

同时 badger-cj 目前**没有跨进程目录锁**（`src/` 里只有进程内的 `Mutex`/`ReadWriteLock`）。
两个进程同时打开同一数据目录时，会各自读 manifest、各自写编号相同的 `.sst` 并互相覆盖，
任何一步都不报错——结果是静默数据丢失或损坏。下游（atelier-starline）曾用应用层的
`.instance.lock` 心跳租约文件绕开这个问题，但它有两个硬伤：

- 依赖墙钟（时间跳变/时钟不一致可能误判过期 → 两个写者同时打开）；
- 强杀/断电后要等 TTL，且锁的持有不是内核保证的。

## 2. 参考实现

badger-go 的目录锁：

- Unix：[`dir_unix.go`](https://raw.githubusercontent.com/hypermodeinc/badger/main/dir_unix.go)：
  打开目录 fd，`flock(fd, LOCK_EX|LOCK_NB)`（读写）或 `flock(fd, LOCK_SH|LOCK_NB)`（只读）；
  旁边的 pid 文件只是报错提示，**不参与判活**；`release` 关闭 fd。
- Windows：[`dir_windows.go`](https://raw.githubusercontent.com/hypermodeinc/badger/main/dir_windows.go)：
  `CreateFile` + `dwShareMode=0` 占住锁文件（badger-go 在 Windows 上目前不支持只读）。

我们采用同样的内核锁语义，并在两处做得更完整：

1. Windows 用 `LockFileEx` 支持**只读共享锁**（不只独占）；
2. Cangjie 没有现成的文件锁 API，使用已在本仓/`mmap-cj` 验证过的 `foreign func` FFI 方式，
   按 `@When[os == ...]` 分平台实现。

其它参考：RocksDB/SQLite 等嵌入式存储用 `LOCK` 文件 + POSIX 记录锁/文件锁；核心原则一致——
锁由内核持有、进程死亡自动释放、文件内容只做诊断不做判活。

## 3. 目标与非目标

### 目标

- `Config.ReadOnly`：只读打开**不改变数据目录**（Linux/macOS 严格零文件变更；Windows 见 §5.4 的 LOCK 元数据例外）。
- 只读打开仍能读到完整数据：SSTable、VLog、MANIFEST，以及**尚未落盘的 WAL 内容**（在内存中重放，不落盘）。
- 只读打开下所有写 API 明确拒绝，错误可区分（`ErrorCode.ReadOnlyDB`）。
- 进程锁：写打开独占、只读打开共享；多个只读可并发；`LOCK_NB` 失败即报错，不无限等待。
- 锁跨进程、跨容器 PID 命名空间、对 SIGKILL / 断电自动恢复，无 TTL、无墙钟依赖。
- 保持 Linux / macOS / Windows 可编译；Linux 为门禁，Windows/macOS 由 CI 覆盖（现状：Windows 为可见性矩阵，macOS 手动）。

### 非目标

- **不支持“运行中的写进程旁边做一致只读”**：没有快照隔离；只读打开拿共享锁，写进程拿独占锁，
  两者互斥。要查运行中的库，先停服务或 `cp -a` 一份副本。
- 不防止**不遵守锁的第三方程序**直接改目录文件（advisory lock 固有限制）。
- 不支持网络文件系统（NFS/CIFS/SMB）上的语义保证——与现有部署要求一致，数据目录必须在本地文件系统
  （cjreg 运维手册已要求 NVMe 本地盘）。
- 本轮不改文件格式（FORMAT/MANIFEST/SST/VLog/WAL 字节布局均不变）。
- 不改 `release/1.6`；1.x 是否回移另议。

## 4. 公共 API 与行为

### 4.1 Config

```cangjie
public struct Config {
    // 新增：只读打开。默认 false。
    public var ReadOnly: Bool
    // init 增加 readOnly!: Bool = false
    // 新增链式方法（与 withDir / withInMemory 同风格）
    public func withReadOnly(readOnly: Bool): Config
}
```

- `ReadOnly && InMemory` 视为无效配置，`Badger.open` 抛 `BadgerException.invalidConfig`。
- `ReadOnly && Dir == ""` 视为无效配置。
- `ManagedTxns` 可与 `ReadOnly` 同时存在（`openManaged` 保留 ReadOnly 位）。
- `DisableWAL` 与 `ReadOnly` 同时存在时：按普通不读 WAL 的语义处理吗？**不**——只读模式默认要恢复
  遗留 WAL；显式 `DisableWAL=true` 时跳过 WAL 重放（与读写打开的语义一致），仅用于诊断。

### 4.2 新增错误码

`src/db/exception.cj`：

- `ErrorCode.ReadOnlyDB` + `BadgerException.readOnlyDB()`：
  message 形如 `database is opened read-only`（可带操作名/路径）。
- `ErrorCode.DirectoryLocked` + `BadgerException.directoryLocked(dir: String, detail: String)`：
  message 提示目录被其他进程占用，包含目录路径和（若有）锁文件里的诊断信息。

注意 `ErrorCode` 的 `==` 用 `match` 手写，新增枚举值必须同步补两个 case。

### 4.3 写 API 矩阵

只读打开时，以下入口**在进入逻辑前**直接抛 `BadgerException.readOnlyDB()`：

| 类别 | API |
|---|---|
| 事务 | `newTransaction(update=true)`、`newTransactionAt(update=true)`、`update`、`updateOrThrow` |
| 批写 | `batchSet`、`batchSetAsync`、`newWriteBatch`、`newWriteBatchAt` |
| 原生写 | `setRaw`、`flushMemTable`、`sync`、`setDiscardTs` |
| 维护 | `compact`、`runVLogGC`、`rewriteBatch`、`Restore` |
| 辅助 | `getSequence`（写租约）、`getMergeOperator`（会启动后台折叠） |

说明：

- `view`、`newTransaction(update=false)`、`get`、`getVS`、`scan`、`size`、`tables`、`levels`、
  `estimateSize`、`newSnapshot`、`getStats`、`isClosed` 等读 API 保持可用；
- `Backup` 只读数据库内容并写入调用方提供的 `OutputStream`，允许；
- `update` 等先在入口检查并**直接抛** `BadgerException`，不再包成 `TxnResult.Error`；
- `Transaction` 自身已有 `update=false` 时写操作抛 `ReadOnlyTransaction`，保持不变。
- 新增 `public func isReadOnly(): Bool`（返回 `opt.ReadOnly`），供 bstorm/测试判断。

### 4.4 `Badger.open` 只读分支

顺序（读写/只读共用骨架，差异列在右列）：

1. 配置校验（`InMemory/ReadOnly` 冲突等）。
2. 目录：
   - 读写：不存在则 `Directory.create`；
   - 只读：要求目录已存在且可读，**不创建**。
3. **获取目录锁**（§5）：读写 `EX`，只读 `SH`；拿不到直接抛 `DirectoryLocked`。
   之后所有步骤包在 `try { ... } catch { 释放锁; 重抛 }` 里，避免打开失败漏锁。
4. 格式校验：读写 `ensureFormat`（可补写 `FORMAT`）；只读只校验，不写（缺失按 format=1 接受）。
5. MANIFEST：读写 `ManifestFile.open`（可创建）；只读 `ManifestFile.openReadOnly`（只读加载，
   缺失时视为空 manifest；`saveChanges` 若被误调直接抛只读错）。
6. `LevelsController`：构造参数增加 `cleanupStale!: Bool`；只读传 `false`，跳过删除孤儿 `.sst`。
   SSTable 读路径本来就是只读（`MmapFile(..., readOnly: true)` 或 `File.readFrom`），不变。
7. WAL 恢复：
   - 读写：保持现状（空 WAL 回收、`MemTable(opt, fid, true)`、open 后同步 flush 恢复的 imm）；
   - 只读：不删任何 `.mem`；对每个 mem 文件用**只读 WAL**（§6）重放到内存 memtable，
     重放出的表留在 `imm` 中（**不 flush**，也不启动 flusher）；空的只读重放表可跳过（不删文件）；
   - 当前 memtable：只读下不创建 WAL 文件（不调用 `WAL.open`），仅作为空内存表存在；
     读写不变（创建新 WAL）。
8. VLog：只读时 `VLogManager` 进入只读模式（§7）：不创建 `0.vlog`，已有段只读打开，
   GC/重写/删除禁止；读写不变。
9. 后台任务：只读不启动 flushLoop / WritePipeline / flusher / compactor / merge 折叠线程；
   不调用 `seedFileIDAfter`（无写）；`running=true`；`oracle` 仅内存初始化。
10. `AutoCloseOnExit`：只读也注册 `atExit { close() }`，保证正常退出释放锁（仅关闭映射，不写盘）。

### 4.5 `Badger.close` 只读分支

`close()` 开头幂等检查后，只读走独立分支：

- 注销信号 handler（若注册过）；
- 不关写通道、不等待 flush 线程（没启动）、不 flush、不删 WAL、不清理 pending vlog 删除；
- 关闭只读 WAL 映射（不 `sealCurrentSegment`、不 `setLength`）、关闭 `lc` 表映射、
  关闭只读 VLog（不 `sync`、不 `setLength`）、关闭只读 MANIFEST 句柄、`oracle.stop()`；
- **最后释放目录锁**（在其余资源关闭之后，避免第二个进程在旧映射未释放时进入）；
- 幂等：重复 `close()` 不重复操作、不重复释放锁。

## 5. 进程目录锁设计

### 5.1 锁模式与语义

| 打开模式 | 锁 | 与其它持有者 |
|---|---|---|
| 读写（`ReadOnly=false`） | 独占 `EX` | 任何其它打开都失败 |
| 只读（`ReadOnly=true`） | 共享 `SH` | 其它只读可共存；写打开失败 |

- **非阻塞**：`LOCK_NB` / `LOCKFILE_FAIL_IMMEDIATELY`；默认失败即报错，不等待、不轮询。
  （可等待/超时作为后续可选配置，不在本期。）
- 持有者信息：写打开（EX）成功后向 `<dir>/LOCK` 写入诊断信息（`pid=`、`host=`、`mode=rw`、
  时间可选）；**只读端永远不写该文件**；内容仅用于报错文案，损坏/缺失/过期一律忽略，不参与判活。
- 文件不删除：`LOCK` 常驻目录（Windows 上是锁对象本身；Unix 上只是诊断文件）。
  删除锁文件不会影响 Unix 的目录 inode 锁正确性，但可能导致诊断信息丢失。

### 5.2 获取顺序与释放

- 在 `Badger.open` 中：先完成目录存在性处理，**在写任何数据文件之前**拿锁；
  只读模式先要求目录存在，再拿共享锁。
- 打开失败（格式不支持、MANIFEST 坏、异常等）：`catch` 中释放锁后重抛。
- `close()` 中：等所有数据资源关闭后再释放锁（见 §4.5）。
- 进程被 `SIGKILL` / 崩溃 / 断电：内核关闭 fd/句柄即释放，无需应用清理；`LOCK` 文件残留无影响。
- 锁在 `Badger` 对象上持有一个字段（`dirLock: ?DirLock`），不依赖析构函数。

### 5.3 Unix 实现（Linux / macOS）

新增 `src/db/dirlock.cj` + 平台 FFI（可拆 `dirlock_unix.cj` / `dirlock_windows.cj`）：

```cangjie
// 伪代码：Unix
let fd = open(dir, O_RDONLY)          // 对目录本身加锁，避免锁文件被删换 inode 绕过
fcntl(fd, F_SETFD, FD_CLOEXEC)        // 子进程不继承
let op = if (readOnly) { LOCK_SH | LOCK_NB } else { LOCK_EX | LOCK_NB }
if (flock(fd, op) != 0) {
    close(fd)
    throw BadgerException.directoryLocked(dir, ...)
}
```

- 常量：Linux/macOS 的 `LOCK_SH=1`、`LOCK_EX=2`、`LOCK_NB=4`、`LOCK_UN=8` 一致；
  `O_CLOEXEC` 值不同，统一改为 `open` 后 `fcntl(F_SETFD, FD_CLOEXEC)`（`F_SETFD=2`、`FD_CLOEXEC=1` 两平台一致）。
- `flock` 锁属于 **open file description**：同进程第二次打开同一目录也会冲突；
  fd 关闭即释放。
- errno：Linux 用 `__errno_location()`、macOS 用 `__error()`（`foreign func`）读取；
  `EWOULDBLOCK`/`EAGAIN` 映射为 `DirectoryLocked`，其它映射为 `ioError`。
- 只读共享锁只需要目录的读权限（`open(dir, O_RDONLY)`），不要求写权限。

### 5.4 Windows 实现

Windows **不能对目录句柄做 `LockFileEx` 字节锁**（已确认，需 sidecar 文件），因此使用持久化
`<dir>/LOCK` 文件：

- `CreateFileW(lockPath, GENERIC_READ|GENERIC_WRITE, FILE_SHARE_READ|FILE_SHARE_WRITE, null,
  OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, null)`（不共享 `FILE_SHARE_DELETE`，防止文件被删换新 inode）；
- `LockFileEx(handle, flags, 0, 1, 0, &overlapped)` 锁 offset 0 起 1 字节：
  `flags = LOCKFILE_FAIL_IMMEDIATELY | (readOnly ? 0 : LOCKFILE_EXCLUSIVE_LOCK)`；
- `release`：`UnlockFileEx` + `CloseHandle`（句柄关闭/进程结束都会释放）；
- `OVERLAPPED` 需按 `@C struct` 定义，FFI 声明与 `mmap-cj` 的 Windows 写法一致；
- 错误用 `GetLastError()`；`ERROR_LOCK_VIOLATION (33)` 映射为 `DirectoryLocked`。

**Windows 的只读例外（需确认/接受）**：目录里没有 `LOCK` 文件时（旧版本创建的库），
只读打开用 `OPEN_ALWAYS` 会创建这个 0 字节的锁文件。它是**元数据文件，不触碰任何数据文件**，
Linux/macOS 上不存在这个例外。替代方案是只读打开在缺失 `LOCK` 时拒绝，但那样旧库必须先被读写端
打开一次才能只读查询，体验较差；本设计选择创建（并在 README/CLI 文案中写明）。
新建库时的读写打开会立即创建 `LOCK`，之后只读端只打开已有文件。

### 5.5 跨平台与边界

- **多进程 / 多容器**：锁在内核文件对象上，不依赖 pid/时间；同一宿主机上的容器共享挂载卷时互斥成立。
  PID 只在诊断信息里，不用于判活（不同 PID 命名空间下 pid 无意义）。
- **路径别名**：Unix 锁目录 inode、Windows 锁文件对象，符号链接/相对路径最终落到同一对象，天然互斥；
  不依赖路径字符串做判重。
- **同进程重复打开**：Unix 由 `flock` 的 open file description 语义拦截；Windows 需加用例确认
  `LockFileEx` 对同进程第二个 handle 的行为，若不互斥则在 `DirLock` 内加一层进程内路径表兜底
  （仅用于同进程早报错，不替代跨进程 OS 锁）。
- **网络文件系统**：NFS/CIFS/SMB 上 `flock`/`LockFileEx` 的跨主机语义不保证；明确不支持，
  文档要求本地文件系统。
- **子进程继承**：Unix `FD_CLOEXEC`；Windows 句柄不继承（`CreateFileW` 默认安全属性）。
- **锁文件权限**：`LOCK` 文件创建失败（只读挂载等）时：读写打开失败（`ioError`）；
  只读端在 Unix 不受影响（锁目录 fd）；Windows 只读需要能打开/创建 LOCK，失败按 `ioError` 报。

## 6. 只读 WAL 与恢复

新增/调整（`src/db/wal.cj`、`src/db/memtable.cj`）：

- `WAL.openReadOnly(path, useMmap!)`（或扩展现有 `openForRead`）：
  - 扫描**所有段**（`<base>`、`<base>.1`、…），不要求 base 文件存在（可能是主段被 seal 成 0 字节）；
  - mmap 模式按**实际文件长度**做只读映射（不按 `capacity` 预分配，避免映射 2×MemTableSize 的虚拟空间）；
  - buffered 模式用 `File(Read)` 打开每段；
  - 提供只读关闭：只关闭/解除映射，**不 `sealCurrentSegment`、不 `setLength`、不 sync**。
- `WAL.readAll()` 的只读路径支持多段（包括 buffered 后端，目前非 mmap 只读 base 文件）；
  逐段只读扫描有效长度，遇坏尾截断（与现有语义一致）。
- `MemTable`：
  - 构造参数增加 WAL 访问模式（只读复用的参数即可）：`ReadWrite`（现状） / `ReadOnly`（只读 WAL，
    供恢复） / `None`（不建 WAL，供只读当前 memtable）；
  - 只读模式下 `decrRef` / `deleteWAL` 绝不删除 `.mem`；`beginReplay`/`endReplay` 已有逻辑不变
    （重放期间不回写 WAL）；
  - 重放仍走 `WAL.replay(memTable)`，事务原子恢复语义（P2-3）保持完全一致。
- `Badger.open` 只读分支对每个 mem 文件重放到内存 `imm`；不 flush、不删文件。
  **空 WAL 文件不回收**（只读，文件保持原样）。

## 7. 只读 VLog、MANIFEST、FORMAT

### 7.1 VLog

- `VLogFile.openReadOnly(path, fid, useMmap)`：
  - `File(path, Read)` 扫描有效长度（`scanValidLength` 只读，可复用）；
  - 映射用 `MmapFile(path, mapSize, readOnly: true)`，`mapSize = physicalLen`（或 `max(physicalLen, valid)`，
    不再按 `maxFileSize` 映射 1GB 稀疏空间）；`physicalLen==0` 时只保留只读 File；
  - 标记 `readOnly` 字段；`close` 只 `m.close()`（**不 sync**）+ `f.close()`（**不 setLength**）；
    `sync` 为 no-op；`write` 抛只读错。
- `VLogManager(dir, opt, readOnly: Bool = false)`：
  - 只读时 `listSegments` 为空也不创建 `0.vlog`；`files` 为空、`currentFile` 用内存占位
    （读取缺失 fid 仍报 `VLog file not found`）；
  - 已有段用 `VLogFile.openReadOnly`；
  - 不注册 `discardChecker`；GC/`deleteFile`/重写入口拒绝；
  - `close` 只关闭只读文件。
- `DiscardStats`：只读模式下只加载不写；`update`/`updateBatch`/`clear` 在只读模式禁止
  （正常路径不会调用，兜底防回归）。

### 7.2 MANIFEST / FORMAT

- `ManifestFile.openReadOnly(path)`：
  - 只读加载现有 MANIFEST（缺失时返回空内存 manifest，不创建文件）；
  - 不保留可写句柄；`saveChanges` 在只读模式抛 `BadgerException.readOnlyDB()`；
  - `close` no-op。
- `ensureFormat` 增加只读参数或新增 `validateFormat`：校验 format/features 上限与未知 feature，
  缺失 `FORMAT` 接受为 format=1，**不补写**。

### 7.3 LevelController

- `LevelsController` 构造增加 `cleanupStale!: Bool = true`；只读传 `false`；
  `loadTables` 仍只读加载 SST（`MmapTableData` 已是只读映射；非 mmap 模式 `File.readFrom` 只读）。
- 只读时不调用 `cleanupStaleTables()`，孤儿 `.sst` 原样保留（不删、不报错）。

## 8. 测试计划（TDD，先红后绿）

### 8.1 只读不变量（核心用例）

1. **目录快照不变**：准备含 SST、VLog、MANIFEST、遗留 WAL 的目录；记录文件名、文件大小、
   内容校验（测试用小文件/小 `VLogFileSize`，逐字节比对）与 mtime；只读打开、读数据、关闭后，
   再记录并断言**文件名集合/大小/字节完全一致**（Linux/macOS；Windows 允许 LOCK 文件例外，
   断言数据文件不变）。覆盖：缺 `FORMAT` 不补写、缺 `MANIFEST` 不创建、预分配 VLog 不截断。
2. **孤儿 .sst 不删除**：手工放一个 MANIFEST 未引用的数字 `.sst`，只读打开/关闭后文件仍在。
3. **WAL 只读重放**：模拟崩溃残留 `.mem`（含多段、含 txn 标记、含空 WAL 文件）：
   只读打开能读到 WAL 中的已提交数据；关闭后 `.mem` 文件保留、数量/大小不变，
   不生成新 `.sst`，MANIFEST 不变；空 WAL 也不被回收。覆盖 `MmapWAL=true/false`。
4. **VLog 读取不截断**：写入大值使数据进 VLog（含崩溃残留的预分配大小），只读读到正确值，
   关闭后 VLog 物理大小不变（不能 `setLength`）；`MmapVLog=true/false` 两路径。
5. **只读写拒绝**：§4.3 表中每个写 API 在只读库上抛 `ErrorCode.ReadOnlyDB`；
   `view`/`get`/`scan`/`size`/`Backup` 仍可用；`Backup` 输出可被 `Restore` 到新库（读写）验证一致。
6. **配置边界**：`ReadOnly+InMemory`、`ReadOnly+空Dir` 抛 `InvalidConfig`；只读打开不存在目录报错且不创建目录。

### 8.2 进程锁

1. 同进程：RW 打开后再次 RW/RO 打开同目录 → `DirectoryLocked`；关闭第一个后成功。
2. 同进程：RO 打开多个（共享）成功；RO 持有期间 RW 打开失败；全部 RO 关闭后 RW 成功。
3. 跨进程（辅助程序或 `std.process` 启动子进程）：子进程持有 EX 时父进程 RO/RW 失败；
   **`SIGKILL` 子进程后**立即可以打开（无 TTL 等待）；子进程正常退出后立即可以打开。
4. 锁释放时机：打开中途失败（如损坏的 MANIFEST/不支持的 FORMAT）后，锁已释放，下一次打开成功。
5. 路径别名：同目录的 `dir` 与 `dir/./` / 符号链接路径互相冲突（Unix 由 inode，Windows 由文件对象）。
6. 只读共享锁不创建文件（Unix）：断言锁获取前后目录文件列表不变；
   Windows 覆盖 LOCK 缺失时创建 0 字节文件的预期行为。
7. 容器/`SIGKILL`/断电无法在单测里完全模拟，至少用 `SIGKILL` 子进程验证内核自动释放；
   断电等价于内核状态清空，无残留判活逻辑可测。

### 8.3 平台

- Linux：必绿（`cjpm build` + `cjpm test -j 4`）。
- Windows：CI 矩阵可见性跑通；`LockFileEx` 共享/独占、`CreateFileW` 路径编码必须有用例覆盖。
- macOS：`ci-macos.yml` 手动/每周跑通；`flock` 目录 fd 与 errno 获取路径覆盖。

## 9. 实施步骤（TDD）

1. 写失败用例（§8.1/§8.2 先红）：只读不变性、WAL 重放、VLog 不截断、写拒绝、锁互斥。
2. 加 `Config.ReadOnly` / `withReadOnly` / `isReadOnly()`、错误码 `ReadOnlyDB` / `DirectoryLocked`。
3. 实现 `DirLock`（Unix `flock` + Windows `LockFileEx` 的 FFI 绑定）并接入 `open`/`close`/异常路径。
4. 实现只读 open 各分支：FORMAT/MANIFEST/Levels/WAL/MemTable/VLog；实现只读 close 分支。
5. 写 API 入口守卫；`WAL`/`VLogFile`/`DiscardStats` 只读关闭与写保护。
6. 全部用例转绿；更新 `README.md`（Config 项、只读语义、锁语义、平台限制）与
   `docs/progress-tracking.md`；同步到 `docs/plans/2026-11-09-v2.1-plus-design.md` 的状态表。
7. 下游 storm-cj-v2 接入由独立文档跟踪；bstorm 依赖升级到含本特性的 badger-cj 版本后再发版。

## 10. 文件改动清单（预估）

| 文件 | 改动 |
|---|---|
| `src/db/config.cj` | `ReadOnly` 字段、init 参数、`withReadOnly` |
| `src/db/exception.cj` | `ErrorCode.ReadOnlyDB` / `DirectoryLocked` 与工厂、相等 match |
| `src/db/dirlock.cj`（及平台 FFI 文件） | 目录锁获取/释放；Unix flock / Windows LockFileEx |
| `src/db/badger.cj` | open/close 只读分支、锁接入、写 API 守卫、`isReadOnly()` |
| `src/db/wal.cj` | 只读多段打开/读取/关闭（不 seal/不截断） |
| `src/db/memtable.cj` | WAL 访问模式（只读重放 / 无 WAL 当前表）、只读不删 WAL |
| `src/db/format.cj` | 只读校验不补写 |
| `src/db/levels.cj` | 只读跳过 `cleanupStaleTables` |
| `src/manifest/manifest_file.cj` | `openReadOnly`、只读禁写 |
| `src/vlog/vlog_manager.cj` | 只读 `VLogFile`/`VLogManager`，不创建、不截断、禁 GC |
| `src/vlog/discard_stats.cj` | 只读禁写 |
| `src/db/readonly_test.cj`、`src/db/dirlock_test.cj`、跨进程辅助 | 新增测试 |
| `README.md`、`docs/progress-tracking.md` | 文档与配置说明 |

## 11. 风险与对策

| 风险 | 对策 |
|---|---|
| 只读路径漏掉某个写点（最危险：静默写盘） | 逐文件审计所有 `File(ReadWrite/OpenMode.Write)`、`MmapFile`（无 readOnly）、`setLength`、`remove`、`Directory.create`；用目录快照用例兜底钉住 |
| WAL 只读重放与读写重放语义漂移 | 复用同一 `WAL.replay`/事务原子恢复逻辑；只改 WAL 的打开/关闭和 MemTable 的 WAL 模式 |
| 多段 WAL / 非 mmap WAL 只读漏段 | 用例覆盖多段 + `MmapWAL=false`；按实际文件长度映射 |
| VLog 只读映射 1GB 稀疏文件导致虚拟地址占用 | 只读按 physicalLen 映射，不按 `maxFileSize` |
| Windows 锁语义与 POSIX 不同 | Windows CI 实测 `LockFileEx` 共享/独占；同进程重复打开若语义不同加进程内兜底；`LOCK` 文件例外写入文档 |
| 锁泄漏导致后续打不开 | 所有 `open` 失败路径 catch 释放；close 幂等；SIGKILL/断电由内核释放；诊断文件不参与判活 |
| 下游把只读库误当可写库 | bstorm 层写入口同步前置拒绝（见下游设计文档）；badger 错误码明确 |
| 1.x 与 2.x 行为分叉 | 本轮只改 2.x；待 2.x 线上验证稳定后再评估 `release/1.6` 回移 |
