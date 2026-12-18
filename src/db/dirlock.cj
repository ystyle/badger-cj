package badgercj.db

import std.fs.*
import std.env.getProcessId
import std.collection.HashMap
import std.sync.Mutex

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

// —— 进程内同一路径的锁表 ——
//
// OS 锁负责跨进程互斥；这层负责同一进程内重复打开时的确定性报错（Unix flock 的
// open-file-description 语义与 Windows LockFileEx 对同进程第二个句柄的行为不完全一致），
// 并按 canonicalize 后的路径归并 `dir` / `dir/.` / 符号链接等别名。
private class DirLockProcessState {
    var exclusive: Bool = false
    var shared: Int64 = 0
}

private let dirLockProcessMutex = Mutex()
private let dirLockProcessStates = HashMap<String, DirLockProcessState>()

protected func acquireProcessDirLock(dir: String, readOnly: Bool): String {
    let key = try {
        canonicalize(Path(dir)).toString()
    } catch (e: Exception) {
        dir
    }
    synchronized(dirLockProcessMutex) {
        let state = match (dirLockProcessStates.get(key)) {
            case Some(s) => s
            case None =>
                let s = DirLockProcessState()
                dirLockProcessStates[key] = s
                s
        }
        if (state.exclusive || (!readOnly && state.shared > 0)) {
            throw BadgerException.directoryLocked(dir, readDirLockInfo(dir))
        }
        if (readOnly) {
            state.shared++
        } else {
            state.exclusive = true
        }
    }
    key
}

protected func releaseProcessDirLock(key: String, readOnly: Bool): Unit {
    synchronized(dirLockProcessMutex) {
        match (dirLockProcessStates.get(key)) {
            case Some(state) =>
                if (readOnly) {
                    if (state.shared > 0) {
                        state.shared--
                    }
                } else {
                    state.exclusive = false
                }
                if (state.shared <= 0 && !state.exclusive) {
                    dirLockProcessStates.remove(key)
                }
            case None => ()
        }
    }
}
