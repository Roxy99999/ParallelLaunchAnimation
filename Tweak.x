// ParallelLaunchAnimation — v3.0.1 紧急安全版
//
// v3.0 摘走系统可复用视图 SBReusableSnapshotItemContainer，导致 SpringBoard
// 视图树错乱、反复崩溃重载（日志里 v3.0 loaded 出现三次），应用无法打开。
//
// 本版【不 hook 任何方法、不创建任何窗口、不碰任何系统视图】。
// 插件加载后只写一行日志，系统行为完全恢复原生。
// 作用：覆盖安装 v3.0 后让手机立刻恢复正常。
//
// 并行动画功能已停用。设置页保留，开关状态不影响本版（本版永远不干预）。

#import <Foundation/Foundation.h>
#include <stdio.h>

static void PLAWriteLine(const char *line) {
    const char *paths[] = {
        "/var/jb/var/mobile/PLA_v301.log",
        "/var/jb/var/mobile/Documents/PLA_v301.log",
        "/var/jb/tmp/PLA_v301.log",
    };
    for (unsigned i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
        FILE *f = fopen(paths[i], "a");
        if (f) { fputs(line, f); fputc('\n', f); fclose(f); return; }
    }
}

__attribute__((constructor)) static void PLAInit(void) {
    @autoreleasepool {
        PLAWriteLine("=== PLA v3.0.1 SAFE MODE loaded: no hooks, system untouched ===");
    }
}
