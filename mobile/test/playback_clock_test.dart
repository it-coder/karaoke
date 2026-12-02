import 'package:flutter_test/flutter_test.dart';
import 'package:karaoke_mobile/services/playback_clock.dart';

void main() {
  late int now;

  PlaybackClock makeClock() {
    now = 1000;
    return PlaybackClock(
      readNative: () async => 0,
      nowMs: () => now,
    );
  }

  test('未开始时停在 0', () {
    final clock = makeClock();
    expect(clock.positionMs, 0);
    expect(clock.isRunning, isFalse);
  });

  test('播放中按本地时钟外推', () {
    final clock = makeClock()..start(2000);
    now += 500;
    expect(clock.positionMs, 2500);
    now += 1500;
    expect(clock.positionMs, 4000);
  });

  test('暂停后进度固化，不再随时间推进', () {
    final clock = makeClock()..start(0);
    now += 800;
    clock.pause();
    expect(clock.positionMs, 800);
    now += 5000;
    expect(clock.positionMs, 800);
    expect(clock.isRunning, isFalse);
  });

  test('暂停后继续播放从上一次位置继续', () {
    final clock = makeClock()..start(0);
    now += 800;
    clock.pause();
    now += 3000; // 暂停期间的时间不算
    clock.start(clock.positionMs);
    now += 200;
    expect(clock.positionMs, 1000);
  });

  test('seek 立即生效', () {
    final clock = makeClock()..start(0);
    now += 500;
    clock.seek(30000);
    now += 250;
    expect(clock.positionMs, 30250);
  });

  test('小幅偏差不重置锚点，避免高亮回跳', () {
    final clock = makeClock()..start(1000);
    now += 1000; // 外推到 2000
    final corrected = clock.correct(2050); // 差 50ms，小于阈值
    expect(corrected, isFalse);
    expect(clock.positionMs, 2000);
  });

  test('大幅漂移用真实位置重置', () {
    final clock = makeClock()..start(1000);
    now += 1000; // 外推到 2000
    final corrected = clock.correct(3000); // 差 1000ms
    expect(corrected, isTrue);
    expect(clock.positionMs, 3000);
    now += 500;
    expect(clock.positionMs, 3500);
  });

  test('暂停时不校正', () {
    final clock = makeClock()..start(0);
    now += 100;
    clock.pause();
    expect(clock.correct(9000), isFalse);
    expect(clock.positionMs, 100);
  });

  test('reset 归零并停止', () {
    final clock = makeClock()..start(5000);
    now += 1000;
    clock.reset();
    expect(clock.positionMs, 0);
    expect(clock.isRunning, isFalse);
  });
}
