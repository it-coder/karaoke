import 'package:flutter/material.dart';

import 'package:karaoke_mobile/core/models.dart';

class ScorePanel extends StatelessWidget {
  final List<PhraseScore> scores;
  final int positionMs;

  const ScorePanel({super.key, required this.scores, required this.positionMs});

  @override
  Widget build(BuildContext context) {
    final finished = scores.where((s) => s.endMs <= positionMs).toList();
    final current = scores
        .where((s) => positionMs >= s.startMs && positionMs < s.endMs)
        .toList();
    final average = finished.isEmpty
        ? 0.0
        : finished.map((s) => s.total).reduce((a, b) => a + b) /
            finished.length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('总分 ${(average * 100).round()}',
            style: const TextStyle(color: Colors.white, fontSize: 18)),
        const SizedBox(height: 4),
        Text(
          current.isEmpty
              ? '等待下一句'
              : '本句 ${(current.first.total * 100).round()} 分',
          style: const TextStyle(color: Colors.white54, fontSize: 13),
        ),
      ],
    );
  }
}
