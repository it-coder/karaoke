import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:karaoke_mobile/services/audio_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.karaoke.app/audio');
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall call) handler;

  setUp(() {
    calls = <MethodCall>[];
    handler = (call) async => null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return handler(call);
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('beginRecording 把起录位置与整首时长一起传给原生', () async {
    handler = (call) async => '/tmp/rec.wav';
    final path = await AudioService().beginRecording(1234, durationMs: 183000);

    expect(path, '/tmp/rec.wav');
    expect(calls.single.method, 'beginRecording');
    expect(calls.single.arguments['songPositionMs'], 1234);
    expect(calls.single.arguments['durationMs'], 183000);
  });

  test('stopCapture 解析录音元信息；空 path 视为没录到', () async {
    handler = (call) async => <String, Object?>{
          'path': '/tmp/rec.wav',
          'durationMs': 183000,
          'bytes': 16133244,
          'truncated': true,
        };
    final rec = await AudioService().stopCapture();
    expect(rec, isNotNull);
    expect(rec!.path, '/tmp/rec.wav');
    expect(rec.durationMs, 183000);
    expect(rec.bytes, 16133244);
    expect(rec.truncated, isTrue);

    handler = (call) async => <String, Object?>{'path': '', 'durationMs': 0};
    expect(await AudioService().stopCapture(), isNull);
  });

  test('暂停停写走独立的 setCapturePaused，不动采样基准', () async {
    await AudioService().setCapturePaused(true);
    expect(calls.single.method, 'setCapturePaused');
    expect(calls.single.arguments['paused'], true);
  });

  test('reviewSnapshot 缺字段时给出安全默认值', () async {
    handler = (call) async => null;
    final snap = await AudioService().reviewSnapshot();
    expect(snap.positionMs, 0);
    expect(snap.playing, isFalse);
    expect(snap.ended, isFalse);

    handler = (call) async => <String, Object?>{
          'positionMs': 4321,
          'playing': true,
          'ended': false,
        };
    final playing = await AudioService().reviewSnapshot();
    expect(playing.positionMs, 4321);
    expect(playing.playing, isTrue);
  });

  // ---- 离线混音（P1）------------------------------------------------------

  test('startMix 带上录音、伴奏与 token', () async {
    await AudioService().startMix(
      recording: '/tmp/rec.wav',
      accompaniment: '/tmp/acc.m4a',
      token: 7,
    );
    expect(calls.single.method, 'startMix');
    expect(calls.single.arguments['recording'], '/tmp/rec.wav');
    expect(calls.single.arguments['accompaniment'], '/tmp/acc.m4a');
    expect(calls.single.arguments['token'], 7);
  });

  test('cancelMix 是独立方法，重唱时用它停掉后台线程', () async {
    await AudioService().cancelMix();
    expect(calls.single.method, 'cancelMix');
  });

  test('原生推来的 mixProgress / mixDone 解成事件，token 原样带回', () async {
    final events = <MixEvent>[];
    final sub = AudioService.mixEvents.listen(events.add);
    // 让订阅先建立（broadcast 流不会给已经过去的事件补发）。
    await Future<void>.delayed(Duration.zero);

    Future<void> emit(String method, Map<String, Object?> args) async {
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
        (_) {},
      );
      await Future<void>.delayed(Duration.zero);
    }

    await emit('mixProgress', {'token': 3, 'progress': 0.25});
    await emit('mixDone', {
      'token': 3,
      'ok': true,
      'path': '/tmp/mix.m4a',
      'durationMs': 61000,
      'bytes': 738124,
      'format': 'm4a',
    });
    await emit('mixDone', {
      'token': 4,
      'ok': false,
      'error': '伴奏解码失败',
    });

    expect(events.length, 3);
    expect(events[0].done, isFalse);
    expect(events[0].token, 3);
    expect(events[0].progress, 0.25);
    expect(events[1].done, isTrue);
    expect(events[1].ok, isTrue);
    expect(events[1].path, '/tmp/mix.m4a');
    expect(events[1].durationMs, 61000);
    // 编码失败时原生回 format=wav，Dart 要能分辨出来提示"没压缩"。
    expect(events[1].format, 'm4a');
    expect(events[2].token, 4);
    expect(events[2].ok, isFalse);
    expect(events[2].error, '伴奏解码失败');
    expect(events[2].format, isNull);

    await sub.cancel();
  });
}
