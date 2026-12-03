import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'package:karaoke_mobile/core/models.dart';

/// 逐字高亮歌词视图。数据来自 Rust 核心的 render_state，
/// 高亮进度由词级时间轴驱动，不依赖视频帧。
///
/// 排版按「当前句」为锚点向上/向下铺满整个可用区域：唱过的句子留在上方并
/// 保持金色，当前句最大且带扫光，还没唱到的句子向下变淡。行数不写死，由
/// 实际高度决定——手机上通常能看到 10 行以上，而不是固定 3 行。
///
/// 性能上有三处刻意设计：
/// 1. **只订阅不重建**：[render] 是一个 [ValueListenable]，扫光推进时 painter
///    直接跟着它重绘，widget 树一帧都不重建（连 LayoutBuilder 都不进）。
///    只有换句（锚点变）时才 setState 一次。
/// 2. **两层画布**：除当前句外的行是静态层，只在换句时重绘；当前句单独一层，
///    每帧重绘。之前整屏一个画布 + `RenderState` 没有 `==`，`shouldRepaint`
///    每帧都为真，等于每秒重画 14 行。
/// 3. **按行算边缘渐隐**：替换掉整屏 `ShaderMask`（一次全屏 saveLayer）。
class LyricsView extends StatefulWidget {
  final List<LyricLine> lines;

  /// 渲染状态的实时来源。painter 监听它重绘，避免每帧重建 widget 树。
  final ValueListenable<RenderState> render;

  /// 每次重新开始演唱自增。重唱时把锚点拉回第一句，
  /// 否则前奏期间会停在上一遍的最后一句上。
  final int runId;

  const LyricsView({
    super.key,
    required this.lines,
    required this.render,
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

  /// 排版结果缓存。slots 只依赖「行数 / 锚点 / 高度」，而这三者在一句之内
  /// 都不变，没必要每帧重算再排序。
  List<LyricSlot> _slots = const [];
  int _slotLineCount = -1;
  int _slotAnchor = -1;
  double _slotHeight = -1;

  final _StyleCache _styles = _StyleCache();
  final _TextCache _texts = _TextCache();

  @override
  void initState() {
    super.initState();
    widget.render.addListener(_onRender);
    _syncAnchor(widget.render.value);
  }

  @override
  void didUpdateWidget(covariant LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.render != widget.render) {
      oldWidget.render.removeListener(_onRender);
      widget.render.addListener(_onRender);
    }
    if (oldWidget.runId != widget.runId) {
      _anchor = 0;
      _sawCurrent = false;
      _resetSlots();
    }
    if (!identical(oldWidget.lines, widget.lines)) {
      // 换歌：文本与排版结果都失效。缓存键必须一起清，否则下一次
      // _slotsFor 会拿「行数/锚点/高度都没变」命中一个已被清空的列表，
      // 整首歌都不显示歌词。
      _texts.clear();
      _styles.clear();
      _resetSlots();
    }
    _syncAnchor(widget.render.value);
  }

  @override
  void dispose() {
    widget.render.removeListener(_onRender);
    super.dispose();
  }

  /// 扫光推进走这里：只有换句才需要重建（布局要动），帧内推进交给 painter
  /// 自己监听同一个 notifier 重绘，widget 树全程不动。
  void _onRender() {
    final index = widget.render.value.lineIndex;
    if (index == null) return;
    if (index == _anchor && _sawCurrent) return;
    setState(() {
      _anchor = index;
      _sawCurrent = true;
    });
  }

  void _syncAnchor(RenderState state) {
    final index = state.lineIndex;
    if (index == null) return;
    _anchor = index;
    _sawCurrent = true;
  }

  /// 丢掉排版缓存。缓存键也要一起失效，见 [didUpdateWidget]。
  void _resetSlots() {
    _slots = const [];
    _slotLineCount = -1;
    _slotAnchor = -1;
    _slotHeight = -1;
  }

  List<LyricSlot> _slotsFor(double height) {
    final count = widget.lines.length;
    if (_slotLineCount == count &&
        _slotAnchor == _anchor &&
        (_slotHeight - height).abs() < 0.5) {
      return _slots;
    }
    _slots = layoutLyricSlots(
      lineCount: count,
      anchor: _anchor,
      height: height,
    );
    _slotLineCount = count;
    _slotAnchor = _anchor;
    _slotHeight = height;
    return _slots;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.lines.isEmpty) {
      return CustomPaint(
        painter: _EmptyPainter(),
        size: Size.infinite,
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        final slots = _slotsFor(size.height);
        final maxWidth = size.width * _widthRatio;
        LyricSlot? current;
        final others = <LyricSlot>[];
        for (final slot in slots) {
          if (slot.distance == 0) {
            current = slot;
          } else {
            others.add(slot);
          }
        }

        return ClipRect(
          child: Stack(
            fit: StackFit.expand,
            // 显式给非方向性对齐：本层不需要 RTL 语义，也避免脱离
            // MaterialApp 单独测试时因为缺 Directionality 直接抛错。
            alignment: Alignment.topLeft,
            children: [
              // 静态层：上一句之前、下一句之后的所有行。
              RepaintBoundary(
                child: CustomPaint(
                  painter: _OtherLinesPainter(
                    lines: widget.lines,
                    slots: others,
                    styles: _styles,
                    texts: _texts,
                    sawCurrent: _sawCurrent,
                    maxWidth: maxWidth,
                  ),
                ),
              ),
              // 当前层：整句话 + 逐字扫光，每帧重画。
              //
              // 一定要把这一层**收缩到一行高**再做 RepaintBoundary。之前它
              // 铺满整个歌词区，虽然只画一个句子的绘制指令，但每帧仍要清空
              // 并重新光栅化整块 1080×2000 的离屏 surface——实测 raster
              // 从 2.4ms 反涨到 4.6ms，还不如不分层。收缩后单帧只碰
              // 1080×98，静态层那 13 行彻底不动。
              if (current != null)
                Positioned(
                  left: 0,
                  right: 0,
                  top: current.top - _currentLinePad,
                  height: _currentSlot + _currentLinePad * 2,
                  child: RepaintBoundary(
                    child: CustomPaint(
                      painter: _CurrentLinePainter(
                        line: widget.lines[current.index],
                        lineIndex: current.index,
                        slot: current,
                        topInset: _currentLinePad,
                        render: widget.render,
                        styles: _styles,
                        texts: _texts,
                        sawCurrent: _sawCurrent,
                        maxWidth: maxWidth,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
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

/// 上下边缘的渐隐带宽（占高度比例）。
const double _edgeFadeRatio = 0.08;

/// 当前层画布在行上下各留的余量。
///
/// 当前句带 14px 半径的金色光晕，字号 34 时行高 58，上下各留 20 才不会被
/// 裁掉；同时这点余量相对于整块歌词区可以忽略，不影响 RepaintBoundary
/// "只重光栅化一行"的收益。
const double _currentLinePad = 20;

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

/// 行中心落在边缘渐隐带里时按位置返回透明度系数。
///
/// 以前用整块 `ShaderMask` 做渐隐，等价于每帧一次全屏 saveLayer；改成按行
/// 算 alpha 后，这笔离屏合成完全省掉，边框处也不会出现渐变遮罩的色带。
double edgeFadeFor(double top, double slotHeight, double height) {
  if (height <= 0) return 1;
  final band = height * _edgeFadeRatio;
  if (band <= 0) return 1;
  final center = top + slotHeight / 2;
  if (center < band) return (center / band).clamp(0.0, 1.0);
  final bottomStart = height - band;
  if (center > bottomStart) {
    return ((height - center) / band).clamp(0.0, 1.0);
  }
  return 1;
}

/// 屏幕上的一行：画第几句、画在哪个 y、离当前句多远。
@immutable
class LyricSlot {
  final int index;
  final double top;
  final int distance;
  final double fontSize;

  /// 边缘渐隐系数，1 表示完全显示。
  final double fade;

  const LyricSlot({
    required this.index,
    required this.top,
    required this.distance,
    required this.fontSize,
    this.fade = 1.0,
  });

  @override
  String toString() =>
      'LyricSlot(index: $index, top: $top, distance: $distance)';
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
      fade: edgeFadeFor(top, slot, height),
    ));
    y = top;
  }
  slots.add(LyricSlot(
    index: center,
    top: anchorTop,
    distance: 0,
    fontSize: _currentFont,
    fade: edgeFadeFor(anchorTop, _currentSlot, height),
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
      fade: edgeFadeFor(below, _slotForDistance(d), height),
    ));
    below += _slotForDistance(d);
  }

  slots.sort((a, b) => a.top.compareTo(b.top));
  return slots;
}

/// 两帧的排版结果是否不同（决定静态层要不要重绘）。
///
/// 抽成独立函数是为了能被测试直接覆盖：静态层的收益全靠"一行没变就不重绘"，
/// 这个判断错了要么白屏要么白重绘，值得单测。
@visibleForTesting
bool lyricSlotsChanged(List<LyricSlot> a, List<LyricSlot> b) {
  if (a.length != b.length) return true;
  for (var i = 0; i < a.length; i++) {
    if (a[i].index != b[i].index ||
        a[i].top != b[i].top ||
        a[i].distance != b[i].distance ||
        a[i].fade != b[i].fade) {
      return true;
    }
  }
  return false;
}

/// 按距离缓存 [TextStyle]。
///
/// 距离只会取有限几个值（一屏十来行），而颜色、字重、投影都由距离唯一确定。
/// 以前每帧为每行新建一个 TextStyle + Color，纯属浪费。
class _StyleCache {
  final Map<int, TextStyle> _cache = <int, TextStyle>{};
  bool? _sawCurrent;

  void clear() {
    _cache.clear();
    _sawCurrent = null;
  }

  TextStyle of(int distance, bool sawCurrent) {
    if (_sawCurrent != sawCurrent) {
      _cache.clear();
      _sawCurrent = sawCurrent;
    }
    return _cache.putIfAbsent(distance, () => _build(distance, sawCurrent));
  }

  static TextStyle _build(int distance, bool sawCurrent) {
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
      // 唱过的都保持金色，只按距离轻微减弱；边缘渐隐已经负责"远去"的观感，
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
}

/// 一行非当前句的排版结果。
class _OtherPaint {
  final int distance;
  final TextPainter painter;

  const _OtherPaint(this.distance, this.painter);
}

/// 当前句的逐字排版结果（正常色 + 金色两套）。
class _WordPaints {
  final double fontSize;
  final List<TextPainter> normal;
  final List<TextPainter> gold;
  final double width;

  const _WordPaints({
    required this.fontSize,
    required this.normal,
    required this.gold,
    required this.width,
  });
}

/// 文本排版缓存，键是**行索引**而不是「文本+样式」拼出来的字符串。
///
/// 扫光要 60fps 重绘，每次重绘都会给当前行的每个字重新 `TextPainter.layout()`。
/// 一行十来个字、十几行同时画，等于每秒上千次 CJK 排版——实测这是演唱期间
/// UI 线程的主要开销。缓存键用行索引后，每帧只剩几次 map 查找，不再产生
/// 任何字符串。
class _TextCache {
  final Map<int, _OtherPaint> _others = <int, _OtherPaint>{};
  final Map<int, _WordPaints> _words = <int, _WordPaints>{};

  /// 上一次排版使用的行宽。旋转、分屏会让缩放字号变，整体失效。
  double _maxWidth = -1;

  void clear() {
    _others.clear();
    _words.clear();
    _maxWidth = -1;
  }

  void _syncWidth(double maxWidth) {
    if ((_maxWidth - maxWidth).abs() < 0.5) return;
    _others.clear();
    _words.clear();
    _maxWidth = maxWidth;
  }

  /// 非当前句：整行一次性排版。
  ///
  /// 缓存只按 (行索引, 距离) 命中；边缘渐隐不进样式，由绘制阶段用
  /// saveLayer 施加，否则淡入淡出会让同一行反复重排版。
  TextPainter other({
    required int index,
    required String text,
    required int distance,
    required TextStyle style,
    required double maxWidth,
  }) {
    _syncWidth(maxWidth);
    _syncWidth(maxWidth);
    final cached = _others[index];
    if (cached != null && cached.distance == distance) return cached.painter;
    final painter = _fit(text, style, maxWidth);
    _others[index] = _OtherPaint(distance, painter);
    return painter;
  }

  /// 当前句：逐字排版，附带金色版本。
  _WordPaints words({
    required int index,
    required LyricLine line,
    required TextStyle style,
    required TextStyle gold,
    required double maxWidth,
  }) {
    _syncWidth(maxWidth);
    _syncWidth(maxWidth);
    final cached = _words[index];
    if (cached != null) return cached;

    final words = line.words.isEmpty
        ? [LyricWord(startMs: line.startMs, endMs: line.endMs, text: line.text)]
        : line.words;

    var used = style;
    var total = 0.0;
    final probe = <TextPainter>[];
    for (final word in words) {
      final p = _layout(word.text, used);
      probe.add(p);
      total += p.width;
    }
    if (maxWidth > 0 && total > maxWidth) {
      used = style.copyWith(
        fontSize:
            (style.fontSize! * maxWidth / total).clamp(12.0, _currentFont),
      );
      total = 0;
      for (var i = 0; i < probe.length; i++) {
        final p = _layout(words[i].text, used);
        probe[i] = p;
        total += p.width;
      }
    }

    final goldStyle = used.copyWith(
      color: _highlight,
      shadows: [
        Shadow(color: _highlight.withValues(alpha: 0.35), blurRadius: 14),
      ],
    );
    final gilded = <TextPainter>[
      for (final word in words) _layout(word.text, goldStyle),
    ];

    final result = _WordPaints(
      fontSize: used.fontSize ?? _currentFont,
      normal: probe,
      gold: gilded,
      width: total,
    );
    _words[index] = result;
    return result;
  }

  static TextPainter _layout(String text, TextStyle style) => TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
      )..layout();

  /// 整行太长时按宽度等比缩字号，避免被裁掉。
  static TextPainter _fit(String text, TextStyle style, double maxWidth) {
    final painter = _layout(text, style);
    if (maxWidth <= 0 || painter.width <= maxWidth) return painter;
    final fontSize = style.fontSize! * maxWidth / painter.width;
    return _layout(
      text,
      style.copyWith(fontSize: fontSize.clamp(12.0, style.fontSize!)),
    );
  }
}

/// 静态层：除当前句外的所有行。
class _OtherLinesPainter extends CustomPainter {
  final List<LyricLine> lines;
  final List<LyricSlot> slots;
  final _StyleCache styles;
  final _TextCache texts;
  final bool sawCurrent;
  final double maxWidth;

  _OtherLinesPainter({
    required this.lines,
    required this.slots,
    required this.styles,
    required this.texts,
    required this.sawCurrent,
    required this.maxWidth,
  });

  @override
  void paint(Canvas canvas, Size size) {
    for (final slot in slots) {
      if (slot.index < 0 || slot.index >= lines.length) continue;
      final line = lines[slot.index];
      final style = styles.of(slot.distance, sawCurrent);
      final painter = texts.other(
        index: slot.index,
        text: line.text,
        distance: slot.distance,
        style: style,
        maxWidth: maxWidth,
      );
      _paintFaded(canvas, painter, size.width, slot);
    }
  }

  /// 边缘行按 fade 压低整体透明度。
  ///
  /// fade 只作用在最上面/最下面两三行，且这些行本来就压到 0.13~0.55 的
  /// alpha，用一次局部 saveLayer 换掉整屏渐变遮罩是划算的。
  void _paintFaded(
      Canvas canvas, TextPainter painter, double width, LyricSlot slot) {
    final dx = (width - painter.width) / 2;
    if (slot.fade >= 0.999) {
      painter.paint(canvas, Offset(dx, slot.top));
      return;
    }
    canvas.saveLayer(
      Rect.fromLTWH(0, slot.top, width, painter.height),
      Paint()..color = Color.fromRGBO(0, 0, 0, slot.fade.clamp(0.0, 1.0)),
    );
    painter.paint(canvas, Offset(dx, slot.top));
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _OtherLinesPainter old) =>
      old.sawCurrent != sawCurrent ||
      old.maxWidth != maxWidth ||
      lyricSlotsChanged(old.slots, slots);
}

/// 当前层：只画当前句，逐字扫光每帧更新。
class _CurrentLinePainter extends CustomPainter {
  final LyricLine line;
  final int lineIndex;
  final LyricSlot slot;

  /// 当前层画布是从 `slot.top - _currentLinePad` 开始的，行顶在局部坐标里的 y。
  final double topInset;

  /// 扫光的唯一数据源。作为 `repaint` 传给 CustomPainter 后，notifier 变化
  /// 只会让这一层重绘，不会冒泡成 widget 重建。
  final ValueListenable<RenderState> render;
  final _StyleCache styles;
  final _TextCache texts;
  final bool sawCurrent;
  final double maxWidth;

  _CurrentLinePainter({
    required this.line,
    required this.lineIndex,
    required this.slot,
    required this.topInset,
    required this.render,
    required this.styles,
    required this.texts,
    required this.sawCurrent,
    required this.maxWidth,
  }) : super(repaint: render);

  @override
  void paint(Canvas canvas, Size size) {
    final state = render.value;
    final style = styles.of(0, sawCurrent);
    final gold = style.copyWith(color: _highlight);
    final paints = texts.words(
      index: lineIndex,
      line: line,
      style: style,
      gold: gold,
      maxWidth: maxWidth,
    );

    var x = (size.width - paints.width) / 2;
    final y = topInset;
    final wordIndex = state.wordIndex;
    final fade = slot.fade.clamp(0.0, 1.0);
    final dim = fade < 0.999;
    if (dim) {
      canvas.saveLayer(
        Rect.fromLTWH(0, y, size.width, paints.fontSize * 1.6),
        Paint()..color = Color.fromRGBO(0, 0, 0, fade),
      );
    }

    for (var i = 0; i < paints.normal.length; i++) {
      final painter = paints.normal[i];
      painter.paint(canvas, Offset(x, y));

      // 本行已经唱过的字也保持金色——不能只有正在扫的那个字亮。
      final isSung = sawCurrent && wordIndex != null && i < wordIndex;
      final isActive = sawCurrent && wordIndex != null && i == wordIndex;
      if (isSung) {
        paints.gold[i].paint(canvas, Offset(x, y));
      } else if (isActive && state.wordProgress > 0) {
        canvas.save();
        canvas.clipRect(
            Rect.fromLTWH(x, y, painter.width * state.wordProgress, painter.height));
        paints.gold[i].paint(canvas, Offset(x, y));
        canvas.restore();
      }
      x += painter.width;
    }

    if (dim) canvas.restore();
  }

  /// 逐字进度不在这里判：它由 `repaint` 通知驱动，每帧自然重绘。
  /// 这里只关心「换成另一句 / 位置挪了 / 颜色语义变了」。
  @override
  bool shouldRepaint(covariant _CurrentLinePainter old) =>
      old.lineIndex != lineIndex ||
      old.slot.fade != slot.fade ||
      old.topInset != topInset ||
      old.sawCurrent != sawCurrent ||
      old.maxWidth != maxWidth;
}

/// 无歌词时的占位。
class _EmptyPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final painter = TextPainter(
      text: const TextSpan(
        text: '暂无歌词',
        style: TextStyle(color: Colors.white24, fontSize: 22),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    painter.paint(
      canvas,
      Offset((size.width - painter.width) / 2,
          (size.height - painter.height) / 2),
    );
  }

  @override
  bool shouldRepaint(covariant _EmptyPainter oldDelegate) => false;
}
