import 'dart:io';

import 'package:file_picker/file_picker.dart' show FilePicker;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app_services.dart';
import '../data/db/app_database.dart';
import '../data/repositories/peer_repository.dart';
import '../services/backup_service.dart';
import '../services/markdown_export_service.dart';
import '../services/sync/secure_channel.dart';
import '../services/sync/sync_server.dart';
import 'desktop_text.dart';
import 'log_page.dart';
import 'model_calls_page.dart';
import 'model_config_page.dart';

/// Mac 端设置（2026-09-29 联调）：按 Mac 实际有的功能取舍，不照搬手机——
/// 模型（周报与咨询用）、手机连接与配对、备份位置与密码、导出为 Markdown
/// （D-52）、运行日志、关于。回顾提醒、健康数据、个人资料、医疗文件空间、
/// 供恢复用的数据导出都是手机的事（D-12）。
class MacSettingsPage extends StatefulWidget {
  const MacSettingsPage({
    super.key,
    required this.services,
    required this.server,
    required this.pairedEvents,
  });

  final AppServices services;

  /// 主页常驻的同步接收服务；配对二维码由它生成。
  final SyncServer? server;

  /// 配对成功时递增（主页在 [SyncServer.onPaired] 里触发）。
  final ValueListenable<int> pairedEvents;

  @override
  State<MacSettingsPage> createState() => _MacSettingsPageState();
}

class _MacSettingsPageState extends State<MacSettingsPage> {
  late final PeerRepository _peerRepo = PeerRepository(widget.services.db);
  List<Peer> _peers = [];
  SyncState? _pull;

  /// 各手机的接收进度（按设备 ID），列表里显示最近同步时间，区分同名手机。
  Map<String, SyncState> _pulls = {};
  PairingInfo? _pairing;
  String _version = '';
  Directory? _backupDir;

  @override
  void initState() {
    super.initState();
    widget.pairedEvents.addListener(_onPaired);
    _load();
  }

  @override
  void dispose() {
    widget.pairedEvents.removeListener(_onPaired);
    // 离开设置页时收起配对窗口，未扫码的一次性配对不留着。
    if (_pairing != null) widget.server?.cancelPairing();
    super.dispose();
  }

  void _onPaired() {
    if (!mounted) return;
    setState(() => _pairing = null);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('配对成功')));
    _load();
  }

  Future<void> _load() async {
    final db = widget.services.db;
    final peers = await _peerRepo.all();
    // 配对过多台手机时取最近收到同步的那台（同 Mac 首页）。
    final pulls = await (db.select(
      db.syncStates,
    )..where((t) => t.direction.equalsValue(SyncDirection.pull))).get();
    pulls.sort(
      (a, b) => (b.lastSuccessAt ?? 0).compareTo(a.lastSuccessAt ?? 0),
    );
    final pull = pulls
        .where((s) => peers.any((p) => p.peerDeviceId == s.peerDeviceId))
        .firstOrNull;
    final info = await PackageInfo.fromPlatform();
    final backupDir = await BackupService.backupRoot();
    if (mounted) {
      setState(() {
        _peers = peers;
        _pull = pull;
        _pulls = {for (final s in pulls) s.peerDeviceId: s};
        _version = '${info.version} (${info.buildNumber})';
        _backupDir = backupDir;
      });
    }
  }

  Future<void> _startPairing() async {
    final server = widget.server;
    if (server == null) return;
    final info = await server.startPairing();
    if (mounted) setState(() => _pairing = info);
  }

  void _cancelPairing() {
    widget.server?.cancelPairing();
    setState(() => _pairing = null);
  }

  /// 移除一台手机（D-13）：解除配对、删掉同步密钥，它再连上来会被拒绝。
  /// 已收到的数据、原件都留在电脑上；要恢复同步就重新配对。
  Future<void> _removePeer(Peer peer) async {
    final last = _pulls[peer.peerDeviceId]?.lastSuccessAt;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('移除「${peer.displayName}」'),
        content: Text(
          '移除后这台手机不能再同步到这台电脑'
          '（最近同步：${_time(last)}）。已经收到的数据和原件都保留在电脑上；'
          '以后要同步，重新配对即可。\n\n'
          '手机卸载重装或换了手机后，电脑上会留下一条旧的配对，可以移除它。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _peerRepo.revoke(peer.peerDeviceId);
    await widget.services.keyStore.delete('sync_peer_${peer.peerDeviceId}');
    await _load();
  }

  String _time(int? ms) {
    if (ms == null) return '—';
    final t = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    return '${t.month}月${t.day}日 ${t.hour.toString().padLeft(2, '0')}:'
        '${t.minute.toString().padLeft(2, '0')}';
  }

  Future<void> _changeBackupPassphrase() async {
    final a = TextEditingController();
    final b = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('更换备份密码'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              '新密码只用于之后的备份；已有的备份仍要用当时的密码解开。',
              style: TextStyle(fontSize: 12),
            ),
            TextField(
              controller: a,
              obscureText: true,
              autofocus: true,
              decoration: const InputDecoration(labelText: '新密码'),
            ),
            TextField(
              controller: b,
              obscureText: true,
              decoration: const InputDecoration(labelText: '再输一次'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final pass = a.text.trim();
    if (pass.isEmpty || pass != b.text.trim()) {
      messenger.showSnackBar(const SnackBar(content: Text('两次输入不一致，密码没有更换')));
      return;
    }
    await widget.services.keyStore.saveRaw('backup_passphrase', pass);
    messenger.showSnackBar(const SnackBar(content: Text('备份密码已更换，下次备份起生效')));
  }

  /// 打开文件夹：Windows 用资源管理器，Mac 用访达。
  Future<void> _openFolder(Directory dir) async {
    await dir.create(recursive: true);
    await Process.run(Platform.isWindows ? 'explorer' : 'open', [dir.path]);
  }

  /// 上次选的 Markdown 导出目录（设置键，只在这台电脑上）。
  static const _exportDirKey = 'markdown_export_dir';

  /// 导出为 Markdown（D-52）：每次弹窗选目录，默认停在上次选的位置。
  /// 选到上次导出过的目录就更新（只补新原件、重写有变化的文档、清理
  /// 不再有的），选到空目录就全新导出。
  Future<void> _exportMarkdown() async {
    final s = widget.services;
    final last = await s.settings.get(_exportDirKey);
    String? initial = last is String && await Directory(last).exists()
        ? last
        : null;
    if (initial == null) {
      final root = await MarkdownExportService.exportRoot();
      await root.create(recursive: true);
      initial = root.path;
    }
    final picked = await FilePicker.getDirectoryPath(
      dialogTitle: '选择导出到哪个文件夹',
      initialDirectory: initial,
    );
    if (picked == null || !mounted) return;
    await s.settings.set(_exportDirKey, picked);
    final target = await MarkdownExportService.resolveTarget(Directory(picked));
    if (!mounted) return;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const AlertDialog(
        content: Row(
          children: [
            SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: 16),
            Text('正在导出…'),
          ],
        ),
      ),
    );
    MarkdownExportResult? result;
    Object? error;
    try {
      result = await MarkdownExportService(
        s.db,
        filesDir: s.filesDir,
      ).export(target);
    } catch (e) {
      error = e;
    }
    if (!mounted) return;
    Navigator.pop(context);
    if (result == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('导出失败：$error')));
      return;
    }
    final r = result;
    final summary = r.updated
        ? '已更新上次的导出：${r.documentCount} 个 Markdown 文件中 '
              '${r.changedDocuments} 个有变化；原件共 ${r.fileCount} 个，'
              '新复制 ${r.copiedFiles} 个'
              '${r.removedFiles == 0 ? '' : '；清理了 ${r.removedFiles} 个不再有的文件'}。'
        : '写出 ${r.documentCount} 个 Markdown 文件，复制了 ${r.fileCount} 个原件。';
    final sub = target.path == picked
        ? ''
        : '\n\n选的文件夹里已有别的文件，导出放在了里面新建的'
              '"${target.path.split(Platform.pathSeparator).last}"文件夹。';
    final missing = r.missingFiles == 0
        ? ''
        : '\n\n有 ${r.missingFiles} 个原件不在这台电脑上，文档里已注明。';
    final open = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('导出完成'),
        content: Text(
          '$summary\n\n位置：${target.path}$sub'
          '\n\n导出的文件没有加密，请保存在安全的位置。$missing',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('关闭'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('打开文件夹'),
          ),
        ],
      ),
    );
    if (open == true) await _openFolder(target);
  }

  Widget _section(String title) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
    child: Text(
      title,
      style: TextStyle(
        fontSize: 13,
        fontWeight: FontWeight.bold,
        color: Theme.of(context).colorScheme.primary,
      ),
    ),
  );

  void _push(Widget page) =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => page));

  @override
  Widget build(BuildContext context) {
    final s = widget.services;
    final server = widget.server;
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        children: [
          _section('模型'),
          ListTile(
            leading: const Icon(Icons.smart_toy_outlined),
            title: const Text('模型配置'),
            subtitle: Text(desktopText('周报和咨询使用电脑端配置的模型，配置不与手机同步')),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _push(ModelConfigPage(services: s)),
          ),
          ListTile(
            leading: const Icon(Icons.receipt_long_outlined),
            title: const Text('模型调用记录'),
            subtitle: Text(desktopText('电脑端发给模型的内容与返回（周报、咨询）')),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _push(ModelCallsPage(services: s)),
          ),
          _section('手机连接'),
          for (final peer in _peers)
            ListTile(
              leading: const Icon(Icons.phone_iphone),
              title: Text(peer.displayName),
              subtitle: Text(
                '配对于 ${_time(peer.pairedAt)} · '
                '最近同步 ${_time(_pulls[peer.peerDeviceId]?.lastSuccessAt)}\n'
                '指纹 ${peer.certFingerprint.substring(0, 16)}… · '
                '最近地址 ${peer.lastSeenAddr ?? "—"}',
              ),
              trailing: TextButton(
                onPressed: () => _removePeer(peer),
                child: const Text('移除'),
              ),
            ),
          ListTile(
            leading: const Icon(Icons.sync),
            title: const Text('同步接收'),
            subtitle: Text(
              [
                (server?.running ?? false)
                    ? '服务运行中，端口 ${server!.port}'
                    : '服务未运行',
                _pull == null
                    ? '还没有收到过同步'
                    : '已确认到第 ${_pull!.ackedContiguousSeq} 条 · 最近 ${_time(_pull!.lastSuccessAt)}',
              ].join('\n'),
            ),
          ),
          if (_pairing != null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('用手机打开 长命百岁 → 设置 → 连接电脑，扫这个码：'),
                  const SizedBox(height: 12),
                  Center(
                    child: Container(
                      color: Colors.white,
                      padding: const EdgeInsets.all(12),
                      child: QrImageView(data: _pairing!.encode(), size: 240),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '地址 ${_pairing!.hosts.join(" / ")} 端口 ${_pairing!.port}',
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  TextButton(
                    onPressed: _cancelPairing,
                    child: const Text('取消配对'),
                  ),
                ],
              ),
            )
          else
            ListTile(
              leading: const Icon(Icons.qr_code_2),
              title: Text(_peers.isEmpty ? '配对手机' : '重新配对'),
              subtitle: const Text('显示二维码，用手机扫码建立加密连接'),
              enabled: server != null,
              onTap: _startPairing,
            ),
          _section('备份与导出'),
          ListTile(
            leading: const Icon(Icons.folder_outlined),
            title: const Text('备份位置'),
            subtitle: Text(_backupDir?.path ?? ''),
            trailing: const Icon(Icons.open_in_new, size: 18),
            onTap: _backupDir == null ? null : () => _openFolder(_backupDir!),
          ),
          ListTile(
            leading: const Icon(Icons.key_outlined),
            title: const Text('更换备份密码'),
            subtitle: Text(desktopText('密码存在电脑端的钥匙串里；忘记密码备份无法解开')),
            onTap: _changeBackupPassphrase,
          ),
          ListTile(
            leading: const Icon(Icons.description_outlined),
            title: const Text('导出为 Markdown'),
            subtitle: const Text(
              '日常记录、病例夹与体检、身体状况、检验指标、健康数据和周报'
              '按类别分文件，原件一起导出；再次导出到同一文件夹只更新变化的部分',
            ),
            onTap: _exportMarkdown,
          ),
          _section('其他'),
          ListTile(
            leading: const Icon(Icons.article_outlined),
            title: const Text('运行日志'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _push(const LogPage()),
          ),
          ListTile(
            leading: const Icon(Icons.info_outline),
            title: const Text('关于'),
            subtitle: Text(desktopText('长命百岁电脑端 · 版本 $_version')),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 8, 16, 24),
            child: Text(
              '回顾提醒、健康数据、个人资料和医疗文件空间都在手机上设置；'
              '用于恢复数据的导出也在手机上。',
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ),
        ],
      ),
    );
  }
}
