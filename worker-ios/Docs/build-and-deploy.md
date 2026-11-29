# worker-ios 构建与部署

## 环境要求

- macOS + Xcode 15 及以上；
- XcodeGen（`brew install xcodegen`）；
- 一台 arm64 真机（iPhone/iPad），iOS 15+；
- 该设备具备可执行内存（dynamic-codesigning）签名条件，否则解密链路无法工作。

Windows 只能编辑源码，不能编译、签名或运行 iOS Worker。

## 生成工程

```bash
cd worker-ios
xcodegen generate
open IPAWorker.xcodeproj
```

在 Xcode 中把 `WorkerApp/WorkerApp.entitlements` 的 App Group 改成你账号下真实存在的分组，并同步修改
`Core/Sources/WorkerCore/WorkerConstants.swift` 的 `appGroupIdentifier`。

`WorkerCore` 也可以单独验证：

```bash
cd worker-ios/Core
swift test
```

## 配置

App 只读取 `Documents/worker-config.json`，仓库内不保存真实令牌：

```json
{
  "apiBaseURL": "https://worker-api.example.com",
  "enrollmentToken": "由管理员一次性签发",
  "allowsInsecureHTTP": false,
  "ipaInputHosts": []
}
```

- `ipaInputHosts` 为空时只允许 `app_store` 输入（Phase 4）；联调期把主站存储域名填进来才启用 `ipa_url`。
- `allowsInsecureHTTP` 仅限本机/内网联调，生产必须为 `false`。

## 签名

- `dynamic-codesigning` 不是普通 entitlement，需要按参考工程的签名方式处理；未满足时自检会报
  `DEVICE_CAPABILITY_MISSING`，Worker 不会领取任务。
- 生产包不要包含 `get-task-allow`。

## 安装与恢复

1. 首次安装后手动打开 App，确认自检四项（app_group / executable_memory / arm64 / os_version_supported）均为 1；
2. 在 App 内点击“启动”，Worker 注册成功后进入“等待任务”；
3. 设备重启或 App 崩溃后，重新打开即可：未完成目录由 `IPAWorkspace.purgeStale` 清理，检查点只用于排错，
   重启后必须先通过心跳确认租约仍然有效；
4. 系统升级后必须重新跑一次授权样本回归，再接入任务队列。

## 目录

- `worker-ios/WorkerApp`：运维 UI 与配置加载；
- `worker-ios/Core/Sources/FairPlayedCore`：提取并加固的 C 核心；
- `worker-ios/Core/Sources/WorkerCore`：协议、任务、解密、存储；
- `worker-ios/Core/Tests`：纯逻辑与输出验证测试；
- `worker-ios/Docs/phase0-audit.md`：参考源码审计结论。
