import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:karaoke_mobile/core/models.dart';
import 'package:karaoke_mobile/data/song_repository.dart';
import 'package:karaoke_mobile/features/library/library_page.dart';

class _FakeRepo implements SongRepository {
  _FakeRepo(this.snapshot);

  LibrarySnapshot snapshot;
  final List<String> deleted = <String>[];
  final List<String> deletedBroken = <String>[];
  int loads = 0;

  @override
  Future<LibrarySnapshot> loadAll() async {
    loads++;
    return snapshot;
  }

  @override
  Future<void> delete(SongInfo song) async {
    deleted.add(song.songId);
    snapshot = LibrarySnapshot(
      songs: snapshot.songs.where((s) => s.songId != song.songId).toList(),
      broken: snapshot.broken,
    );
  }

  @override
  Future<void> deleteBroken(BrokenPackage broken) async {
    deletedBroken.add(broken.fileName);
    snapshot = LibrarySnapshot(
      songs: snapshot.songs,
      broken: snapshot.broken
          .where((b) => b.fileName != broken.fileName)
          .toList(),
    );
  }
}

SongInfo _song(
  String id,
  String title,
  String artist, {
  int bytes = 16000000,
}) {
  return SongInfo(
    songId: id,
    title: title,
    artist: artist,
    durationMs: 192000,
    filePath: '/tmp/$id.kpkg',
    bytes: bytes,
  );
}

List<SongInfo> _songs() => [
      _song('qinghuaci', '青花瓷', '周杰伦'),
      _song('dongfengpo', '东风破', '周杰伦'),
      _song('aiyidian', '爱一点', '莫文蔚'),
    ];

Widget _page(SongRepository repository) =>
    MaterialApp(home: LibraryPage(repository: repository));

void main() {
  group('列表', () {
    testWidgets('列出歌名、歌手、时长与总占用', (tester) async {
      final repo = _FakeRepo(LibrarySnapshot(songs: _songs()));
      await tester.pumpWidget(_page(repo));
      await tester.pumpAndSettle();

      expect(find.text('青花瓷'), findsOneWidget);
      expect(find.text('东风破'), findsOneWidget);
      expect(find.text('莫文蔚'), findsOneWidget);
      // 三首各 16MB → 45.8MB。
      expect(find.text('共 3 首 · 45.8 MB'), findsOneWidget);
      expect(find.text('3:12'), findsNWidgets(3));
      // 长按删除没有视觉线索，必须有文字提示。
      expect(find.text('长按歌曲可删除'), findsOneWidget);
    });

    testWidgets('没有封面的歌退回音符图标，不空一块', (tester) async {
      final repo = _FakeRepo(LibrarySnapshot(songs: _songs()));
      await tester.pumpWidget(_page(repo));
      await tester.pumpAndSettle();

      expect(find.byType(SongCover), findsNWidgets(3));
      expect(find.byIcon(Icons.music_note), findsNWidgets(3));
    });

    testWidgets('曲库为空时给出导入入口', (tester) async {
      final repo = _FakeRepo(const LibrarySnapshot());
      await tester.pumpWidget(_page(repo));
      await tester.pumpAndSettle();

      expect(find.text('曲库还是空的'), findsOneWidget);
      expect(find.text('从 WebDAV 导入'), findsOneWidget);
      // 空库不显示搜索框——搜也搜不出东西。
      expect(find.byType(TextField), findsNothing);
    });
  });

  group('搜索', () {
    testWidgets('按歌名过滤，统计行变成匹配数', (tester) async {
      final repo = _FakeRepo(LibrarySnapshot(songs: _songs()));
      await tester.pumpWidget(_page(repo));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '青花');
      await tester.pump();

      expect(find.text('青花瓷'), findsOneWidget);
      expect(find.text('东风破'), findsNothing);
      expect(find.text('匹配 1 / 3 首'), findsOneWidget);
    });

    testWidgets('按歌手过滤', (tester) async {
      final repo = _FakeRepo(LibrarySnapshot(songs: _songs()));
      await tester.pumpWidget(_page(repo));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '周杰伦');
      await tester.pump();

      expect(find.text('青花瓷'), findsOneWidget);
      expect(find.text('东风破'), findsOneWidget);
      expect(find.text('爱一点'), findsNothing);
      expect(find.text('匹配 2 / 3 首'), findsOneWidget);
    });

    testWidgets('多个关键词要全部命中，歌名与歌手可以混着搜', (tester) async {
      final repo = _FakeRepo(LibrarySnapshot(songs: _songs()));
      await tester.pumpWidget(_page(repo));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '周杰伦 东风');
      await tester.pump();

      expect(find.text('东风破'), findsOneWidget);
      expect(find.text('青花瓷'), findsNothing);
    });

    testWidgets('搜不到时给清空入口', (tester) async {
      final repo = _FakeRepo(LibrarySnapshot(songs: _songs()));
      await tester.pumpWidget(_page(repo));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '不存在的歌');
      await tester.pump();

      expect(find.text('没有匹配的歌'), findsOneWidget);
      await tester.tap(find.text('清空搜索'));
      await tester.pump();

      expect(find.text('青花瓷'), findsOneWidget);
      expect(find.text('共 3 首 · 45.8 MB'), findsOneWidget);
    });

    testWidgets('大小写不敏感', (tester) async {
      final repo = _FakeRepo(
        LibrarySnapshot(
          songs: [_song('letitbe', 'Let It Be', 'The Beatles')],
        ),
      );
      await tester.pumpWidget(_page(repo));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'beatles');
      await tester.pump();

      expect(find.text('Let It Be'), findsOneWidget);
    });
  });

  group('删除', () {
    testWidgets('长按弹确认框，确认后从列表消失', (tester) async {
      final repo = _FakeRepo(LibrarySnapshot(songs: _songs()));
      await tester.pumpWidget(_page(repo));
      await tester.pumpAndSettle();

      await tester.longPress(find.text('青花瓷'));
      await tester.pumpAndSettle();

      expect(find.text('删除《青花瓷》'), findsOneWidget);
      expect(find.textContaining('释放 15.3 MB'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();

      expect(repo.deleted, ['qinghuaci']);
      expect(find.text('青花瓷'), findsNothing);
      expect(find.text('共 2 首 · 30.5 MB'), findsOneWidget);
    });

    testWidgets('取消后什么都不发生', (tester) async {
      final repo = _FakeRepo(LibrarySnapshot(songs: _songs()));
      await tester.pumpWidget(_page(repo));
      await tester.pumpAndSettle();

      await tester.longPress(find.text('青花瓷'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();

      expect(repo.deleted, isEmpty);
      expect(find.text('青花瓷'), findsOneWidget);
    });

    testWidgets('删除时仓库抛错会提示，列表不变', (tester) async {
      final repo = _FailingDeleteRepo(LibrarySnapshot(songs: _songs()));
      await tester.pumpWidget(_page(repo));
      await tester.pumpAndSettle();

      await tester.longPress(find.text('青花瓷'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();

      expect(find.textContaining('删除失败'), findsOneWidget);
      expect(find.text('青花瓷'), findsOneWidget);
    });
  });

  group('坏包', () {
    testWidgets('横幅点出明细：文件名、原因、体积', (tester) async {
      final repo = _FakeRepo(
        const LibrarySnapshot(
          songs: [],
          broken: [
            BrokenPackage(
              fileName: 'bad.kpkg',
              bytes: 2048,
              reason: 'ZIP 结构损坏，多半是下载没完成',
            ),
          ],
        ),
      );
      await tester.pumpWidget(_page(repo));
      await tester.pumpAndSettle();

      expect(find.text('1 个包打不开，已从曲库跳过'), findsOneWidget);
      // 好歌全挂时，列表区不该空白。
      expect(find.text('曲库里没有可唱的包'), findsOneWidget);

      await tester.tap(find.text('查看'));
      await tester.pumpAndSettle();

      expect(find.text('bad.kpkg'), findsOneWidget);
      expect(
        find.text('ZIP 结构损坏，多半是下载没完成 · 2 KB'),
        findsOneWidget,
      );
    });

    testWidgets('从明细里删掉坏包后横幅消失', (tester) async {
      final repo = _FakeRepo(
        LibrarySnapshot(
          songs: _songs(),
          broken: const [
            BrokenPackage(
              fileName: 'bad.kpkg',
              bytes: 2048,
              reason: '缺少 manifest.json，不是 kpkg 包',
            ),
          ],
        ),
      );
      await tester.pumpWidget(_page(repo));
      await tester.pumpAndSettle();

      await tester.tap(find.text('查看'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('删除这个包'));
      await tester.pumpAndSettle();

      expect(repo.deletedBroken, ['bad.kpkg']);
      expect(find.text('1 个包打不开，已从曲库跳过'), findsNothing);
      // 好的歌还在。
      expect(find.text('青花瓷'), findsOneWidget);
    });
  });

  testWidgets('加载失败给重试，而不是空白页', (tester) async {
    final repo = _FailingLoadRepo();
    await tester.pumpWidget(_page(repo));
    await tester.pumpAndSettle();

    expect(find.text('读取曲库失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    repo.failing = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(find.text('青花瓷'), findsOneWidget);
  });
}

class _FailingDeleteRepo extends _FakeRepo {
  _FailingDeleteRepo(super.snapshot);

  @override
  Future<void> delete(SongInfo song) async {
    throw Exception('磁盘只读');
  }
}

class _FailingLoadRepo extends _FakeRepo {
  _FailingLoadRepo() : super(const LibrarySnapshot());

  bool failing = true;

  @override
  Future<LibrarySnapshot> loadAll() async {
    if (failing) throw Exception('目录不可读');
    return LibrarySnapshot(songs: _songs());
  }
}
