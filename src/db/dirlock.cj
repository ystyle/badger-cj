package badgercj.db

import std.fs.*
import std.env.getProcessId

/**
 * 目录锁的诊断信息（`<dir>/LOCK`）。
 *
 * 该文件只用于冲突报错时告诉用户"谁占着"，**不参与判活**：锁的正确性完全由
 * 内核文件锁（Unix flock / Windows LockFileEx）保证；文件内容缺失、损坏、过期都忽略。
 */
protected func readDirLockInfo(dir: String): String {
    let p = Path(dir + "/LOCK")
    if (!exists(p)) {
        return ""
    }
    try {
        let text = String.fromUtf8(File.readFrom(p)).trimAscii()
        return text
    } catch (e: Exception) {
        return ""
    }
}

/** 写锁持有者信息（仅写打开、且仅在拿到独占锁后调用；只读打开永不写）。失败可忽略。 */
protected func writeDirLockInfo(dir: String): Unit {
    try {
        File.writeTo(Path(dir + "/LOCK"), ("pid=" + getProcessId().toString() + "\n").toArray())
    } catch (e: Exception) {
        // 诊断信息不是锁的一部分，写失败不影响正确性
    }
}
