import 'package:flutter_test/flutter_test.dart';
import 'package:live_a_long_life/data/db/app_database.dart';
import 'package:live_a_long_life/data/repositories/health_repository.dart';
import 'package:live_a_long_life/data/repositories/settings_repository.dart';
import 'package:live_a_long_life/services/health_service.dart';
import 'package:live_a_long_life/services/sleep_merge.dart';

import '../data/test_helpers.dart';

/// 本地时间快捷构造（测试机时区无关紧要，合并逻辑只看相对间隔）。
int at(int day, int hour, [int minute = 0]) =>
    DateTime(2026, 9, day, hour, minute).millisecondsSinceEpoch;

HealthSample sample({
  required String uuid,
  required int start,
  required int end,
  SleepStage? stage,
  String source = 'Apple Watch',
  HealthSampleType type = HealthSampleType.sleep,
}) =>
    HealthSample(
      id: uuid,
      userId: 'u',
      createdAt: 0,
      createdOnDevice: 'd',
      version: 1,
      platformUuid: uuid,
      sampleType: type,
      startUtc: start,
      endUtc: end,
      tz: 'Asia/Shanghai',
      tzInferred: true,
      sleepStage: stage,
      sourceName: source,
      fetchedAt: 0,
    );

void main() {
  group('睡眠合并（D-11）', () {
    test('重叠阶段去重不相加；入睡/醒来取阶段样本首尾；归到醒来那天', () {
      final segments = mergeSleepSamples([
        // 23:30–03:00 核心，02:00–04:00 深睡（重叠 1 小时）
        sample(uuid: 'a', start: at(25, 23, 30), end: at(26, 3), stage: SleepStage.core),
        sample(uuid: 'b', start: at(26, 2), end: at(26, 4), stage: SleepStage.deep),
        // 清醒不计入时长
        sample(uuid: 'c', start: at(26, 4), end: at(26, 4, 30), stage: SleepStage.awake),
        // 在床样本单独汇总
        sample(uuid: 'd', start: at(25, 23), end: at(26, 5), stage: SleepStage.inBed),
      ]);

      expect(segments, hasLength(1));
      final s = segments.single;
      // 23:30–04:00 并集 = 4.5 小时 = 270 分钟
      expect(s.sleepDurationMin, 270);
      expect(s.sleepOnsetMs, at(25, 23, 30));
      expect(s.wakeMs, at(26, 4));
      expect(s.inBedDurationMin, 6 * 60);
      expect(s.localDate, '2026-09-26'); // 醒来那天
    });

    test('间隔超过 1 小时分成两段；午睡归当天', () {
      final segments = mergeSleepSamples([
        sample(uuid: 'a', start: at(25, 23), end: at(26, 7), stage: SleepStage.core),
        sample(uuid: 'b', start: at(26, 13), end: at(26, 14), stage: SleepStage.core),
      ]);
      expect(segments, hasLength(2));
      expect(segments[0].localDate, '2026-09-26');
      expect(segments[1].sleepDurationMin, 60);
      // 一天两段时主段取时长最长的
      final main = sleepForDate(segments, '2026-09-26');
      expect(main!.sleepDurationMin, 8 * 60);
    });

    test('多来源同时有阶段数据：只用优先级最高的来源（Watch > iPhone）', () {
      final segments = mergeSleepSamples([
        sample(uuid: 'w', start: at(26, 0), end: at(26, 6), stage: SleepStage.core),
        sample(
            uuid: 'p',
            start: at(26, 0),
            end: at(26, 8), // iPhone 记得更长，但不应采用
            stage: SleepStage.asleepUnspecified,
            source: 'iPhone'),
      ]);
      expect(segments.single.sleepDurationMin, 6 * 60);
      expect(segments.single.sourceName, 'Apple Watch');
    });

    test('只有在床数据：睡眠时长未知，不把在床写入睡眠时长（D-11）', () {
      final segments = mergeSleepSamples([
        sample(uuid: 'a', start: at(25, 23), end: at(26, 7), stage: SleepStage.inBed, source: 'iPhone'),
      ]);
      final s = segments.single;
      expect(s.sleepDurationMin, isNull);
      expect(s.sleepOnsetMs, isNull);
      expect(s.inBedDurationMin, 8 * 60);
      expect(s.localDate, '2026-09-26');
    });

    test('已在来源删除的样本不参与合并', () {
      final removed = HealthSample(
        id: 'x',
        userId: 'u',
        createdAt: 0,
        createdOnDevice: 'd',
        version: 1,
        platformUuid: 'x',
        sampleType: HealthSampleType.sleep,
        startUtc: at(26, 0),
        endUtc: at(26, 6),
        tz: 'Asia/Shanghai',
        tzInferred: true,
        sleepStage: SleepStage.core,
        sourceName: 'Apple Watch',
        fetchedAt: 0,
        removedInSourceAt: 1,
      );
      expect(mergeSleepSamples([removed]), isEmpty);
    });
  });

  group('安卓活动能量按来源取一个求和', () {
    EnergyPoint p(double kcal, String source) =>
        EnergyPoint(startMs: 0, endMs: 1, kcal: kcal, sourceName: source);

    test('Watch 优先，iPhone 的重复计量不累加', () {
      expect(
          activeEnergyOfPreferredSource(
              [p(200, 'Apple Watch'), p(120, 'Apple Watch'), p(300, 'iPhone')]),
          320);
    });

    test('没有点时为 null（不是 0）', () {
      expect(activeEnergyOfPreferredSource([]), isNull);
    });
  });

  group('健身指标的来源挑选', () {
    test('锻炼、站立：按来源分别求和，取合计最大的来源', () {
      expect(
          maxSourceTotal(const [
            SourcedValue('watch', 30),
            SourcedValue('watch', 25),
            SourcedValue('phone', 40),
          ]),
          55);
      expect(maxSourceTotal(const []), isNull);
    });

    test('训练心率：只用样本最多的来源，算平均和最高', () {
      final hr = workoutHeartRate(const [
        SourcedValue('watch', 140),
        SourcedValue('watch', 150),
        SourcedValue('watch', 172),
        SourcedValue('other', 90),
      ])!;
      expect(hr.avg, closeTo(154, 0.01));
      expect(hr.max, 172);
      expect(workoutHeartRate(const []), isNull);
    });
  });

  group('HealthService 同步（假端口）', () {
    late TestEnv env;
    late HealthRepository repo;
    late SettingsRepository settings;

    setUp(() async {
      env = await TestEnv.create();
      repo = HealthRepository(env.db, env.ctx);
      settings = SettingsRepository(env.db);
    });

    tearDown(() => env.dispose());

    HealthService serviceWith(HealthPort port) => HealthService(
        repository: repo, settings: settings, tz: 'Asia/Shanghai', port: port);

    test('样本入库、步数与活动能量按天聚合；重复同步不重复建行', () async {
      final yesterday = DateTime.now().subtract(const Duration(days: 1));
      final port = _FakePort(
        samples: [
          HealthSampleInput(
            platformUuid: 'sleep-1',
            sampleType: HealthSampleType.sleep,
            startUtcMs: yesterday.millisecondsSinceEpoch,
            endUtcMs:
                yesterday.add(const Duration(hours: 7)).millisecondsSinceEpoch,
            tz: 'Asia/Shanghai',
            sleepStage: SleepStage.core,
            sourceName: 'Apple Watch',
          ),
        ],
        energy: 320,
        steps: 8000,
      );
      final service = serviceWith(port);

      expect(await service.syncNow(), 1);
      // 再次同步：同一 UUID 不重复。
      expect(await service.syncNow(), 0);

      final today = DateTime.now();
      final localDate =
          '${today.year}-${today.month.toString().padLeft(2, '0')}-${today.day.toString().padLeft(2, '0')}';
      final steps = await repo.dailyValue(localDate, HealthMetric.steps);
      expect(steps!.value, 8000);
      final kcal =
          await repo.dailyValue(localDate, HealthMetric.activeEnergyKcal);
      expect(kcal!.value, 320);

      // dayData 汇总可读。
      final day = await service.dayData(localDate);
      expect(day.steps, 8000);
      expect(day.activeEnergyKcal, 320);
    });

    test('A-12：读不到任何数据时不建行，dayData 为空（暂未读取到 ≠ 0）', () async {
      final service =
          serviceWith(_FakePort(samples: [], steps: null));
      expect(await service.syncNow(), 0);
      final today = DateTime.now();
      final localDate =
          '${today.year}-${today.month.toString().padLeft(2, '0')}-${today.day.toString().padLeft(2, '0')}';
      expect(await repo.dailyValue(localDate, HealthMetric.steps), isNull);
      expect((await service.dayData(localDate)).isEmpty, isTrue);
    });

    test('healthkit_enabled_types 关掉的类型不入库（R-17 设置）', () async {
      await settings.set('healthkit_enabled_types', ['steps']);
      final yesterday = DateTime.now().subtract(const Duration(days: 1));
      final port = _FakePort(
        samples: [
          HealthSampleInput(
            platformUuid: 's1',
            sampleType: HealthSampleType.sleep,
            startUtcMs: yesterday.millisecondsSinceEpoch,
            endUtcMs:
                yesterday.add(const Duration(hours: 7)).millisecondsSinceEpoch,
            tz: 'Asia/Shanghai',
            sleepStage: SleepStage.core,
            sourceName: 'Apple Watch',
          ),
        ],
        energy: 100,
        steps: 5000,
      );
      final service = serviceWith(port);
      expect(await service.syncNow(), 0); // 睡眠被关掉
      final today = DateTime.now();
      final localDate =
          '${today.year}-${today.month.toString().padLeft(2, '0')}-${today.day.toString().padLeft(2, '0')}';
      expect((await repo.dailyValue(localDate, HealthMetric.steps))!.value,
          5000);
      expect(await repo.dailyValue(localDate, HealthMetric.activeEnergyKcal),
          isNull);
    });

    test('autoSync：开关关着不读；开着先确认授权再同步', () async {
      final port = _FakePort(samples: [], steps: 100);
      final service = serviceWith(port);

      await service.autoSync();
      expect(port.authChecks, 0);
      expect(await settings.get('health_last_sync_ms'), isNull);

      await settings.set('healthkit_sync_enabled', true);
      await service.autoSync();
      expect(port.authChecks, 1);
      expect(await settings.get('health_last_sync_ms'), isNotNull);
    });

    test('autoSync：读取失败不抛出，也不推进同步时间（下次重读）', () async {
      await settings.set('healthkit_sync_enabled', true);
      final port = _FakePort(samples: [], steps: 100)
        ..fetchError = Exception('Authorization not determined');
      await serviceWith(port).autoSync();
      expect(await settings.get('health_last_sync_ms'), isNull);
    });

    test('活动能量：升级后第一次同步从最早一天起重算旧值，之后只读增量窗口',
        () async {
      final old = DateTime(2026, 8, 15); // 早于健身数据回补起点
      final oldDate =
          '${old.year}-${old.month.toString().padLeft(2, '0')}-${old.day.toString().padLeft(2, '0')}';
      // 旧版本按来源名取单一来源求和写下的偏低值。
      await repo.upsertDaily(
        localDate: oldDate,
        aggTz: 'Asia/Shanghai',
        intervalStartUtcMs: 0,
        intervalEndUtcMs: 1,
        metric: HealthMetric.activeEnergyKcal,
        value: 5,
      );
      final port = _FakePort(samples: [], energy: 450, steps: null);
      final service = serviceWith(port);

      await service.syncNow();
      expect(
          (await repo.dailyValue(oldDate, HealthMetric.activeEnergyKcal))!
              .value,
          450);
      expect(port.energyDays.first, DateTime.parse(oldDate));
      expect(await settings.get(HealthService.energyRecalcKey), isTrue);

      port.energyDays.clear();
      await service.syncNow();
      // 第二次从上次同步往前 2 天读起，最多 3～4 天。
      expect(port.energyDays.length, lessThanOrEqualTo(4));
    });

    test('健身数据：第一次同步从 2026-09-01 回补，写入健身指标和训练心率；之后照常增量',
        () async {
      final start = DateTime.now().subtract(const Duration(days: 1));
      final port = _FakePort(
        samples: [
          HealthSampleInput(
            platformUuid: 'w1',
            sampleType: HealthSampleType.workout,
            startUtcMs: start.millisecondsSinceEpoch,
            endUtcMs:
                start.add(const Duration(minutes: 30)).millisecondsSinceEpoch,
            tz: 'Asia/Shanghai',
            workoutType: 'RUNNING',
            sourceName: 'Apple Watch',
          ),
        ],
        energy: 500,
        fitness: {
          HealthMetric.exerciseMinutes: 42,
          HealthMetric.restingHeartRate: 58,
        },
        heart: const [SourcedValue('watch', 150), SourcedValue('watch', 160)],
        steps: null,
      );
      final service = serviceWith(port);
      await service.syncNow();

      expect(port.fetchStarts.single, HealthService.backfillStart);
      expect(port.energyDays.first, HealthService.backfillStart);
      expect(await settings.get(HealthService.backfillKey), isTrue);
      expect(service.backfilling.value, isFalse);
      expect(
          (await repo.dailyValue('2026-09-01', HealthMetric.exerciseMinutes))!
              .value,
          42);
      final w = (await env.db.select(env.db.healthSamples).get()).single;
      expect(w.avgHeartRate, 155);
      expect(w.maxHeartRate, 160);
      final day = DateTime.now();
      final data = await service.dayData(HealthService.localDateOf(day));
      expect(data.fitness[HealthMetric.restingHeartRate], 58);

      port.fetchStarts.clear();
      await service.syncNow();
      expect(port.fetchStarts.single.isAfter(HealthService.backfillStart),
          isTrue);
    });

    test('关掉 fitness 时不读健身指标和训练心率', () async {
      await settings.set('healthkit_enabled_types',
          ['sleep', 'steps', 'workout', 'active_energy']);
      final port = _FakePort(samples: [], energy: 300, steps: null);
      await serviceWith(port).syncNow();
      expect(
          port.requestedMetrics
              .every((m) => m.length == 1 && m.contains(HealthMetric.activeEnergyKcal)),
          isTrue);
    });

    test('回补中途失败：不置完成，下次重来', () async {
      final port = _FakePort(samples: [], steps: null)
        ..fetchError = Exception('boom');
      final service = serviceWith(port);
      await expectLater(service.syncNow(), throwsException);
      expect(await settings.get(HealthService.backfillKey), isNot(isTrue));
      expect(service.backfilling.value, isFalse);
    });

    test('同步进行中再次调用共用同一次', () async {
      final service =
          serviceWith(_FakePort(samples: [], steps: 100));
      final a = service.syncNow();
      final b = service.syncNow();
      expect(identical(a, b), isTrue);
      await a;
      final c = service.syncNow();
      expect(identical(c, a), isFalse);
      await c;
    });
  });
}

class _FakePort implements HealthPort {
  _FakePort({
    required this.samples,
    this.energy,
    this.fitness = const {},
    this.heart = const [],
    required this.steps,
  });

  final List<HealthSampleInput> samples;

  /// 每天返回的活动能量（统计查询的结果）；null 表示读不到。
  final double? energy;

  /// 每天返回的健身指标。
  final Map<HealthMetric, double> fitness;

  /// 任意时段返回的心率样本。
  final List<SourcedValue> heart;
  final int? steps;

  /// 读过按天指标的日期（本地零点），用来核对读取范围。
  final energyDays = <DateTime>[];

  /// 每次 dailyStats 请求的指标。
  final requestedMetrics = <Set<HealthMetric>>[];

  /// fetch 的起点。
  final fetchStarts = <DateTime>[];

  int authChecks = 0;
  Object? fetchError;

  @override
  Future<bool> requestAuthorization() async => true;

  @override
  Future<void> ensureReadAuthorization() async => authChecks++;

  @override
  Future<HealthFetchResult> fetch(DateTime start, DateTime end) async {
    if (fetchError != null) throw fetchError!;
    fetchStarts.add(start);
    return HealthFetchResult(samples: samples);
  }

  @override
  Future<Map<HealthMetric, double>> dailyStats(
      DateTime dayStart, DateTime dayEnd, Set<HealthMetric> metrics) async {
    energyDays.add(dayStart);
    requestedMetrics.add(metrics);
    return {
      if (energy != null && metrics.contains(HealthMetric.activeEnergyKcal))
        HealthMetric.activeEnergyKcal: energy!,
      for (final e in fitness.entries)
        if (metrics.contains(e.key)) e.key: e.value,
    };
  }

  @override
  Future<List<SourcedValue>> heartRates(DateTime start, DateTime end) async =>
      heart;

  @override
  Future<int?> totalSteps(DateTime start, DateTime end) async => steps;
}
