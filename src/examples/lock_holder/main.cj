package badgercj.examples.lock_holder

import std.env.*
import std.fs.*
import std.time.*
import badgercj.db.*

// 目录锁跨进程测试辅助：打开数据目录并持有锁，写 ready 文件后等待父进程杀掉。
// 用法：lock_holder <dir> <rw|ro> <ready-file>
main(args: Array<String>): Int64 {
    if (args.size < 3) {
        println("usage: lock_holder <dir> <rw|ro> <ready-file>")
        return 2
    }
    let dir = args[0]
    let mode = args[1]
    let ready = args[2]
    var opt = Config(dir: dir, memTableSize: 64 * 1024u64,
        vlogFileSize: 64 * 1024u64)
    if (mode == "ro") {
        opt = opt.withReadOnly(true)
    }
    let db = Badger.open(opt)
    File.writeTo(Path(ready), "LOCKED".toArray())
    // 等父进程 kill：最长 24h，避免 while(true) 被编译器告警
    var i = 0
    while (i < 86400) {
        sleep(Duration.second)
        i++
    }
    db.close()
    0
}
