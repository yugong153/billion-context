# Windows：让 billion-context 的窗口跟随本地 llama-server

> 脚本本体（三个 `.ps1` 与 `start-watch.vbs`）全部是**纯 ASCII**，以避免 Windows
> PowerShell 5.1 的代码页问题；说明文字才是中文。
>
> 适用于 **DSH 桌面端以 bundle 方式挂载 bili、上游是本地 llama-server** 这类组合：
> 客户端与代理都不对齐窗口，于是模型换了、预算没换。

## 问题

bili 解析模型窗口是一套阶梯：客户端上报的 `x-bili-plugin-context-window` →
路由配置 `providers.<baseUrl>.models.<model>.context` → models.dev 注册表 →
内置表 → 全局 `modelContextLimit`（默认 200000）。

它**不读** llama-server 的 `/props`（dist 里对 `default_generation_settings` 零命中），
而 DSH 这类客户端也不会上报窗口（日志原文：`sent no context window`）。

结果：在 LocModel / LM Studio 里换模型或改 `-c` 之后，bili 仍按旧数字分配预算，
于是窗口高估 → 上游 413 / preflight 失败 / 压缩净亏。

## 复现环境（DSH 场景）

- DSH 桌面端，bili 以 bundle 挂载（`dsh.bundle.patch.yml` 把宿主机的
  `compaction-basic.auto` 置 false、停用 `command-compact`，压缩全部交给 bili 的
  `compress` 工具）
- billion-context 0.1.219，代理在 `18788`
- LocModel 拉起 `llama-server -c 131072 --jinja -fa on ...`，在 `8686`

两条日志就能看出分工：

```
[route] no provider route matched ... -- its per-provider settings are IGNORED
agent=dsh sent no context window
```

第一行：模型没在对应 provider 的 `models` 里声明，那一整段 per-provider 设置被忽略；
第二行：拿不到客户端上报的窗口。于是落到全局默认（`maxContextLimit` 的 75%、
`nudgeGrowthTokens` 50000），和实际的 `-c 131072` 完全脱钩。

此时表象不是报错，而是“自动压缩好像没了”：增长门和压力门都按一个偏小的窗口算，
永远不触发；而一旦真的触发，摘要又比省下来的还贵。

## 为什么判断窗口还要乘 0.85

光把窗口对齐到 131072 还不够，因为 **bili 自己的 token 估算偏低**。同一轮请求：

```
bili measured outbound ~103,068 TEXT tokens (messages ~69,792 / tools[] ~33,252)
upstream 400: n_prompt_tokens = 135,598, n_ctx = 131072
```

低估 31.6%（按 usage 计量 117,338 对 135,598 算是 15.6%）。它拿 10 万出头的数
去和 114,688 的墙比，当然觉得“还早”，于是不压、直接发出，撞 400。

所以脚本把 `compress.modelContextLimit` 写成 `n_ctx × scale`（本仓库作者用 85%），
`models.<m>.context` 仍写真实 `n_ctx`：前者是“什么时候该压”的尺子，后者是
路由/上游的真实窗口。代价是可用上下文少 15%，换来不再 413。

## 根治 vs 权宜

真正的修法只有两条，任选其一：

1. **客户端发头**：DSH 手里已经有 `contextWindow: 131072`（`cordis.patch.yml` 里 8686 那条），
   却没发 `x-bili-plugin-context-window`；
2. **bili 读上游**：探测 `/props` 的 `default_generation_settings.n_ctx`（llama.cpp 系都有）。

两条都不在本目录的改动范围内，所以这里只是个**外部补齐**。上游若要收编，建议做成第 2 条。

## 做法

轮询 `/props`，一次把五件事写对：

- `providers["http://127.0.0.1:<port>"].models["<model_path>"].context` = 真实 `n_ctx`
- `providers[...].models["<model_path>"].output` = 输出预算（`min(MaxOutputTokens, n_ctx/4)`）
- `compress.modelContextLimit` = `n_ctx × scale`
- `compress.nudgeGrowthTokens` = `modelContextLimit × 21.54%`
- `compress.minPressureBenefitTokens` = `modelContextLimit × 10.77%`

后两个是**绝对 token 数**，不是百分比，窗口一变就会失配：24K 的增长门放在 64K 窗口上
几乎永远够不到。脚本按它们当前生效时的比例（111411 窗口下的 24000 / 12000）重新推导，
换模型时不用手算。

百分比字段（`maxContextLimit` / `emergencyThresholdPercent`）不碰：它们本来就跟着
`modelContextLimit` 缩放。

只在**真的变了**的时候备份 + 写盘 + `POST /__bili/config/reload`，所以常驻轮询不刷盘。

编辑是**文本级**的（只替换数字、插一条模型条目），不会把 `["read"]` 这种单元素数组
重写成字符串，也不会重排键顺序。写盘前先用 `ConvertFrom-Json` 自检，失败就放弃。

## 换模型时只要跑一次脚本

脚本不碰 DSH 的 YAML（改错了 DSH 起不来），但会**检查并指出**三处漂移：

1. `llm-pi-ai.providers.<x>.models[].id` 是否还是旧路径；
2. 同一条目的 `contextWindow` / `maxTokens` 是否和真实窗口、输出预算一致；
3. `subagent-model-selection-settings.allowedModels` 里是否还挂着旧 `.gguf`。

第 3 条最容易漏：它单独存了一份模型 id，改完 `llm-pi-ai` 不一起改，
子 agent 的选择器里还留着旧模型。

换模型的标准动作：

```powershell
# 1. 在 LocModel / LM Studio 里换模型、改 -c
# 2. 跑脚本
powershell -NoProfile -ExecutionPolicy Bypass -File bili-window-sync.ps1 -WindowScalePct 85
# 3. 看它报的 DSH 漂移，改 cordis.patch.yml，重启 DSH
# 4. 再跑一次，直到三行都 in sync
```

## 文件

| 文件 | 作用 |
| --- | --- |
| `bili-window-sync.ps1` | 单次同步，幂等 |
| `bili-window-sync-watch.ps1` | 常驻守护，10 秒一轮，Mutex 单实例 |
| `start-watch.vbs` | 无窗口启动器（给计划任务用） |
| `install-task.ps1` | 注册 / 卸载登录触发的计划任务 |

## 安装

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File install-task.ps1
```

卸载：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File install-task.ps1 -Uninstall
```

## 参数

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `-UpstreamPort` | 8686 | llama-server 端口 |
| `-BiliPort` | 18788 | bili 的 OpenAI 兼容入口端口（不是 Web UI 端口） |
| `-ConfigPath` | `~/.config/billion-context/billion-context.json` | 配置路径 |
| `-DshPatchPath` | `~/.dsh/profiles/desktop/cordis.patch.yml` | DSH 的 patch 层 |
| `-MaxOutputTokens` | 16384 | 写进模型条目的 `output` 上限 |
| `-WindowScalePct` | 100（或环境变量 `BILI_WINDOW_SCALE_PCT`） | 判断窗口缩放百分比；本仓库作者用 85 |
| `-GrowthRatio` | 0.2154 | `nudgeGrowthTokens` 占判断窗口的比例 |
| `-BenefitRatio` | 0.1077 | `minPressureBenefitTokens` 占判断窗口的比例 |
| `-SkipDshCheck` | 关 | 跳过 DSH 漂移检查 |
| `-Quiet` | 关 | 不打印心跳，只记真变化 |

> 这两个门必须小于“实际可压缩量”。可压缩量 = 总量 − 保留区
> （`preserveRecentMessages` + `preserveRecentTokens`），而保留区常被最近几条
> 大工具输出撑满：实测某会话总量 101,393 时可压缩只有 13,962，增长门 24,000
> 依然进不去。真压不动时先降 `preserveRecentMessages`，再考虑降门。

## 三个 Windows 上的坑（脚本里都已处理）

1. **机器上没有独立 PowerShell 7 时**，`pwsh` 可能只是某个工具的私有解释器，
   计划任务找不到它 → 一律指向 `%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`。
2. **PowerShell 5.1 按 ANSI 解码无 BOM 的 UTF-8**：非 ASCII 字节会被误读，
   GBK 双字节的尾字节甚至可能落在 `\` / `{` 上而弄坏转义。因此三个 `.ps1`
   保持纯 ASCII（注释也用英文）。你若要加中文注释，请把文件存成
   **UTF-8 with BOM**，否则在 stock Windows 上会语法报错。
3. **`New-Object System.Threading.Mutex($true,$name)` 三参形式在 5.1 不可用**
   → 用 `[System.Threading.Mutex]::new(...)`。

## 一个已经崩掉的会话是救不回来的

这不是配置问题。如果会话已经实际超过 `n_ctx`，三个口子会同时堵住：

- preflight 的“一次性折叠”额度已用（日志：`one-shot fold is already spent`）；
- nudge 需要增长量，但 400 不产生成功用量样本，`growth` 冻结，永远不够；
- 本轮 payload 已超，nudge 注入的提醒也发不出去。

结论：**开新会话**。新会话的 preflight 额度还在，第一次超限时 bili 会自己
（通过摘要模型，不经过主模型）折一刀，这才是能在“请求已经超大”时自救的路径。

## 验证

```powershell
# 幂等：连跑两次，第二次不该写盘
powershell -NoProfile -File bili-window-sync.ps1

# 自愈：手动把 models.<model>.context 改坏，10 秒内应被改回并热重载
```

日志：`~/.local/state/billion-context/window-sync.log`（超过 1MB 自动轮转一份 `.1`）。
反查压缩有没有真的跑：`bili.log` 里看 `nudge INJECT` / `preflight compressed ... tokens saved` /
`compress requested`。

## 边界

- 只碰本地那一个 provider 键内的 `models`（`context` / `output`）与 `compress`
  的 `modelContextLimit`、`nudgeGrowthTokens`、`minPressureBenefitTokens`；
  其它 provider 段、百分比字段、`preserve*` 不动。
- DSH 的 YAML 只读不写，漂移只报警告。
- 上游没起来时直接跳过，不会把配置写坏。
- 目标 provider 键必须先在 bili 配置页存在一次——脚本只补模型条目，不新建整段。
