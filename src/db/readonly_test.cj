package badgercj.db

import std.unittest.*
import std.unittest.testmacro.*
import std.fs.*
import std.collection.*
import badgercj.table.*

/**
 * 只读模式测试：目录不变性、WAL 内存重放、VLog 不截断、写 API 拒绝。
 *
 * 目录快照比较用「文件名 + 大小 + 内容 FNV 摘要」；测试都使用很小的
 * MemTableSize / VLogFileSize，避免触碰真实的 1GB 预分配文件。
 */
@Test
class ReadOnlyTest {

    private func dirDigest(dir: String): String {
        let names = ArrayList<String>()
        for (entry in Directory.readFrom(Path(dir))) {
            // LOCK 是目录锁元数据；Windows 上只读打开可能补建 0 字节 LOCK（设计文档 §5.4 例外）
            if (entry.name == "LOCK") {
                continue
            }
            names.add(entry.name)
        }
        names.sort()
        let sb = StringBuilder()
        for (name in names) {
            let data = File.readFrom(Path(dir + "/" + name))
            var h1: UInt64 = 0
            var h2: UInt64 = 0
            for (b in data) {
                h1 = (h1 + UInt64(b)) % 1000000007u64
                h2 = (h2 * 131u64 + UInt64(b)) % 1000000007u64
            }
            sb.append("${name}:${data.size}:${h1}:${h2};")
        }
        sb.toString()
    }

    private func smallConfig(dir: String): Config {
        Config(dir: dir, memTableSize: 64 * 1024u64,
            vlogFileSize: 64 * 1024u64, valueThreshold: 1024u64)
    }

    private func seedDb(dir: String): Unit {
        let db = Badger.open(smallConfig(dir))
        db.updateOrThrow({ txn =>
            txn.set("k1".toArray(), "v1".toArray())
            txn.set("big".toArray(), Array<Byte>(4096, repeat: 0x41))
        })
        db.flushMemTable()
        db.close()
    }

    private func expectError(fn: () -> Unit): ?BadgerException {
        try {
            fn()
            None
        } catch (e: BadgerException) {
            Some(e)
        } catch (e: Exception) {
            None
        }
    }

    private func expectReadOnly(fn: () -> Unit, what: String): Unit {
        let err = expectError(fn)
        @Assert(err.isSome(), true)
        if (let Some(e) <- err) {
            @Assert(e.code == ErrorCode.ReadOnlyDB, true)
            println("[readonly] ${what} rejected: ${e.message}")
        } else {
            @Fail("${what} did not throw BadgerException")
        }
    }

    @TestCase
    func testReadOnlyOpenDoesNotModifyDirectory(): Unit {
        let dir = "/tmp/badger_ro_unchanged"
        cleanupDir(dir)
        seedDb(dir)
        let before = dirDigest(dir)

        let ro = Badger.open(smallConfig(dir).withReadOnly(true))
        @Assert(ro.isReadOnly(), true)
        @Assert(ro.get("k1".toArray()).isSome(), true)
        @Assert(ro.get("big".toArray()).isSome(), true)
        @Assert(ro.scan("".toArray()).iterator().next().isSome(), true)
        let v = ro.view { txn => txn.get("k1".toArray()) }
        @Assert(v.isSome(), true)

        ro.close()
        @Assert(dirDigest(dir) == before, true)
        cleanupDir(dir)
    }

    @TestCase
    func testReadOnlyDoesNotCreateFormat(): Unit {
        let dir = "/tmp/badger_ro_no_format"
        cleanupDir(dir)
        seedDb(dir)
        let formatPath = dir + "/FORMAT"
        remove(Path(formatPath))
        let before = dirDigest(dir)

        let ro = Badger.open(smallConfig(dir).withReadOnly(true))
        @Assert(ro.get("k1".toArray()).isSome(), true)
        ro.close()

        @Assert(exists(Path(formatPath)), false)
        @Assert(dirDigest(dir) == before, true)
        cleanupDir(dir)
    }

    @TestCase
    func testReadOnlyKeepsOrphanSst(): Unit {
        let dir = "/tmp/badger_ro_orphan"
        cleanupDir(dir)
        seedDb(dir)
        let orphan = dir + "/999.sst"
        File.writeTo(Path(orphan), "orphan".toArray())
        let before = dirDigest(dir)

        let ro = Badger.open(smallConfig(dir).withReadOnly(true))
        @Assert(ro.get("k1".toArray()).isSome(), true)
        ro.close()

        @Assert(exists(Path(orphan)), true)
        @Assert(dirDigest(dir) == before, true)
        cleanupDir(dir)
    }

    private func runWalReplay(dir: String, mmapWAL: Bool): Unit {
        cleanupDir(dir)
        let opt = Config(dir: dir, memTableSize: 64 * 1024u64,
            vlogFileSize: 64 * 1024u64, valueThreshold: 1024u64, mmapWAL: mmapWAL)
        let db1 = Badger.open(opt)
        db1.updateOrThrow({ txn =>
            txn.set("wal_k1".toArray(), "wal_v1".toArray())
            txn.set("wal_k2".toArray(), "wal_v2".toArray())
        })
        db1.flushWAL()
        // 崩溃快照：保留 .mem 在盘上，关闭并恢复快照目录
        testCrashSnapshotAndClose(dir, db1)
        let before = dirDigest(dir)

        let ro = Badger.open(opt.withReadOnly(true))
        @Assert(ro.get("wal_k1".toArray()).isSome(), true)
        if (let Some(vs) <- ro.get("wal_k1".toArray())) {
            @Assert(vs.value, "wal_v1".toArray())
        }
        @Assert(ro.get("wal_k2".toArray()).isSome(), true)
        ro.close()

        // 只读恢复不冲刷、不删 WAL、不生成新文件
        @Assert(testCountFilesWithSuffix(dir, ".sst") == 0, true)
        @Assert(testCountFilesWithSuffix(dir, ".mem") == 1, true)
        @Assert(dirDigest(dir) == before, true)
        cleanupDir(dir)
    }

    @TestCase
    func testReadOnlyReplaysWalMmap(): Unit {
        runWalReplay("/tmp/badger_ro_wal_mmap", true)
    }

    @TestCase
    func testReadOnlyReplaysWalBuffered(): Unit {
        runWalReplay("/tmp/badger_ro_wal_buffered", false)
    }

    @TestCase
    func testReadOnlyWalReadDoesNotTruncateSegments(): Unit {
        let dir = "/tmp/badger_ro_wal_segments"
        cleanupDir(dir)
        Directory.create(Path(dir), recursive: true)
        let base = "${dir}/1.mem"
        let wal = WAL.open(base, capacity: 64, useMmap: true)
        let n: Int64 = 60
        for (i in 0..n) {
            wal.write(("k${i}").toArray(), ValueStruct(("value_${i}_padding_padding_" + i.toString()).toArray()).encode())
        }
        wal.flush()
        // 不 close：保留预分配的多段
        @Assert(exists(Path(base + ".1")), true)
        let before = dirDigest(dir)

        let rw = WAL.openForRead(base, useMmap: true)
        let entries = rw.readAll()
        rw.close()
        @Assert(entries.size, n)
        @Assert(dirDigest(dir) == before, true)
        cleanupDir(dir)
    }

    private func runVlogReadOnly(dir: String, useMmap: Bool): Unit {
        cleanupDir(dir)
        let opt = Config(dir: dir, memTableSize: 64 * 1024u64,
            vlogFileSize: 64 * 1024u64, valueThreshold: 1024u64, mmapVLog: useMmap)
        let db1 = Badger.open(opt)
        let big = Array<Byte>(4096, repeat: 0x5A)
        db1.updateOrThrow({ txn => txn.set("vlog_key".toArray(), big) })
        db1.flushWAL()
        testCrashSnapshotAndClose(dir, db1)
        let vlogSizeBefore = testFileBytesSize("${dir}/0.vlog")
        let before = dirDigest(dir)

        let ro = Badger.open(opt.withReadOnly(true))
        match (ro.get("vlog_key".toArray())) {
            case Some(vs) => @Assert(vs.value, big)
            case None => @Fail("vlog_key missing on read-only open")
        }
        ro.close()

        @Assert(testFileBytesSize("${dir}/0.vlog") == vlogSizeBefore, true)
        @Assert(dirDigest(dir) == before, true)
        cleanupDir(dir)
    }

    @TestCase
    func testReadOnlyVlogNotTruncatedMmap(): Unit {
        runVlogReadOnly("/tmp/badger_ro_vlog_mmap", true)
    }

    @TestCase
    func testReadOnlyVlogNotTruncatedFile(): Unit {
        runVlogReadOnly("/tmp/badger_ro_vlog_file", false)
    }

    @TestCase
    func testReadOnlyRejectsWrites(): Unit {
        let dir = "/tmp/badger_ro_rejects"
        cleanupDir(dir)
        seedDb(dir)
        let before = dirDigest(dir)
        let db = Badger.open(smallConfig(dir).withReadOnly(true))

        expectReadOnly({ => let _ = db.newTransaction(update: true) }, "newTransaction(update=true)")
        expectReadOnly({ => let _ = db.newTransactionAt(0, update: true) }, "newTransactionAt(update=true)")
        expectReadOnly({ => db.updateOrThrow({ txn => txn.set("x".toArray(), "y".toArray()) }) },
            "updateOrThrow")
        let entries = ArrayList<Entry>()
        entries.add(Entry("x".toArray(), "y".toArray()))
        expectReadOnly({ => db.batchSet(entries) }, "batchSet")
        expectReadOnly({ => db.batchSetAsync(entries) }, "batchSetAsync")
        expectReadOnly({ => let _ = db.newWriteBatch() }, "newWriteBatch")
        expectReadOnly({ => let _ = db.newWriteBatchAt(1) }, "newWriteBatchAt")
        expectReadOnly({ => let _ = db.getMergeOperator("mk".toArray(), { old, new => new }) },
            "getMergeOperator")
        expectReadOnly({ => db.flushMemTable() }, "flushMemTable")
        expectReadOnly({ => db.sync() }, "sync")
        expectReadOnly({ => db.compact() }, "compact")
        expectReadOnly({ => let _ = db.runVLogGC(0.5) }, "runVLogGC")
        expectReadOnly({ => db.rewriteBatch(ArrayList()) }, "rewriteBatch")
        expectReadOnly({ => db.setRaw("x".toArray(), "y".toArray(), 0, 1, 0) }, "setRaw")
        expectReadOnly({ => db.setDiscardTs(1) }, "setDiscardTs")
        expectReadOnly({ => let _ = db.getSequence("seq".toArray(), 4) }, "getSequence")
        let emptyIn = "/tmp/badger_ro_restore_input"
        File.writeTo(Path(emptyIn), [1u8])
        let f = File(Path(emptyIn), Read)
        expectReadOnly({ => db.Restore(f) }, "Restore")
        f.close()
        remove(Path(emptyIn))

        // 读 API 仍然可用
        @Assert(db.get("k1".toArray()).isSome(), true)
        @Assert(db.scan("".toArray()).iterator().next().isSome(), true)
        @Assert(db.size().LSM > 0, true)

        db.close()
        @Assert(dirDigest(dir) == before, true)
        cleanupDir(dir)
    }

    @TestCase
    func testReadOnlyConfigValidation(): Unit {
        let missing = "/tmp/badger_ro_missing_dir"
        cleanupDir(missing)
        let err = expectError({ => let _ = Badger.open(Config(dir: missing).withReadOnly(true)) })
        @Assert(err.isSome(), true)
        @Assert(exists(Path(missing)), false)

        let bad = expectError({ =>
            let _ = Badger.open(Config(dir: "", inMemory: true).withReadOnly(true))
        })
        @Assert(bad.isSome(), true)
        if (let Some(e) <- bad) {
            @Assert(e.code == ErrorCode.InvalidConfig, true)
        }
    }
}
