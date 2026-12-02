import 'package:flutter/material.dart';

import 'package:karaoke_mobile/core/models.dart';

/// 逐字高亮歌词视图。数据来自 Rust 核心的 render_state，
/// 高亮进度由词级时间轴驱动，不依赖视频帧。
///
/// 排版按「当前句」为锚点向上/向下铺满整个可用区域：唱过的句子留在上方并
/// 保持金色，当前句最大且带扫光，还没唱到的句子向下变淡。行数不写死，由
/// 实际高度决定——手机上通常能看到 10 行以上，而不是固定 3 行。
class LyricsView extends StatefulWidget {
  final List<LyricLine> lines;
  final RenderState state;

  /// 每次重新开始演唱自增。重唱时把锚点拉回第一句，
  /// 否则前奏期间会停在上一遍的最后一句上。
  final int runId;

  const LyricsView({
    super.key,
    required this.lines,
    required this.state,
    this.runId = 0,
  });

  @override
  State<LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends State<LyricsView> {
  /// 当前句锚点。`lineIndex` 在行与行之间的气口（LRC 行末到下一句起点）会变成
  /// null，直接拿它排版会让歌词整块闪回第一句；这里记住最近一次命中的行。
  int _anchor = 0;

  /// 是否已经进入过任意一句。决定前奏时第一句是「预告」还是「已唱」。
  bool _sawCurrent = false;

  @override
  void initState() {
    super.initState();
    _syncAnchor();
  }

  @override
  void didUpdateWidget(covariant LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.runId != widget.runId) {
      _anchor = 0;
      _sawCurrent = false;
    }
    _syncAnchor();
  }

  void _syncAnchor() {
    final index = widget.state.lineIndex;
    if (index == null) return;
    _anchor = index;
    _sawCurrent = true;
  }

  @override
  Widget build(BuildContext context) {
    // 上下各留一段渐隐，密集的歌词滚到边缘时不会硬切。
    return ShaderMask(
      shaderCallback: (rect) => const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          Colors.transparent,
          Colors.black,
          Colors.black,
          Colors.transparent,
        ],
        stops: [0.0, 0.08, 0.92, 1.0],
      ).createShader(rect),
      blendMode: BlendMode.dstIn,
      // CustomPaint 默认不裁剪，靠边的行会画到进度条/按钮上去。
      child: ClipRect(
        child: CustomPaint(
          painter: _LyricsPainter(
            lines: widget.lines,
            state: widget.state,
            anchor: _anchor,
            sawCurrent: _sawCurrent,
          ),
          size: Size.infinite,
        ),
      ),
    );
  }
}

/// 金色：和扫光、进度条同一套高亮色。
const Color _highlight = Color(0xFFFFD54F);

/// 当前句字号。与上下行拉开接近一倍，一眼能看出「唱到这句」。
const double _currentFont = 34;
const double _nearFont = 24;
const double _farFont = 20;

/// 一行占的竖直高度（含行距）。
const double _currentSlot = 58;
const double _nearSlot = 43;
const double _farSlot = 37;

/// 当前句顶部落在这里。略高于垂直中线，把更多空间留给「还没唱的句子」。
const double _anchorRatio = 0.33;

/// 文字最多占宽度的比例，超了自动缩字号。
const double _widthRatio = 0.92;

/// 屏幕上的一行：画第几句、画在哪个 y、离当前句多远。
@immutable
class LyricSlot {
  final int index;
  final double top;
  final int distance;
  final double fontSize;

  const LyricSlot({
    required this.index,
    required this.top,
    required this.distance,
    required this.fontSize,
  });

  @override
  String toString() =>
      'LyricSlot(index: $index, top: $top, distance: $distance)';
}

double _slotForDistance(int distance) {
  final d = distance.abs();
  if (d == 0) return _currentSlot;
  if (d == 1) return _nearSlot;
  return _farSlot;
}

double _fontForDistance(int distance) {
  final d = distance.abs();
  if (d == 0) return _currentFont;
  if (d == 1) return _nearFont;
  return _farFont;
}

/// 计算可见行。不写死行数：向上铺到顶、向下铺到底，能放几行放几行。
@visibleForTesting
List<LyricSlot> layoutLyricSlots({
  required int lineCount,
  required int anchor,
  required double height,
}) {
  if (lineCount <= 0 || height <= 0) return const [];
  final center = anchor.clamp(0, lineCount - 1);
  final anchorTop = height * _anchorRatio;
  final slots = <LyricSlot>[];

  // 向上：唱过的句子，铺到顶为止。
  var y = anchorTop;
  for (var d = 1; center - d >= 0; d++) {
    final slot = _slotForDistance(d);
    final top = y - slot;
    if (top + slot < 0) break;
    slots.add(LyricSlot(
      index: center - d,
      top: top,
      distance: -d,
      fontSize: _fontForDistance(d),
    ));
    y = top;
  }
  slots.add(LyricSlot(
    index: center,
    top: anchorTop,
    distance: 0,
    fontSize: _currentFont,
  ));

  // 向下：还没唱到的句子，铺到底为止。
  var below = anchorTop + _currentSlot;
  for (var d = 1; center + d < lineCount; d++) {
    if (below > height) break;
    slots.add(LyricSlot(
      index: center + d,
      top: below,
      distance: d,
      fontSize: _fontForDistance(d),
    ));
    below += _slotForDistance(d);
  }

  slots.sort((a, b) => a.top.compareTo(b.top));
  return slots;
}

/// 文本排版缓存。
///
/// 扫光要 60fps 重绘，而每次重绘都会给当前行的每个字重新 `TextPainter.layout()`。
/// 一行十来个字、十几行同时画，等于每秒上千次 CJK 排版——实测这是演唱期间
/// CPU 的主要开销（约占进程的一半）。同样的「文字 + 字号 + 颜色」排版结果
/// 完全一致，缓存起来只失效于字号变化。
final Map<String, TextPainter> _layoutCache = <String, TextPainter>{};

TextPainter _cachedPainter(String text, TextStyle style) {
  final shadows = style.shadows;
  final blur =
      (shadows != null && shadows.isNotEmpty) ? shadows.first.blurRadius : 0;
  final key = '$text\u0000${style.fontSize}\u0000${style.fontWeight?.value}'
      '\u0000${style.color?.toARGB32()}\u0000$blur';
  final cached = _layoutCache[key];
  if (cached != null) return cached;
  final painter = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: TextDirection.ltr,
  )..layout();
  // 一首歌通常几十行，缓存上限给宽一点；真超了就整体清空重来，
  // 比维护 LRU 简单，也不会长期吃内存。
  if (_layoutCache.length > 800) _layoutCache.clear();
  _layoutCache[key] = painter;
  return painter;
}

class _LyricsPainter extends CustomPainter {
  final List<LyricLine> lines;
  final RenderState state;
  final int anchor;
  final bool sawCurrent;

  _LyricsPainter({
    required this.lines,
    required this.state,
    required this.anchor,
    required this.sawCurrent,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (lines.isEmpty) {
      _drawCenteredText(canvas, size, '暂无歌词', Colors.white24, 22);
      return;
    }

    final maxWidth = size.width * _widthRatio;
    for (final slot in layoutLyricSlots(
      lineCount: lines.length,
      anchor: anchor,
      height: size.height,
    )) {
      _drawLine(canvas, size, lines[slot.index], slot, maxWidth);
    }
  }

  /// 按距离给出字号、字重、颜色。
  ///
  /// 颜色语义：唱过 = 金（越远越淡），当前 = 亮白 + 已唱部分转金，
  /// 未唱 = 白但低透明度，仅随距离进一步变淡。
  TextStyle _styleFor(int distance) {
    final d = distance.abs();
    final weight = d == 0
        ? FontWeight.w600
        : d == 1
            ? FontWeight.w500
            : FontWeight.w400;

    final Color color;
    if (d == 0) {
      // 预告态：前奏还没开始唱，第一句只做「下一句」提示，不上金色。
      color = sawCurrent
          ? Colors.white.withValues(alpha: 0.88)
          : Colors.white.withValues(alpha: 0.40);
    } else if (distance < 0) {
      // 唱过的都保持金色，只按距离轻微减弱；顶部渐隐已经负责"远去"的观感，
      // 这里不要再压暗一遍，否则屏幕最上面的几句会发褐、难读。
      final alpha = (0.90 - 0.06 * (d - 1)).clamp(0.55, 0.90);
      color = _highlight.withValues(alpha: alpha.toDouble());
    } else {
      final alpha = (0.42 - 0.05 * (d - 1)).clamp(0.13, 0.42);
      color = Colors.white.withValues(alpha: alpha.toDouble());
    }

    return TextStyle(
      fontSize: _fontForDistance(distance),
      fontWeight: weight,
      color: color,
      height: 1.2,
      shadows: d == 0
          ? [
              Shadow(
                color: Colors.black.withValues(alpha: 0.55),
                blurRadius: 8,
              ),
            ]
          : null,
    );
  }

  /// 行太长时按宽度等比缩字号，避免整句被裁掉。
  TextPainter _fitted(String text, TextStyle style, double maxWidth) {
    final painter = _cachedPainter(text, style);
    if (painter.width <= maxWidth) return painter;
    final fontSize = style.fontSize! * maxWidth / painter.width;
    return _cachedPainter(
      text,
      style.copyWith(fontSize: fontSize.clamp(12.0, style.fontSize!)),
    );
  }

  void _drawLine(
      Canvas canvas, Size size, LyricLine line, LyricSlot slot, double maxWidth) {
    if (slot.distance != 0) {
      // 非当前句不需要逐字，整行一次画完，省掉每次重绘的多次 layout。
      final painter = _fitted(line.text, _styleFor(slot.distance), maxWidth);
      painter.paint(canvas, Offset((size.width - painter.width) / 2, slot.top));
      return;
    }

    final words = line.words.isEmpty
        ? [LyricWord(startMs: line.startMs, endMs: line.endMs, text: line.text)]
        : line.words;

    var style = _styleFor(0);
    // 先按自然宽度量一遍，超宽再整体缩放。
    var natural = 0.0;
    for (final word in words) {
      natural += _cachedPainter(word.text, style).width;
    }
    if (natural > maxWidth && natural > 0) {
      style = style.copyWith(
        fontSize:
            (style.fontSize! * maxWidth / natural).clamp(12.0, _currentFont),
      );
    }

    final highlightStyle = style.copyWith(
      color: _highlight,
      shadows: [
        Shadow(
          color: _highlight.withValues(alpha: 0.35),
          blurRadius: 14,
        ),
      ],
    );

    final painters = <TextPainter>[];
    var totalWidth = 0.0;
    for (final word in words) {
      final painter = _cachedPainter(word.text, style);
      painters.add(painter);
      totalWidth += painter.width;
    }

    var x = (size.width - totalWidth) / 2;
    final wordIndex = state.wordIndex;
    for (var i = 0; i < painters.length; i++) {
      final painter = painters[i];
      painter.paint(canvas, Offset(x, slot.top));

      // 本行已经唱过的字也保持金色——不能只有正在扫的那个字亮。
      final isSung = sawCurrent && wordIndex != null && i < wordIndex;
      final isActive = sawCurrent && wordIndex != null && i == wordIndex;
      if (isSung) {
        _cachedPainter(words[i].text, highlightStyle)
            .paint(canvas, Offset(x, slot.top));
      } else if (isActive && state.wordProgress > 0) {
        canvas.save();
        canvas.clipRect(Rect.fromLTWH(
            x, slot.top, painter.width * state.wordProgress, painter.height));
        _cachedPainter(words[i].text, highlightStyle)
            .paint(canvas, Offset(x, slot.top));
        canvas.restore();
      }
      x += painter.width;
    }
  }

  void _drawCenteredText(
      Canvas canvas, Size size, String text, Color color, double fontSize) {
    final painter = TextPainter(
      text: TextSpan(
          text: text, style: TextStyle(color: color, fontSize: fontSize)),
      textDirection: TextDirection.ltr,
    )..layout();
    painter.paint(
        canvas,
        Offset((size.width - painter.width) / 2,
            (size.height - painter.height) / 2));
  }

  @override
  bool shouldRepaint(covariant _LyricsPainter oldDelegate) =>
      oldDelegate.state != state ||
      oldDelegate.lines != lines ||
      oldDelegate.anchor != anchor ||
      oldDelegate.sawCurrent != sawCurrent;
}
