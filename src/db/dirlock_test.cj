package badgercj.db

import std.unittest.*
import std.unittest.testmacro.*
import std.fs.*
import std.time.*
import std.process.{launch, ProcessRedirect}

/**
 * 进程目录锁测试：独占/共享语义、同进程重复打开、打开失败释放锁、
 * 跨进程持有与 SIGKILL 后内核自动释放。
 */
@Test
class DirLockTest {

    private func baseConfig(dir: String): Config {
        Config(dir: dir, memTableSize: 64 * 1024u64, vlogFileSize: 64 * 1024u64)
    }

    private func expectLockError(fn: () -> Unit): ?BadgerException {
        try {
            fn()
            None
        } catch (e: BadgerException) {
            Some(e)
        } catch (e: Exception) {
            None
        }
    }

    private func expectLocked(fn: () -> Unit, what: String): Unit {
        let err = expectLockError(fn)
        @Assert(err.isSome(), true)
        if (let Some(e) <- err) {
            @Assert(e.code == ErrorCode.DirectoryLocked, true)
            println("[lock] ${what} blocked: ${e.message}")
        } else {
            @Fail("${what} did not throw BadgerException")
        }
    }

    private func seed(dir: String): Unit {
        cleanupDir(dir)
        let db = Badger.open(baseConfig(dir))
        db.updateOrThrow({ txn => txn.set("k".toArray(), "v".toArray()) })
        db.close()
    }

    @TestCase
    func testExclusiveAndSharedSemantics(): Unit {
        let dir = "/tmp/badger_lock_semantics"
        seed(dir)
        let opt = baseConfig(dir)

        let rw1 = Badger.open(opt)
        expectLocked({ => let _ = Badger.open(opt) }, "second RW open")
        expectLocked({ => let _ = Badger.open(opt.withReadOnly(true)) }, "RO open while RW")
        expectLocked({ => let _ = Badger.open(baseConfig(dir + "/.")) }, "RW open via path alias")
        rw1.close()

        let ro1 = Badger.open(opt.withReadOnly(true))
        let ro2 = Badger.open(opt.withReadOnly(true))
        @Assert(ro1.isReadOnly(), true)
        expectLocked({ => let _ = Badger.open(opt) }, "RW open while RO holds")
        ro1.close()
        ro2.close()

        // 全部只读关闭后写打开恢复可用
        let rw2 = Badger.open(opt)
        @Assert(rw2.get("k".toArray()).isSome(), true)
        rw2.close()
        cleanupDir(dir)
    }

    @TestCase
    func testFailedOpenReleasesLock(): Unit {
        let dir = "/tmp/badger_lock_failed_open"
        cleanupDir(dir)
        Directory.create(Path(dir), recursive: true)
        let formatPath = dir + "/FORMAT"
        File.writeTo(Path(formatPath), "format=999\nfeatures=\n".toArray())

        let err = expectLockError({ => let _ = Badger.open(baseConfig(dir)) })
        @Assert(err.isSome(), true)
        if (let Some(e) <- err) {
            @Assert(e.code == ErrorCode.InvalidConfig, true)
        }

        // 修正 FORMAT 后可以再次打开（证明上一次失败路径释放了目录锁）
        File.writeTo(Path(formatPath), "format=1\nfeatures=\n".toArray())
        let db = Badger.open(baseConfig(dir))
        @Assert(db.get("missing".toArray()).isNone(), true)
        db.close()
        cleanupDir(dir)
    }

    private func helperPath(): String {
        let unixPath = "target/release/bin/badgercj.examples.lock_holder"
        if (exists(Path(unixPath))) {
            return unixPath
        }
        unixPath + ".exe"
    }

    @TestCase
    func testCrossProcessLockAndKillRelease(): Unit {
        let dir = "/tmp/badger_lock_cross_proc"
        let ready = "/tmp/badger_lock_cross_proc_ready"
        cleanupDir(dir)
        if (exists(Path(ready))) {
            remove(Path(ready))
        }
        let exe = helperPath()
        @Assert(exists(Path(exe)), true)
        let proc = launch(exe, [dir, "rw", ready],
            stdIn: ProcessRedirect.Inherit,
            stdOut: ProcessRedirect.Inherit,
            stdErr: ProcessRedirect.Inherit)

        var waited = 0
        while (!exists(Path(ready)) && waited < 500) {
            sleep(Duration.millisecond * 20)
            waited++
        }
        @Assert(exists(Path(ready)), true)

        let opt = baseConfig(dir)
        expectLocked({ => let _ = Badger.open(opt) }, "parent RW while child holds")
        expectLocked({ => let _ = Badger.open(opt.withReadOnly(true)) }, "parent RO while child holds")

        // 强杀子进程：内核关闭句柄/释放锁，下一次打开无需等待任何 TTL
        proc.terminate(force: true)
        let waitFut = spawn { proc.wait() }
        waitFut.get(Duration.second * 10)

        // Windows 进程退出信号到达与锁句柄关闭之间可能有极短窗口，给一小段收敛时间
        var dbOpt: ?Badger = None
        var tries = 0
        while (dbOpt.isNone() && tries < 100) {
            try {
                dbOpt = Some(Badger.open(opt))
            } catch (e: BadgerException) {
                match (e.code) {
                    case ErrorCode.DirectoryLocked =>
                        if (tries == 99) {
                            throw e
                        }
                    case _ => throw e
                }
                sleep(Duration.millisecond * 20)
            }
            tries++
        }
        let db = match (dbOpt) {
            case Some(d) => d
            case None => throw BadgerException.directoryLocked(dir, "")
        }
        @Assert(db.get("missing".toArray()).isNone(), true)
        db.close()
        remove(Path(ready))
        cleanupDir(dir)
    }
}
