import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:health/health.dart';

import '../data/db/app_database.dart';
import '../data/repositories/health_repository.dart';
import '../data/repositories/settings_repository.dart';
import 'app_log.dart';
import 'health_live.dart';
import 'sleep_merge.dart';

/// 一天的设备数据（没有的项为 null，表示"暂未读取到"，不是 0，D-11）。
class DeviceDayData {
  const DeviceDayData({
    required this.sleep,
    required this.workouts,
    required this.steps,
    required this.activeEnergyKcal,
    this.fitness = const {},
  });

  final SleepSegment? sleep;
  final List<HealthSample> workouts;
  final double? steps;
  final double? activeEnergyKcal;

  /// 健身指标（锻炼分钟、站立分钟、步行跑步距离、静息能量、静息心率），
  /// 只含读到的（plan-fitness）。
  final Map<HealthMetric, double> fitness;

  bool get isEmpty =>
      sleep == null &&
      workouts.isEmpty &&
      steps == null &&
      activeEnergyKcal == null &&
      fitness.isEmpty;
}

/// 活动能量原始点（安卓按来源取一个再求和时用，见 [activeEnergyOfPreferredSource]）。
class EnergyPoint {
  const EnergyPoint({
    required this.startMs,
    required this.endMs,
    required this.kcal,
    required this.sourceName,
  });

  final int startMs;
  final int endMs;
  final double kcal;
  final String sourceName;
}

class HealthFetchResult {
  const HealthFetchResult({required this.samples});

  final List<HealthSampleInput> samples;
}

/// 安卓读到的活动能量原始点：按来源优先级（Watch > iPhone > 其他）只取一个
/// 来源求和，避免多来源重复累加。没有点时为 null（D-11）。
/// iOS 不用它，改用统计查询（见 [HealthKitPort.activeEnergy]）。
double? activeEnergyOfPreferredSource(List<EnergyPoint> points) {
  if (points.isEmpty) return null;
  int rank(String s) => s.toLowerCase().contains('watch')
      ? 0
      : s.toLowerCase().contains('iphone')
          ? 1
          : 2;
  final bestRank =
      points.map((e) => rank(e.sourceName)).reduce((a, b) => a < b ? a : b);
  var total = 0.0;
  for (final e in points.where((e) => rank(e.sourceName) == bestRank)) {
    total += e.kcal;
  }
  return total;
}

/// 带来源的一个读数（锻炼分钟、站立时间、心率等按来源挑选时用）。
class SourcedValue {
  const SourcedValue(this.source, this.value);

  final String source;
  final double value;
}

/// 累计量（锻炼分钟、站立时间）的一天合计：按来源分别求和，取合计最大的
/// 一个来源。这两项插件不支持统计查询，只能读原始样本；手表和手机可能重复
/// 记录，直接全加会重复，按来源名挑又怕手表被改过名字，取最大的最稳妥
/// （与咨询实时读取的做法一致，D-44）。没有读数时为 null。
double? maxSourceTotal(List<SourcedValue> values) {
  if (values.isEmpty) return null;
  final bySource = <String, double>{};
  for (final v in values) {
    bySource[v.source] = (bySource[v.source] ?? 0) + v.value;
  }
  return bySource.values.reduce((a, b) => a > b ? a : b);
}

/// 一次体能训练的平均、最高心率：只用样本最多的那个来源（训练时戴的
/// 手表每几秒记一次，其他来源零星几条，混在一起会拉偏平均值）。
/// 没有心率样本时为 null，不写 0（D-11）。
({double avg, double max})? workoutHeartRate(List<SourcedValue> points) {
  if (points.isEmpty) return null;
  final bySource = <String, List<double>>{};
  for (final p in points) {
    (bySource[p.source] ??= []).add(p.value);
  }
  final best = bySource.values.reduce((a, b) => b.length > a.length ? b : a);
  final sum = best.reduce((a, b) => a + b);
  return (avg: sum / best.length, max: best.reduce((a, b) => a > b ? a : b));
}

/// 对 health 插件的最小抽象，测试用假实现替换。
///
/// health 插件的限制（docs/development.md §4.1）：health 插件不支持 HKAnchoredObjectQuery，
/// 拿不到"已删除样本"，也没有锚点。所以：
/// - 增量按时间窗重读（上次同步往前多读 2 天），UUID 幂等去重；
/// - 苹果健康里删除的样本暂时无法同步删除（A-31 删除部分待原生实现）；
/// - 缺席不判定删除，符合 D-11。
abstract class HealthPort {
  Future<bool> requestAuthorization();

  /// 自动同步前确认读取授权，不会反复打扰用户（见 [HealthService.autoSync]）。
  Future<void> ensureReadAuthorization();
  Future<HealthFetchResult> fetch(DateTime start, DateTime end);
  Future<int?> totalSteps(DateTime start, DateTime end);

  /// 一天（[dayStart, dayEnd)）的按天指标（不含步数）。只读 [metrics] 里的；
  /// 读不到的指标不出现在结果里，不是 0（D-11）。
  Future<Map<HealthMetric, double>> dailyStats(
      DateTime dayStart, DateTime dayEnd, Set<HealthMetric> metrics);

  /// [start, end] 内的心率样本（次/分），给体能训练算平均和最高心率。
  Future<List<SourcedValue>> heartRates(DateTime start, DateTime end);
}

/// health 插件：iOS 读 HealthKit，安卓读 Health Connect（plan-android AN-M5）。
class HealthKitPort implements HealthPort {
  HealthKitPort({required this.tz});

  /// 读取时设备的时区；样本上标为推断（schema §2.5）。
  final String tz;

  final _health = Health();
  bool _configured = false;

  static const _iosTypes = [
    HealthDataType.SLEEP_IN_BED,
    HealthDataType.SLEEP_ASLEEP,
    HealthDataType.SLEEP_AWAKE,
    HealthDataType.SLEEP_DEEP,
    HealthDataType.SLEEP_REM,
    HealthDataType.SLEEP_LIGHT, // iOS 的 asleepCore
    HealthDataType.WORKOUT,
    HealthDataType.STEPS,
    HealthDataType.ACTIVE_ENERGY_BURNED,
    // 健身指标（plan-fitness）：按天读，不读原始样本入库。
    HealthDataType.EXERCISE_TIME,
    HealthDataType.APPLE_STAND_TIME,
    HealthDataType.DISTANCE_WALKING_RUNNING,
    HealthDataType.BASAL_ENERGY_BURNED,
    HealthDataType.RESTING_HEART_RATE,
    HealthDataType.HEART_RATE,
  ];

  /// iOS 上用统计查询按天读的指标。只能放累计量：插件对离散量（如静息
  /// 心率）选的统计方式不对，HealthKit 直接抛 NSException，Dart 接不住，
  /// 应用当场闪退（2026-12-13 真机）。
  static const _statTypes = {
    HealthMetric.activeEnergyKcal: HealthDataType.ACTIVE_ENERGY_BURNED,
    HealthMetric.distanceWalkingRunningM: HealthDataType.DISTANCE_WALKING_RUNNING,
    HealthMetric.basalEnergyKcal: HealthDataType.BASAL_ENERGY_BURNED,
  };

  /// 插件的区间查询不支持锻炼时间和站立时间，读原始样本按来源求和。
  static const _sampleSumTypes = {
    HealthMetric.exerciseMinutes: HealthDataType.EXERCISE_TIME,
    HealthMetric.standMinutes: HealthDataType.APPLE_STAND_TIME,
  };

  /// Health Connect 没有"在床"类型，睡眠会话（SleepSessionRecord）是整段
  /// 从入睡到起床，按在床处理；阶段各自对应（D-11：在床不计入睡眠时长）。
  static const _androidTypes = [
    HealthDataType.SLEEP_SESSION,
    HealthDataType.SLEEP_ASLEEP,
    HealthDataType.SLEEP_AWAKE,
    HealthDataType.SLEEP_DEEP,
    HealthDataType.SLEEP_REM,
    HealthDataType.SLEEP_LIGHT,
    HealthDataType.WORKOUT,
    HealthDataType.STEPS,
    HealthDataType.ACTIVE_ENERGY_BURNED,
  ];

  /// 安卓读体能训练时插件会顺带读会话内的距离与总能量，没授权这两项时
  /// 训练摘要缺字段；只申请权限，不单独读取。
  static const _androidAuthOnly = [
    HealthDataType.DISTANCE_DELTA,
    HealthDataType.TOTAL_CALORIES_BURNED,
  ];

  static List<HealthDataType> get _types =>
      Platform.isAndroid ? _androidTypes : _iosTypes;

  Future<void> _ensureConfigured() async {
    if (_configured) return;
    await _health.configure();
    _configured = true;
  }

  @override
  Future<bool> requestAuthorization() async {
    await _ensureConfigured();
    if (Platform.isAndroid) {
      // 系统没有 Health Connect（或需要更新）时不弹权限页，按未授权处理。
      final status = await _health.getHealthConnectSdkStatus();
      if (status != HealthConnectSdkStatus.sdkAvailable) return false;
      final types = [..._androidTypes, ..._androidAuthOnly];
      return _health.requestAuthorization(types,
          permissions: [for (final _ in types) HealthDataAccess.READ]);
    }
    // 咨询实时读取的类型一并申请（D-44）：授权已决定的不再弹框，新增的
    // 类型在下次启动 autoSync 时弹一次。
    return _health.requestAuthorization({..._types, ...liveReadTypes}.toList());
  }

  /// iOS：授权已决定过时不弹框、直接返回；只有"未决定"时才弹。重装换签名后
  /// 授权会变回"未决定"，不申请的话每次读取都报 Authorization not determined
  /// （2026-10-26 排查：10-24、10-25 设备数据为空）。
  /// 安卓：Health Connect 每次申请都会打开权限页，自动同步时不申请，
  /// 仍由设置页的开关负责。
  @override
  Future<void> ensureReadAuthorization() async {
    if (!Platform.isIOS) return;
    await requestAuthorization();
  }

  @override
  Future<HealthFetchResult> fetch(DateTime start, DateTime end) async {
    await _ensureConfigured();
    final points = await _health.getHealthDataFromTypes(
      // 只读睡眠和体能训练；步数、活动能量等按天另行读取（dailyStats）。
      types: _types.where(_isSampleType).toList(),
      startTime: start,
      endTime: end,
    );
    final samples = <HealthSampleInput>[];
    for (final dp in points) {
      final input = _toSampleInput(dp);
      if (input != null) samples.add(input);
    }
    return HealthFetchResult(samples: samples);
  }

  @override
  Future<int?> totalSteps(DateTime start, DateTime end) async {
    await _ensureConfigured();
    return _health.getTotalStepsInInterval(start, end);
  }

  static bool _isSampleType(HealthDataType t) => switch (t) {
        HealthDataType.WORKOUT ||
        HealthDataType.SLEEP_IN_BED ||
        HealthDataType.SLEEP_SESSION ||
        HealthDataType.SLEEP_ASLEEP ||
        HealthDataType.SLEEP_AWAKE ||
        HealthDataType.SLEEP_DEEP ||
        HealthDataType.SLEEP_REM ||
        HealthDataType.SLEEP_LIGHT =>
          true,
        _ => false,
      };

  /// iOS：活动能量、步行跑步距离、静息能量用统计查询
  /// （HKStatisticsCollectionQuery 求和），静息心率读原始样本取平均，整天作为
  /// 一个分桶，由系统按"健康"App 的来源优先级去重，与"健康"App 显示的值
  /// 同一口径（D-11）。不能自己按来源名挑一个来源求和：手表改过名字、或
  /// 一天里多个来源各记一段时，会丢掉大部分能量。锻炼分钟、站立时间插件
  /// 不支持统计查询，读原始样本取合计最大的来源（[maxSourceTotal]）。
  /// 安卓：插件的区间查询未经真机验证，只读活动能量，按来源取一个求和。
  @override
  Future<Map<HealthMetric, double>> dailyStats(
      DateTime dayStart, DateTime dayEnd, Set<HealthMetric> metrics) async {
    await _ensureConfigured();
    final out = <HealthMetric, double>{};
    if (Platform.isAndroid) {
      if (!metrics.contains(HealthMetric.activeEnergyKcal)) return out;
      final points = await _health.getHealthDataFromTypes(
        types: const [HealthDataType.ACTIVE_ENERGY_BURNED],
        startTime: dayStart,
        endTime: dayEnd,
      );
      final kcal = activeEnergyOfPreferredSource([
        for (final dp in points)
          if (dp.value case final NumericHealthValue v)
            EnergyPoint(
              startMs: dp.dateFrom.millisecondsSinceEpoch,
              endMs: dp.dateTo.millisecondsSinceEpoch,
              kcal: v.numericValue.toDouble(),
              sourceName: dp.sourceName,
            ),
      ]);
      if (kcal != null) out[HealthMetric.activeEnergyKcal] = kcal;
      return out;
    }
    for (final MapEntry(key: metric, value: type) in _statTypes.entries) {
      if (!metrics.contains(metric)) continue;
      final points = await _health.getHealthIntervalDataFromTypes(
        startDate: dayStart,
        endDate: dayEnd,
        types: [type],
        interval: dayEnd.difference(dayStart).inSeconds,
      );
      double? value;
      for (final dp in points) {
        if (dp.value case final NumericHealthValue v) {
          value = (value ?? 0) + v.numericValue.toDouble();
        }
      }
      if (value != null) out[metric] = value;
    }
    for (final MapEntry(key: metric, value: type) in _sampleSumTypes.entries) {
      if (!metrics.contains(metric)) continue;
      final points = await _health.getHealthDataFromTypes(
        types: [type],
        startTime: dayStart,
        endTime: dayEnd,
      );
      var total = maxSourceTotal([
        for (final dp in points)
          if (dp.value case final NumericHealthValue v)
            SourcedValue(dp.sourceId, v.numericValue.toDouble()),
      ]);
      // 站立时间插件按秒返回。
      if (total != null && type == HealthDataType.APPLE_STAND_TIME) {
        total /= 60;
      }
      if (total != null) out[metric] = total;
    }
    // 静息心率是离散量，读原始样本取平均（一天通常只有一个值）。
    if (metrics.contains(HealthMetric.restingHeartRate)) {
      final points = await _health.getHealthDataFromTypes(
        types: const [HealthDataType.RESTING_HEART_RATE],
        startTime: dayStart,
        endTime: dayEnd,
      );
      final hr = workoutHeartRate([
        for (final dp in points)
          if (dp.value case final NumericHealthValue v)
            SourcedValue(dp.sourceId, v.numericValue.toDouble()),
      ]);
      if (hr != null) out[HealthMetric.restingHeartRate] = hr.avg;
    }
    return out;
  }

  /// 安卓暂不读心率（没有申请这项权限），返回空。
  @override
  Future<List<SourcedValue>> heartRates(DateTime start, DateTime end) async {
    if (Platform.isAndroid) return const [];
    await _ensureConfigured();
    final points = await _health.getHealthDataFromTypes(
      types: const [HealthDataType.HEART_RATE],
      startTime: start,
      endTime: end,
    );
    return [
      for (final dp in points)
        if (dp.value case final NumericHealthValue v)
          SourcedValue(dp.sourceId, v.numericValue.toDouble()),
    ];
  }

  HealthSampleInput? _toSampleInput(HealthDataPoint dp) {
    if (dp.type == HealthDataType.WORKOUT) {
      final summary = dp.workoutSummary;
      return HealthSampleInput(
        platformUuid: dp.uuid,
        sampleType: HealthSampleType.workout,
        startUtcMs: dp.dateFrom.toUtc().millisecondsSinceEpoch,
        endUtcMs: dp.dateTo.toUtc().millisecondsSinceEpoch,
        tz: tz,
        tzInferred: true,
        sourceBundleId: dp.sourceId,
        workoutType: summary?.workoutType,
        energyKcal: summary?.totalEnergyBurned.toDouble(),
        distanceM: summary?.totalDistance.toDouble(),
        sourceName: dp.sourceName,
      );
    }
    final stage = switch (dp.type) {
      HealthDataType.SLEEP_IN_BED ||
      HealthDataType.SLEEP_SESSION =>
        SleepStage.inBed,
      HealthDataType.SLEEP_ASLEEP => SleepStage.asleepUnspecified,
      HealthDataType.SLEEP_AWAKE => SleepStage.awake,
      HealthDataType.SLEEP_DEEP => SleepStage.deep,
      HealthDataType.SLEEP_REM => SleepStage.rem,
      HealthDataType.SLEEP_LIGHT => SleepStage.core,
      _ => null,
    };
    if (stage == null) return null;
    return HealthSampleInput(
      platformUuid: dp.uuid,
      sampleType: HealthSampleType.sleep,
      startUtcMs: dp.dateFrom.toUtc().millisecondsSinceEpoch,
      endUtcMs: dp.dateTo.toUtc().millisecondsSinceEpoch,
      tz: tz,
      tzInferred: true,
      sourceBundleId: dp.sourceId,
      sleepStage: stage,
      sourceName: dp.sourceName,
    );
  }
}

/// 健康数据同步（D-11、schema §2.5/§2.6）。
class HealthService {
  HealthService({
    required HealthRepository repository,
    required SettingsRepository settings,
    required String tz,
    HealthPort? port,
  })  : _repo = repository,
        _settings = settings,
        _tz = tz {
    _port = port ?? HealthKitPort(tz: tz);
  }

  final HealthRepository _repo;
  final SettingsRepository _settings;
  final String _tz;
  late final HealthPort _port;

  static const lastSyncKey = 'health_last_sync_ms';

  /// 旧版本按来源名取单一来源求和，活动能量偏低；升级后第一次同步时，
  /// 把已有的活动能量从最早一天起用统计查询重算一遍，成功后置为 true。
  static const energyRecalcKey = 'health_active_energy_recalc_done';

  /// 健身数据一次性回补（plan-fitness §4）：没完成时从 [backfillStart] 起
  /// 重读全部数据，成功后置为 true。以后要再往前补时换新键，不复用这个。
  static const backfillKey = 'health_fitness_backfill_done';
  static final backfillStart = DateTime(2026, 9, 1);

  /// `healthkit_enabled_types` 里 `fitness` 一项控制的按天指标（另含训练心率）。
  static const fitnessMetrics = {
    HealthMetric.exerciseMinutes,
    HealthMetric.standMinutes,
    HealthMetric.distanceWalkingRunningM,
    HealthMetric.basalEnergyKcal,
    HealthMetric.restingHeartRate,
  };

  /// 正在回补时为 true，设置页据此显示"正在读取 9 月 1 日以来的数据"。
  final backfilling = ValueNotifier(false);

  Future<bool> requestAuthorization() => _port.requestAuthorization();

  Future<int>? _running;

  /// 启动和回到前台时调用：设置里开了才读，先确认授权再同步。
  /// 失败只记日志、不抛出——调用方都是 unawaited，异常否则无处可见。
  Future<void> autoSync() async {
    try {
      final enabled =
          await _settings.get('healthkit_sync_enabled') as bool? ?? false;
      if (!enabled) return;
      await _port.ensureReadAuthorization();
      final n = await syncNow();
      AppLog.I.i('health', '健康数据同步完成：新样本 $n 条');
    } catch (e, st) {
      AppLog.I.e('health', '健康数据同步失败', e, st);
    }
  }

  /// 读取并入库。返回写入的新样本数；读不到就是 0——
  /// 未授权和确实没有数据无法区分，界面按"暂未读取到"处理（D-11、A-12）。
  /// 同步进行中再调用时共用同一次（启动、回前台、设置页开关可能同时触发）。
  Future<int> syncNow() =>
      _running ??= _sync().whenComplete(() => _running = null);

  Future<int> _sync() async {
    final now = DateTime.now();
    final lastMs = await _settings.get(lastSyncKey) as int?;
    // 首次读近 30 天；之后从上次同步往前多读 2 天，UUID 去重。
    var start = lastMs == null
        ? now.subtract(const Duration(days: 30))
        : DateTime.fromMillisecondsSinceEpoch(lastMs)
            .subtract(const Duration(days: 2));
    // 健身数据一次性回补（plan-fitness §4）：从回补起点重读全部数据。
    final backfillDone = await _settings.get(backfillKey) as bool? ?? false;
    if (!backfillDone && start.isAfter(backfillStart)) start = backfillStart;
    backfilling.value = !backfillDone;
    try {
      return await _syncFrom(start, now);
    } finally {
      backfilling.value = false;
    }
  }

  Future<int> _syncFrom(DateTime start, DateTime now) async {
    final enabled =
        ((await _settings.get('healthkit_enabled_types') as List?) ??
                SettingsRepository.defaults['healthkit_enabled_types']! as List)
            .cast<String>();
    final fitness = enabled.contains('fitness');

    final result = await _port.fetch(start, now);
    final inputs = result.samples.where((s) {
      if (s.sampleType == HealthSampleType.sleep) {
        return enabled.contains('sleep');
      }
      return enabled.contains('workout');
    }).toList();
    final inserted = await _repo.upsertSamples(inputs);

    final metrics = {
      if (enabled.contains('active_energy')) HealthMetric.activeEnergyKcal,
      if (fitness) ...fitnessMetrics,
    };
    var dailyStart = DateTime(start.year, start.month, start.day);
    // 旧版本按来源名取单一来源求和，活动能量偏低；第一次用统计查询时把
    // 已有的值从最早一天起重算覆盖。
    final recalcDone = await _settings.get(energyRecalcKey) as bool? ?? false;
    if (!recalcDone && metrics.contains(HealthMetric.activeEnergyKcal)) {
      final earliest =
          await _repo.earliestDailyDate(HealthMetric.activeEnergyKcal);
      if (earliest != null) {
        final d = DateTime.parse(earliest);
        if (d.isBefore(dailyStart)) dailyStart = d;
      }
    }

    // 按天聚合：逐天写入（同一天重复读取覆盖，schema §2.6）。
    for (var day = dailyStart;
        !day.isAfter(now);
        day = day.add(const Duration(days: 1))) {
      final dayEnd = day.add(const Duration(days: 1));
      Future<void> write(HealthMetric metric, double value) =>
          _repo.upsertDaily(
            localDate: _localDate(day),
            aggTz: _tz,
            intervalStartUtcMs: day.toUtc().millisecondsSinceEpoch,
            intervalEndUtcMs: dayEnd.toUtc().millisecondsSinceEpoch,
            metric: metric,
            value: value,
          );
      if (enabled.contains('steps')) {
        final steps = await _port.totalSteps(day, dayEnd);
        if (steps != null) await write(HealthMetric.steps, steps.toDouble());
      }
      if (metrics.isNotEmpty) {
        final stats = await _port.dailyStats(day, dayEnd, metrics);
        for (final e in stats.entries) {
          await write(e.key, e.value);
        }
      }
    }

    if (fitness && enabled.contains('workout')) {
      await _fillWorkoutHeartRates(start, now);
    }

    if (metrics.contains(HealthMetric.activeEnergyKcal) && !recalcDone) {
      await _settings.set(energyRecalcKey, true);
    }
    await _settings.set(backfillKey, true);
    await _settings.set(lastSyncKey, now.millisecondsSinceEpoch);
    return inserted;
  }

  /// 给时间窗内还没有心率的体能训练补上平均、最高心率（plan-fitness §2.2）。
  /// 一次训练读失败只记日志，不影响其他数据；训练时段内没有心率样本的
  /// 留空，下次同步窗口内再试。
  Future<void> _fillWorkoutHeartRates(DateTime start, DateTime now) async {
    final workouts = await _repo.workoutsWithoutHeartRate(
      startUtcMs: start.millisecondsSinceEpoch,
      endUtcMs: now.millisecondsSinceEpoch,
    );
    for (final w in workouts) {
      try {
        final hr = workoutHeartRate(await _port.heartRates(
          DateTime.fromMillisecondsSinceEpoch(w.startUtc),
          DateTime.fromMillisecondsSinceEpoch(w.endUtc),
        ));
        if (hr != null) {
          await _repo.updateWorkoutHeartRate(w.id, avg: hr.avg, max: hr.max);
        }
      } catch (e, st) {
        AppLog.I.e('health', '读取体能训练心率失败', e, st);
      }
    }
  }

  static String localDateOf(DateTime day) => _localDate(day);

  static String _localDate(DateTime day) =>
      '${day.year}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';

  /// 某天的设备数据汇总（日视图与睡眠记录的设备参考用，schema §3.7）。
  /// 设备值在显示时计算，不写入记录版本；排序上永远让位于用户值（D-07）。
  Future<DeviceDayData> dayData(String localDate) async {
    final day = DateTime.parse(localDate);
    final windowStart =
        day.subtract(const Duration(days: 1)).millisecondsSinceEpoch;
    final windowEnd = day.add(const Duration(days: 1)).millisecondsSinceEpoch;

    final sleepSamples = await _repo.samplesBetween(
      sampleType: HealthSampleType.sleep,
      startUtcMs: windowStart,
      endUtcMs: windowEnd,
    );
    final sleep = sleepForDate(mergeSleepSamples(sleepSamples), localDate);

    final workouts = await _repo.samplesBetween(
      sampleType: HealthSampleType.workout,
      startUtcMs: day.millisecondsSinceEpoch,
      endUtcMs: day.add(const Duration(days: 1)).millisecondsSinceEpoch,
    );

    return DeviceDayData(
      sleep: sleep,
      workouts: workouts,
      steps: (await _repo.dailyValue(localDate, HealthMetric.steps))?.value,
      activeEnergyKcal:
          (await _repo.dailyValue(localDate, HealthMetric.activeEnergyKcal))
              ?.value,
      fitness: {
        for (final m in fitnessMetrics)
          if (await _repo.dailyValue(localDate, m) case final row?)
            m: row.value,
      },
    );
  }
}
