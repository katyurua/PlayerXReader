import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// 基于系统 Chromium WebView 的条漫竖向浏览组件：
/// 直接加载本地 `SmbStreamProxy` 提供的静态 HTML 与 `/comic_page` 图片流，
/// 复用浏览器原生的并发拉取、后台 C++ 解码、GPU 分块合成、滚动锚定与双指缩放能力。
class WebComicStripView extends StatefulWidget {
  final String url;
  final ValueChanged<int> onPageChanged;
  final ValueChanged<double> onTapVerticalFraction;

  const WebComicStripView({
    super.key,
    required this.url,
    required this.onPageChanged,
    required this.onTapVerticalFraction,
  });

  @override
  State<WebComicStripView> createState() => WebComicStripViewState();
}

class WebComicStripViewState extends State<WebComicStripView> {
  late final WebViewController _controller;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..enableZoom(true)
      ..addJavaScriptChannel(
        'PxrComic',
        onMessageReceived: (msg) {
          try {
            final data = jsonDecode(msg.message) as Map<String, dynamic>;
            final type = data['type'] as String?;
            if (type == 'page') {
              final page = (data['page'] as num?)?.toInt();
              if (page != null) widget.onPageChanged(page);
            } else if (type == 'tap') {
              final ny = (data['ny'] as num?)?.toDouble() ?? 0.5;
              widget.onTapVerticalFraction(ny);
            }
          } catch (e) {
            debugPrint('[WEB_COMIC_STRIP_VIEW] 捕获异常(L50): $e');
          }
        },
      )
      ..loadRequest(Uri.parse(widget.url));
  }

  @override
  void didUpdateWidget(covariant WebComicStripView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _controller.loadRequest(Uri.parse(widget.url));
    }
  }

  Future<void> scrollToPage(int index) async {
    await _controller.runJavaScript('window.scrollToPage($index);');
  }

  final Set<Factory<OneSequenceGestureRecognizer>> _gestureRecognizers = {
    Factory<EagerGestureRecognizer>(() => EagerGestureRecognizer()),
  };

  @override
  Widget build(BuildContext context) {
    return WebViewWidget(
      controller: _controller,
      gestureRecognizers: _gestureRecognizers,
    );
  }
}
