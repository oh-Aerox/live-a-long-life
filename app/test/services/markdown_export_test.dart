import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:live_a_long_life/data/db/app_database.dart';
import 'package:live_a_long_life/data/field_meta.dart';
import 'package:live_a_long_life/data/repositories/attachment_repository.dart';
import 'package:live_a_long_life/data/repositories/medical_document_repository.dart';
import 'package:live_a_long_life/data/repositories/record_repository.dart';
import 'package:live_a_long_life/data/time_value.dart';
import 'package:live_a_long_life/services/markdown_export_service.dart';
import 'package:path/path.dart' as p;

import '../data/test_helpers.dart';

void main() {
  late TestEnv env;
  late Directory tmp;
  late Directory filesDir;
  late RecordRepository records;
  late MedicalDocumentRepository documents;
  late AttachmentRepository attachments;

  setUp(() async {
    env = await TestEnv.create();
    tmp = await Directory.systemTemp.createTemp('md_export_');
    filesDir = Directory(p.join(tmp.path, 'files'))..createSync();
    records = RecordRepository(env.db, env.ctx);
    documents = MedicalDocumentRepository(env.db, env.ctx);
    attachments = AttachmentRepository(env.db, env.ctx, filesDir: filesDir);
  });

  tearDown(() async {
    await env.dispose();
    await tmp.delete(recursive: true);
  });

  TimeValue day(String d) => TimeValue(
    localDate: d,
    precision: TimePrecision.dateOnly,
    source: TimeValueSource.userStated,
  );

  TimeValue at(DateTime local) => TimeValue(
    instantUtcMs: local.millisecondsSinceEpoch,
    tz: 'Asia/Shanghai',
    localDate:
        '${local.year}-${local.month.toString().padLeft(2, '0')}-'
        '${local.day.toString().padLeft(2, '0')}',
    precision: TimePrecision.exact,
    source: TimeValueSource.userStated,
  );

  FieldMeta meta(ReviewStatus s) =>
      FieldMeta(origin: FieldOrigin.modelInferred, reviewStatus: s);

  Future<String> importImage(String name) async {
    final src = File(p.join(tmp.path, name))
      ..writeAsBytesSync(utf8.encode(name));
    final r = await attachments.importFile(
      src,
      mimeType: 'image/jpeg',
      originalFilename: name,
    );
    return r.attachment.id;
  }

  Future<MarkdownExportResult> run() =>
      MarkdownExportService(env.db).export(Directory(p.join(tmp.path, 'out')));

  String read(String rel) =>
      File(p.join(tmp.path, 'out', rel)).readAsStringSync();
  bool exists(String rel) => File(p.join(tmp.path, 'out', rel)).existsSync();

  test('日常记录按类型分文件，按日期新→旧、同一天按时间，饮食照片只注明张数', () async {
    final photo = await importImage('lunch.jpg');
    await records.create(
      recordType: RecordType.meal,
      occurred: at(DateTime(2026, 11, 30, 12, 5)),
      dataJson: jsonEncode({
        'status': 'eaten',
        'meal_slot': 'lunch',
        'description': '牛肉面',
        'items': [
          {'name': '牛肉面', 'amount_text': '一碗'},
        ],
        'photo_attachment_ids': [photo],
        'notes': '汤没喝完',
      }),
      fieldMeta: const FieldMetaMap({}),
      producedBy: ProducedBy.userEdit(),
    );
    await records.create(
      recordType: RecordType.meal,
      occurred: at(DateTime(2026, 11, 30, 7, 40)),
      dataJson: jsonEncode({
        'status': 'eaten',
        'meal_slot': 'breakfast',
        'description': '豆浆油条',
        'items': [
          {'name': '豆浆'},
          {'name': '油条'},
        ],
      }),
      fieldMeta: const FieldMetaMap({}),
      producedBy: ProducedBy.userEdit(),
    );
    await records.create(
      recordType: RecordType.meal,
      occurred: day('2026-11-29'),
      dataJson: jsonEncode({'status': 'skipped', 'meal_slot': 'dinner'}),
      fieldMeta: const FieldMetaMap({}),
      producedBy: ProducedBy.userEdit(),
    );
    final deleted = await records.create(
      recordType: RecordType.mood,
      occurred: day('2026-11-30'),
      dataJson: jsonEncode({'description': '删掉的'}),
      fieldMeta: const FieldMetaMap({}),
      producedBy: ProducedBy.userEdit(),
    );
    await records.markDeleted(deleted.id);

    final result = await run();
    final meal = read('日常记录/饮食.md');
    expect(meal, contains('共 3 条'));
    expect(
      meal.indexOf('## 2026-11-30'),
      lessThan(meal.indexOf('## 2026-11-29')),
    );
    expect(meal.indexOf('07:40'), lessThan(meal.indexOf('12:05')));
    expect(meal, contains('午餐：牛肉面'));
    // 份量没写在描述里的单列；明细都在描述里的不重复。
    expect(meal, contains('内容：牛肉面（一碗）'));
    expect(meal, isNot(contains('内容：豆浆、油条')));
    expect(meal, contains('备注：汤没喝完'));
    expect(meal, contains('晚餐：明确没吃'));
    // 照片不导出，只注明张数。
    expect(meal, contains('照片：1 张（在应用里查看）'));
    expect(Directory(p.join(tmp.path, 'out', '附件')).existsSync(), isFalse);
    // 已删除的不导出，没有记录的类型不建文件。
    expect(exists('日常记录/心情.md'), isFalse);
    expect(read('索引.md'), contains('[饮食](日常记录/饮食.md)（3 条）'));
    expect(result.documentCount, greaterThan(0));
  });

  test('医疗文件一份一个文件，分病例夹与体检，标核对状态和异常，原件只注明个数', () async {
    final page = await importImage('report.jpg');
    final doc = await documents.create(
      pages: [MedicalPageRef(attachmentId: page, messageId: 'm', pageNo: 1)],
      docType: MedicalDocType.physicalExam,
      examDate: day('2025-03-02'),
    );
    await documents.updateInstitution(doc.id, '某某医院/体检中心');
    await records.create(
      recordType: RecordType.labPanel,
      occurred: day('2025-03-02'),
      dataJson: jsonEncode({
        'medical_document_id': doc.id,
        'results': [
          {
            'panel_raw': '血常规',
            'item_name_raw': '血红蛋白',
            'value_raw': '172',
            'value_num': 172,
            'unit_raw': 'g/L',
            'ref_range_raw': '130-175',
            'ref_low': 130,
            'ref_high': 175,
          },
          {
            'panel_raw': '血常规',
            'item_name_raw': '白细胞计数',
            'value_raw': '11.2',
            'value_num': 11.2,
            'unit_raw': '10^9/L',
            'ref_range_raw': '3.5-9.5',
            'ref_low': 3.5,
            'ref_high': 9.5,
            'flag_raw': '↑',
          },
        ],
        'findings': [
          {'section_raw': '超声提示', 'text_raw': '脂肪肝\n胆囊息肉'},
        ],
        'medications': [
          {'name': '阿莫西林', 'dose': '0.5g', 'frequency': '每日三次'},
        ],
      }),
      fieldMeta: FieldMetaMap({
        'results.0': meta(ReviewStatus.confirmed),
        'results.1': meta(ReviewStatus.unreviewed),
        'findings.0': meta(ReviewStatus.edited),
      }),
      producedBy: ProducedBy.medicalExtract('c'),
    );
    // 一份没提取、原件不在这台电脑上的病例。
    await documents.create(
      pages: const [
        MedicalPageRef(attachmentId: 'gone', messageId: 'm', pageNo: 1),
      ],
      docType: MedicalDocType.visitRecord,
      examDate: day('2025-04-01'),
    );
    await records.create(
      recordType: RecordType.condition,
      occurred: day('2025-03-02'),
      dataJson: jsonEncode({
        'name': '脂肪肝',
        'persistence': 'long_term',
        'status': 'active',
        'source_kind': 'report',
        'evidence_text': '超声提示：脂肪肝',
        'medical_document_id': doc.id,
      }),
      fieldMeta: FieldMetaMap({'condition': meta(ReviewStatus.confirmed)}),
      producedBy: ProducedBy.medicalExtract('c'),
    );

    final result = await run();
    // 机构名里的斜杠不能当成目录。
    const path = '体检/2025-03-02 某某医院 体检中心 体检报告.md';
    final md = read(path);
    expect(md, contains('| 血常规 | 血红蛋白 | 172 | g/L | 130-175 |  | 已核对 |'));
    expect(
      md,
      contains('| 血常规 | 白细胞计数 | **11.2** | 10^9/L | 3.5-9.5 | ↑ | 未核对 |'),
    );
    expect(md, contains('### 超声提示（已修改）'));
    expect(md, contains('脂肪肝  \n胆囊息肉'));
    expect(md, contains('| 阿莫西林 |  | 0.5g |  | 每日三次 |  |  | 未核对 |'));
    expect(md, contains('- 原件：1 个，没有随导出，在应用里查看'));
    expect(Directory(p.join(tmp.path, 'out', '附件')).existsSync(), isFalse);

    final visit = read('病例夹/2025-04-01 门诊病历.md');
    expect(visit, contains('还没有提取内容'));
    expect(visit, contains('原件请在应用里查看'));
    expect(read('体检/目录.md'), contains('(2025-03-02%20某某医院%20体检中心%20体检报告.md)'));

    final cond = read('身体状况.md');
    expect(cond, contains('## 长期状况'));
    expect(cond, contains('2025-03-02　脂肪肝（已核对，检查报告）'));
    expect(cond, contains('依据：超声提示：脂肪肝'));
    expect(cond, contains('(体检/2025-03-02%20某某医院%20体检中心%20体检报告.md)'));

    final labs = read('检验指标.md');
    expect(labs, contains('## 血常规'));
    expect(labs, contains('### 血红蛋白'));
    expect(labs, contains('| 2025-03-02 | **11.2** |'));

    final index = read('索引.md');
    expect(index, contains('[体检](体检/目录.md)（1 份）'));
    expect(index, contains('[病例夹](病例夹/目录.md)（1 份）'));
    expect(index, contains('原件没有随导出'));
    expect(result.documentCount, greaterThan(0));
  });

  test('健康数据按天合并步数、睡眠、体能训练；周报同一周只留最新', () async {
    final db = env.db;
    Future<void> daily(String date, HealthMetric m, double v) => db
        .into(db.healthDaily)
        .insert(
          HealthDailyCompanion.insert(
            id: '$date-${m.name}',
            userId: 'u',
            createdAt: 0,
            createdOnDevice: 'd',
            localDate: date,
            aggTz: 'Asia/Shanghai',
            intervalStartUtc: 0,
            intervalEndUtc: 0,
            metric: m,
            value: v,
            fetchedAt: 0,
          ),
        );
    await daily('2026-11-30', HealthMetric.steps, 8123.4);
    await daily('2026-11-30', HealthMetric.activeEnergyKcal, 410);
    Future<void> sample(
      String id,
      HealthSampleType type,
      DateTime s,
      DateTime e, {
      SleepStage? stage,
      String? workout,
    }) => db
        .into(db.healthSamples)
        .insert(
          HealthSamplesCompanion.insert(
            id: id,
            userId: 'u',
            createdAt: 0,
            createdOnDevice: 'd',
            platformUuid: id,
            sampleType: type,
            startUtc: s.millisecondsSinceEpoch,
            endUtc: e.millisecondsSinceEpoch,
            tz: 'Asia/Shanghai',
            sleepStage: Value(stage),
            workoutType: Value(workout),
            sourceName: 'Apple Watch',
            fetchedAt: 0,
          ),
        );
    await sample(
      's1',
      HealthSampleType.sleep,
      DateTime(2026, 11, 29, 23, 30),
      DateTime(2026, 11, 30, 7, 0),
      stage: SleepStage.core,
    );
    await sample(
      'w1',
      HealthSampleType.workout,
      DateTime(2026, 11, 30, 18),
      DateTime(2026, 11, 30, 18, 45),
      workout: 'running',
    );

    Future<void> weekly(String id, int generatedAt, String body) => db
        .into(db.analysisArtifacts)
        .insert(
          AnalysisArtifactsCompanion.insert(
            id: id,
            userId: 'u',
            createdAt: 0,
            createdOnDevice: 'd',
            kind: AnalysisKind.weeklyReview,
            periodStart: '2026-11-23',
            periodEnd: '2026-11-29',
            dataGeneration: 'g',
            dataCutoffSeq: 1,
            dependsOn: '{}',
            generatedAt: generatedAt,
            generator: '{}',
            modelCallIds: '[]',
            contentMd: body,
            citations: '[]',
          ),
        );
    await weekly('a1', 1, '旧的');
    await weekly('a2', 2, '## 本周概况\n睡得不错');

    await run();
    final health = read('健康数据.md');
    expect(
      health,
      contains(
        '| 2026-11-30 | 8123 | 410 | 23:30–07:00，睡了 7 小时 30 分 | 跑步 45 分钟 |',
      ),
    );
    final report = read('周报/2026-11-23 至 2026-11-29.md');
    expect(report, contains('睡得不错'));
    expect(report, isNot(contains('旧的')));
    expect(read('索引.md'), contains('[周报](周报/目录.md)（1 份）'));
  });

  test('健身.md：每日活动与体能训练详情（距离、配速、心率）；不认识的指标跳过', () async {
    final db = env.db;
    Future<void> daily(String date, HealthMetric m, double v) => db
        .into(db.healthDaily)
        .insert(
          HealthDailyCompanion.insert(
            id: '$date-${m.name}',
            userId: 'u',
            createdAt: 0,
            createdOnDevice: 'd',
            localDate: date,
            aggTz: 'Asia/Shanghai',
            intervalStartUtc: 0,
            intervalEndUtc: 0,
            metric: m,
            value: v,
            fetchedAt: 0,
          ),
        );
    await daily('2026-12-11', HealthMetric.activeEnergyKcal, 637.4);
    await daily('2026-12-11', HealthMetric.exerciseMinutes, 66);
    await daily('2026-12-11', HealthMetric.standMinutes, 142.3);
    await daily('2026-12-11', HealthMetric.distanceWalkingRunningM, 7234);
    await daily('2026-12-11', HealthMetric.basalEnergyKcal, 1680);
    await daily('2026-12-11', HealthMetric.restingHeartRate, 58.2);
    await daily('2026-12-10', HealthMetric.steps, 5000);
    // 更新版本的手机同步来的、这一版不认识的指标。
    await db.customStatement(
      "INSERT INTO health_daily (id, user_id, created_at, created_on_device, "
      "local_date, agg_tz, interval_start_utc, interval_end_utc, metric, "
      "value, fetched_at) VALUES ('x', 'u', 0, 'd', '2026-12-11', "
      "'Asia/Shanghai', 0, 0, 'vo2_max', 40, 0)",
    );
    final start = DateTime.utc(2026, 12, 8, 11, 5); // 上海 19:05
    await db
        .into(db.healthSamples)
        .insert(
          HealthSamplesCompanion.insert(
            id: 'w1',
            userId: 'u',
            createdAt: 0,
            createdOnDevice: 'd',
            platformUuid: 'w1',
            sampleType: HealthSampleType.workout,
            startUtc: start.millisecondsSinceEpoch,
            endUtc: start
                .add(const Duration(minutes: 37))
                .millisecondsSinceEpoch,
            tz: 'Asia/Shanghai',
            workoutType: const Value('RUNNING'),
            energyKcal: const Value(328),
            distanceM: const Value(5100),
            avgHeartRate: const Value(151.6),
            maxHeartRate: const Value(171),
            sourceName: 'Apple Watch',
            fetchedAt: 0,
          ),
        );

    await run();
    final fitness = read('健身.md');
    expect(
      fitness,
      contains('| 2026-12-11 | 637 | 66 | 142 | 7.2 | 1680 | 58 |'),
    );
    // 只有步数的那天不在健身表里。
    expect(fitness, isNot(contains('2026-12-10')));
    expect(
      fitness,
      contains(
        '| 2026-12-08 | 19:05–19:42 | 跑步 | 37 分钟 | 328 | 5.10 公里 | '
        '每公里 7 分 15 秒 | 152 | 171 | Apple Watch |',
      ),
    );
    expect(read('索引.md'), contains('[健身](健身.md)（1 天，体能训练 1 次）'));
    // 健康数据.md 照旧。
    expect(read('健康数据.md'), contains('| 2026-12-11 |  | 637 |'));
  });

  test('再次导出到同一目录：内容没变的文档不重写、清理不再有的（含旧版导出的原件），用户的文件不碰', () async {
    final photo = await importImage('a.jpg');
    Future<RecordRow> meal(String date, String desc, {List<String>? photos}) =>
        records.create(
          recordType: RecordType.meal,
          occurred: day(date),
          dataJson: jsonEncode({
            'status': 'eaten',
            'meal_slot': 'lunch',
            'description': desc,
            'photo_attachment_ids': ?photos,
          }),
          fieldMeta: const FieldMetaMap({}),
          producedBy: ProducedBy.userEdit(),
        );
    await meal('2026-11-01', '面条', photos: [photo]);
    final mood = await records.create(
      recordType: RecordType.mood,
      occurred: day('2026-11-01'),
      dataJson: jsonEncode({'description': '还行'}),
      fieldMeta: const FieldMetaMap({}),
      producedBy: ProducedBy.userEdit(),
    );

    // 旧版导出复制过原件：清单里带哈希的 附件/ 文件。
    final out = Directory(p.join(tmp.path, 'out'))..createSync();
    File(p.join(out.path, '附件', '饮食 2026-11-01 1.jpg'))
      ..createSync(recursive: true)
      ..writeAsStringSync('jpg');
    File(
      p.join(out.path, MarkdownExportService.manifestName),
    ).writeAsStringSync(
      jsonEncode({
        'format_version': 1,
        'files': {'附件/饮食 2026-11-01 1.jpg': 'abc'},
      }),
    );

    final first = await run();
    expect(first.updated, isTrue);
    expect(first.removedFiles, 1);
    expect(Directory(p.join(out.path, '附件')).existsSync(), isFalse);
    expect(exists(MarkdownExportService.manifestName), isTrue);
    File(p.join(tmp.path, 'out', '我的笔记.md')).writeAsStringSync('自己写的');
    final healthless = File(p.join(tmp.path, 'out', '日常记录', '饮食.md'));
    final mealTime = healthless.lastModifiedSync();

    // 心情删掉、新增一顿饭。
    await records.markDeleted(mood.id);
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await meal('2026-11-02', '米饭');

    final second = await run();
    expect(second.updated, isTrue);
    expect(read('日常记录/饮食.md'), contains('米饭'));
    expect(healthless.lastModifiedSync(), isNot(mealTime));
    expect(exists('日常记录/心情.md'), isFalse);
    expect(second.removedFiles, 1);
    expect(read('我的笔记.md'), '自己写的');

    // 什么都没变：最多索引重写（导出时间到分钟，跨分钟才变）。
    final third = await run();
    expect(third.removedFiles, 0);
    expect(third.changedDocuments, lessThanOrEqualTo(1));
  });

  test('选到已有别的文件的目录时导出到里面的子文件夹；空目录和导出过的目录直接用', () async {
    final empty = Directory(p.join(tmp.path, 'empty'))..createSync();
    expect((await MarkdownExportService.resolveTarget(empty)).path, empty.path);
    final missing = Directory(p.join(tmp.path, 'nope'));
    expect(
      (await MarkdownExportService.resolveTarget(missing)).path,
      missing.path,
    );

    final docs = Directory(p.join(tmp.path, 'docs'))..createSync();
    File(p.join(docs.path, '简历.pdf')).writeAsStringSync('x');
    final sub = await MarkdownExportService.resolveTarget(docs);
    expect(sub.path, p.join(docs.path, '长命百岁导出'));

    await MarkdownExportService(env.db).export(sub);
    // 再选同一个"文稿"，还是更新那个子文件夹；直接选子文件夹也一样。
    expect((await MarkdownExportService.resolveTarget(docs)).path, sub.path);
    expect((await MarkdownExportService.resolveTarget(sub)).path, sub.path);

    // 子文件夹名被用户自己的文件夹占了就加序号。
    final other = Directory(p.join(tmp.path, 'other'))..createSync();
    File(p.join(other.path, 'x.txt')).writeAsStringSync('x');
    Directory(p.join(other.path, '长命百岁导出')).createSync();
    File(p.join(other.path, '长命百岁导出', 'y.txt')).writeAsStringSync('y');
    expect(
      (await MarkdownExportService.resolveTarget(other)).path,
      p.join(other.path, '长命百岁导出 2'),
    );
  });

  test('没有数据时只写索引', () async {
    final result = await run();
    expect(read('索引.md'), contains('还没有可以导出的数据'));
    expect(result.documentCount, 1);
  });
}
