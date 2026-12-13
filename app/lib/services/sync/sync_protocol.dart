/// 同步协议版本（D-54）。手机和电脑每次请求、每次响应都带上它。
///
/// 只在同步的数据格式不兼容时加 1，比如同步表加了列、加了枚举值，旧版
/// 收到会写入失败或读坏。两端不一致时不传数据，在落后的一端提示升级。
/// 不带这个字段的是加入版本检查之前的版本，按 1 算。
///
/// - 1：加入版本检查之前
/// - 2：健身数据（health_samples 加心率列，health_daily 加新指标，D-53）
const syncProtocolVersion = 2;

/// 请求或响应里对方的协议版本。
int peerProtocolOf(Map<String, Object?> body) =>
    (body['protocol'] as num?)?.toInt() ?? 1;

/// 版本不一致时给用户看的说明。[localIsPhone] 表示说明显示在手机上。
String versionMismatchMessage({
  required int peerProtocol,
  required bool localIsPhone,
}) {
  final localOlder = peerProtocol > syncProtocolVersion;
  final older = localOlder == localIsPhone ? '手机端' : '电脑端';
  return '$older版本较旧，两端的同步格式不一致。'
      '请把$older升级到与另一端相同的版本，升级后会接着同步，数据不会丢';
}
