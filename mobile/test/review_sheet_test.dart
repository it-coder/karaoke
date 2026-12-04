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
  String? lastOpenPath;
  bool playing = false;
  int position = 0;
  bool failOpen = false;

  @override
  Future<void> openReview(String path) async {
    openCount++;
    lastOpenPath = path;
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

  // ---- 混音版（P1）--------------------------------------------------------

  testWidgets('混音就绪时默认播混音版，可切回现场版', (tester) async {
    final audio = _FakeAudio();
    final mix = ValueNotifier<MixState>(
      const MixState(progress: 1, path: '/tmp/mix.wav'),
    );
    await tester.pumpWidget(_host(ReviewSheet(
      audio: audio,
      recording: _recording,
      mix: mix,
    )));
    await tester.pump();

    // 有成品就直接放成品——用户点回放就是想听成品。
    expect(audio.lastOpenPath, '/tmp/mix.wav');
    expect(find.text('混音版'), findsWidgets);
    expect(find.textContaining('已混合'), findsOneWidget);

    await tester.tap(find.text('现场版'));
    await tester.pump();
    expect(audio.lastOpenPath, '/tmp/rec.wav');
    expect(find.text('现场录音'), findsOneWidget);
    // 切换要保留进度，不能跳回 0。
    expect(audio.openCount, 2);

    await tester.pumpWidget(const SizedBox());
    mix.dispose();
  });

  testWidgets('混音进行中显示进度，且不给出点了没反应的切换', (tester) async {
    final audio = _FakeAudio();
    final mix = ValueNotifier<MixState>(
      const MixState(running: true, progress: 0.42),
    );
    await tester.pumpWidget(_host(ReviewSheet(
      audio: audio,
      recording: _recording,
      mix: mix,
    )));
    await tester.pump();

    expect(audio.lastOpenPath, '/tmp/rec.wav');
    expect(find.textContaining('正在生成混音版'), findsOneWidget);
    expect(find.textContaining('42%'), findsOneWidget);
    expect(find.text('混音版'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    mix.dispose();
  });

  testWidgets('混音在面板打开后完成：出现切换，但不打断正在播的现场版', (tester) async {
    final audio = _FakeAudio();
    final mix = ValueNotifier<MixState>(
      const MixState(running: true, progress: 0.5),
    );
    await tester.pumpWidget(_host(ReviewSheet(
      audio: audio,
      recording: _recording,
      mix: mix,
    )));
    await tester.pump();
    expect(audio.openCount, 1);

    mix.value = const MixState(progress: 1, path: '/tmp/mix.wav');
    await tester.pump();

    // 只把开关点亮，不偷偷换掉正在播的音源。
    expect(find.text('混音版'), findsOneWidget);
    expect(audio.openCount, 1);
    expect(audio.lastOpenPath, '/tmp/rec.wav');

    await tester.tap(find.text('混音版'));
    await tester.pump();
    expect(audio.lastOpenPath, '/tmp/mix.wav');

    await tester.pumpWidget(const SizedBox());
    mix.dispose();
  });

  testWidgets('编码失败退回 WAV 时说明未压缩，但仍可听', (tester) async {
    final audio = _FakeAudio();
    final mix = ValueNotifier<MixState>(
      const MixState(progress: 1, path: '/tmp/mix.wav', format: 'wav'),
    );
    await tester.pumpWidget(_host(ReviewSheet(
      audio: audio,
      recording: _recording,
      mix: mix,
    )));
    await tester.pump();

    // 成品可用，只是没压缩——不能提示"失败"，用户会以为听不了。
    expect(audio.lastOpenPath, '/tmp/mix.wav');
    expect(find.textContaining('未能压成 AAC'), findsOneWidget);
    expect(find.textContaining('混音失败'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    mix.dispose();
  });

  testWidgets('混音失败时提示，现场版照常可听', (tester) async {
    final audio = _FakeAudio();
    final mix = ValueNotifier<MixState>(
      const MixState(error: '伴奏解码失败'),
    );
    await tester.pumpWidget(_host(ReviewSheet(
      audio: audio,
      recording: _recording,
      mix: mix,
    )));
    await tester.pump();

    expect(find.textContaining('混音失败'), findsOneWidget);
    expect(find.textContaining('伴奏解码失败'), findsOneWidget);
    expect(find.byType(Slider), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    mix.dispose();
  });

  // ---- 作品回放的双音轨（P2.1）--------------------------------------------

  testWidgets('作品回放：两条固定音轨，默认第一条，可切第二条', (tester) async {
    final audio = _FakeAudio();
    await tester.pumpWidget(_host(ReviewSheet(
      audio: audio,
      recording: _recording,
      tracks: const [
        ReviewTrack(label: '混音版', path: '/tmp/work.m4a'),
        ReviewTrack(label: '现场版', path: '/tmp/work-live.wav'),
      ],
      headerTitle: '退出',
    )));
    await tester.pump();

    // 默认播主音轨（成品），标题用歌名而不是"混音版"。
    expect(audio.lastOpenPath, '/tmp/work.m4a');
    expect(find.text('退出'), findsOneWidget);
    expect(find.text('混音版'), findsOneWidget);

    await tester.tap(find.text('现场版'));
    await tester.pump();
    expect(audio.lastOpenPath, '/tmp/work-live.wav');
    expect(audio.openCount, 2);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('作品只有一条音轨时不显示切换', (tester) async {
    final audio = _FakeAudio();
    await tester.pumpWidget(_host(ReviewSheet(
      audio: audio,
      recording: _recording,
      tracks: const [
        ReviewTrack(label: '现场版', path: '/tmp/work.wav'),
      ],
      headerTitle: '泡沫',
    )));
    await tester.pump();

    expect(audio.lastOpenPath, '/tmp/work.wav');
    // 只有一个 chip 就没有"切换"的意义，直接不渲染这一行。
    expect(find.text('现场版'), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });
}
