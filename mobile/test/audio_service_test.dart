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
}
