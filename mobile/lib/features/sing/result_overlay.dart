import 'package:flutter/material.dart';

/// 结果页要展示的内容，全部由演唱页算好再传进来。
///
/// 三种收尾的文案以前散在 `sing_page` 里，抽出来是为了能单独测：
/// 没开麦、开了麦但一句都没唱完、正常出分。
@immutable
class ResultSummary {
  /// 大号主文案：分数，或「未计分 / 未评分」。
  final String scoreText;

  /// 主文案下方的一句说明。
  final String subtitle;

  /// 主文案是否为真实分数（决定字号与是否显示「已唱 N 句」）。
  final bool isNumber;

  final int sungCount;
  final int average;

  const ResultSummary({
    required this.scoreText,
    required this.subtitle,
    required this.isNumber,
    required this.sungCount,
    required this.average,
  });

  factory ResultSummary.from({
    required bool scored,
    required int sungCount,
    required int average,
  }) {
    if (!scored) {
      return const ResultSummary(
        scoreText: '未计分',
        subtitle: '没有采到麦克风数据，本次只跟唱不计分',
        isNumber: false,
        sungCount: 0,
        average: 0,
      );
    }
    if (sungCount == 0) {
      return const ResultSummary(
        scoreText: '未评分',
        subtitle: '还没唱完一句，没有可评分的内容',
        isNumber: false,
        sungCount: 0,
        average: 0,
      );
    }
    return ResultSummary(
      scoreText: '$average',
      subtitle: commentFor(average),
      isNumber: true,
      sungCount: sungCount,
      average: average,
    );
  }

  /// 按分数给一句评价。
  static String commentFor(int score) {
    if (score >= 90) return '稳得像是原唱本人';
    if (score >= 75) return '唱得不错，尾音再稳一点';
    if (score >= 60) return '基本跟上了，多练两遍';
    return '先把调找回来，再来一次';
  }
}

/// 演唱结束后的整页结果层。
///
/// 它必须铺满整个页面，而不是只铺在歌词区里：早先的版本把结果页塞进歌词区，
/// 底部「伴唱 / 结束」还露在外面，用户能点到已经失效的开关，看着也像没唱完。
/// 这里用 [GestureDetector] + `HitTestBehavior.opaque` 把下层的点击一并吃掉。
class ResultOverlay extends StatelessWidget {
  final String title;
  final ResultSummary summary;
  final bool hasRecording;
  final VoidCallback onReview;
  final VoidCallback onRestart;
  final VoidCallback onExit;

  /// 保存作品（P2）。为空表示这次没有可保存的音频，按钮不出现。
  final VoidCallback? onSave;

  /// 正在复制文件。
  final bool saving;

  /// 已经保存过。再点一次只会产生重复作品，所以直接禁用。
  final bool saved;

  /// 非空表示暂时不能保存，按钮禁用并显示这句话。
  ///
  /// 目前只有一种情况：混音还在生成。此时保存只能拿到现场版（WAV，5.3MB/分钟），
  /// 而用户点「保存作品」期待的是成品，所以宁可让他等十几秒。
  final String? saveBlockedHint;

  const ResultOverlay({
    super.key,
    required this.title,
    required this.summary,
    required this.hasRecording,
    required this.onReview,
    required this.onRestart,
    required this.onExit,
    this.onSave,
    this.saving = false,
    this.saved = false,
    this.saveBlockedHint,
  });

  @override
  Widget build(BuildContext context) {
    final summary = this.summary;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {},
      child: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color(0xFF1B2133),
              Color(0xFF10131D),
              Color(0xFF0A0C12),
            ],
            stops: [0.0, 0.55, 1.0],
          ),
        ),
        child: SafeArea(
          child: Center(
            // 矮屏 + 大字号会溢出，给一层滚动兜底。
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // 表头被盖住了，把歌名带上来，否则看不出这是哪首的结果。
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: Colors.white70,
                      height: 1.2,
                    ),
                  ),
                  const SizedBox(height: 26),
                  const Text('本次得分',
                      style: TextStyle(color: Colors.white54, fontSize: 13)),
                  const SizedBox(height: 6),
                  Text(
                    summary.scoreText,
                    style: TextStyle(
                      fontSize: summary.isNumber ? 68 : 26,
                      fontWeight: FontWeight.w700,
                      color: const Color(0xFFFFD54F),
                      height: 1.15,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    summary.subtitle,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                  if (summary.isNumber) ...[
                    const SizedBox(height: 6),
                    Text(
                      '已唱 ${summary.sungCount} 句 · 平均 ${summary.average} 分',
                      style:
                          const TextStyle(color: Colors.white38, fontSize: 12),
                    ),
                  ],
                  const SizedBox(height: 28),
                  Wrap(
                    alignment: WrapAlignment.center,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 12,
                    runSpacing: 8,
                    children: [
                      // 只有真的录到了文件才给回放入口，否则点了没反应更困惑。
                      if (hasRecording)
                        FilledButton.icon(
                          onPressed: onReview,
                          style: FilledButton.styleFrom(
                            backgroundColor: const Color(0xFFFFD54F),
                            foregroundColor: const Color(0xFF161B29),
                          ),
                          icon: const Icon(Icons.headphones, size: 18),
                          label: const Text('回放录音'),
                        ),
                      if (hasRecording && onSave != null) _saveButton(),
                      OutlinedButton.icon(
                        onPressed: onRestart,
                        icon: const Icon(Icons.replay, size: 18),
                        label: const Text('重唱'),
                      ),
                      TextButton(
                        onPressed: onExit,
                        child: const Text('返回曲库',
                            style: TextStyle(
                                color: Colors.white54, fontSize: 13)),
                      ),
                    ],
                  ),
                  if (saveBlockedHint != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      saveBlockedHint!,
                      textAlign: TextAlign.center,
                      style:
                          const TextStyle(color: Colors.white38, fontSize: 11),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 保存作品按钮的三种状态：可保存 / 保存中 / 已保存。
  ///
  /// 已保存后禁用而不是变成"再存一份"：一次演唱对应一份作品，重复点只会让
  /// 「我的作品」里堆出几条一模一样的东西。
  Widget _saveButton() {
    final blocked = saveBlockedHint != null;
    final enabled = !blocked && !saving && !saved;
    final String label;
    if (saved) {
      label = '已保存';
    } else if (saving) {
      label = '保存中…';
    } else {
      label = '保存作品';
    }
    return OutlinedButton.icon(
      onPressed: enabled ? onSave : null,
      style: OutlinedButton.styleFrom(
        foregroundColor: const Color(0xFFFFD54F),
        disabledForegroundColor: saved ? const Color(0xFFFFD54F) : Colors.white38,
        side: BorderSide(
          color: saved
              ? const Color(0x66FFD54F)
              : (blocked ? Colors.white24 : const Color(0x66FFD54F)),
        ),
      ),
      icon: saving
          ? const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                strokeWidth: 1.6,
                valueColor: AlwaysStoppedAnimation<Color>(Colors.white38),
              ),
            )
          : Icon(saved ? Icons.check_circle : Icons.bookmark_add_outlined,
              size: 18),
      label: Text(label),
    );
  }
}
