import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;

void main() => runApp(const PhoneStreamerApp());

/// 传给 Isolate 的帧数据（必须可序列化，所以只传原始字节）
class _FramePayload {
  final int width;
  final int height;
  final Uint8List yBytes;
  final Uint8List uBytes;
  final Uint8List vBytes;
  final int uvRowStride;
  final int uvPixelStride;

  _FramePayload({
    required this.width,
    required this.height,
    required this.yBytes,
    required this.uBytes,
    required this.vBytes,
    required this.uvRowStride,
    required this.uvPixelStride,
  });
}

/// 在后台 Isolate 中执行：YUV420 → RGB → 缩小 → JPEG
/// （纯 Dart 转换较慢，所以先缩到 320 宽再编码，保证流畅）
Uint8List? _encodeFrameIsolate(_FramePayload p) {
  final w = p.width;
  final h = p.height;

  // 目标缩小尺寸（宽缩到320，等比）
  final scale = w > 320 ? 320 / w : 1.0;
  final outW = (w * scale).round();
  final outH = (h * scale).round();

  final image = img.Image(width: outW, height: outH);

  for (int oy = 0; oy < outH; oy++) {
    final sy = (oy / scale).round().clamp(0, h - 1);
    for (int ox = 0; ox < outW; ox++) {
      final sx = (ox / scale).round().clamp(0, w - 1);

      // YUV 4:2:0 采样
      final yIdx = sy * w + sx;
      final uvIdx = p.uvPixelStride * (sx ~/ 2) + p.uvRowStride * (sy ~/ 2);

      final y = p.yBytes[yIdx];
      final u = p.uBytes[uvIdx];
      final v = p.vBytes[uvIdx];

      // YUV → RGB 标准转换
      int r = (y + v * 1436 / 1024 - 179).round();
      int g = (y - u * 46549 / 131072 + 44 - v * 93604 / 131072 + 91).round();
      int b = (y + u * 1814 / 1024 - 227).round();

      image.setPixelRgb(
        ox,
        oy,
        r.clamp(0, 255),
        g.clamp(0, 255),
        b.clamp(0, 255),
      );
    }
  }

  return Uint8List.fromList(img.encodeJpg(image, quality: 60));
}

class PhoneStreamerApp extends StatelessWidget {
  const PhoneStreamerApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(home: const StreamerPage());
  }
}

class StreamerPage extends StatefulWidget {
  const StreamerPage({super.key});
  @override
  State<StreamerPage> createState() => _StreamerPageState();
}

class _StreamerPageState extends State<StreamerPage> {
  CameraController? _controller;
  Socket? _socket;
  final TextEditingController _ipInput = TextEditingController();
  bool _streaming = false;
  bool _encoding = false; // 防止帧堆积
  String _status = '初始化摄像头...';
  int _sentFrames = 0;

  @override
  void initState() {
    super.initState();
    _initCamera();
  }

  Future<void> _initCamera() async {
    final cameras = await availableCameras();
    if (cameras.isEmpty) {
      setState(() => _status = '未找到摄像头');
      return;
    }
    // 用后置摄像头 + 低分辨率（帧数据小，传输快）
    final back = cameras.firstWhere(
      (c) => c.lensDirection == CameraLensDirection.back,
      orElse: () => cameras.first,
    );
    _controller = CameraController(
      back,
      ResolutionPreset.low, // 约 240p/360p，够用且流畅
      enableAudio: false,
    );
    await _controller!.initialize();
    if (mounted) setState(() => _status = '摄像头就绪，输入PC的IP开始推流');
  }

  Future<void> _startStreaming() async {
    final ip = _ipInput.text.trim();
    if (ip.isEmpty) {
      setState(() => _status = '请先输入PC的IP地址');
      return;
    }
    try {
      setState(() => _status = '连接 $ip:9000 ...');
      _socket = await Socket.connect(
        ip,
        9000,
        timeout: const Duration(seconds: 5),
      );
      setState(() {
        _streaming = true;
        _status = '推流中...';
      });

      _socket!.done.then((_) {
        if (mounted) {
          setState(() {
            _streaming = false;
            _status = '连接已断开';
          });
        }
      });

      // 启动帧流
      _sentFrames = 0;
      _controller!.startImageStream(_onFrame);
    } catch (e) {
      setState(() => _status = '连接失败: $e');
    }
  }

  /// 每来一帧回调（30fps），用 _encoding 标志节流：
  /// 上一帧没编码完就丢弃当前帧，实际发送约 3~8 fps
  Future<void> _onFrame(CameraImage image) async {
    if (!_streaming || _encoding) return;
    _encoding = true;

    try {
      // Android 的 YUV420_888 格式：planes[0]=Y, [1]=V, [2]=U（注意V/U顺序）
      final payload = _FramePayload(
        width: image.width,
        height: image.height,
        yBytes: Uint8List.fromList(image.planes[0].bytes),
        uBytes: Uint8List.fromList(image.planes[2].bytes),
        vBytes: Uint8List.fromList(image.planes[1].bytes),
        uvRowStride: image.planes[2].bytesPerRow,
        uvPixelStride: image.planes[2].bytesPerPixel ?? 1,
      );

      final jpeg = await compute(_encodeFrameIsolate, payload);
      if (jpeg == null || !_streaming) return;

      // 发送协议: [4字节大端长度][JPEG数据]
      final len = jpeg.length;
      _socket!.add([
        (len >> 24) & 0xFF,
        (len >> 16) & 0xFF,
        (len >> 8) & 0xFF,
        len & 0xFF,
      ]);
      _socket!.add(jpeg);
      _sentFrames++;

      if (mounted) {
        setState(() => _status = '推流中... 已发送 $_sentFrames 帧');
      }
    } catch (e) {
      debugPrint('帧处理错误: $e');
    } finally {
      _encoding = false;
    }
  }

  Future<void> _stopStreaming() async {
    if (_controller?.value.isStreamingImages ?? false) {
      await _controller!.stopImageStream();
    }
    await _socket?.close();
    _socket = null;
    setState(() {
      _streaming = false;
      _status = '已停止推流';
    });
  }

  @override
  void dispose() {
    _stopStreaming();
    _controller?.dispose();
    _ipInput.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('手机推流端')),
      body: Column(
        children: [
          // 摄像头预览
          Expanded(
            child: (_controller?.value.isInitialized ?? false)
                ? AspectRatio(
                    aspectRatio: _controller!.value.aspectRatio,
                    child: CameraPreview(_controller!),
                  )
                : const Center(child: CircularProgressIndicator()),
          ),
          // 控制区
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                TextField(
                  controller: _ipInput,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'PC 的局域网 IP（如 192.168.1.100）',
                    border: OutlineInputBorder(),
                  ),
                  enabled: !_streaming,
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    onPressed: (_controller?.value.isInitialized ?? false)
                        ? (_streaming ? _stopStreaming : _startStreaming)
                        : null,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: _streaming ? Colors.red : Colors.green,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                    child: Text(_streaming ? '停止推流' : '开始推流'),
                  ),
                ),
                const SizedBox(height: 8),
                Text(_status, style: const TextStyle(fontSize: 14)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
