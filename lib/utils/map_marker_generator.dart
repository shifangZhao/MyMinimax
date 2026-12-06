import 'dart:typed_data';
import 'package:flutter/services.dart' show rootBundle;

/// 加载用户定位图标 PNG 并返回字节。
///
/// 图标原图尖头朝上，**朝向不在 Flutter 侧烘焙**：原生端每秒数十次按传感器/GPS
/// 更新 `marker.rotateAngle`，这边每帧重画一张位图既浪费也来不及。
Future<Uint8List> generateUserLocationIcon() async {
  final rawBytes = await rootBundle.load('assets/images/user_location_marker.png');
  return rawBytes.buffer.asUint8List();
}
