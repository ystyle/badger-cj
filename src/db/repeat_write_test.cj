package badgercj.db

import std.unittest.*
import std.unittest.testmacro.*
import std.fs.*
import std.collection.*
import badgercj.table.CompressionType

// 同一 key 反复写入（值较大 → 多版本跨 block）后的读路径护栏：
//
// 数据一直在盘上，错的是**读**：块索引只存「每块首条」，多版本被拆到相邻 block 时，
// findBlock 若停在组中段的块，块内下界 seek 只能看到偏旧的版本（「读到倒数第几条」）。
@Test
class RepeatWriteTest {

    func payloadOf(n: Int64, pad: Int64): Array<Byte> {
        let filler = String(Array<Rune>(pad, repeat: r'A'))
        ("版本" + n.toString() + "：" + filler).toArray()
    }

    func openAt(dir: String): Badger {
        Badger.open(Config(dir: dir, memTableSize: 256 * 1024u64)
            .withSyncWrites(true).withCompression(CompressionType.None))
    }

    // 形态：先放一个 900B 的相邻 key，让目标 key 的多版本组从块中间开始；
    // 关库重开后 get 必须是**最新**那一版。
    @TestCase
    func testNewestVersionVisibleAfterReopen(): Unit {
        let dir = "/tmp/badger_rw_newest"
        if (exists(Path(dir))) { remove(Path(dir), recursive: true) }
        let db = openAt(dir)
        db.updateOrThrow({ txn =>
            txn.set("repeat_row:meta:schema".toArray(),
                String(Array<Rune>(900, repeat: r'S')).toArray())
        })
        var n: Int64 = 1
        while (n <= 10) {
            let filler = String(Array<Rune>(1400, repeat: r'A'))
            let v = "{\"id\":\"k1\",\"payload\":\"版本" + n.toString() + "：" + filler + "\"}"
            db.updateOrThrow({ txn => txn.set("repeat_row:primary:k1".toArray(), v.toArray()) })
            n++
        }
        db.close()
        let db2 = openAt(dir)
        let got = db2.get("repeat_row:primary:k1".toArray()).getOrThrow()
        let text = String.fromUtf8(got.value)
        db2.close()
        remove(Path(dir), recursive: true)
        @Expect(text.contains("版本10："), true)
    }

    // 每个版本都必须能按「它自己的 ts」精确读回（snapshot / managed 读走的同一条路）。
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