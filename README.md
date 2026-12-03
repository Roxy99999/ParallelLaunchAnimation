# 并行动画 · 验证版（v0.1）

目标：实现安卓（小米 / iQOO / vivo）那种「点图标 A 启动 → 立刻回桌面 → 再点图标 B 时，A 的放大动画不消失、继续播完」的效果。

**这一版不实现效果，只收集真机证据**。它不会改变任何系统行为：所有被替换的方法都原样调用原实现，不改参数、不阻断、不提前返回。

## 为什么先做验证版

iOS 的启动放大动画是 `SBIconZoomAnimator` → `SBHomeScreenIconTransitionAnimator` → `SBUIAnimationController` → `SBToAppsWorkspaceTransaction` 这条事务链的一部分。「回桌面后动画立刻消失」是系统事务状态机的设计，不是 bug。要让它继续播，必须先知道真机上到底是哪一步、以什么参数触发了取消。

本地能拿到的 SpringBoard 二进制是 iOS 14 时代的，不能直接当成 iOS 15.4.1 的事实。所以本版在启动时把所有候选方法逐个验证：方法是否存在、参数个数是否匹配、返回值是否为 void，只有三项全通过才替换，否则跳过并写进日志。

## 安装后怎么测

1. 安装 deb，回到桌面（本版不需要注销，但需要 SpringBoard 重新加载 tweak；按你的习惯注销一次用户空间即可）。
2. 确认屏幕顶部没有报错，正常点开任意一个 App。
3. 在放大动画还没播完时立刻上滑回桌面。
4. 马上再点另一个 App 图标。
5. 重复 3~4 次。屏幕顶部若短暂出现黄色 `PLA xxx` 标签，说明对应的打断方法被调用了。

## 怎么取日志

日志文件：`/var/mobile/Documents/PLA_debug.log`

用文件管理器（Filza 等）打开并复制全文发回即可。日志包含：

- 加载时的 iOS 版本、各个候选类是否存在、每个候选方法的真实类型编码；
- `SBUIAnimationController` 等类的关键 ivar 名称与类型；
- 每次打断调用的：类名、方法名、`self` 的真实类、reason 参数；
- 那一刻窗口树里所有 Zoom / Animator / IconView 视图的类名、frame、alpha、hidden、anchorPoint。

有了这些，正式版就能在准确的时机抓取动画视图，不必再猜类名和签名。

## 安全设计

- 不用 Logos `%hook`，用 `method_setImplementation`，替换前校验方法存在 + 参数个数 + void 返回。
- 每个替换函数第一行就调用原 IMP（日志与提示在原调用之前，不影响参数与时序语义）。
- 不 hook 任何 ABI 不确定的方法；`cancelTransition:withCompletionSpeed:completionCurve:` 这类只做只读类型探测。

## 构建

GitHub Actions（macOS + Theos），rootless，`arm64` + `arm64e` 双架构。署名 `Roxy99999`。
