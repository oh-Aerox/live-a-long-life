import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import '../data/condition_entry.dart';
import '../data/data_profile.dart';
import '../data/db/app_database.dart';
import '../data/field_meta.dart';
import '../data/lab_abnormal.dart';
import '../data/record_summary.dart';
import '../data/same_item.dart';
import '../data/time_value.dart';
import '../data/workout_names.dart';
import 'sleep_merge.dart';

/// 一次 Markdown 导出的结果。
class MarkdownExportResult {
  MarkdownExportResult({
    required this.directory,
    required this.updated,
    required this.documentCount,
    required this.changedDocuments,
    required this.fileCount,
    required this.copiedFiles,
    required this.removedFiles,
    required this.missingFiles,
  });

  final Directory directory;

  /// 是在上次导出的基础上更新（目录里有导出清单）。
  final bool updated;

  /// 这次导出的 Markdown 文件总数，其中内容有变化、重新写入的 [changedDocuments] 个。
  final int documentCount;
  final int changedDocuments;

  /// 导出里的原件总数，其中这次新复制的 [copiedFiles] 个（其余上次已复制过）。
  final int fileCount;
  final int copiedFiles;

  /// 上次导出过、这次不再有的文件（删掉的记录、改了名的文件），已清理。
  final int removedFiles;

  /// 引用到但这台电脑上没有的原件数。
  final int missingFiles;
}

/// 电脑端把数据导出成按类别分文件的 Markdown（D-52），给人看也方便交给
/// AI。只读数据库，不写任何记录（D-12）；和手机的"导出数据"（供恢复用的
/// data.json）是两回事，不能用来恢复。
///
/// 布局：
/// - `索引.md`：导出时间、各文件链接、核对状态说明
/// - `日常记录/饮食.md` 等：每类一个文件，按日期新→旧分节，一天内按时间
/// - `病例夹/`、`体检/`：每份医疗文件一个文件（检验结果、文字内容、用药）
/// - `身体状况.md`、`检验指标.md`：长期状况与近期疾病、各项目历次结果
/// - `健康数据.md`：设备的步数、活动能量、睡眠、体能训练，按天
/// - `健身.md`：每日活动（锻炼、站立、距离、静息能量与心率）和体能训练详情
/// - `周报/`：每份周报一个文件
/// - `附件/`：引用到的原件，文档里用相对链接
///
/// 再次导出到同一目录就是更新：文档按最新数据重写（内容没变的不动），
/// 原件只复制新增或变化的；目录里的导出清单（[manifestName]）记着上次
/// 写了哪些文件，这次不再生成的删掉。清单之外的文件（用户自己放的）不碰。
class MarkdownExportService {
  MarkdownExportService(this._db, {required this.filesDir});

  final AppDatabase _db;

  /// 本机附件目录（同 [ExportService.filesDir]）。
  final Directory filesDir;

  /// 默认导出位置：文稿下的"长命百岁导出"（与备份目录并列）。
  static Future<Directory> exportRoot() async {
    final documents = Platform.isWindows
        ? (await getApplicationDocumentsDirectory()).path
        : p.join(Platform.environment['HOME'] ?? '.', 'Documents');
    return Directory(p.join(documents, DataProfile.suffixed('长命百岁导出')));
  }

  /// 导出清单的文件名（隐藏文件）：记录导出写了哪些文件，原件带哈希。
  static const manifestName = '.长命百岁导出清单.json';

  /// 用户选的目录 [chosen] 实际导出到哪里：空目录或上次导出过的目录
  /// 直接用；里面已有别的文件（比如选了"文稿"）时，在里面建"长命百岁导出"
  /// 子文件夹，免得和用户的文件混在一起，那个名字也被占了就加序号。
  static Future<Directory> resolveTarget(Directory chosen) async {
    Future<bool> usable(Directory d) async {
      if (!await d.exists()) return true;
      if (await File(p.join(d.path, manifestName)).exists()) return true;
      return await d.list().every((e) => p.basename(e.path) == '.DS_Store');
    }

    if (await usable(chosen)) return chosen;
    final base = p.join(chosen.path, DataProfile.suffixed('长命百岁导出'));
    var dir = Directory(base);
    for (var n = 2; !await usable(dir); n++) {
      dir = Directory('$base $n');
    }
    return dir;
  }

  static const _dailyTypes = [
    RecordType.meal,
    RecordType.sleep,
    RecordType.mood,
    RecordType.symptom,
    RecordType.exercise,
    RecordType.note,
  ];

  late Directory _out;
  final _attachments = <String, Attachment>{};
  final _localFiles = <String, File>{};

  /// 附件 ID → 导出后的相对路径（相对导出根目录）；同一原件只复制一次。
  final _copied = <String, String>{};
  final _usedNames = <String>{};
  final _missing = <String>{};

  /// 上次导出清单里的文件（相对路径 → 原件哈希，文档为 null）。
  Map<String, String?> _previous = {};

  /// 这次导出写出的文件，同上。
  final _written = <String, String?>{};
  int _changedDocuments = 0;
  int _copiedFiles = 0;

  /// 导出到 [target]（不存在会新建）。
  Future<MarkdownExportResult> export(Directory target) async {
    _out = target;
    for (final c in [_attachments, _localFiles, _copied, _pendingCopies]) {
      c.clear();
    }
    _usedNames.clear();
    _missing.clear();
    _written.clear();
    _changedDocuments = 0;
    _copiedFiles = 0;
    await _out.create(recursive: true);
    _previous = await _readManifest();
    await _loadAttachments();

    final rows = await _currentRecords();
    final byType = <RecordType, List<_Rec>>{};
    for (final r in rows) {
      (byType[r.record.recordType] ??= []).add(r);
    }

    final index = <String>[];

    final daily = <String>[];
    for (final type in _dailyTypes) {
      final list = byType[type] ?? const <_Rec>[];
      if (list.isEmpty) continue;
      final name = recordTypeLabels[type]!;
      await _write('日常记录/$name.md', _dailyFile(type, list));
      daily.add('- [$name](${_link('日常记录/$name.md')})（${list.length} 条）');
    }
    if (daily.isNotEmpty) index.addAll(['## 日常记录', '', ...daily, '']);

    final medical = await _medicalSection(byType);
    if (medical.isNotEmpty) index.addAll(['## 医疗', '', ...medical, '']);

    final health = await _healthFile();
    final fitness = await _fitnessFile();
    final weekly = await _weeklyReports();
    if (health != null || fitness != null || weekly.isNotEmpty) {
      index.addAll(['## 健康数据与周报', '']);
      if (health != null) {
        await _write('健康数据.md', health.$1);
        index.add('- [健康数据](${_link('健康数据.md')})（${health.$2} 天）');
      }
      if (fitness != null) {
        await _write('健身.md', fitness.$1);
        index.add(
          '- [健身](${_link('健身.md')})（${fitness.$2} 天，'
          '体能训练 ${fitness.$3} 次）',
        );
      }
      index.addAll(weekly);
      index.add('');
    }

    final now = DateTime.now();
    await _write(
      '索引.md',
      [
        '# 长命百岁导出',
        '',
        '导出于 ${_dateTime(now.millisecondsSinceEpoch)}，内容是这台电脑上从手机'
            '同步来的数据。导出的文件没有加密，请保存在安全的位置。',
        '',
        if (index.isEmpty) '还没有可以导出的数据。' else ...index,
        '## 说明',
        '',
        '- 医疗文件里的检验结果、文字内容、用药和身体状况都标了核对状态：'
            '**已核对**、**已修改**是你在手机上确认或改过的，**未核对**是模型从'
            '原件里提取、还没确认的，可能有识别错误。',
        '- 日常记录是从你发的消息里整理出来的，描述尽量沿用原话。',
        '- 原件在 `附件/` 文件夹里，文档里的链接都是相对路径，整个文件夹'
            '一起移动不会失效。${_missing.isEmpty ? '' : '有 ${_missing.length} '
                      '个原件不在这台电脑上，文档里注明了"原件不在电脑上"。'}',
        '',
      ].join('\n'),
    );

    final removed = await _removeStale();
    await File(p.join(_out.path, manifestName)).writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'format_version': 1,
        'exported_at': now.toUtc().toIso8601String(),
        'files': _written,
      }),
    );

    return MarkdownExportResult(
      directory: _out,
      updated: _previous.isNotEmpty,
      documentCount: _written.values.where((v) => v == null).length,
      changedDocuments: _changedDocuments,
      fileCount: _copied.length,
      copiedFiles: _copiedFiles,
      removedFiles: removed,
      missingFiles: _missing.length,
    );
  }

  Future<Map<String, String?>> _readManifest() async {
    final f = File(p.join(_out.path, manifestName));
    if (!await f.exists()) return {};
    try {
      final files = (jsonDecode(await f.readAsString()) as Map)['files'] as Map;
      return files.map((k, v) => MapEntry(k as String, v as String?));
    } on Object {
      // 清单坏了按全新导出处理：旧文件留着不删，只是不再认得。
      return {};
    }
  }

  /// 删掉上次导出过、这次不再生成的文件，以及因此变空的文件夹。
  Future<int> _removeStale() async {
    var removed = 0;
    final dirs = <String>{};
    for (final rel in _previous.keys) {
      if (_written.containsKey(rel)) continue;
      // 清单是可以被改的文件，越出导出目录的路径不认。
      if (p.isAbsolute(rel) || p.split(rel).contains('..')) continue;
      final f = File(p.join(_out.path, rel));
      if (await f.exists()) {
        await f.delete();
        removed++;
      }
      dirs.add(p.dirname(rel));
    }
    // 深的先删；只删空的，用户放进去的文件在就留着。
    final sorted = dirs.where((d) => d != '.').toList()
      ..sort((a, b) => p.split(b).length.compareTo(p.split(a).length));
    for (final rel in sorted) {
      final d = Directory(p.join(_out.path, rel));
      if (await d.exists() && await d.list().isEmpty) await d.delete();
    }
    return removed;
  }

  // ---- 读取 ----

  Future<void> _loadAttachments() async {
    for (final a in await _db.select(_db.attachments).get()) {
      _attachments[a.id] = a;
    }
    final copies = await (_db.select(
      _db.attachmentCopies,
    )..where((t) => t.state.equals('present'))).get();
    for (final c in copies) {
      final stored = c.localPath;
      if (stored == null) continue;
      // local_path 存的是文件名（旧数据是绝对路径），按本机附件目录解析。
      final f = File(p.join(filesDir.path, p.basename(stored)));
      if (await f.exists()) _localFiles[c.attachmentId] = f;
    }
  }

  Future<List<_Rec>> _currentRecords() async {
    final query = _db.select(_db.records).join([
      innerJoin(
        _db.recordRevisions,
        _db.recordRevisions.id.equalsExp(_db.records.currentRevisionId),
      ),
    ])..where(_db.records.deletedAt.isNull());
    return [
      for (final row in await query.get())
        _Rec(row.readTable(_db.records), row.readTable(_db.recordRevisions)),
    ];
  }

  // ---- 日常记录 ----

  /// 摘要里没带上的字段，按类型列在条目下面。
  static const _extraFields = {
    RecordType.meal: ['notes'],
    RecordType.sleep: ['quality_score'],
    RecordType.mood: ['score'],
    RecordType.symptom: ['severity_text', 'ongoing'],
    RecordType.exercise: ['intensity_text'],
    RecordType.note: ['tags'],
  };

  String _dailyFile(RecordType type, List<_Rec> list) {
    final name = recordTypeLabels[type]!;
    final out = <String>['# $name', '', '共 ${list.length} 条，按日期从新到旧，同一天按时间先后。'];
    for (final (date, recs) in _byDate(list)) {
      out.addAll(['', '## ${date ?? '日期不详'}', '']);
      for (final r in recs) {
        out.addAll(_dailyEntry(type, r));
      }
    }
    out.add('');
    return out.join('\n');
  }

  List<String> _dailyEntry(RecordType type, _Rec r) {
    final data = r.data;
    final time = _timeRange(r);
    final lines = <String>[
      '- ${time == null ? '' : '$time　'}${_inline(recordSummary(type, data))}',
    ];
    void sub(String label, Object? value) {
      if (value == null || value is List && value.isEmpty) return;
      lines.add('  - $label：${_inline(fieldValueText(value))}');
    }

    // 饮食摘要用了 description 时，明细里有描述没提到的（份量、别的
    // 食物）才单列，免得同一句话写两遍。
    if (type == RecordType.meal &&
        data['description'] is String &&
        !_coveredBy(data['description'] as String, data['items'])) {
      sub('内容', data['items']);
    }
    for (final key in _extraFields[type]!) {
      sub(fieldLabels[key] ?? key, data[key]);
    }
    if (type == RecordType.meal) {
      final photos = [
        for (final id in (data['photo_attachment_ids'] as List? ?? const []))
          if (id is String) id,
      ];
      for (var i = 0; i < photos.length; i++) {
        final label = photos.length == 1 ? '照片' : '照片 ${i + 1}';
        lines.add(
          '  - ${_attachmentLink(photos[i], label, from: '日常记录', name: '饮食 ${r.record.localDate ?? ''} ${i + 1}', embed: true)}',
        );
      }
    }
    return lines;
  }

  /// 饮食明细的每项食物和份量是否都已写在描述里。
  static bool _coveredBy(String description, Object? items) {
    if (items is! List) return true;
    for (final item in items) {
      if (item is! Map) continue;
      for (final key in const ['name', 'amount_text']) {
        final v = item[key];
        if (v is String && v.isNotEmpty && !description.contains(v)) {
          return false;
        }
      }
    }
    return true;
  }

  /// 按日期新→旧分组，组内按发生时刻先后（没有时刻的按创建先后）。
  static List<(String?, List<_Rec>)> _byDate(List<_Rec> list) {
    final groups = <String?, List<_Rec>>{};
    for (final r in list) {
      (groups[r.record.localDate] ??= []).add(r);
    }
    final dates = groups.keys.toList()
      ..sort((a, b) {
        if (a == null) return 1;
        if (b == null) return -1;
        return b.compareTo(a);
      });
    return [
      for (final d in dates)
        (
          d,
          groups[d]!..sort((a, b) {
            final c = a.sortKey.compareTo(b.sortKey);
            return c != 0
                ? c
                : a.record.createdAt.compareTo(b.record.createdAt);
          }),
        ),
    ];
  }

  static String? _timeRange(_Rec r) {
    final start = timeOfDayText(r.occurred);
    final endTv = r.occurredEnd;
    final end = endTv == null ? null : timeOfDayText(endTv);
    if (start == null) return null;
    return end == null ? start : '$start–$end';
  }

  // ---- 医疗 ----

  Future<List<String>> _medicalSection(
    Map<RecordType, List<_Rec>> byType,
  ) async {
    final index = <String>[];
    final docs = await (_db.select(
      _db.medicalDocuments,
    )..where((t) => t.deletedAt.isNull())).get();
    final panelOf = <String, _Rec>{};
    for (final r in byType[RecordType.labPanel] ?? const <_Rec>[]) {
      final docId = r.data['medical_document_id'];
      if (docId is String) panelOf[docId] = r;
    }

    // 文件名先全部定好，身体状况和检验指标里要链接回来。
    final docPath = <String, String>{};
    final sorted = [...docs]
      ..sort((a, b) => _docDate(b).compareTo(_docDate(a)));
    for (final d in sorted) {
      final folder = d.docType == MedicalDocType.physicalExam ? '体检' : '病例夹';
      docPath[d.id] = _unique('$folder/${_safeName(_docTitle(d))}', '.md');
    }

    var records = 0, exams = 0;
    for (final d in sorted) {
      final path = docPath[d.id]!;
      await _write(path, _documentFile(d, panelOf[d.id], path));
      if (d.docType == MedicalDocType.physicalExam) {
        exams++;
      } else {
        records++;
      }
    }
    if (records > 0) {
      await _write(
        '病例夹/目录.md',
        _folderIndex('病例夹', sorted, docPath, exam: false),
      );
      index.add('- [病例夹](${_link('病例夹/目录.md')})（$records 份）');
    }
    if (exams > 0) {
      await _write('体检/目录.md', _folderIndex('体检', sorted, docPath, exam: true));
      index.add('- [体检](${_link('体检/目录.md')})（$exams 份）');
    }

    final conditions = byType[RecordType.condition] ?? const <_Rec>[];
    if (conditions.isNotEmpty) {
      await _write('身体状况.md', _conditionsFile(conditions, docPath));
      index.add('- [身体状况](${_link('身体状况.md')})（${conditions.length} 条）');
    }

    final labs = await _labFile(docPath);
    if (labs != null) {
      await _write('检验指标.md', labs.$1);
      index.add('- [检验指标](${_link('检验指标.md')})（${labs.$2} 项）');
    }
    return index;
  }

  static String _docDate(MedicalDocument d) {
    for (final raw in [d.examDate, d.reportDate]) {
      if (raw == null) continue;
      final date = TimeValue.decode(raw).localDate;
      if (date != null) return date;
    }
    return _date(d.uploadedAt);
  }

  static String _docTitle(MedicalDocument d) => [
    _docDate(d),
    if (d.institutionText?.trim().isNotEmpty ?? false)
      d.institutionText!.trim(),
    d.visitTitle?.trim().isNotEmpty ?? false
        ? d.visitTitle!.trim()
        : medicalDocTypeLabels[d.docType]!,
  ].join(' ');

  String _folderIndex(
    String title,
    List<MedicalDocument> docs,
    Map<String, String> docPath, {
    required bool exam,
  }) {
    final out = ['# $title', '', '按日期从新到旧。', ''];
    for (final d in docs) {
      if ((d.docType == MedicalDocType.physicalExam) != exam) continue;
      final path = docPath[d.id]!;
      out.add(
        '- [${_inline(_docTitle(d))}](${_link(p.basename(path))})'
        '（${medicalDocTypeLabels[d.docType]}）',
      );
    }
    out.add('');
    return out.join('\n');
  }

  String _documentFile(MedicalDocument d, _Rec? panel, String path) {
    final from = p.dirname(path);
    String? dateOf(String? raw) =>
        raw == null ? null : TimeValue.decode(raw).localDate;
    final out = <String>[
      '# ${_inline(_docTitle(d))}',
      '',
      '- 类型：${medicalDocTypeLabels[d.docType]}',
      if (d.institutionText?.trim().isNotEmpty ?? false)
        '- 医疗机构：${_inline(d.institutionText!)}',
      if (dateOf(d.examDate) case final v?) '- 检查日期：$v',
      if (dateOf(d.reportDate) case final v?) '- 报告日期：$v',
      '- 上传时间：${_dateTime(d.uploadedAt)}',
    ];

    if (panel == null) {
      out.addAll(['', '这份文件还没有提取内容，请看下面的原件。']);
    } else {
      final data = panel.data;
      final meta = panel.meta;
      final results = data['results'] as List? ?? const [];
      if (results.isNotEmpty) {
        out.addAll([
          '',
          '## 检验结果',
          '',
          '| 大项 | 项目 | 结果 | 单位 | 参考范围 | 标记 | 核对 |',
          '|---|---|---|---|---|---|---|',
        ]);
        for (var i = 0; i < results.length; i++) {
          final r = (results[i] as Map).cast<String, Object?>();
          final abnormal = isAbnormalLab(
            flagRaw: r['flag_raw'] as String?,
            valueRaw: '${r['value_raw'] ?? ''}',
            valueNum: (r['value_num'] as num?)?.toDouble(),
            refLow: (r['ref_low'] as num?)?.toDouble(),
            refHigh: (r['ref_high'] as num?)?.toDouble(),
            refRangeRaw: r['ref_range_raw'] as String?,
          );
          final value = _cell(r['value_raw']);
          final flag = _cell(r['flag_raw']);
          out.add(
            '| ${[_cell(r['panel_raw']), _cell(r['item_name_raw']), abnormal && value.isNotEmpty ? '**$value**' : value, _cell(r['unit_raw']), _cell(r['ref_range_raw']), flag.isEmpty && abnormal ? '异常' : flag, _review(meta['results.$i'])].join(' | ')} |',
          );
        }
      }
      final findings = data['findings'] as List? ?? const [];
      if (findings.isNotEmpty) {
        out.addAll(['', '## 文字内容']);
        for (var i = 0; i < findings.length; i++) {
          final f = (findings[i] as Map).cast<String, Object?>();
          final section = '${f['section_raw'] ?? ''}'.trim();
          out.addAll([
            '',
            '### ${section.isEmpty ? '内容 ${i + 1}' : _inline(section)}'
                '（${_review(meta['findings.$i'])}）',
            '',
            _block('${f['text_raw'] ?? ''}'),
          ]);
        }
      }
      final meds = data['medications'] as List? ?? const [];
      if (meds.isNotEmpty) {
        out.addAll([
          '',
          '## 用药',
          '',
          '| 药品 | 规格 | 单次用量 | 用法 | 频次 | 疗程 | 数量 | 核对 |',
          '|---|---|---|---|---|---|---|---|',
        ]);
        for (var i = 0; i < meds.length; i++) {
          final m = (meds[i] as Map).cast<String, Object?>();
          out.add(
            '| ${[
              for (final k in const ['name', 'spec', 'dose', 'route', 'frequency', 'duration', 'quantity']) _cell(m[k]),
              _review(meta['medications.$i']),
            ].join(' | ')} |',
          );
        }
      }
      if (results.isEmpty && findings.isEmpty && meds.isEmpty) {
        out.addAll(['', '提取过，但没有识别出内容。']);
      }
    }

    final pages = _pagesOf(d);
    if (pages.isNotEmpty) {
      out.addAll(['', '## 原件', '']);
      final base = p.basenameWithoutExtension(path);
      for (var i = 0; i < pages.length; i++) {
        final label = pages.length == 1 ? '原件' : '第 ${i + 1} 页';
        out.add(
          '- ${_attachmentLink(pages[i], label, from: from, name: pages.length == 1 ? base : '$base 第${i + 1}页', embed: true)}',
        );
      }
    }
    out.add('');
    return out.join('\n');
  }

  /// 页面的附件 ID，按页序；同一个附件（多页 PDF）只列一次。
  static List<String> _pagesOf(MedicalDocument d) {
    final list =
        (jsonDecode(d.pages) as List).cast<Map<String, Object?>>().toList()
          ..sort(
            (a, b) => ((a['page_no'] as num?) ?? 0).compareTo(
              (b['page_no'] as num?) ?? 0,
            ),
          );
    final ids = <String>[];
    for (final page in list) {
      final id = page['attachment_id'];
      if (id is String && !ids.contains(id)) ids.add(id);
    }
    return ids;
  }

  String _conditionsFile(List<_Rec> list, Map<String, String> docPath) {
    final entries = [
      for (final r in list) ConditionEntry(r.record, r.rev, r.data, r.meta),
    ];
    final groups = ConditionEntry.groups(entries);
    final out = <String>['# 身体状况', '', '同一问题在不同日期报告里的各条记录归在一起，最新的在前。'];
    for (final (title, longTerm) in const [('长期状况', true), ('近期疾病', false)]) {
      final part = groups.where((g) => g.first.longTerm == longTerm).toList();
      if (part.isEmpty) continue;
      out.addAll(['', '## $title']);
      for (final g in part) {
        final latest = g.first;
        out.addAll([
          '',
          '### ${_inline(latest.mergedInto ?? latest.name)}'
              '${latest.resolved ? '（已痊愈）' : ''}',
          '',
        ]);
        for (final c in g) {
          final d = c.data;
          final doc = docPath[c.medicalDocumentId];
          final source = switch (d['source_kind']) {
            'report' => '检查报告',
            'visit' => '就医',
            'user_stated' => '自述',
            _ => null,
          };
          out.add(
            '- ${c.date ?? '日期不详'}　${_inline(c.name)}'
            '（${_review(c.meta['condition'])}${source == null ? '' : '，$source'}）',
          );
          void sub(String label, Object? v) {
            if (v is String && v.trim().isNotEmpty) {
              out.add('  - $label：${_inline(v)}');
            }
          }

          sub('依据', d['evidence_text']);
          sub('发展情况', d['development_text']);
          sub('最近复查', d['last_checked_date']);
          if (doc != null) {
            out.add(
              '  - 来源：[${_inline(p.basenameWithoutExtension(doc))}](${_link(doc)})',
            );
          }
        }
      }
    }
    out.add('');
    return out.join('\n');
  }

  Future<(String, int)?> _labFile(Map<String, String> docPath) async {
    final rows =
        await (_db.select(_db.labResults)..orderBy([
              (t) => OrderingTerm.desc(t.examDate),
              (t) => OrderingTerm.asc(t.resultIndex),
              (t) => OrderingTerm.asc(t.part),
            ]))
            .get();
    final byItem = <String, List<LabResult>>{};
    for (final r in rows) {
      if (SameItem.isPlaceholderValue(r.valueRaw)) continue;
      (byItem[r.itemKey] ??= []).add(r);
    }
    if (byItem.isEmpty) return null;

    // 分组口径同趋势页（D-42）：最近一次能认出分组的为准。
    final groupOf = <String, String>{};
    for (final r in rows.reversed) {
      final g = SameItem.trendGroup(r.panelRaw, r.itemKey);
      if (g != '其他' || !groupOf.containsKey(r.itemKey)) groupOf[r.itemKey] = g;
    }
    final groups = <String, List<String>>{};
    for (final key in byItem.keys) {
      (groups[groupOf[key] ?? '其他'] ??= []).add(key);
    }
    final names = groups.keys.toList()..sort(SameItem.compareTrendGroups);

    final out = <String>['# 检验指标', '', '各项目的历次结果，按检查日期从新到旧。分组与项目名同应用里的"指标趋势"。'];
    for (final g in names) {
      out.addAll(['', '## $g']);
      for (final key in groups[g]!..sort()) {
        out.addAll([
          '',
          '### ${_inline(key)}',
          '',
          '| 日期 | 结果 | 单位 | 参考范围 | 标记 | 核对 | 来源 |',
          '|---|---|---|---|---|---|---|',
        ]);
        for (final r in byItem[key]!) {
          final abnormal = isAbnormalLab(
            flagRaw: r.flagRaw,
            valueRaw: r.valueRaw,
            valueNum: r.valueNum,
            refLow: r.refLow,
            refHigh: r.refHigh,
            refRangeRaw: r.refRangeRaw,
          );
          final doc = docPath[r.medicalDocumentId];
          final value = _cell(r.valueRaw);
          final flag = _cell(r.flagRaw);
          out.add(
            '| ${[r.examDate ?? '', abnormal && value.isNotEmpty ? '**$value**' : value, _cell(r.unitRaw), _cell(r.refRangeRaw), flag.isEmpty && abnormal ? '异常' : flag, _reviewText(r.reviewStatus), doc == null ? '' : '[${_cell(r.itemNameRaw)}](${_link(doc)})'].join(' | ')} |',
          );
        }
      }
    }
    out.add('');
    return (out.join('\n'), byItem.length);
  }

  // ---- 健康数据与周报 ----

  Future<(String, int)?> _healthFile() async {
    final daily = await _dailyRows();
    final samples = await (_db.select(
      _db.healthSamples,
    )..where((t) => t.deletedAt.isNull() & t.removedInSourceAt.isNull())).get();

    final steps = <String, double>{};
    final energy = <String, double>{};
    for (final d in daily) {
      switch (d.metric) {
        case HealthMetric.steps:
          steps[d.localDate] = d.value;
        case HealthMetric.activeEnergyKcal:
          energy[d.localDate] = d.value;
        default: // 其余指标在 健身.md
      }
    }
    final sleep = <String, SleepSegment>{};
    for (final s in mergeSleepSamples(samples)) {
      final prev = sleep[s.localDate];
      // 一天有几段时取睡得最久的（午睡不顶替夜里的睡眠）。
      if (prev == null ||
          (s.sleepDurationMin ?? s.inBedDurationMin ?? 0) >
              (prev.sleepDurationMin ?? prev.inBedDurationMin ?? 0)) {
        sleep[s.localDate] = s;
      }
    }
    final workouts = <String, List<String>>{};
    final sortedWorkouts =
        samples.where((s) => s.sampleType == HealthSampleType.workout).toList()
          ..sort((a, b) => a.startUtc.compareTo(b.startUtc));
    for (final w in sortedWorkouts) {
      final minutes = ((w.endUtc - w.startUtc) / 60000).round();
      final kcal = w.energyKcal == null ? '' : '，${w.energyKcal!.round()} 千卡';
      (workouts[_date(w.startUtc)] ??= []).add(
        '${workoutLabel(w.workoutType)} $minutes 分钟$kcal',
      );
    }

    final dates = {
      ...steps.keys,
      ...energy.keys,
      ...sleep.keys,
      ...workouts.keys,
    }.toList()..sort((a, b) => b.compareTo(a));
    if (dates.isEmpty) return null;

    final out = <String>[
      '# 健康数据',
      '',
      '来自手机读取的设备数据（苹果健康等），按天从新到旧。空格表示那天没读到，'
          '不代表是 0。睡眠按醒来那天算。',
      '',
      '| 日期 | 步数 | 活动能量（千卡） | 睡眠 | 体能训练 |',
      '|---|---|---|---|---|',
    ];
    for (final d in dates) {
      out.add(
        '| ${[d, steps[d]?.round().toString() ?? '', energy[d]?.round().toString() ?? '', _sleepText(sleep[d]), _cell((workouts[d] ?? const []).join('；'))].join(' | ')} |',
      );
    }
    out.add('');
    return (out.join('\n'), dates.length);
  }

  /// 按天指标的全部行。只读认识的指标：手机升级后可能同步来新指标，
  /// 不能让整份导出失败（plan-fitness §3.3）。
  Future<List<HealthDailyData>> _dailyRows() =>
      (_db.select(_db.healthDaily)..where(
            (t) =>
                t.deletedAt.isNull() & t.metric.isInValues(HealthMetric.values),
          ))
          .get();

  /// `健身.md`：每日活动和体能训练详情。没有任何健身数据时为 null。
  /// 返回（内容、有每日活动的天数、体能训练次数）。
  Future<(String, int, int)?> _fitnessFile() async {
    const columns = [
      HealthMetric.activeEnergyKcal,
      HealthMetric.exerciseMinutes,
      HealthMetric.standMinutes,
      HealthMetric.distanceWalkingRunningM,
      HealthMetric.basalEnergyKcal,
      HealthMetric.restingHeartRate,
    ];
    final byDate = <String, Map<HealthMetric, double>>{};
    for (final d in await _dailyRows()) {
      if (!columns.contains(d.metric)) continue;
      (byDate[d.localDate] ??= {})[d.metric] = d.value;
    }
    // 只有活动能量的天（升级前就有）也算，表格里其他列留空。
    final dates = byDate.keys.toList()..sort((a, b) => b.compareTo(a));
    final workouts =
        await (_db.select(_db.healthSamples)
              ..where(
                (t) =>
                    t.deletedAt.isNull() &
                    t.removedInSourceAt.isNull() &
                    t.sampleType.equalsValue(HealthSampleType.workout),
              )
              ..orderBy([(t) => OrderingTerm.desc(t.startUtc)]))
            .get();
    final hasFitness = byDate.values.any(
      (m) => m.keys.any((k) => k != HealthMetric.activeEnergyKcal),
    );
    if (!hasFitness && workouts.isEmpty) return null;

    String num(double? v, [int digits = 0]) =>
        v == null ? '' : v.toStringAsFixed(digits);
    final out = <String>[
      '# 健身',
      '',
      '来自手机读取的设备数据（苹果健康），按天从新到旧。空格表示那天没读到，'
          '不代表是 0。',
      '站立是站立分钟数，不是圆环上的站立小时数；圆环的目标值暂不读取。',
      '',
    ];
    if (dates.isNotEmpty) {
      out.addAll([
        '## 每日活动',
        '',
        '| 日期 | 活动能量（千卡） | 锻炼（分钟） | 站立（分钟） | 步行跑步距离（公里） | 静息能量（千卡） | 静息心率 |',
        '|---|---|---|---|---|---|---|',
        for (final d in dates)
          '| ${[d, num(byDate[d]![HealthMetric.activeEnergyKcal]), num(byDate[d]![HealthMetric.exerciseMinutes]), num(byDate[d]![HealthMetric.standMinutes]), num(byDate[d]![HealthMetric.distanceWalkingRunningM] == null ? null : byDate[d]![HealthMetric.distanceWalkingRunningM]! / 1000, 1), num(byDate[d]![HealthMetric.basalEnergyKcal]), num(byDate[d]![HealthMetric.restingHeartRate])].join(' | ')} |',
        '',
      ]);
    }
    if (workouts.isNotEmpty) {
      out.addAll([
        '## 体能训练',
        '',
        '时间按训练时设备所在的时区。',
        '',
        '| 日期 | 时间 | 类型 | 时长 | 能量（千卡） | 距离 | 配速 | 平均心率 | 最高心率 | 来源 |',
        '|---|---|---|---|---|---|---|---|---|---|',
      ]);
      for (final w in workouts) {
        final start = _inZone(w.startUtc, w.tz);
        final end = _inZone(w.endUtc, w.tz);
        String hm(DateTime t) =>
            '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
        final durationMs = w.endUtc - w.startUtc;
        final distance = w.distanceM == null || w.distanceM! <= 0
            ? ''
            : '${(w.distanceM! / 1000).toStringAsFixed(2)} 公里';
        out.add(
          '| ${['${start.year}-${start.month.toString().padLeft(2, '0')}-${start.day.toString().padLeft(2, '0')}', '${hm(start)}–${hm(end)}', _cell(workoutLabel(w.workoutType)), '${(durationMs / 60000).round()} 分钟', num(w.energyKcal), distance, workoutPace(w.workoutType, w.distanceM, durationMs) ?? '', num(w.avgHeartRate), num(w.maxHeartRate), _cell(w.sourceName)].join(' | ')} |',
        );
      }
      out.add('');
    }
    return (out.join('\n'), dates.length, workouts.length);
  }

  static bool _tzReady = false;

  /// 把 UTC 时刻换成样本记录的时区里的时间；时区名认不出时用本机时区。
  static DateTime _inZone(int utcMs, String zone) {
    try {
      if (!_tzReady) {
        tzdata.initializeTimeZones();
        _tzReady = true;
      }
      return tz.TZDateTime.fromMillisecondsSinceEpoch(
        tz.getLocation(zone),
        utcMs,
      );
    } catch (_) {
      return DateTime.fromMillisecondsSinceEpoch(utcMs).toLocal();
    }
  }

  static String _sleepText(SleepSegment? s) {
    if (s == null) return '';
    String hm(int ms) {
      final t = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
      return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    }

    String dur(int min) => '${min ~/ 60} 小时 ${min % 60} 分';
    if (s.sleepDurationMin != null &&
        s.sleepOnsetMs != null &&
        s.wakeMs != null) {
      return '${hm(s.sleepOnsetMs!)}–${hm(s.wakeMs!)}，睡了 ${dur(s.sleepDurationMin!)}';
    }
    if (s.inBedDurationMin != null &&
        s.inBedStartMs != null &&
        s.inBedEndMs != null) {
      return '在床 ${hm(s.inBedStartMs!)}–${hm(s.inBedEndMs!)}（${dur(s.inBedDurationMin!)}），睡眠时长未知';
    }
    return '';
  }

  Future<List<String>> _weeklyReports() async {
    final list =
        await (_db.select(_db.analysisArtifacts)
              ..where(
                (t) =>
                    t.kind.equalsValue(AnalysisKind.weeklyReview) &
                    t.deletedAt.isNull(),
              )
              ..orderBy([(t) => OrderingTerm.desc(t.generatedAt)]))
            .get();
    // 同一周重新生成过的只留最新一份。
    final latest = <String, AnalysisArtifact>{};
    for (final a in list) {
      latest.putIfAbsent('${a.periodStart}|${a.periodEnd}', () => a);
    }
    if (latest.isEmpty) return const [];
    final sorted = latest.values.toList()
      ..sort((a, b) => b.periodStart.compareTo(a.periodStart));
    final index = ['# 周报', '', '按周从新到旧。', ''];
    for (final a in sorted) {
      final title = '${a.periodStart} 至 ${a.periodEnd}';
      await _write(
        '周报/$title.md',
        [
          '# 周报：$title',
          '',
          '生成于 ${_dateTime(a.generatedAt)}。内容由模型根据当时的记录生成，'
              '仅供参考。',
          '',
          a.contentMd.trim(),
          '',
        ].join('\n'),
      );
      index.add('- [$title](${_link('$title.md')})');
    }
    index.add('');
    await _write('周报/目录.md', index.join('\n'));
    return ['- [周报](${_link('周报/目录.md')})（${sorted.length} 份）'];
  }

  // ---- 附件 ----

  /// 原件的 Markdown：复制到 `附件/`，返回从 [from] 目录出发的链接。
  /// 图片在 [embed] 时直接嵌进文档；不在本机的注明。
  String _attachmentLink(
    String attachmentId,
    String label, {
    required String from,
    required String name,
    bool embed = false,
  }) {
    final a = _attachments[attachmentId];
    final local = _localFiles[attachmentId];
    if (a == null || local == null) {
      _missing.add(attachmentId);
      return '$label：原件不在电脑上';
    }
    final rel = _copied[attachmentId] ??= _unique(
      '附件/${_safeName(name)}',
      _extOf(a),
    );
    _pendingCopies[rel] = (local, a.sha256);
    final link = _link(p.relative(rel, from: from));
    final image = a.mimeType.startsWith('image/') && a.mimeType != 'image/heic';
    return embed && image
        ? '$label\n\n  ![$label]($link)\n'
        : '[$label]($link)';
  }

  final _pendingCopies = <String, (File, String)>{};

  static String _extOf(Attachment a) {
    final fromName = a.originalFilename == null
        ? ''
        : p.extension(a.originalFilename!);
    if (fromName.isNotEmpty) return fromName.toLowerCase();
    return switch (a.mimeType) {
      'application/pdf' => '.pdf',
      'image/jpeg' => '.jpg',
      'image/png' => '.png',
      'image/heic' => '.heic',
      'image/webp' => '.webp',
      'image/gif' => '.gif',
      _ => '',
    };
  }

  // ---- 写文件与格式 ----

  Future<void> _write(String rel, String content) async {
    final f = File(p.join(_out.path, rel));
    // 内容没变的不重写，修改时间不变，同步盘、版本管理不会当成改动。
    if (!await f.exists() || await f.readAsString() != content) {
      await f.parent.create(recursive: true);
      await f.writeAsString(content);
      _changedDocuments++;
    }
    _written[rel] = null;
    // 文档里引用到的原件随文档一起写出；上次已复制、哈希相同的跳过。
    for (final MapEntry(key: path, value: (source, sha))
        in _pendingCopies.entries) {
      final target = File(p.join(_out.path, path));
      if (_previous[path] != sha || !await target.exists()) {
        await target.parent.create(recursive: true);
        await source.copy(target.path);
        _copiedFiles++;
      }
      _written[path] = sha;
    }
    _pendingCopies.clear();
  }

  /// 在导出里没用过的相对路径（重名加序号）。
  String _unique(String stem, String ext) {
    var candidate = '$stem$ext';
    for (var n = 2; _usedNames.contains(candidate.toLowerCase()); n++) {
      candidate = '$stem ($n)$ext';
    }
    _usedNames.add(candidate.toLowerCase());
    return candidate;
  }

  /// 文件名里不能用的字符换成空格，过长的截断。
  static String _safeName(String s) {
    final cleaned = s
        .replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final short = cleaned.length > 60
        ? cleaned.substring(0, 60).trim()
        : cleaned;
    return short.isEmpty ? '未命名' : short;
  }

  /// Markdown 链接目标：空格、括号等编码，中文保留原样（Typora、Obsidian、
  /// VS Code 都认）。
  static String _link(String rel) => rel
      .split(p.separator)
      .join('/')
      .replaceAll('%', '%25')
      .replaceAll(' ', '%20')
      .replaceAll('(', '%28')
      .replaceAll(')', '%29');

  /// 表格单元格：去掉换行，转义竖线。
  static String _cell(Object? v) {
    if (v == null) return '';
    return '$v'
        .replaceAll('|', r'\|')
        .replaceAll(RegExp(r'\s*\n\s*'), ' ')
        .trim();
  }

  /// 列表项里的一行文字：换行并成空格。
  static String _inline(String s) =>
      s.replaceAll(RegExp(r'\s*\n\s*'), ' ').trim();

  /// 原文段落：保留换行（行尾两个空格是 Markdown 的硬换行）。
  static String _block(String s) =>
      s.trim().split('\n').map((l) => l.trimRight()).join('  \n');

  static String _review(FieldMeta? m) =>
      _reviewText(m?.reviewStatus ?? ReviewStatus.unreviewed);

  static String _reviewText(ReviewStatus s) => switch (s) {
    ReviewStatus.confirmed => '已核对',
    ReviewStatus.edited => '已修改',
    ReviewStatus.unreviewed => '未核对',
  };

  static String _date(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    return '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
  }

  static String _dateTime(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    return '${_date(ms)} ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }
}

/// 一条记录和它的当前版本。
class _Rec {
  _Rec(this.record, this.rev)
    : data = (jsonDecode(rev.data) as Map).cast<String, Object?>(),
      meta = FieldMetaMap.decode(rev.fieldMeta),
      occurred = TimeValue.decode(rev.occurred),
      occurredEnd = rev.occurredEnd == null
          ? null
          : TimeValue.decode(rev.occurredEnd!);

  final RecordRow record;
  final RecordRevision rev;
  final Map<String, Object?> data;
  final FieldMetaMap meta;
  final TimeValue occurred;
  final TimeValue? occurredEnd;

  /// 一天之内的排序键：有时刻按时刻，有时段按时段起点，其余排最后。
  int get sortKey {
    final t = occurred;
    if (t.instantUtcMs != null) {
      final d = DateTime.fromMillisecondsSinceEpoch(t.instantUtcMs!).toLocal();
      return d.hour * 60 + d.minute;
    }
    if (t.partOfDay != null) {
      return const {
        PartOfDay.earlyMorning: 3 * 60,
        PartOfDay.morning: 9 * 60,
        PartOfDay.noon: 12 * 60,
        PartOfDay.afternoon: 15 * 60,
        PartOfDay.evening: 18 * 60,
        PartOfDay.night: 21 * 60,
      }[t.partOfDay]!;
    }
    return 24 * 60;
  }
}
