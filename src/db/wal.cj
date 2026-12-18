package badgercj.db

import std.fs.*
import std.io.*
import std.sync.*
import std.collection.*
import std.time.*
import badgercj.vlog.*
import badgercj.table.*
import mmapcj.*
import ystyle::crc.*

/**
 * WAL（memtable 的 write-ahead log）。
 *
 * v2.0 起有两种后端（由 `Config.MmapWAL` 选择）：
 *
 * - **mmap（默认）**：每个段按 `capacity` 预分配并建立**段内固定映射**，`write` 直接把编码
 *   结果 memcpy 进映射区，`sync` 走 `msync`；段写满即**换段**（新开 `${fid}.mem.N`），
 *   段内不做运行中 remap——go badger 的 `Truncate + remap` 自述存在段错误窗口
 *   （memtable.go:417），此处从设计上规避。
 * - **buffered（回退）**：`File + BufferedOutputStream(64KB)`，v1.x 语义；`capacity <= 0`
 *   或 `Config.MmapWAL=false` 时启用，文件随写入增长、不换段。
 *
 * 段命名：第 0 段 = `<fid>.mem`（主段，外部按此名识别），第 N 段 = `<fid>.mem.N`。
 * 读取按段序拼接，恢复语义与单文件一致：每段解析到第一个坏条目即止。
 *
 * 崩溃一致性两种后端一致：未 sync 时页面/缓冲写回顺序不可控，恢复依赖 `LogEntry` 的 CRC
 * 校验 + 尾部截断（`readAll` 解析到第一个校验失败即停），与写方式无关。mmap 后端额外消除了
 * 缓冲后端"缓冲未满不落盘"的不确定窗口——映射页由内核按节奏写回。
 */
public class WAL {
    private let pathStr: String
    private let capacity: Int64
    private var mmap: ?MmapFile
    private var file: ?File
    private var buf: ?BufferedOutputStream<File>
    private var writeOffset: Int64
    /** 当前段序号：0 = 主段 `<path>`，N = `<path>.N` */
    private var segIndex: Int64
    private let lock: Mutex
    private let readOnly: Bool

    private init(path: String, capacity: Int64, readOnly!: Bool = false) {
        this.pathStr = path
        this.capacity = capacity
        this.mmap = None
        this.file = None
        this.buf = None
        this.writeOffset = 0
        this.segIndex = 0
        this.lock = Mutex()
        this.readOnly = readOnly
    }

    // ---------------- 段管理 ----------------

    /** 第 index 段的路径：0 为主段（外部约定名），其余带 `.N` 后缀。 */
    private static func segmentPath(base: String, index: Int64): String {
        if (index == 0) {
            return base
        }
        return "${base}.${index}"
    }

    /**
     * 已存在的段序号（升序、连续）。
     * 段号由本类单调递增地创建，删除也总是整体删除，因此遇到第一个空缺即可停止扫描。
     */
    private static func scanSegments(base: String): ArrayList<Int64> {
        let result = ArrayList<Int64>()
        // 主段 `.mem` 可能不存在（例如只读恢复时主段已被移除、只剩 `.1` 等历史段）；
        // 从 0（或从 1）起按序收集存在的段，遇到第一个空缺停止。
        var i: Int64 = if (exists(Path(base))) { 0 } else { 1 }
        while (exists(Path(segmentPath(base, i)))) {
            result.add(i)
            i += 1
        }
        return result
    }

    /** 打开一段用于写入（mmap 模式）：映射大小取 max(capacity, 现有长度, minSize)。 */
    private func openMmapSegment(segPath: String, minSize: Int64): Unit {
        let existed = exists(Path(segPath))
        // 映射大小取 max(capacity, 现有文件长度)：既有段可能大于 capacity（例如由非 mmap
        // 后端写入的残留文件），若按 capacity 截断会把有效数据截掉——恢复阶段读到的是残缺记录。
        let existingLen = if (existed) {
            let rf = File(Path(segPath), Read)
            let l = rf.length
            rf.close()
            l
        } else {
            0
        }
        var mapSize = if (existingLen > capacity) { existingLen } else { capacity }
        // 单条记录本身大于 capacity 时，段必须能容纳它，否则换段也无法写入
        if (minSize > mapSize) {
            mapSize = minSize
        }
        this.mmap = Some(MmapFile(segPath, mapSize))
        // mmap 段不再同时持有第二个 File 句柄：Windows 上 mmap-cj 以 share=0 打开文件，
        // 同进程再开一个 File 句柄会 sharing violation；读写/恢复全部走 mmap，
        // 需要截断时在 sealCurrentSegment 解除映射后再重新打开文件。
        this.file = None
        if (existed) {
            // 已存在的段（含崩溃残留）：writeOffset 必须是**有效数据长度**，而不是文件长度——
            // 预分配文件的长度是 capacity，直接当作写偏移会让容量检查立刻判定"已满"，
            // 后续写入全部失败；若残留段由非 mmap 后端写入，长度还可能超过 capacity。
            let (_, validLen) = decodeSegment(segPath, this.mmap, true)
            this.writeOffset = validLen
        } else {
            this.writeOffset = 0
        }
    }

    /** 封口当前段：落盘 → 解除映射 → 截断回收 → 关闭句柄。 */
    private func sealCurrentSegment(): Unit {
        if (let Some(m) <- mmap) {
            m.sync()
            m.close()
            mmap = None
            let segPath = segmentPath(pathStr, segIndex)
            if (exists(Path(segPath))) {
                let f = File(Path(segPath), ReadWrite)
                if (f.length > writeOffset) {
                    f.setLength(writeOffset)
                }
                f.close()
            }
            return
        }
        if (let Some(f) <- file) {
            // 回收未写入的预分配空间：段长度 == 该段实际写入长度
            if (f.length > writeOffset) {
                f.setLength(writeOffset)
            }
            f.close()
            file = None
        }
    }

    /**
     * 换段：封口当前段后新开一段继续追加。
     * 段内始终是固定映射 + 顺序追加，不做运行中 remap（规避 go 自述的段错误窗口）。
     *
     * @param minSize 新段至少需要容纳的字节数（单条记录超过 capacity 时按此扩展）
     */
    private func rotate(minSize: Int64): Unit {
        if (readOnly) {
            throw Exception("WAL is opened read-only")
        }
        sealCurrentSegment()
        segIndex += 1
        openMmapSegment(segmentPath(pathStr, segIndex), minSize)
    }

    // ---------------- 打开 ----------------

    /**
     * 打开（或创建）WAL。
     *
     * @param capacity 每段的预分配大小，应不小于该 memtable 可能写入的编码字节数
     *                 （调用方传 arena 大小 = 2 × MemTableSize）。`<= 0` 时退化为 buffered 后端。
     * @param useMmap 是否使用 mmap 写路径（配合 `Config.MmapWAL`）。
     */
    public static func open(path: String, capacity!: Int64 = 0, useMmap!: Bool = true): WAL {
        let p = Path(path)
        let dir = p.parent
        if (dir.toString() != "" && !exists(dir)) {
            Directory.create(dir, recursive: true)
        }

        let mmapMode = useMmap && capacity > 0
        let wal = WAL(path, if (mmapMode) { capacity } else { 0 })

        if (mmapMode) {
            let segs = scanSegments(path)
            if (segs.isEmpty()) {
                wal.segIndex = 0
                wal.openMmapSegment(path, 0)
            } else {
                let last = segs[segs.size - 1]
                wal.segIndex = last
                wal.openMmapSegment(segmentPath(path, last), 0)
                // 末段已写满：直接开新段，避免后续写入立即触发换段判定
                if (wal.writeOffset >= wal.capacity) {
                    wal.rotate(0)
                }
            }
        } else {
            let f = File(p, ReadWrite)
            wal.file = Some(f)
            wal.buf = Some(BufferedOutputStream<File>(f, 65536))
            wal.writeOffset = f.length
        }

        return wal
    }

    /**
     * 只读打开（恢复期读取用，不写入、不截断、不创建）。
     * mmap 模式下映射长度取**实际文件长度**，避免映射超出文件末尾导致访问越界。
     */
    public static func openForRead(path: String, useMmap!: Bool = true): WAL {
        // 只读恢复：不创建、不映射、不保留可写句柄；readAll 时按段只读映射实际长度。
        // 这样 close 天然无副作用（不 seal/不截断），也避免长期持有预分配段的映射。
        WAL(path, 0, readOnly: true)
    }

    // ---------------- 写 ----------------

    public func write(key: Array<Byte>, valueEncoded: Array<Byte>): Unit {
        if (readOnly) {
            throw Exception("WAL is opened read-only")
        }
        let entry = LogEntry(key, valueEncoded)
        let encoded = entry.encode()
        let need = Int64(encoded.size)

        lock.lock()
        try {
            if (mmap.isSome()) {
                // 段写满即换段：单条超过 capacity 时新段按需放大，保证一定能写入
                if (writeOffset + need > capacity) {
                    rotate(need)
                }
                let m = mmap ?? throw Exception("WAL not open for write")
                m.write(encoded, writeOffset)
                writeOffset += need
                return
            }
            let b = buf ?? throw Exception("WAL not open for write")
            b.write(encoded)
            writeOffset += need
        } finally {
            lock.unlock()
        }
    }

    /**
     * 批量追加：整批只取一次锁，连续条目合并成**一块连续内存**一次映射写
     * （分组提交的 WAL 侧）。
     *
     * 批内按条目边界切段：单条记录不允许跨段，放不下就先把已攒条目落进当前段、
     * rotate 到新段继续。崩溃时 replay 的 scanValidLength 仍按条目边界截断。
     *
     * 实现要点：直接按算好的总长度分配一块 chunk、逐字段 copyTo 写入并增量算 CRC——
     * 不用 `ArrayList<Byte>` 逐字节追加（旧实现每字节约一次容器写入，是写路径的瓶颈）。
     */
    public func writeBatch(keys: ArrayList<Array<Byte>>, values: ArrayList<Array<Byte>>): Unit {
        if (readOnly) {
            throw Exception("WAL is opened read-only")
        }
        if (keys.size == 0) {
            return
        }
        lock.lock()
        try {
            if (mmap.isNone() && buf.isNone()) {
                throw Exception("WAL not open for write")
            }
            var chunkStart: Int64 = 0
            var chunkBytes: Int64 = 0
            var i: Int64 = 0
            while (i < keys.size) {
                let entrySize = Int64(entrySize(keys[i], values[i]))
                if (chunkBytes > 0 && writeOffset + chunkBytes + entrySize > capacity) {
                    writeBatchChunk(keys, values, chunkStart, i, chunkBytes)
                    chunkStart = i
                    chunkBytes = 0
                }
                if (writeOffset + entrySize > capacity) {
                    rotate(entrySize)
                }
                chunkBytes += entrySize
                i++
            }
            if (chunkBytes > 0) {
                writeBatchChunk(keys, values, chunkStart, keys.size, chunkBytes)
            }
        } finally {
            lock.unlock()
        }
    }
    
    private func entrySize(key: Array<Byte>, value: Array<Byte>): UInt32 {
        UInt32(9 + key.size + value.size + 4)
    }
    
    /** 把 [start, end) 的条目编码进一块连续内存并一次写出（调用方持 lock）。 */
    private func writeBatchChunk(keys: ArrayList<Array<Byte>>, values: ArrayList<Array<Byte>>,
                                 start: Int64, end: Int64, totalBytes: Int64): Unit {
        let chunk = Array<Byte>(totalBytes, repeat: 0)
        var off: Int64 = 0
        for (j in start..end) {
            let key = keys[j]
            let value = values[j]
            let keyLen = UInt32(key.size)
            let valLen = UInt32(value.size)
            chunk[off] = UInt8(keyLen & 0xFF)
            chunk[off + 1] = UInt8((keyLen >> 8) & 0xFF)
            chunk[off + 2] = UInt8((keyLen >> 16) & 0xFF)
            chunk[off + 3] = UInt8((keyLen >> 24) & 0xFF)
            chunk[off + 4] = UInt8(valLen & 0xFF)
            chunk[off + 5] = UInt8((valLen >> 8) & 0xFF)
            chunk[off + 6] = UInt8((valLen >> 16) & 0xFF)
            chunk[off + 7] = UInt8((valLen >> 24) & 0xFF)
            key.copyTo(chunk, 0, off + 8, key.size)
            value.copyTo(chunk, 0, off + 8 + Int64(key.size), value.size)
            let metaOff = off + 8 + Int64(key.size) + Int64(value.size)
            chunk[metaOff] = 0 // WAL 层 meta 恒 0（与 LogEntry(key, value).encode() 一致）
            let crc = CRC32C()
            crc.write(chunk[off..(off + 8)])
            crc.write(key)
            crc.write(value)
            crc.write(chunk[metaOff..(metaOff + 1)])
            let checksum = crc.sum32()
            let crcOff = metaOff + 1
            chunk[crcOff] = UInt8(checksum & 0xFF)
            chunk[crcOff + 1] = UInt8((checksum >> 8) & 0xFF)
            chunk[crcOff + 2] = UInt8((checksum >> 16) & 0xFF)
            chunk[crcOff + 3] = UInt8((checksum >> 24) & 0xFF)
            off += Int64(entrySize(key, value))
        }
        if (let Some(m) <- mmap) {
            m.write(chunk, writeOffset)
        } else if (let Some(b) <- buf) {
            b.write(chunk)
        } else {
            throw Exception("WAL not open for write")
        }
        writeOffset += totalBytes
    }
    
    /**
     * 落盘缓冲。mmap 后端写即入映射、无用户态缓冲，此方法为空操作（语义保持，调用方无需分支）。
     */
    public func flush(): Unit {
        if (readOnly) {
            return
        }
        if (mmap.isSome()) {
            return
        }
        lock.lock()
        try {
            if (let Some(b) <- buf) {
                b.flush()
            }
        } finally {
            lock.unlock()
        }
    }

    /**
     * 同步到持久介质。mmap 后端 = `msync(MS_SYNC)`（等价 fsync）；buffered 后端 = 刷新缓冲
     * （v1.x 语义：仅交给内核，不做 fsync）。
     */
    public func sync(): Unit {
        if (readOnly) {
            return
        }
        lock.lock()
        try {
            if (let Some(m) <- mmap) {
                m.sync()
                return
            }
            if (let Some(b) <- buf) {
                b.flush()
            }
        } finally {
            lock.unlock()
        }
    }

    // ---------------- 读 ----------------

    /**
     * 读取一段：返回 (条目, 有效长度)。
     *
     * 预分配段的尾部是 0 填充：全 0 头的条目 CRC 必然不匹配，因此会在该处停止——
     * 这正是崩溃后"只恢复已写部分"的既有语义。
     */
    private func decodeSegment(segPath: String, mapped: ?MmapFile, isCurrent: Bool): (ArrayList<LogEntry>, Int64) {
        var data: Array<Byte>
        if (isCurrent) {
            if (let Some(m) <- mapped) {
                let total = m.size
                if (total <= 0) {
                    return (ArrayList<LogEntry>(), 0)
                }
                // 段按 capacity 稀疏预分配，映射大小 = 容量：**不能整段读入**，
                // 否则分配量随容量走（容量较大时直接 OOM）。先分块扫描出有效长度再读该段。
                let valid = scanValidLength(m, total)
                if (valid <= 0) {
                    return (ArrayList<LogEntry>(), 0)
                }
                data = m.read(0, valid)
            } else {
                return (ArrayList<LogEntry>(), 0)
            }
        } else {
            // 历史段：临时只读映射，避免长期占用虚拟地址空间
            if (!exists(Path(segPath))) {
                return (ArrayList<LogEntry>(), 0)
            }
            let f = File(Path(segPath), Read)
            let len = f.length
            f.close()
            if (len <= 0) {
                return (ArrayList<LogEntry>(), 0)
            }
            let rm = MmapFile(segPath, len, readOnly: true)
            // 未正常 seal 的段（崩溃残留）文件长度仍是预分配容量，同样只读有效部分
            let valid = scanValidLength(rm, len)
            let d = if (valid > 0) {
                rm.read(0, valid)
            } else {
                Array<Byte>()
            }
            rm.close()
            data = d
        }
        return decodeEntries(data, Int64(data.size))
    }

    public func readAll(): ArrayList<LogEntry> {
        lock.lock()

        try {
            let entries = ArrayList<LogEntry>()

            if (readOnly) {
                // 只读恢复：逐段按只读映射读取有效长度（含多段、主段 0 字节而数据在 `.1`）。
                // 段内顺序追加，段间保持写入先后；坏尾按既有语义截断。
                for (i in scanSegments(pathStr)) {
                    let (parsed, _) = decodeSegment(segmentPath(pathStr, i), Option<MmapFile>.None, false)
                    entries.add(all: parsed)
                }
                return entries
            }

            if (mmap.isSome()) {
                // 逐段按序拼接：段内顺序追加，段间保持写入先后
                for (i in 0..(segIndex + 1)) {
                    let segPath = segmentPath(pathStr, i)
                    let isCurrent = (i == segIndex)
                    let (parsed, validLen) = decodeSegment(segPath, mmap, isCurrent)
                    entries.add(all: parsed)
                    if (isCurrent) {
                        // 末段的 writeOffset 收敛为有效长度，供后续追加使用
                        writeOffset = validLen
                    }
                }
                return entries
            }

            if (let Some(b) <- buf) {
                b.flush()
            }
            let f = file ?? throw Exception("WAL file not open")
            let fileLength = f.length
            if (fileLength == 0) {
                return entries
            }
            f.seek(SeekPosition.Begin(0))
            let data = Array<Byte>(fileLength, repeat: 0)
            let bytesRead = f.read(data)
            if (bytesRead != fileLength) {
                throw Exception("Failed to read complete WAL file: got ${bytesRead}, expected ${fileLength}")
            }
            let (parsed, _) = decodeEntries(data, fileLength)
            return parsed
        } finally {
            lock.unlock()
        }
    }

    /**
     * 按顺序解码条目，遇到第一个解码/校验失败即停止（等价"尾部截断"）。
     * 返回 (条目列表, 成功解析的字节数)。
     *
     * `entrySize <= 0` 的防御用于杜绝解码器返回零长度时可能造成的死循环。
     */
    /** 从字节数组读小端 u32。 */
    private func u32At(data: Array<Byte>, offset: Int64): UInt32 {
        UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8) |
            (UInt32(data[offset + 2]) << 16) | (UInt32(data[offset + 3]) << 24)
    }

    /**
     * 扫描映射段的有效数据长度。
     *
     * 段按 capacity 稀疏预分配，后部是 0 填充：全 0 头的条目 CRC 必然不匹配，扫描在该处
     * 停止——与 `decodeEntries` 的「尾部截断」语义一致。**必须按块读取**：内存占用为
     * O(块大小 + 单条记录)，不随段容量增长；整段读入会在容量较大时直接 OOM。
     *
     * `earlyExit` 只用于判「段里有没有条目」（`hasValidEntriesOnDisk`）：解出第一条即返回，
     * 不必扫完整个有效前缀——崩溃残留的段可能是容量大小，全扫一遍纯属浪费。
     */
    private func scanValidLength(m: MmapFile, total: Int64, earlyExit!: Bool = false): Int64 {
        // 判空只关心第一条记录：块开小一点（记录跨块时走下面的「单条读取」分支按准确长度重读），
        // 让「容量大小但全是 0」的残留段只需读几 KB，而不是 1MB 块。
        var chunkSize: Int64 = 1 << 20
        if (earlyExit) {
            chunkSize = 4096
        }
        var valid: Int64 = 0
        var blockStart: Int64 = 0
        while (blockStart < total) {
            let remain = total - blockStart
            let n = if (remain > chunkSize) { chunkSize } else { remain }
            let block = m.read(blockStart, n)
            var p: Int64 = 0
            var stop = false
            while (true) {
                let avail = Int64(block.size) - p
                if (avail < 13) {
                    break
                }
                let keyLen = u32At(block, p)
                let valLen = u32At(block, p + 4)
                let entrySize = 13 + Int64(keyLen) + Int64(valLen)
                if (entrySize <= 13) {
                    stop = true
                    break
                }
                if (avail < entrySize) {
                    break
                }
                let slice = block[p..(p + entrySize)]
                try {
                    let (_, decoded) = LogEntry.decode(slice, 0)
                    if (decoded != entrySize) {
                        stop = true
                        break
                    }
                } catch (e: Exception) {
                    stop = true
                    break
                }
                p += entrySize
                if (earlyExit) {
                    return valid + p
                }
            }
            if (p > 0) {
                valid += p
                blockStart += p
            }
            if (stop) {
                break
            }
            if (p > 0) {
                continue
            }
            // 块首条不完整（跨块或单条大于块）：按头部长度单条读取，保证仍能前进
            if (Int64(block.size) < 13) {
                break
            }
            let keyLen = u32At(block, 0)
            let valLen = u32At(block, 4)
            let entrySize = 13 + Int64(keyLen) + Int64(valLen)
            if (entrySize <= 13 || blockStart + entrySize > total) {
                break
            }
            let one = m.read(blockStart, entrySize)
            try {
                let (_, decoded) = LogEntry.decode(one, 0)
                if (decoded != entrySize) {
                    break
                }
            } catch (e: Exception) {
                break
            }
            valid += entrySize
            blockStart += entrySize
            if (earlyExit) {
                return valid
            }
        }
        return valid
    }

    private func decodeEntries(data: Array<Byte>, length: Int64): (ArrayList<LogEntry>, Int64) {
        let entries = ArrayList<LogEntry>()
        var offset: Int64 = 0
        while (offset + 9 <= length) {
            try {
                let (entry, entrySize) = LogEntry.decode(data, offset)
                if (entrySize <= 0) {
                    println("[badger] WAL decode returned non-positive size at offset ${offset}/${length}, truncating rest of WAL")
                    break
                }
                entries.add(entry)
                offset += entrySize
            } catch (e: Exception) {
                // 解码失败按 WAL 尾部截断处理：不再解析剩余字节（语义不变），
                // 但必须留痕——否则被丢掉的这段写记录在恢复后毫无痕迹。
                println("[badger] WAL decode failed at offset ${offset}/${length}, truncating rest of WAL: " + e.toString())
                break
            }
        }
        return (entries, offset)
    }

    // ---------------- 恢复 ----------------

    protected func replay(mt: MemTable): Unit {
        // 恢复期标记：期间 mt.put 不回写 WAL（数据本就来自 WAL；重写还会撞上
        // 段容量上限——残留段可能大于本 memtable 的 capacity）
        mt.beginReplay()
        try {
            replayEntries(mt)
        } finally {
            mt.endReplay()
        }
    }

    private func replayEntries(mt: MemTable): Unit {
        let entries = readAll()

        var pendingTxnEntries = ArrayList<(Array<Byte>, ValueStruct)>()
        var lastTxnTs: UInt64 = 0

        for (entry in entries) {
            let vs = ValueStruct.decode(entry.value)

            if (vs.isFinTxn()) {
                let txnTs = parseTs(entry.key)
                if (txnTs == lastTxnTs) {
                    // 整事务原子恢复（评审 P2-3）：任一条目写失败（超限/arena 满）
                    // → 丢弃整个事务，不再恢复其余条目。此前逐条跳过会让失败事务的
                    // 部分数据"复活"，与"失败必报"语义矛盾。启动不崩仍由外层容错保证。
                    var txnFailed = false
                    for ((key, value) in pendingTxnEntries) {
                        if (txnFailed) {
                            continue
                        }
                        let cleanVs = value.clearTxnMarks()
                        try {
                            mt.put(key, cleanVs)
                        } catch (e: Exception) {
                            // 整事务丢弃是刻意的原子性选择（失败事务不许部分复活），
                            // 但"失败必报"：不打印则这次数据丢失在恢复期完全不可见。
                            txnFailed = true
                            println("[badger] WAL replay: txn put failed, dropping whole txn (ts=${txnTs}): " + e.toString())
                        }
                    }
                }
                pendingTxnEntries.clear()
                lastTxnTs = 0
            } else if (vs.isTxnEntry()) {
                let txnTs = parseTs(entry.key)
                if (lastTxnTs == 0) {
                    lastTxnTs = txnTs
                    pendingTxnEntries.add((entry.key, vs))
                } else if (txnTs == lastTxnTs) {
                    pendingTxnEntries.add((entry.key, vs))
                } else {
                    pendingTxnEntries.clear()
                    lastTxnTs = txnTs
                    pendingTxnEntries.add((entry.key, vs))
                }
            } else {
                if (lastTxnTs != 0) {
                    pendingTxnEntries.clear()
                    lastTxnTs = 0
                }
                try {
                    mt.put(entry.key, vs)
                } catch (e: Exception) {
                    // 单条坏数据（超限/容器满）跳过，其余继续恢复
                    // （跳过语义不变，但必须留痕：否则这条数据静默丢失，事后无法归因）
                    println("[badger] WAL replay: skip bad entry (keyLen=${entry.key.size}): " + e.toString())
                }
            }
        }
    }

    // ---------------- 关闭 / 删除 ----------------

    /**
     * 关闭：同步落盘 → 解除映射 → 截断回收（把每段预分配的稀疏空间缩回实际写入长度）。
     * 截断必须在 munmap 之后，否则已解除的映射区再被访问会 SIGBUS。
     */
    public func close(): Unit {
        if (readOnly) {
            return
        }
        lock.lock()

        try {
            if (mmap.isSome()) {
                // 历史段在换段时已封口并截断，这里只需收尾当前段
                sealCurrentSegment()
                return
            }
            if (let Some(b) <- buf) {
                b.flush()
            }
            if (let Some(f) <- file) {
                f.close()
                file = None
            }
            buf = None
        } finally {
            lock.unlock()
        }
    }

    public func delete(): Unit {
        if (readOnly) {
            return
        }
        lock.lock()

        try {
            if (mmap.isSome()) {
                if (let Some(m) <- mmap) {
                    m.close()
                }
                mmap = None
                if (let Some(f) <- file) {
                    f.close()
                    file = None
                }
            } else {
                if (let Some(b) <- buf) {
                    b.flush()
                }
                if (let Some(f) <- file) {
                    f.close()
                    file = None
                }
                buf = None
            }

            // 删除所有段（与开库回收遗留空 WAL 共用同一份实现）
            deleteSegmentFiles(pathStr)
        } finally {
            lock.unlock()
        }
    }

    public func path(): String {
        return pathStr
    }

    /**
     * 删除某个 WAL 的全部段（`<base>`、`<base>.1` …）。
     *
     * 「WAL 段怎么删」只有这一处实现：正常路径是 flush 出队后 `MemTable.decrRef` →
     * `WAL.delete`；开库回收遗留的空 WAL 也走这里。两处各写一份删除逻辑，段命名规则
     * 一变就会漏删——漏掉的正是「空 WAL 越积越多」这类问题。
     */
    internal static func deleteSegmentFiles(base: String): Unit {
        var i: Int64 = 0
        while (exists(Path(segmentPath(base, i)))) {
            remove(Path(segmentPath(base, i)))
            i += 1
        }
    }

    /**
     * 盘上是否还有**可恢复条目**（只读判断：不建 memtable、不预分配、不改文件内容）。
     *
     * 用途：开库时判废遗留 WAL。判据只能是「能不能解出条目」，不能是文件大小——
     *
     * - mmap 后端开库即把段 `ftruncate` 到 capacity，崩溃残留通常是**容量大小的稀疏全零
     *   文件**，`size == 0` 判据覆盖不到；为这种文件建 replay memtable 的代价是每份至少
     *   一个 `AtomicStorage` 段（8192 × MAX_HEIGHT 个原子对象），几百份同时驻留会 OOM；
     * - 段按需换段，主段可能被 seal 成 0 字节而数据在 `<base>.1`（首条记录大于段容量时
     *   `rotate` 先封口主段），按大小判空还会删掉唯一的数据副本。
     *
     * 逐段只读映射 + `scanValidLength(earlyExit: true)`：全零段在第一条记录就 CRC 失配，
     * 代价是一次映射读取，与段容量无关。
     */
    internal static func hasValidEntriesOnDisk(path: String): Bool {
        let probe = WAL(path, 0)
        for (idx in scanSegments(path)) {
            let segPath = segmentPath(path, idx)
            let f = File(Path(segPath), Read)
            let len = f.length
            f.close()
            if (len <= 0) {
                continue
            }
            var valid: Int64 = 0
            // 只读映射：不 ftruncate、不建缓冲，纯判空
            let mapped = MmapFile(segPath, len, readOnly: true)
            try {
                valid = probe.scanValidLength(mapped, len, earlyExit: true)
            } finally {
                mapped.close()
            }
            if (valid > 0) {
                return true
            }
        }
        return false
    }
}
