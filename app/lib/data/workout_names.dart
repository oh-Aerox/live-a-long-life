/// 运动类型的中文名。库里存的是平台原样给的类型代码：苹果健康是
/// `functionalStrengthTraining` 这类驼峰写法，实时查询拿不到摘要时退回
/// 插件枚举名 `FUNCTIONAL_STRENGTH_TRAINING`。两种写法去掉下划线、转小写
/// 后一致，按这个键查；查不到的照原样显示，不丢信息，嵌进句子里时可
/// 用 [unknown] 换成泛称。
String workoutLabel(String? type, {String? unknown}) {
  if (type == null || type.isEmpty) return '体能训练';
  return _labels[type.replaceAll('_', '').toLowerCase()] ?? unknown ?? type;
}

const _labels = {
  'americanfootball': '美式橄榄球',
  'archery': '射箭',
  'australianfootball': '澳式橄榄球',
  'badminton': '羽毛球',
  'barre': '芭杆训练',
  'baseball': '棒球',
  'basketball': '篮球',
  'biking': '骑行',
  'bowling': '保龄球',
  'boxing': '拳击',
  'calisthenics': '徒手训练',
  'climbing': '攀岩',
  'coretraining': '核心训练',
  'cricket': '板球',
  'crosscountryskiing': '越野滑雪',
  'crosstraining': '交叉训练',
  'curling': '冰壶',
  'cycling': '骑行',
  'dance': '舞蹈',
  'danceinspiredtraining': '舞蹈训练',
  'downhillskiing': '高山滑雪',
  'elliptical': '椭圆机',
  'equestriansports': '马术',
  'fencing': '击剑',
  'fishing': '钓鱼',
  'flexibility': '柔韧训练',
  'functionalstrengthtraining': '功能性力量训练',
  'golf': '高尔夫',
  'gymnastics': '体操',
  'handball': '手球',
  'handcycling': '手摇车',
  'highintensityintervaltraining': '高强度间歇训练',
  'hiking': '徒步',
  'hockey': '曲棍球',
  'hunting': '狩猎',
  'jumprope': '跳绳',
  'kickboxing': '自由搏击',
  'lacrosse': '长曲棍球',
  'martialarts': '武术',
  'mindandbody': '身心训练',
  'mixedcardio': '混合有氧',
  'mixedmetaboliccardiotraining': '混合有氧',
  'other': '其他运动',
  'paddlesports': '桨板运动',
  'pilates': '普拉提',
  'play': '玩耍',
  'preparationandrecovery': '准备与恢复',
  'racquetball': '短柄墙球',
  'rowing': '划船',
  'rugby': '橄榄球',
  'running': '跑步',
  'runningtreadmill': '跑步机',
  'sailing': '帆船',
  'skatingsports': '滑冰',
  'snowboarding': '单板滑雪',
  'snowsports': '雪上运动',
  'soccer': '足球',
  'softball': '垒球',
  'squash': '壁球',
  'stairclimbing': '爬楼梯',
  'stairs': '爬楼梯',
  'steptraining': '踏板操',
  'strengthtraining': '力量训练',
  'surfingsports': '冲浪',
  'swimming': '游泳',
  'tabletennis': '乒乓球',
  'taichi': '太极',
  'tennis': '网球',
  'trackandfield': '田径',
  'traditionalstrengthtraining': '传统力量训练',
  'underwaterdiving': '潜水',
  'volleyball': '排球',
  'walking': '步行',
  'waterfitness': '水中健身',
  'waterpolo': '水球',
  'watersports': '水上运动',
  'weightlifting': '举重',
  'wheelchairrunpace': '轮椅（跑步速度）',
  'wheelchairwalkpace': '轮椅（步行速度）',
  'wrestling': '摔跤',
  'yoga': '瑜伽',
};

/// 体能训练的配速（导出与展示用，不入库，plan-fitness §2.3）：
/// 跑步、步行、徒步给"每公里 X 分 Y 秒"；骑行给"X 公里/小时"；游泳给
/// "每百米 X 分 Y 秒"；其他类型、没有距离或时长时为 null。
String? workoutPace(String? type, double? distanceM, int durationMs) {
  if (type == null || distanceM == null || distanceM <= 0 || durationMs <= 0) {
    return null;
  }
  final key = type.replaceAll('_', '').toLowerCase();
  final seconds = durationMs / 1000;
  String minSec(double s) {
    final total = s.round();
    return '${total ~/ 60} 分 ${total % 60} 秒';
  }

  if (key.startsWith('swimming')) {
    return '每百米 ${minSec(seconds / (distanceM / 100))}';
  }
  if (key == 'biking' || key == 'cycling' || key == 'handcycling') {
    return '${(distanceM / 1000 / (seconds / 3600)).toStringAsFixed(1)} 公里/小时';
  }
  if (key.startsWith('running') || key == 'walking' || key == 'hiking') {
    return '每公里 ${minSec(seconds / (distanceM / 1000))}';
  }
  return null;
}
