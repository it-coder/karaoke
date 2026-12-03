import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:karaoke_mobile/features/sing/review_sheet.dart';
import 'package:karaoke_mobile/services/audio_service.dart';

/// 只记录调用、不碰平台通道。试听面板的行为（自动播放、暂停、关闭）
/// 全在 Dart 侧，原生只提供 position / playing。
class _FakeAudio extends AudioService {
  int openCount = 0;
  int playCount = 0;
  int pauseCount = 0;
  int closeCount = 0;
  int? lastSeek;
  bool playing = false;
  int position = 0;
  bool failOpen = false;

  @override
  Future<void> openReview(String path) async {
    openCount++;
    if (failOpen) {
      throw PlatformException(code: 'REVIEW_FAILED', message: '打不开录音');
    }
  }

  @override
  Future<void> reviewPlay() async {
    playCount++;
    playing = true;
  }

  @override
  Future<void> reviewPause() async {
    pauseCount++;
    playing = false;
  }

  @override
  Future<void> reviewSeek(int positionMs) async {
    lastSeek = positionMs;
    position = positionMs;
  }

  @override
  Future<ReviewSnapshot> reviewSnapshot() async => ReviewSnapshot(
        positionMs: position,
        playing: playing,
        ended: false,
      );

  @override
  Future<void> closeReview() async {
    closeCount++;
    playing = false;
  }
}

const _recording = Recording(
  path: '/tmp/rec.wav',
  durationMs: 60000,
  bytes: 44 + 60000 * 44100 ~/ 1000 * 2,
);

Widget _host(Widget child) => MaterialApp(home: Scaffold(body: child));

void main() {
  testWidgets('打开面板即自动播放，并说明这是现场录音', (tester) async {
    final audio = _FakeAudio();
    await tester.pumpWidget(_host(ReviewSheet(audio: audio, recording: _recording)));
    await tester.pump();

    expect(audio.openCount, 1);
    expect(audio.playCount, 1);
    expect(find.text('现场录音'), findsOneWidget);
    // 必须写清楚"未混音"，否则用户会以为伴奏没做进去。
    expect(find.textContaining('未与伴奏混音'), findsOneWidget);
    // 进度 0 / 总长 1:00
    expect(find.text('0:00'), findsOneWidget);
    expect(find.text('1:00'), findsOneWidget);
    // 正在播放时按钮是暂停图标。
    expect(find.byIcon(Icons.pause), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('点按钮切换播放与暂停，图标随之变化', (tester) async {
    final audio = _FakeAudio();
    await tester.pumpWidget(_host(ReviewSheet(audio: audio, recording: _recording)));
    await tester.pump();

    await tester.tap(find.byIcon(Icons.pause));
    await tester.pump();
    expect(audio.pauseCount, 1);
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);

    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pump();
    expect(audio.playCount, 2);
    expect(find.byIcon(Icons.pause), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('轮询把播放器位置同步到时间文字上', (tester) async {
    final audio = _FakeAudio();
    await tester.pumpWidget(_host(ReviewSheet(audio: audio, recording: _recording)));
    await tester.pump();

    audio.position = 15000;
    // 轮询周期 100ms，推进两拍确保至少触发一次并完成异步回报。
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    expect(find.text('0:15'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('关闭面板会释放播放器实例', (tester) async {
    final audio = _FakeAudio();
    await tester.pumpWidget(_host(ReviewSheet(audio: audio, recording: _recording)));
    await tester.pump();

    await tester.tap(find.byIcon(Icons.close));
    await tester.pump();
    expect(audio.closeCount, greaterThanOrEqualTo(1));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('打不开录音时显示错误而不是空白进度条', (tester) async {
    final audio = _FakeAudio()..failOpen = true;
    await tester.pumpWidget(_host(ReviewSheet(audio: audio, recording: _recording)));
    await tester.pump();

    expect(find.text('打不开录音'), findsOneWidget);
    expect(find.byType(Slider), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('超出包时长被截断时给出提示', (tester) async {
    final audio = _FakeAudio();
    await tester.pumpWidget(_host(ReviewSheet(
      audio: audio,
      recording: const Recording(
        path: '/tmp/rec.wav',
        durationMs: 30000,
        bytes: 100,
        truncated: true,
      ),
    )));
    await tester.pump();

    expect(find.textContaining('尾部可能被截断'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });
}
