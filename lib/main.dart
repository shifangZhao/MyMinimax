import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'app/app.dart';
import 'core/i18n/i18n_provider.dart';
import 'features/memory/data/foreground_service.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 全局错误处理：防止未捕获异常导致白屏崩溃
  FlutterError.onError = (FlutterErrorDetails details) {
    FlutterError.presentError(details);
    if (!kDebugMode) {
      debugPrint('[FlutterError] ${details.exception}');
    }
  };

  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    debugPrint('[PlatformDispatcher] $error\n$stack');
    return true;
  };

  // 预加载 i18n 翻译文件
  final i18n = await I18nService.load();

  // 初始化前台保活服务
  ForegroundService.init();

  // 全局溢出兜底：生产环境不红屏，显示灰色占位
  ErrorWidget.builder = (FlutterErrorDetails details) {
    debugPrint('[OverflowFallback] ${details.exception}');
    return Container(
      color: const Color(0x1A000000),
      child: const Center(
        child: Icon(Icons.broken_image_outlined, size: 20, color: Color(0x40000000)),
      ),
    );
  };

  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
  ));

  // 帧耗时观测（仅 --dart-define=FRAME_LOG=true 时生效）
  if (const bool.fromEnvironment('FRAME_LOG')) {
    final buffer = <FrameTiming>[];
    SchedulerBinding.instance.addTimingsCallback((timings) {
      buffer.addAll(timings);
      if (buffer.length < 150) return;
      var build = 0.0, raster = 0.0, total = 0.0, worst = 0.0;
      for (final t in buffer) {
        build += t.buildDuration.inMicroseconds;
        raster += t.rasterDuration.inMicroseconds;
        final tot = t.totalSpan.inMicroseconds.toDouble();
        total += tot;
        if (tot > worst) worst = tot;
      }
      final n = buffer.length;
      debugPrint('[FRAME] n=$n build=${(build / n / 1000).toStringAsFixed(1)}ms '
          'raster=${(raster / n / 1000).toStringAsFixed(1)}ms '
          'total=${(total / n / 1000).toStringAsFixed(1)}ms '
          'max=${(worst / 1000).toStringAsFixed(1)}ms');
      buffer.clear();
    });
  }

  runApp(
    ProviderScope(
      overrides: [
        i18nProvider.overrideWith((ref) => I18nNotifier.withService(i18n)),
      ],
      child: const AgentApp(),
    ),
  );

  // 延迟启动前台服务，避免阻塞 UI 初始化
  WidgetsBinding.instance.addPostFrameCallback((_) {
    ForegroundService.start();
  });
}
