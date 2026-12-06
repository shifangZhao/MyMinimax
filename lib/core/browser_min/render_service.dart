import 'dart:async';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// 无头渲染引擎 —— 浏览器能力的最小化形态。
///
/// 只做一件事：给一个 URL，返回渲染后的 HTML / 纯文本。
/// 没有 UI、没有标签页、没有 CDP、没有交互能力；Agent 拿不到点击/填表/截图。
///
/// 生命周期：
/// - 单实例、串行队列（同一时刻只渲染一个页面）
/// - 渲染完空闲 [idleDispose] 后自动销毁，释放 WebView 内存
/// - 渲染超时或主框架报错时立即销毁，下次重建，避免半死状态
class BrowserRenderService {
  BrowserRenderService._();

  static final BrowserRenderService instance = BrowserRenderService._();

  /// HTML 上限 2MB，避免超大页面把上下文撑爆。
  static const int _maxHtmlChars = 2 * 1024 * 1024;

  /// 纯文本上限 200KB，实际取用前还会再按工具需要截断。
  static const int _maxTextChars = 200 * 1024;

  static const Duration _idleDispose = Duration(seconds: 60);
  static const String _mobileUA =
      'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/120.0.0.0 Mobile Safari/537.36';

  Future<void> _tail = Future<void>.value();
  HeadlessInAppWebView? _engine;
  InAppWebViewController? _controller;
  Completer<void>? _created;
  Completer<void>? _loaded;
  String? _mainFrameError;
  Timer? _idleTimer;
  bool _busy = false;

  /// 只有我们自己发起导航后才认 load 回调，避免 about:blank 的首个 load 提前唤醒。
  bool _navigating = false;

  /// 队列入口。所有调用串行执行，异常转成 [RenderResult.ok] == false。
  Future<RenderResult> render(
    String url, {
    Duration timeout = const Duration(seconds: 15),
    Duration settle = const Duration(milliseconds: 600),
  }) {
    final completer = Completer<RenderResult>();
    _tail = _tail.then((_) async {
      try {
        completer.complete(await _renderOnce(url, timeout, settle));
      } catch (e) {
        completer.complete(RenderResult(ok: false, error: e.toString()));
      }
    });
    return completer.future;
  }

  Future<RenderResult> _renderOnce(
    String url,
    Duration timeout,
    Duration settle,
  ) async {
    _idleTimer?.cancel();
    _busy = true;
    try {
      final controller = await _ensureEngine()
          .timeout(const Duration(seconds: 8), onTimeout: () => throw 'WebView 启动超时');

      _loaded = Completer<void>();
      _mainFrameError = null;

      _navigating = true;
      await controller.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
      await _loaded!.future.timeout(timeout);

      final mainError = _mainFrameError;
      if (mainError != null) {
        await _teardown();
        return RenderResult(ok: false, error: mainError);
      }

      // 等 SPA 把首屏渲染完：readyState 只说明文档加载完，正文可能还在异步填充
      await _waitReady(controller, const Duration(seconds: 3));
      await _waitContentStable(controller);
      if (settle > Duration.zero) {
        await Future<void>.delayed(settle);
      }

      final html = await _evalString(
        controller,
        'document.documentElement ? document.documentElement.outerHTML : ""',
      );
      final text = await _evalString(
        controller,
        'document.body ? document.body.innerText : ""',
      );
      final finalUrl = (await controller.getUrl())?.toString() ?? url;

      return RenderResult(
        ok: true,
        html: _cap(html, _maxHtmlChars),
        text: _cap(text, _maxTextChars),
        finalUrl: finalUrl,
      );
    } catch (e) {
      // 超时 / 崩溃：丢弃实例，下次重建
      await _teardown();
      return RenderResult(ok: false, error: e.toString());
    } finally {
      _busy = false;
      _navigating = false;
      _scheduleIdleDispose();
    }
  }

  Future<InAppWebViewController> _ensureEngine() async {
    final existing = _controller;
    if (existing != null) return existing;

    _created = Completer<void>();
    final engine = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri('about:blank')),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        domStorageEnabled: true,
        databaseEnabled: true,
        cacheEnabled: true,
        useShouldOverrideUrlLoading: true,
        supportMultipleWindows: false,
        // Agent 只读网页，不需要本地文件与混合内容权限
        allowFileAccess: false,
        allowContentAccess: false,
        mixedContentMode: MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
        mediaPlaybackRequiresUserGesture: true,
        userAgent: _mobileUA,
      ),
      onWebViewCreated: (controller) {
        _controller = controller;
        final c = _created;
        if (c != null && !c.isCompleted) c.complete();
      },
      shouldOverrideUrlLoading: (controller, action) async {
        final scheme = action.request.url?.scheme ?? '';
        return (scheme == 'http' || scheme == 'https')
            ? NavigationActionPolicy.ALLOW
            : NavigationActionPolicy.CANCEL;
      },
      onCreateWindow: (controller, action) async => false,
      onLoadStop: (controller, url) {
        if (!_navigating) return;
        final c = _loaded;
        if (c != null && !c.isCompleted) c.complete();
      },
      onReceivedError: (controller, request, error) {
        if (request.isForMainFrame == true && _navigating) {
          _mainFrameError = error.description;
          final c = _loaded;
          if (c != null && !c.isCompleted) c.complete();
        }
      },
      onReceivedHttpError: (controller, request, response) {
        final code = response.statusCode ?? 0;
        if (request.isForMainFrame == true && code >= 400 && _navigating) {
          _mainFrameError = 'HTTP $code';
          final c = _loaded;
          if (c != null && !c.isCompleted) c.complete();
        }
      },
    );

    _engine = engine;
    await engine.run();
    await _created!.future.timeout(const Duration(seconds: 8));
    final controller = _controller;
    if (controller == null) throw 'WebView 未就绪';
    return controller;
  }

  /// 正文长度连续两次采样不变才认为渲染结束，最多等 2.5s。
  Future<void> _waitContentStable(InAppWebViewController controller) async {
    final deadline = DateTime.now().add(const Duration(milliseconds: 2500));
    var stable = 0;
    var last = -1;
    while (DateTime.now().isBefore(deadline)) {
      final raw = await _evalString(
          controller, 'document.body ? document.body.innerText.length : 0');
      final len = int.tryParse(raw) ?? 0;
      if (len > 0 && len == last) {
        stable++;
        if (stable >= 2) return;
      } else {
        stable = 0;
      }
      last = len;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  Future<void> _waitReady(
    InAppWebViewController controller,
    Duration limit,
  ) async {
    final deadline = DateTime.now().add(limit);
    while (DateTime.now().isBefore(deadline)) {
      final state = await _evalString(controller, 'document.readyState');
      if (state == 'complete') return;
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
  }

  Future<String> _evalString(
    InAppWebViewController controller,
    String source,
  ) async {
    try {
      final value = await controller.evaluateJavascript(source: source);
      return (value ?? '').toString();
    } catch (_) {
      return '';
    }
  }

  void _scheduleIdleDispose() {
    _idleTimer?.cancel();
    _idleTimer = Timer(_idleDispose, () {
      if (_busy) {
        _scheduleIdleDispose();
        return;
      }
      _teardown();
    });
  }

  Future<void> _teardown() async {
    _idleTimer?.cancel();
    _idleTimer = null;
    final engine = _engine;
    _engine = null;
    _controller = null;
    _created = null;
    _loaded = null;
    _mainFrameError = null;
    if (engine != null) {
      try {
        await engine.dispose();
      } catch (_) {}
    }
  }

  /// 应用退出/内存紧张时可主动释放。
  Future<void> dispose() => _teardown();

  static String _cap(String value, int max) =>
      value.length <= max ? value : value.substring(0, max);
}

class RenderResult {
  const RenderResult({
    required this.ok,
    this.html = '',
    this.text = '',
    this.finalUrl = '',
    this.error,
  });

  final bool ok;
  final String html;
  final String text;
  final String finalUrl;
  final String? error;
}
