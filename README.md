# PocketAgent

> 基于 Flutter 的个人 AI Agent 应用（Android）。一套预设（Base URL + API Key + 模型 ID）即可驱动，
> 支持 OpenAI 兼容与 Anthropic 双协议，不绑定任何模型厂商。

## 功能

- **智能对话**：多轮上下文、流式输出、思考模式、长会话压缩、断点恢复
- **Agent 引擎**：意图分析、工具调用链、循环熔断、状态持久化
- **任务中心**：一次性 / 周期 / 倒计时任务，独立任务线程、执行记录与失败重试。**仅在 App 运行期间由 30 秒轮询执行**，不注册系统闹钟、不常驻后台；过期任务按“补跑一次 / 跳过并记录”策略处理
- **工具系统**：87 个工具，按 `basic / file / map / phone / trend / mcp` 分组按需激活
- **记忆系统**：结构化 `memory.md` + 检索，自改进心跳每日整理
- **手机原生能力**：通讯录、短信、日历、定位、通知监听、截图、OCR、内嵌 Python
- **地图**：高德地图、地点搜索、路线规划与导航
- **扩展**：Skill 加载、MCP 服务接入

## API 预设

设置 → API 预设：添加多套配置随时切换。

| 字段 | 说明 |
|---|---|
| 协议 | OpenAI 兼容（`/chat/completions`）或 Anthropic（`/v1/messages`） |
| Base URL | 含版本前缀，如 `https://api.openai.com/v1` |
| API Key | 服务商密钥 |
| 模型 ID | 完整模型名 |
| 上下文窗口 | 按模型填写，超出后自动压缩 |
| 嵌入模型 | 可选；配置后启用记忆向量化（留空自动降级为纯文本检索） |

## 构建

要求：Flutter 3.x、JDK 17+、Android SDK。

```powershell
flutter pub get

# 模拟器调试（x86_64）
$env:POCKET_TARGET_ABI='x86_64'
flutter build apk --profile

# 真机发布（默认 arm64-v8a）
Remove-Item Env:POCKET_TARGET_ABI -ErrorAction SilentlyContinue
flutter build apk --release
```

- 产物目录：`build/app/outputs/flutter-apk/`
- Chaquopy 的 CPython 只支持 64 位，因此每次构建只包含一个 ABI
- 当前 `release` 使用 debug 签名配置，仅用于个人分发；上架应用商店前需替换为自己的 keystore

## 安装

从 [Releases](https://github.com/shifangZhao/PocketAgent/releases) 下载最新 APK，允许“安装未知来源应用”后安装。

## 数据

- 配置：SharedPreferences（API 预设 JSON，含密钥，请勿外泄）
- 数据目录：应用私有目录下的 `.pocketagent`

## License

见 LICENSE
