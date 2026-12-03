# CLAUDE.md

本仓库的构建方式、代码组织、实现约束与验证流程见 `AGENTS.md`，修改前请先阅读。

@AGENTS.md

最易被简化的三条（详见 `AGENTS.md`「实现约束」）：

1. 控制通道由 SDP 解析，不得固定为 28 —— 不同机型为 `miwear`/ch28 或 `xiaoai`/ch24
2. 电量在主进程之外读取 —— `batteryPercentSingle` 为进程级缓存，须使用 `--battery-json` 子进程
3. 菜单栏项目通过 `item.length = 0` 隐藏 —— 不使用 `isVisible`
