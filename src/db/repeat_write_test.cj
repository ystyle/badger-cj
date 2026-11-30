package badgercj.db

import std.unittest.*
import std.unittest.testmacro.*
import std.collection.*
import std.fs.*
import badgercj.table.CompressionType

// 反复写同一个 key / 多 key 混写之后，读回的必须是自己那条的值。
//
// 这一组用例是给「关库重开之后读到旧版本」这个缺陷留的复现与护栏：
// 数据确实写进了 SST（用例直接扫 SST 里的字面量验证），但读路径返回的是**第 4 新**的版本，
// 与写入总量无关（10/20/30 版都落后 3 版）。
//
// 比较一律用完整字符串：`版本1` 是 `版本10` 的前缀，按前缀比会误判（诊断时踩过）。
@Test
class RepeatWriteTest {

    func payloadOf(n: Int64, pad: Int64): Array<Byte> {
        let filler = String(Array<Rune>(pad, repeat: r'A'))
        ("版本" + n.toString() + "：" + filler).toArray()
    }

    func versionOf(payload: String): String {
        let runes = payload.toRuneArray()
        var i = Int64(0)
        while (i + 2 < runes.size) {
            if (runes[i] == r'版' && runes[i + 1] == r'本') {
                let sb = StringBuilder()
                var j = i + 2
                while (j < runes.size && runes[j] != r'：') { sb.append(runes[j]); j++ }
                return sb.toString()
            }
            i++
        }
        "?"
    }

    func containsBytes(hay: Array<Byte>, needle: Array<Byte>): Bool {
        if (needle.size == 0 || hay.size < needle.size) { return false }
        var i: Int64 = 0
        while (i + needle.size <= hay.size) {
            var j: Int64 = 0
            var hit = true
            while (j < needle.size) {
                if (hay[i + j] != needle[j]) { hit = false; break }
                j++
            }
            if (hit) { return true }
            i++
        }
        false
    }

    func openAt(dir: String): Badger {
        Badger.open(Config(dir: dir, memTableSize: 256 * 1024u64)
            .withSyncWrites(true).withCompression(CompressionType.None))
    }

    // ---- 以下是目前通过的护栏（简单形态下没问题） ----

    @TestCase
    func testSameKeyLatestWinsAfterReopen(): Unit {
        let dir = "/tmp/badger_rw_samekey"
        if (exists(Path(dir))) { remove(Path(dir), recursive: true) }
        let db = openAt(dir)
        for (n in 1..=10) {
            db.updateOrThrow({ txn => txn.set("k1".toArray(), payloadOf(n, 1400)) })
        }
        db.close()
        let db2 = openAt(dir)
        let got = String.fromUtf8(db2.get("k1".toArray()).getOrThrow().value)
        db2.close()
        remove(Path(dir), recursive: true)
        @Expect(got == String.fromUtf8(payloadOf(10, 1400)), true)
    }

    @TestCase
    func testDifferentKeysEachOwnValue(): Unit {
        let dir = "/tmp/badger_rw_diffkeys"
        if (exists(Path(dir))) { remove(Path(dir), recursive: true) }
        let db = openAt(dir)
        for (n in 1..=10) {
            db.updateOrThrow({ txn => txn.set(("k" + n.toString()).toArray(), payloadOf(n, 1400)) })
        }
        db.close()
        let db2 = openAt(dir)
        let bad = ArrayList<String>()
        for (n in 1..=10) {
            let got = String.fromUtf8(db2.get(("k" + n.toString()).toArray()).getOrThrow().value)
            if (got != String.fromUtf8(payloadOf(n, 1400))) { bad.add("k" + n.toString()) }
        }
        db2.close()
        remove(Path(dir), recursive: true)
        @Expect(bad.size, 0)
    }

    @TestCase
    func testNewestVersionVisibleAfterReopen(): Unit {
        // 形态：同一 key 连续 10 版 + 一个相邻 key（表名:meta:schema）。
        // 数据确实在 SST 里（下面单独验证），但 get 返回的是**第 4 新**的一版。
        let dir = "/tmp/badger_rw_newest"
        if (exists(Path(dir))) { remove(Path(dir), recursive: true) }
        let db = openAt(dir)
        db.updateOrThrow({ txn =>
            txn.set("repeat_row:meta:schema".toArray(),
                String(Array<Rune>(900, repeat: r'S')).toArray()) })
        for (n in 1..=10) {
            let filler = String(Array<Rune>(1400, repeat: r'A'))
            let v = "{\"id\":\"k1\",\"payload\":\"版本" + n.toString() + "：" + filler + "\"}"
            db.updateOrThrow({ txn => txn.set("repeat_row:primary:k1".toArray(), v.toArray()) })
        }
        db.close()

        // 先证明数据在盘上：SST 里能找到最后一版的字面量
        var sstBytes = Array<Byte>(0, repeat: 0)
        for (f in Directory.readFrom(Path(dir))) {
            if (f.name.endsWith(".sst")) { sstBytes = File.readFrom(Path(dir + "/" + f.name)) }
        }
        let inSst = containsBytes(sstBytes, "版本10：".toArray())

        let db2 = openAt(dir)
        let got = String.fromUtf8(db2.get("repeat_row:primary:k1".toArray()).getOrThrow().value)
        db2.close()
        remove(Path(dir), recursive: true)
        @Expect(inSst, true)                              // 数据在 SST 里
        @Expect(versionOf(got), "10")                     // 读到的必须是最新那版
    }

    // 每个版本都必须能按「它自己的 ts」精确读回（snapshot / managed 读走的同一条路：
    // Transaction.get -> db.get(key, readTsOpt) -> TableAdapter 迭代器 seek）。
    // 修复前：多版本跨块时按中间版本的 ts 读会落到组里偏旧的一块 —— 10 个版本里有 6 个读回旧值。
    @TestCase
    func testEveryVersionReadableAtItsOwnTs(): Unit {
        let dir = "/tmp/badger_rw_exact_ts"
        if (exists(Path(dir))) { remove(Path(dir), recursive: true) }
        let db = openAt(dir)
        let versions = ArrayList<UInt64>()
        var n: Int64 = 1
        while (n <= 10) {
            let v = payloadOf(n, 1400)
            db.updateOrThrow({ txn => txn.set("k1".toArray(), v) })
            versions.add(db.get("k1".toArray()).getOrThrow().version)
            n++
        }
        db.close()

        let db2 = openAt(dir)
        var i: Int64 = 0
        while (i < versions.size) {
            let got = db2.get("k1".toArray(), readTsOpt: Some(versions[i]))
            @Assert(got.isSome(), true)
            if (let Some(vs) <- got) {
                @Expect(String.fromUtf8(vs.value), String.fromUtf8(payloadOf(i + 1, 1400)))
            }
            i++
        }
        db2.close()
        remove(Path(dir), recursive: true)
    }
}
