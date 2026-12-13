import 'package:flutter_test/flutter_test.dart';
import 'package:live_a_long_life/data/workout_names.dart';

void main() {
  test('苹果健康驼峰写法和插件枚举名都译成中文', () {
    expect(workoutLabel('functionalStrengthTraining'), '功能性力量训练');
    expect(workoutLabel('FUNCTIONAL_STRENGTH_TRAINING'), '功能性力量训练');
    expect(workoutLabel('cycling'), '骑行');
  });

  test('没有类型算体能训练，认不出的照原样或换成泛称', () {
    expect(workoutLabel(null), '体能训练');
    expect(workoutLabel('newSport'), 'newSport');
    expect(workoutLabel('newSport', unknown: '运动'), '运动');
  });

  test('配速：跑步每公里、骑行公里每小时、游泳每百米；其他类型和没距离的不给', () {
    const min37 = 37 * 60 * 1000;
    expect(workoutPace('RUNNING', 5100, min37), '每公里 7 分 15 秒');
    expect(workoutPace('walking', 3000, 30 * 60 * 1000), '每公里 10 分 0 秒');
    expect(workoutPace('BIKING', 20000, 60 * 60 * 1000), '20.0 公里/小时');
    expect(workoutPace('SWIMMING', 1000, 25 * 60 * 1000), '每百米 2 分 30 秒');
    expect(workoutPace('TRADITIONAL_STRENGTH_TRAINING', 100, min37), isNull);
    expect(workoutPace('RUNNING', null, min37), isNull);
    expect(workoutPace('RUNNING', 0, min37), isNull);
  });
}
