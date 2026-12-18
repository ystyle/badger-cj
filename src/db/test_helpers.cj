package badgercj.db

import std.fs.*
import std.io.*

public func bytesToString(bytes: Array<Byte>): String {
    String.fromUtf8(bytes)
}

public func cleanupDir(path: String): Unit {
    if (exists(Path(path))) {
        remove(Path(path), recursive: true)
    }
}

// —— 数据文件检查辅助（持久化 / 崩溃恢复测试用）——
//
// 用途：持久化验证分两层——
//   ① 读层：close → reopen → get 命中（数据语义完整）；
//   ② 数据文件层：目录里真实存在 .sst / MANIFEST / WAL，且数量与生命周期符合预期
//      （落盘时机、WAL 清理、空库不产文件等），防止"只在内存里自洽、从未真正落盘"
//      的假持久化（issue: flush-no-persist-oom-mcp-hang 教训）。
// 命名带 test 前缀，避免与业务代码顶层函数冲突。

// 统计目录内指定后缀（".sst"/".mem"/".vlog"）的文件数；目录不存在返回 0
public func testCountFilesWithSuffix(dir: String, suffix: String): Int64 {
    if (!exists(Path(dir))) {
        return 0
    }
    var count: Int64 = 0
    for (entry in Directory.readFrom(Path(dir))) {
        if (entry.name.endsWith(suffix)) {
            count++
        }
    }
    count
}

// 文件字节数；不存在返回 0
public func testFileBytesSize(path: String): Int64 {
    if (!exists(Path(path))) {
        return 0
    }
    let f = File(path, Read)
    let len = f.length
    f.close()
    len
}

// 目录文件快照 "name=size,..."（诊断打印用）
public func testDirFileSnapshot(dir: String): String {
    if (!exists(Path(dir))) {
        return "[]"
    }
    var result = "["
    var first = true
    for (entry in Directory.readFrom(Path(dir))) {
        let p = Path(dir + "/" + entry.name)
        var size: Int64 = 0
        if (exists(p)) {
            let f = File(p, Read)
            size = f.length
            f.close()
        }
        if (!first) {
            result += ","
        }
        result += "${entry.name}=${size}"
        first = false
    }
    result += "]"
    result
}

// —— 崩溃模拟辅助（目录锁落地后）——
//
// 目录锁禁止"同一目录开两个 Badger"（包含模拟崩溃的测试）。真实的 kill -9 场景里，
// 旧进程的锁随进程死亡由内核释放，磁盘上是当时的文件快照。测试里等价做法：
// 在旧实例仍持有锁时把目录复制成快照 → 正常 close 旧实例（释放锁）→ 用快照覆盖原目录
// → 再打开即等价于崩溃后重启。注意只适用于小目录（WAL/VLog 按实际文件读，大稀疏文件会很慢）。
public func testCopyDir(src: String, dst: String): Unit {
    if (exists(Path(dst))) {
        remove(Path(dst), recursive: true)
    }
    Directory.create(Path(dst), recursive: true)
    for (entry in Directory.readFrom(Path(src))) {
        let sp = "${src}/${entry.name}"
        let dp = "${dst}/${entry.name}"
        if (entry.isDirectory()) {
            testCopyDir(sp, dp)
        } else if (entry.name == "LOCK") {
            // 目录锁文件是瞬态元数据：Windows 上被强制字节锁占据，其他句柄读会失败；
            // 快照后的重新打开会重建它，不需要复制。
        } else if (entry.name.endsWith(".vlog")) {
            // VLog 段按 maxFileSize（默认 1GB）稀疏预分配；测试里绝大多数值为空。
            // 探首 64KB 全 0 = 没有任何有效条目 → 写成空文件（逻辑内容等价，避免整段读入 OOM）。
            let f = File(Path(sp), Read)
            let length = f.length
            let probeLen = if (length > 64 * 1024) { 64 * 1024 } else { length }
            var n: Int64 = 0
            let probe = Array<Byte>(if (probeLen > 0) { probeLen } else { 1 }, repeat: 0)
            if (probeLen > 0) {
                n = f.read(probe)
            }
            f.close()
            var nonZero = false
            for (i in 0..n) {
                if (probe[i] != 0) {
                    nonZero = true
                    break
                }
            }
            if (nonZero) {
                File.writeTo(Path(dp), File.readFrom(Path(sp)))
            } else {
                File.writeTo(Path(dp), Array<Byte>())
            }
        } else {
            let data = File.readFrom(Path(sp))
            File.writeTo(Path(dp), data)
        }
    }
}

public func testCrashSnapshotAndClose(dir: String, db: Badger): Unit {
    let tmp = "${dir}_crash_snapshot"
    if (exists(Path(tmp))) {
        remove(Path(tmp), recursive: true)
    }
    testCopyDir(dir, tmp)
    db.close()
    if (exists(Path(dir))) {
        remove(Path(dir), recursive: true)
    }
    testCopyDir(tmp, dir)
    remove(Path(tmp), recursive: true)
}
