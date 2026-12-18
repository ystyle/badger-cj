package badgercj.db

import std.fs.*

/**
 * Unix 目录锁（Linux / macOS）：对数据目录本身的 fd 做 flock。
 *
 * - 读写打开：`LOCK_EX | LOCK_NB`
 * - 只读打开：`LOCK_SH | LOCK_NB`
 * - 锁属于 open file description：同进程再次打开同一目录也会冲突；fd 关闭即释放
 * - 进程被 SIGKILL / 崩溃 / 断电：内核关闭 fd，锁自动释放，无残留需要清理
 * - 不创建/不删除任何文件（`LOCK` 只是写打开写入的诊断信息）
 */

// open 是 varargs（见 cangjie-mem「foreign func 声明 varargs 函数必须用 ...」）
@When[os != "Windows"]
@FastNative
foreign func open(pathname: CPointer<UInt8>, flags: Int32, ...): Int32

@When[os != "Windows"]
@FastNative
foreign func close(fd: Int32): Int32

@When[os != "Windows"]
@FastNative
foreign func flock(fd: Int32, operation: Int32): Int32

@When[os != "Windows"]
@FastNative
foreign func fcntl(fd: Int32, cmd: Int32, ...): Int32

@When[os == "Linux"]
@FastNative
foreign func __errno_location(): CPointer<Int32>

@When[os == "macOS"]
@FastNative
foreign func __error(): CPointer<Int32>

@When[os == "Linux"]
private unsafe func currentErrno(): Int32 {
    __errno_location().read()
}

@When[os == "macOS"]
private unsafe func currentErrno(): Int32 {
    __error().read()
}

// EAGAIN / EWOULDBLOCK（Linux 11；macOS 35）
@When[os == "Linux"]
private func lockWouldBlockErrno(): Int32 {
    11
}

@When[os == "macOS"]
private func lockWouldBlockErrno(): Int32 {
    35
}

// Linux/macOS 一致：LOCK_SH=1、LOCK_EX=2、LOCK_NB=4
@When[os != "Windows"]
private const DIR_LOCK_SH: Int32 = 1

@When[os != "Windows"]
private const DIR_LOCK_EX: Int32 = 2

@When[os != "Windows"]
private const DIR_LOCK_NB: Int32 = 4

// F_SETFD=2、FD_CLOEXEC=1（Linux/macOS 一致）
@When[os != "Windows"]
private const DIR_LOCK_F_SETFD: Int32 = 2

@When[os != "Windows"]
private const DIR_LOCK_FD_CLOEXEC: Int32 = 1

// O_RDONLY=0（Linux/macOS 一致）
@When[os != "Windows"]
private const DIR_LOCK_O_RDONLY: Int32 = 0

@When[os != "Windows"]
private func cStringBytes(s: String): Array<Byte> {
    let bytes = s.toArray()
    let out = Array<Byte>(bytes.size + 1, repeat: 0)
    bytes.copyTo(out, 0, 0, bytes.size)
    out
}

@When[os != "Windows"]
protected class DirLock {
    private let dir: String
    private let key: String
    private let readOnly: Bool
    private var fd: Int32
    private var released: Bool

    private init(dir: String, key: String, readOnly: Bool, fd: Int32) {
        this.dir = dir
        this.key = key
        this.readOnly = readOnly
        this.fd = fd
        this.released = false
    }

    public static func acquire(dir: String, readOnly: Bool): DirLock {
        let key = acquireProcessDirLock(dir, readOnly)
        try {
            let cbytes = cStringBytes(dir)
            var fd: Int32 = -1
            unsafe {
                let handle = acquireArrayRawData(cbytes)
                fd = open(handle.pointer, DIR_LOCK_O_RDONLY, 0u32)
                releaseArrayRawData(handle)
            }
            if (fd < 0) {
                throw BadgerException.ioError("cannot open data directory for locking: ${dir}")
            }
            var fcntlRet: Int32 = 0
            unsafe {
                fcntlRet = fcntl(fd, DIR_LOCK_F_SETFD, DIR_LOCK_FD_CLOEXEC)
            }
            if (fcntlRet < 0) {
                unsafe { close(fd) }
                throw BadgerException.ioError("cannot set close-on-exec on data directory lock: ${dir}")
            }
            let op = (if (readOnly) { DIR_LOCK_SH } else { DIR_LOCK_EX }) | DIR_LOCK_NB
            var ret: Int32 = 0
            unsafe {
                ret = flock(fd, op)
            }
            if (ret != 0) {
                let err = unsafe { currentErrno() }
                unsafe { close(fd) }
                if (err == lockWouldBlockErrno()) {
                    throw BadgerException.directoryLocked(dir, readDirLockInfo(dir))
                }
                throw BadgerException.ioError("flock failed (errno=${err}): ${dir}")
            }
            if (!readOnly) {
                writeDirLockInfo(dir)
            }
            DirLock(dir, key, readOnly, fd)
        } catch (e: Exception) {
            releaseProcessDirLock(key, readOnly)
            throw e
        }
    }

    public func release(): Unit {
        if (released) {
            return
        }
        released = true
        if (fd >= 0) {
            unsafe { close(fd) }
            fd = -1
        }
        releaseProcessDirLock(key, readOnly)
    }

    public func isReleased(): Bool {
        released
    }
}
