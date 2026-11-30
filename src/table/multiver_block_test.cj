package badgercj.table

import std.unittest.*
import std.unittest.testmacro.*
import std.collection.*

// 同一 user key 的多版本被拆到相邻 block 时，块定位的两条硬要求：
//
// ① **精确命中**：块首 key 也是合法查询目标（Table.get / 精确 ts 读）。组起点回溯只能
//    发生在「key 落在块首之前」的情况，不能把「key 恰好等于块首」也往左推——那会让
//    块内下界 seek 解不出该 key，直接静默 miss。
// ② **下界落点**：readTs 大于组内全部版本时，seek 必须落在组**最早**的那一块，否则
//    只能看到组里偏旧的版本（值大 → 每块只装几条 → 多版本必然跨块）。
@Test
class MultiVersionBlockTest {

    // 存储 key = userKey + 8 字节「ts 取反」大端（与写入路径 keyWithTs 同构）
    func storageKey(userKey: Array<Byte>, ts: UInt64): Array<Byte> {
        let out = Array<Byte>(userKey.size + 8, repeat: 0)
        var i = 0
        while (i < userKey.size) {
            out[i] = userKey[i]
            i++
        }
        let inv = 0xFFFFFFFFFFFFFFFFu64 ^ ts
        var b = 0
        while (b < 8) {
            out[userKey.size + b] = UInt8((inv >> UInt64((7 - b) * 8)) & 0xFF)
            b++
        }
        out
    }

    // 40 版同 key、900B 值（每块约 4 条）→ 组必然跨 8 个块
    func buildSingleGroup(): Table {
        let builder = TableBuilder(blockSize: 4096, bloomFalsePositive: 0.01)
        let userKey = "kk".toArray()
        var v: UInt64 = 40
        while (v >= 1) {
            builder.add(storageKey(userKey, v),
                ValueStruct(Array<Byte>(900, repeat: UInt8(v % 256)), version: v))
            if (v == 1) {
                break
            }
            v--
        }
        Table(1, builder.finish())
    }

    @TestCase
    func testExactGetOfBlockFirstKeys(): Unit {
        let table = buildSingleGroup()
        @Assert(table.numBlocks() > 1, true)
        var i: Int64 = 0
        var checked: Int64 = 0
        while (i < table.numBlocks()) {
            let blockFirst = table.getOffsetKey(i)
            match (table.get(blockFirst)) {
                case Some(_) => checked++
                case None => @Fail("块 ${i} 的块首 key 精确 get 失败（组起点回溯把落点推离了目标块）")
            }
            i++
        }
        // 组跨越多个块 ⇒ 不止一个块首 key 被检查（少于 2 个说明夹具没造出跨块形态）
        @Assert(checked >= 2, true)
    }

    @TestCase
    func testLowerBoundSeekLandsOnGroupStart(): Unit {
        let table = buildSingleGroup()
        let userKey = "kk".toArray()
        let seekKey = storageKey(userKey, 1000)  // 比组内所有版本都新
        let idx = table.findBlock(seekKey)
        @Assert(idx, 0)
        let iter = table.blockIterator(idx)
        iter.seek(seekKey)
        @Assert(iter.isValid(), true)
        @Assert(iter.key(), storageKey(userKey, 40))
    }

    // 组从上一块**中间**开始（前面有别的 user key 占位）：回溯判据必须看上一块的末条，
    // 只看块首会把这里判成「不同组」而停在偏旧的那一块
    @TestCase
    func testLowerBoundSeekWhenGroupStartsMidBlock(): Unit {
        let builder = TableBuilder(blockSize: 4096, bloomFalsePositive: 0.01)
        var j: Int64 = 0
        while (j < 3) {
            builder.add(storageKey(("aa" + j.toString()).toArray(), 1),
                ValueStruct(Array<Byte>(900, repeat: 7u8), version: 1))
            j++
        }
        let userKey = "kk".toArray()
        var v: UInt64 = 10
        while (v >= 1) {
            builder.add(storageKey(userKey, v),
                ValueStruct(Array<Byte>(900, repeat: UInt8(v % 256)), version: v))
            if (v == 1) {
                break
            }
            v--
        }
        let table = Table(1, builder.finish())
        let seekKey = storageKey(userKey, 1000)
        let idx = table.findBlock(seekKey)
        let iter = table.blockIterator(idx)
        iter.seek(seekKey)
        @Assert(iter.isValid(), true)
        @Assert(iter.key(), storageKey(userKey, 10))
    }
}