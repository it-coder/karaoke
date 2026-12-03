import 'package:flutter/material.dart';

import 'package:karaoke_mobile/features/library/library_page.dart';

import 'package:karaoke_mobile/core/frb_generated.dart';
import 'package:karaoke_mobile/services/perf_probe.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  PerfProbe.install();
  await KaraokeCore.init();
  runApp(const KaraokeApp());
}

class KaraokeApp extends StatelessWidget {
  const KaraokeApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Karaoke',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF1D9E75)),
        useMaterial3: true,
      ),
      home: const LibraryPage(),
    );
  }
}
