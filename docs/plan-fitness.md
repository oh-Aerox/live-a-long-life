# 健身数据入库与导出进度

本文记录"健身数据入库、同步到电脑、导出为 `健身.md`"的进度。方案和取舍见 [decisions.md](decisions.md) D-53，字段见 [schema.md](schema.md) §2.5、§2.6、§4.2，验收见 [product-spec.md](product-spec.md) A-40，验证结果记入 [platform-matrix.md](platform-matrix.md) P-13、P-55。真机验证通过后删去本文。

## 任务清单

| 状态 | 任务 | 说明 |
|---|---|---|
| [x] | F-1 数据结构 | `HealthMetric` 新增 5 个值；`health_samples` 加平均、最高心率两列，schemaVersion 20；读 `health_daily` 整表的地方只读认识的指标 |
| [x] | F-2 每日指标 | `HealthPort.dailyStats`：统计查询读活动能量、步行跑步距离、静息能量，锻炼、站立读原始样本取合计最大的来源，静息心率读原始样本取平均；`fitness` 开关 |
| [x] | F-3 训练心率 | 同步后给窗口内没有心率的体能训练读训练时段心率，取样本最多的来源 |
| [x] | F-4 回补 | 从 2026-09-01 起一次性重读；设置键 `health_fitness_backfill_done`；设置页显示进度 |
| [x] | F-5 导出 | `健身.md`、索引链接、配速计算；`健康数据.md` 不变 |
| [x] | F-6 周报与咨询 | 周报输入与 `get_device_data` 带上新指标和训练心率；prompts.md 同步 |
| [x] | F-7 测试与构建 | 单测（来源挑选、配速、回补、迁移、导出、导出恢复带心率列、未知指标跳过）全部通过；iOS、macOS 构建通过 |
| [ ] | F-8 真机验证 | 手机与电脑同时升级；对照"健康"App 连续 7 天的活动能量、锻炼分钟；抽查 5 次训练的心率、距离；确认 9 月 1 日起的数据都已回补、`健身.md` 正确；结果记入 platform-matrix |
| [x] | F-9 文档 | requirements R-17、R-40，decisions D-11、D-44、D-52、D-53，schema，prompts，product-spec，platform-matrix，development，README |

## 真机验证时要看的

- 锻炼分钟、站立分钟取的是合计最大的来源，确认与"健康"App 的值一致；不一致时记下各来源的值。
- 训练心率是否与"健身"App 训练详情里的平均、最高心率接近。
- 回补耗时（约 100 天，每天 6 次左右查询）和期间设置页的进度提示。
