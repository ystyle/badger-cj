package badgercj.db

import std.fs.*

/**
 * Windows 目录锁：持久化 `<dir>/LOCK` 文件 + LockFileEx。
 *
 * Windows 不能对目录句柄做字节锁，也不支持共享锁的目录打开语义，因此用 sidecar 文件：
 * - 读写打开：`LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY`
 * - 只读打开：`LOCKFILE_FAIL_IMMEDIATELY`（共享锁，可多只读共存）
 * - 锁在 offset 0 起的 1 字节（Windows 字节锁是 mandatory：其它进程读该文件会被拒，
 *   错误文案里的持有者诊断信息可能读不到——只是少了提示，不影响锁正确性）
 * - 句柄关闭 / 进程被杀：内核释放锁；文件本身不删除（避免删后换 inode 绕过）
 */

private const W_GENERIC_READ: UInt32 = 0x80000000u32
private const W_GENERIC_WRITE: UInt32 = 0x40000000u32
private const W_FILE_SHARE_READ: UInt32 = 0x00000001u32
private const W_FILE_SHARE_WRITE: UInt32 = 0x00000002u32
private const W_OPEN_ALWAYS: UInt32 = 4u32
private const W_FILE_ATTRIBUTE_NORMAL: UInt32 = 0x80u32
private const W_LOCKFILE_FAIL_IMMEDIATELY: UInt32 = 0x00000001u32
private const W_LOCKFILE_EXCLUSIVE_LOCK: UInt32 = 0x00000002u32
private const W_ERROR_LOCK_VIOLATION: UInt32 = 33u32
private const W_LOCK_OFFSET: UInt32 = 0u32

@When[os == "Windows"]
@C
protected struct DirLockOverlapped {
    var internalField: UIntNative = 0
    var internalHighField: UIntNative = 0
    var offset: UInt32 = 0
    var offsetHigh: UInt32 = 0
    var hEvent: CPointer<Unit> = CPointer<Unit>()
}

@When[os == "Windows"]
@FastNative
foreign func CreateFileW(lpFileName: CPointer<UInt16>, dwDesiredAccess: UInt32, dwShareMode: UInt32,
    lpSecurityAttributes: CPointer<Unit>, dwCreationDisposition: UInt32, dwFlagsAndAttributes: UInt32,
    hTemplateFile: CPointer<Unit>): CPointer<Unit>

@When[os == "Windows"]
@FastNative
foreign func LockFileEx(hFile: CPointer<Unit>, dwFlags: UInt32, dwReserved: UInt32,
    nNumberOfBytesToLockLow: UInt32, nNumberOfBytesToLockHigh: UInt32,
    lpOverlapped: CPointer<DirLockOverlapped>): Int32

@When[os == "Windows"]
@FastNative
foreign func UnlockFileEx(hFile: CPointer<Unit>, dwReserved: UInt32,
    nNumberOfBytesToUnlockLow: UInt32, nNumberOfBytesToUnlockHigh: UInt32,
    lpOverlapped: CPointer<DirLockOverlapped>): Int32

@When[os == "Windows"]
@FastNative
foreign func CloseHandle(hObject: CPointer<Unit>): Int32

@When[os == "Windows"]
@FastNative
foreign func GetLastError(): UInt32

@When[os == "Windows"]
private func wrapUtf16(s: String): Array<UInt16> {
    let bytes = s.toArray()
    let n = bytes.size
    var count: Int64 = 0
    var i: Int64 = 0
    while (i < n) {
        let b = UInt32(bytes[i])
        if ((b & UInt32(0x80)) == UInt32(0)) {
            i += 1
        } else if ((b & UInt32(0xE0)) == UInt32(0xC0)) {
            i += 2
        } else if ((b & UInt32(0xF0)) == UInt32(0xE0)) {
            i += 3
        } else {
            i += 4
            count += 1
        }
        count += 1
    }
    let result = Array<UInt16>(count + 1, repeat: UInt16(0))
    i = 0
    var j: Int64 = 0
    while (i < n) {
        let b0 = UInt32(bytes[i])
        if ((b0 & UInt32(0x80)) == UInt32(0)) {
            result[j] = UInt16(b0)
            i += 1
        } else if ((b0 & UInt32(0xE0)) == UInt32(0xC0)) {
            let b1 = UInt32(bytes[i + 1])
            let cp = (b0 & UInt32(0x1F)) << 6 | (b1 & UInt32(0x3F))
            result[j] = UInt16(cp)
            i += 2
        } else if ((b0 & UInt32(0xF0)) == UInt32(0xE0)) {
            let b1 = UInt32(bytes[i + 1])
            let b2 = UInt32(bytes[i + 2])
            let cp = (b0 & UInt32(0x0F)) << 12 | (b1 & UInt32(0x3F)) << 6 | (b2 & UInt32(0x3F))
            result[j] = UInt16(cp)
            i += 3
        } else {
            let b1 = UInt32(bytes[i + 1])
            let b2 = UInt32(bytes[i + 2])
            let b3 = UInt32(bytes[i + 3])
            let cp = (b0 & UInt32(0x07)) << 18 | (b1 & UInt32(0x3F)) << 12 |
                (b2 & UInt32(0x3F)) << 6 | (b3 & UInt32(0x3F))
            let cp2 = cp - UInt32(0x10000)
            result[j] = UInt16(UInt32(0xD800) | (cp2 >> 10))
            j += 1
            result[j] = UInt16(UInt32(0xDC00) | (cp2 & UInt32(0x3FF)))
            i += 4
        }
        j += 1
    }
    result
}

@When[os == "Windows"]
protected class DirLock {
    private let dir: String
    private let key: String
    private let readOnly: Bool
    private var handle: CPointer<Unit>
    private var released: Bool

    private init(dir: String, key: String, readOnly: Bool, handle: CPointer<Unit>) {
        this.dir = dir
        this.key = key
        this.readOnly = readOnly
        this.handle = handle
        this.released = false
    }

    public static func acquire(dir: String, readOnly: Bool): DirLock {
        let key = acquireProcessDirLock(dir, readOnly)
        try {
            let lockPath = dir + "/LOCK"
            let path16 = wrapUtf16(lockPath)
            var handle = CPointer<Unit>()
            var createErr: UInt32 = 0
            unsafe {
                let pathHandle = acquireArrayRawData(path16)
                // OPEN_ALWAYS：只读时若 LOCK 缺失会创建 0 字节元数据文件（设计文档 §5.4 例外）
                handle = CreateFileW(CPointer<UInt16>(pathHandle.pointer),
                    W_GENERIC_READ | W_GENERIC_WRITE,
                    W_FILE_SHARE_READ | W_FILE_SHARE_WRITE,
                    CPointer<Unit>(), W_OPEN_ALWAYS, W_FILE_ATTRIBUTE_NORMAL, CPointer<Unit>())
                // GetLastError 必须紧跟 API 调用后读取：releaseArrayRawData/println 等可能覆盖它
                if (handle.isNull()) {
                    createErr = GetLastError()
                }
                releaseArrayRawData(pathHandle)
            }
            if (handle.isNull()) {
                throw BadgerException.ioError("cannot open lock file '${lockPath}' (winerr=${createErr})")
            }
            let flags = W_LOCKFILE_FAIL_IMMEDIATELY |
                (if (readOnly) { 0u32 } else { W_LOCKFILE_EXCLUSIVE_LOCK })
            var ovItem = DirLockOverlapped()
            ovItem.offset = W_LOCK_OFFSET
            ovItem.offsetHigh = 0
            let ov = Array<DirLockOverlapped>(1, repeat: ovItem)
            var lockRet: Int32 = 0
            var lockErr: UInt32 = 0
            unsafe {
                let ovHandle = acquireArrayRawData(ov)
                lockRet = LockFileEx(handle, flags, 0, 1, 0, ovHandle.pointer)
                if (lockRet == 0) {
                    lockErr = GetLastError()
                }
                releaseArrayRawData(ovHandle)
            }
            if (lockRet == 0) {
                unsafe { CloseHandle(handle) }
                if (lockErr == W_ERROR_LOCK_VIOLATION) {
                    throw BadgerException.directoryLocked(dir, readDirLockInfo(dir))
                }
                throw BadgerException.ioError("LockFileEx failed on '${lockPath}' (winerr=${lockErr})")
            }
            if (!readOnly) {
                writeDirLockInfo(dir)
            }
            DirLock(dir, key, readOnly, handle)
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
        if (!handle.isNull()) {
            var ovItem = DirLockOverlapped()
            ovItem.offset = W_LOCK_OFFSET
            ovItem.offsetHigh = 0
            let ov = Array<DirLockOverlapped>(1, repeat: ovItem)
            unsafe {
                let ovHandle = acquireArrayRawData(ov)
                UnlockFileEx(handle, 0, 1, 0, ovHandle.pointer)
                releaseArrayRawData(ovHandle)
                CloseHandle(handle)
            }
            handle = CPointer<Unit>()
        }
        releaseProcessDirLock(key, readOnly)
    }

    public func isReleased(): Bool {
        released
    }
}
