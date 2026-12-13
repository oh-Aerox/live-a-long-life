# 健身数据入库与导出实施计划

本文是"健身数据入库、同步到电脑、导出为 `健身.md`"的实施依据和进度记录：任务完成后在第 7 节勾选，验证结果更新到 [platform-matrix.md](platform-matrix.md)。实现落地后，按第 6 节把结论写进 requirements、decisions、schema 等文档，本文只保留进度。

依据：[requirements.md](requirements.md) R-16～R-19、R-39；[decisions.md](decisions.md) D-07、D-11、D-44、D-52；[schema.md](schema.md) §2.5、§2.6；[development.md](development.md) §4.1（统计查询的读法）。

## 0. 背景与范围

- **问题：** 苹果"健身"App 的数据（圆环里的活动能量、锻炼分钟、站立，体能训练的心率、距离、配速）都在 HealthKit 里。现在入库的只有睡眠、步数、体能训练、活动能量四项（R-17、D-11），锻炼分钟、站立时间、心率等只在咨询时实时读取、不保存（D-44），所以同步不到电脑，电脑端导出的 Markdown（D-52）里也没有。
- **为什么不在电脑上直接读：** Mac 没有 HealthKit 数据库，健康数据在 iCloud 中端到端加密、没有公开接口。只能由手机读取后入库，经现有局域网同步（D-13）到电脑，再由电脑端导出。手机端就是本应用，不另做应用。
- **本期做（A + B）：**
  - **A. 每日健身指标入库：** 锻炼分钟、站立分钟、步行跑步距离、静息心率、静息能量按天聚合写入 `health_daily`。活动能量已改用统计查询（`HealthPort.activeEnergy`），本期沿用同一读法。
  - **B. 体能训练详情：** 体能训练导出距离和配速；同步时按训练时段读心率，算出平均、最高心率并保存。
  - **导出：** 电脑端导出新增独立的 `健身.md`。
  - **回补：** 一次性重读 **2026-09-01** 起至今的数据（每日指标、体能训练和训练心率），之后照常增量同步。
- **本期不做：**
  - **C. 圆环目标与站立小时：** 活动、锻炼、站立目标值（`HKActivitySummary`），以及圆环里的"站立小时数"（`appleStandHour` 分类样本，与"站立分钟" `appleStandTime` 不是一回事），health 插件都不支持，需要原生 channel，留待以后。导出里只有实际值，不写"完成百分比"。
  - 运动路线（定位，D-44 已明确不接）、心率区间、配速分段、VO₂max、功率等更细的训练指标。
  - 苹果健康里删除样本的同步删除（仍受 health 插件限制，见 development.md §4.1）。

## 1. 目标与完成标准

1. 手机同步后，`health_daily` 里 2026-09-01 起每天有锻炼分钟、站立分钟、步行跑步距离、静息心率、静息能量（读得到的才有行，D-11），活动能量与"健康"App 的值一致。
2. 2026-09-01 起的每条体能训练都有距离（有的话）和平均、最高心率（训练时段内有心率样本的话）。
3. 电脑端同步后导出，生成 `健身.md`，并在 `索引.md` 里有链接；`健康数据.md` 保持原样（体能训练列仍在，作为速览）。
4. 全套单测通过；iOS、macOS 构建通过；手机和电脑升级到同一版本后同步正常，不崩溃。

## 2. 数据读取

### 2.1 每日指标：统一改用统计查询

health 13.3.2 的 `getHealthIntervalDataFromTypes(startDate, endDate, types, interval)` 在 iOS 上用 `HKStatisticsCollectionQuery`（`anchorDate` 为 `startDate`，`interval` 单位为秒），统计选项按类型的 aggregationStyle 自动选：累计类用 `.cumulativeSum`，离散类用 `.discreteAverage`。统计查询由系统按"健康"App 的来源优先级去重，与"健康"App 显示的口径一致（D-11）。活动能量已按这个办法实现（`HealthKitPort.activeEnergy`）：每天单独查一次，`interval` 取当天的秒数，整天作为一个分桶，不用关心分桶边界和返回点的日期换算。

`HealthPort` 新增 `Future<Map<HealthMetric, double>> dailyStats(DateTime dayStart, DateTime dayEnd)`，沿用同一做法，一次读一天的全部新指标；`activeEnergy` 并入其中。增量同步每天约 6 次查询，回补约 100 天共约 600 次，只做一次，可以接受。

| `HealthMetric`（新增） | HealthDataType | 统计方式 | 单位 | 说明 |
|---|---|---|---|---|
| `activeEnergyKcal`（已有） | `ACTIVE_ENERGY_BURNED` | 求和 | 千卡 | 圆环"活动"；已用统计查询，并入 `dailyStats` |
| `exerciseMinutes` | `EXERCISE_TIME` | 求和 | 分钟 | 圆环"锻炼" |
| `standMinutes` | `APPLE_STAND_TIME` | 求和 | 分钟 | 站立时间（不是圆环的站立小时数，见第 0 节） |
| `distanceWalkingRunningM` | `DISTANCE_WALKING_RUNNING` | 求和 | 米 | |
| `basalEnergyKcal` | `BASAL_ENERGY_BURNED` | 求和 | 千卡 | 静息能量 |
| `restingHeartRate` | `RESTING_HEART_RATE` | 平均 | 次/分 | 一天通常一个值 |

- 步数仍用 `getTotalStepsInInterval`（已是统计查询，口径正确，不改）。
- 新类型都已在 `liveReadTypes` 里申请过读取授权（D-44），不会多弹授权；入库的类型列表 `_iosTypes` 加上它们，方便以后单独控制。
- `healthkit_enabled_types` 新增 `fitness` 一项，默认开启，控制以上新增的五个指标和训练心率；活动能量仍归 `active_energy`。
- **待实测确认：** 与"健康"App 连续 7 天对比活动能量和锻炼分钟（P-13 的验证方法）。
- **安卓：** 同一接口在 Health Connect 上走 aggregate 查询。`EXERCISE_TIME`、`APPLE_STAND_TIME` 等是 iOS 专有类型，安卓端只读插件支持的那几个（先读距离、静息能量、静息心率，读不到就没有行），真机验证结果记入 platform-matrix。

### 2.2 体能训练心率

- 每次同步拿到体能训练后，对**新写入的、或还没有心率值的**训练，读取训练起止时段内的 `HEART_RATE` 样本，算平均和最高，写入 `health_samples` 的新列 `avg_heart_rate`、`max_heart_rate`。
- 多来源时优先 Apple Watch（与 D-11 睡眠的来源优先级相同），没有手表来源的再用其他来源。只按来源名匹配不可靠（手表可能被改过名字，活动能量曾因此偏低，见 development.md §4.1），用 `source_bundle_id`（手表写入的样本通常是 `com.apple.health.<设备 UUID>`，实现前用真实数据确认；来源名可能已被用户改过）与来源名一起判断，规则写成纯函数并单测。
- 训练时段内没有心率样本时两列留空，不写 0（D-11）。
- 心率按训练逐条读，一次回补约 100 天、每周 5～10 次训练，请求量可以接受；放在每日指标写完之后执行，失败只记日志，不影响其他数据。

### 2.3 体能训练距离与配速

- `health_samples.distance_m` 已经在保存，只是没导出，不用改读取。
- 配速在导出时计算，不入库：跑步、步行、徒步给"每公里 X 分 Y 秒"；骑行给"X 公里/小时"；游泳给"每百米 X 分 Y 秒"；其他类型只给距离。距离为空或为 0 时不给配速。

## 3. 存储与同步

### 3.1 `health_daily`：只加枚举值，不迁移

`metric` 列是文本（`EnumConverter`），给 `HealthMetric` 加值不用改表。同一天同指标覆盖本行的规则不变（schema §2.6）。

### 3.2 `health_samples`：加两列，迁移到 schemaVersion 20

| 字段 | 类型 | 说明 |
|---|---|---|
| `avg_heart_rate` | 数值，可空 | 训练时段内的平均心率（次/分），只对 `workout` 有意义 |
| `max_heart_rate` | 数值，可空 | 训练时段内的最高心率 |

- 迁移 `if (from < 20)` 用 `addColumn`，旧行两列为空，靠回补填上。改完 `tables.dart` 后重新生成 drift 代码（`build_runner` 要加 `--force-jit`，见 development.md §5）。
- `HealthRepository.upsertSamples` 现在对已存在的样本只刷新 `fetched_at`；要改成：已存在且心率列为空、这次带了心率时补写心率，并照常 `logChange`，这样电脑端能收到更新。另加 `updateWorkoutHeartRate(id, avg, max)` 供 2.2 使用。
- `health_samples`、`health_daily` 已在同步、导出恢复、备份的表清单里（`sync_server.dart`、`export_service.dart`、`backup_service.dart`），新列和新枚举值随行一起走，不改协议。需确认这三处按列序列化时包含新列，并补恢复测试：旧版本的导出（没有这两列）恢复到新版本时不报错。

### 3.3 版本兼容：手机和电脑要一起升级

`enumFromDb` 用的是不带 `orElse` 的 `firstWhere`，旧版本的电脑收到 `exercise_minutes` 这样不认识的指标会抛异常，导出恢复同样如此。处理：

1. 手机端和电脑端同一版本一起发布、一起安装（README 和发版说明写明）；
2. 同时让 `health_daily` 的读取对不认识的指标容错：电脑端汇总、导出、周报读 `health_daily` 时跳过不认识的行并记日志，不让一个新指标弄坏整份导出。具体做法实现时再定：给 `HealthMetric` 加一个 `unknown` 兜底值，或只在这张表的读取处捕获异常。不改通用的 `enumFromDb`，其他表的枚举出错时仍应报错。

## 4. 回补 2026-09-01 起的数据

- 新增设置键 `health_fitness_backfill_done`（布尔值）。`autoSync` 时如果它不是 true，本次同步的起点用 `2026-09-01 00:00`（本地时间），不用 `health_last_sync_ms` 往前 2 天；全部步骤成功后再置为 true，中途失败的下次重来（按 UUID 和"日期 + 指标"幂等，重来无副作用）。
- 回补范围：每日指标（活动能量已在升级时单独重算过，见 development.md §4.1，这里随其他指标一起再读一遍）、步数、体能训练（UUID 去重，已有的补心率）、睡眠（顺带重读，UUID 去重）。
- 回补写入的行都会进入变更日志，下次同步一并发到电脑；电脑端再导出时 `健身.md` 和 `健康数据.md` 一起更新（D-52 的"再次导出就是更新"）。
- 只回补一次。以后如果要再往前补，改起点日期并换一个新的设置键，不复用这个键。
- 回补期间设置页"健康数据"那一栏显示"正在读取 9 月 1 日以来的数据"，完成后恢复原样。

## 5. 导出 `健身.md`

由 `markdown_export_service.dart` 新增 `_fitnessFile()` 生成，规则同 D-52：没有任何健身数据时不建文件；内容没变不重写；`索引.md` 的"健康数据与周报"一节加链接和天数、训练次数。日期按新到旧排。

```markdown
# 健身

来自手机读取的设备数据（苹果健康），按天从新到旧。空格表示那天没读到，不代表是 0。
站立是站立分钟数，不是圆环上的站立小时数；圆环的目标值暂不读取。

## 每日活动

| 日期 | 活动能量（千卡） | 锻炼（分钟） | 站立（分钟） | 步行跑步距离（公里） | 静息能量（千卡） | 静息心率 |
|---|---|---|---|---|---|---|
| 2026-12-11 | 637 | 66 | 142 | 7.2 | 1680 | 58 |

## 体能训练

| 日期 | 时间 | 类型 | 时长 | 能量（千卡） | 距离 | 配速 | 平均心率 | 最高心率 | 来源 |
|---|---|---|---|---|---|---|---|---|---|
| 2026-12-08 | 19:05–19:42 | 跑步 | 37 分钟 | 328 | 5.10 公里 | 每公里 7 分 15 秒 | 152 | 171 | Apple Watch |
```

- 数值：能量、分钟取整；距离保留两位小数（公里）；心率取整。
- "时间"用训练开始时设备的时区（schema §2.5 的 `tz`）显示。
- "来源"用 `source_name`，同一行内多来源时不合并（保留原样，便于排查重复记录）。
- 体能训练按开始时间新到旧排；同一天多次各一行（A-30 的精神：不合并）。
- 不导出：心率原始样本、来源应用的 bundle id、`fetched_at` 等内部字段。

## 6. 影响面与需要同步修改的文档

**代码（实现时改，本文不改代码）：**

| 文件 | 改动 |
|---|---|
| `lib/data/db/tables.dart` | `HealthMetric` 加 5 个值；`HealthSamples` 加 2 列 |
| `lib/data/db/app_database.dart` | schemaVersion 20 与迁移；重新生成 `.g.dart` |
| `lib/data/repositories/health_repository.dart` | `HealthSampleInput` 带心率；`upsertSamples` 补写心率；`updateWorkoutHeartRate` |
| `lib/services/health_service.dart` | `HealthPort.dailyStats`（并入现有的 `activeEnergy`）、训练心率读取；`_sync` 写新指标；回补逻辑 |
| `lib/services/markdown_export_service.dart` | `_fitnessFile()`、索引链接；`_healthFile()` 里对 `HealthMetric` 的 `switch` 补上新值（否则编译不过） |
| `lib/services/analysis_service.dart` | 周报输入的 `health_daily` 会自动带上新指标（按 `enumToDb(metric)` 输出），需决定是否全部发给模型；体能训练可附平均心率 |
| `lib/services/consult_tools.dart` | `get_device_data` 的描述与返回加上新指标（电脑端咨询只能用它，D-44） |
| `lib/ui/settings_page.dart`、`day_view_page.dart` | 设置里的读取项说明、回补进度；日视图是否显示新指标（可选，本期可不做） |
| `test/` | 假 `HealthPort` 实现 `dailyStats`；心率来源选择、配速计算、`_fitnessFile` 输出、迁移、旧导出恢复、未知指标容错的单测 |

**文档（实现落地后改，届时删去本表）：**

| 文档 | 改动 |
|---|---|
| requirements.md | R-17 从"四项"改为列出入库的全部类型；新增一条 R（健身数据可导出到电脑） |
| decisions.md | D-11 入库范围与"按天聚合用统计查询"的落实；D-44 首段"除四类外"的说法；D-52 文件清单加 `健身.md`；新增一条 D 记录本方案（统计查询替换来源优先级求和、训练心率入库、回补起点、不做圆环目标的理由） |
| schema.md | §2.5 加两列；§2.6 `metric` 取值和"用于"说明 |
| prompts.md | 周报和咨询的输入字段变化 |
| product-spec.md | §9 健康数据的读取项；新增验收场景（健身数据导出与"健康"App 对照） |
| platform-matrix.md | P-13 的验证方法补锻炼分钟；新增 P 项"健身数据入库与导出"，状态按实际验证填写 |
| development.md | §4.1 统计查询那一条补上新指标 |
| README.md（根目录） | "读取苹果健康"和"导出为 Markdown"两处的说明 |

## 7. 任务清单

| 状态 | 任务 | 说明 |
|---|---|---|
| [ ] | F-1 数据结构 | `HealthMetric` 新值；`health_samples` 两列与迁移 20；未知指标容错；生成代码 |
| [ ] | F-2 每日指标 | `dailyStats` 统计查询（活动能量已改，并入）；`fitness` 开关 |
| [ ] | F-3 训练心率 | 训练时段心率读取与来源选择（纯函数 + 单测）；`upsertSamples` 补写 |
| [ ] | F-4 回补 | 从 2026-09-01 起一次性重读；设置键与进度显示 |
| [ ] | F-5 导出 | `健身.md`、索引链接、配速计算；`健康数据.md` 不变 |
| [ ] | F-6 周报与咨询 | 周报输入、`get_device_data` 加新指标；prompts.md 同步 |
| [ ] | F-7 测试与构建 | 全套单测；iOS、macOS 构建；旧导出恢复测试 |
| [ ] | F-8 真机验证 | 手机与电脑同时升级；对照"健康"App 连续 7 天的活动能量、锻炼分钟；抽查 5 次训练的心率、距离；确认 9 月 1 日起的数据都已回补、`健身.md` 正确；结果记入 platform-matrix |
| [ ] | F-9 文档收尾 | 按第 6 节更新各文档与 README |
