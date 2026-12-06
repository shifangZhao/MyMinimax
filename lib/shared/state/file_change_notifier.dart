import 'package:flutter/foundation.dart';

/// 文件系统变更版本号：任何写文件/删文件后自增，UI 靠它刷新。
///
/// 原定义在浏览器模块的 `browser_state.dart` 里，浏览器模块移除后挪到这里，
/// 保持与具体功能解耦。
final fileChangeNotifier = ValueNotifier<int>(0);
