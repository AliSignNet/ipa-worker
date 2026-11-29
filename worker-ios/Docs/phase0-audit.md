# Phase 0 参考源码审计记录

- 参考仓库：`https://github.com/pxx917144686/APP`
- 审计提交：`194a9e5c6a3f13b56acbcc1873992a579e62d3c8`
- 审计范围：`APP/Vendor/FairPlayedCore/*`、`APP/Services/Decrypt/*`、`APP/Services/Download/*`、`APP/Services/Store/*`
- 审计方式：静态阅读源码（未运行设备侧流程）

## 1. 许可证结论

| 组件 | 许可证 | 结论 |
| --- | --- | --- |
| 仓库根（APP 主工程） | Unlicense（README 声明） | 可商用、可修改，保留声明即可 |
| `Vendor/AppleAuth` | MIT | 可商用 |
| `Vendor/GRDB.swift` | MIT | 可商用 |
| `Vendor/ZIPFoundation` | MIT | 可商用 |
| `Services/TestFlight/IPadnKit` | GPL-2.0 | **不使用**，避免传染性许可 |

注意：仓库根目录没有 `LICENSE` 文件，只有 README 的 Unlicense 声明。正式商用前建议向仓库作者取得书面确认，并把该提交冻结为内部基线。

## 2. 提取清单

保留并改造（已复制到 `Core/Sources/FairPlayedCore`）：

- `fpcore.c/.h`：Mach-O 解析、`mremap_encrypted` 调用、解密校验、按文件解密。
- `FPBridge.c/.h`：目录遍历、目标统计、解包/打包桥接。
- `zipio.c/.h`：ZIP 读写（自带实现，无第三方依赖，仅依赖 zlib）。

不提取：

- 全部 SwiftUI 页面、本地任务队列（`DecryptInbox`）、签名/分享/OTA 安装服务；
- `ForgeLocalInstallServer`、`Signing*`、`LoopbackServer` 等会引入安装服务器密钥的模块；
- `IPadnKit`（GPL-2.0）；
- 任何预编译 `dylib/.so/.wasm` 与仓库内的密钥、证书。

## 3. 核心机制确认

- 解密依赖私有系统调用 489（`mremap_encrypted`），仅 `__arm64__ && TARGET_OS_IPHONE` 分支有效，其他平台返回 `ENOTSUP`。
- 依赖 `LC_ENCRYPTION_INFO(_64)` 中的 `cryptoff/cryptsize/cryptid`，处理后需把 `cryptid` 写回 0。
- 依赖 `dynamic-codesigning`（`MAP_JIT`）运行条件；缺失时任何页面都无法解密。
- 多架构仅处理 `CPU_TYPE_ARM64` 切片，`FP_MAX_SLICES = 8`。
- `SINF` 复制依赖 `SC_Info/Manifest.plist` 的 `SinfPaths` / `SinfReplicationPaths`。

结论：方案第 3.1 节的硬件前置条件成立，且必须在真机验证，Windows/macOS 模拟器与 CI 无法替代。

## 4. 必须修复的安全问题

以下问题在参考实现中存在，提取版本已修改，不在 Worker 中保留原行为：

1. **无解压体积/数量上限**：可被 Zip Bomb 打满磁盘。已增加条目数、单条目、总解压体积、压缩比上限。
2. **未拒绝反斜杠**：`a\..\b` 在部分解包器上会绕过路径检查。已统一拒绝 `\`。
3. **父目录符号链接逃逸**：原实现只对最终文件用 `O_NOFOLLOW`，中间目录若是符号链接仍可写出工作区。已在创建目录时逐级 `lstat` 拒绝符号链接组件。
4. **特殊文件未显式拒绝**：仅识别 `S_IFLNK`，其余类型落入普通文件分支。已只允许普通文件/目录/符号链接。
5. **符号链接目标校验过宽**：`strstr("..")` 会误伤合法名，也会放过 `a/../..` 这类组合。已改为逐段解析并限制在任务目录内。
6. **`..` 检查只认 `/` 分隔**，未处理重复分隔符与长度上限。
7. **输出未验证**：参考实现只检查“文件存在”，失败项会产出 `-PARTIAL` 文件。Worker 改为结构化结果 + 独立验证器，`partial` 一律视为失败。
8. **`fp_parse` 边界**：`sizeofcmds` 上限已有，但 `slice_off + slice_size` 与文件大小的关系依赖调用方。已在 Worker 侧增加文件大小与偏移校验。

## 5. 尚未验证（阻塞项）

- 真机 `dynamic-codesigning` 是否可用；
- App Group 是否可写；
- 授权样本 IPA 能否完整解密并通过校验；
- 解密耗时与内存峰值是否满足单任务预算。

以上任一项失败时，Worker 只能停留在本地调试阶段，不得接入主站任务队列。
