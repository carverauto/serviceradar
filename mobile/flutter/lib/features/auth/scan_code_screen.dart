import 'dart:async';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:zxing_lib/common.dart';
import 'package:zxing_lib/multi.dart';
import 'package:zxing_lib/zxing.dart'
    show BinaryBitmap, PlanarYUVLuminanceSource, ReaderException;

import '../../app/providers.dart';
import '../../core/network/serviceradar_api.dart';

/// Keep the camera, frames and untrusted text inside this route. The only
/// successful result is an installation address for review in Connect.
typedef ScanResult = ({Uri? address, String? notice});
typedef _Luma = ({Uint8List bytes, int stride, int width, int height});

enum _CameraIssue {
  denied,
  restricted,
  unavailable;

  String guidance(TargetPlatform platform, List<Locale> preferences) {
    // These directions refer to the phone's Settings app. MaterialApp currently
    // resolves to English even when the device uses another language.
    final locale = basicLocaleListResolution(preferences, const [
      Locale('en'),
      Locale('es'),
    ]);
    final ios = platform == TargetPlatform.iOS;
    if (locale.languageCode == 'es') {
      final path = ios
          ? 'Ajustes > Apps > ServiceRadar > Cámara'
          : 'Ajustes > Aplicaciones > ServiceRadar > Permisos > Cámara';
      return switch (this) {
        denied =>
          'El acceso a la cámara está desactivado. Escribe la dirección del servidor manualmente o activa el acceso en $path.',
        restricted => 'El acceso a la cámara está restringido. Escribe la dirección del servidor manualmente.',
        unavailable =>
          'La cámara no está disponible. Escribe la dirección del servidor manualmente o revisa los permisos en $path.',
      };
    }
    final path = ios
        ? 'Settings > Apps > ServiceRadar > Camera'
        : 'Settings > Apps > ServiceRadar > Permissions > Camera';
    return switch (this) {
      denied =>
        'Camera access is off. Enter the server address manually or allow access in $path.',
      restricted =>
        'Camera access is restricted. Enter the server address manually.',
      unavailable =>
        'The camera is unavailable. Enter the server address manually or check access in $path.',
    };
  }
}

List<String> _readCodes(_Luma frame) {
  final source = PlanarYUVLuminanceSource(
    frame.bytes,
    frame.stride,
    frame.height,
    width: frame.width,
  );
  try {
    final codes = QRCodeMultiReader().decodeMultiple(
      BinaryBitmap(HybridBinarizer(source)),
    );
    return [for (final code in codes) code.text];
  } on ReaderException {
    return const [];
  }
}

class ScanCodeScreen extends ConsumerStatefulWidget {
  const ScanCodeScreen({super.key});

  @override
  ConsumerState<ScanCodeScreen> createState() => _ScanCodeScreenState();
}

class _ScanCodeScreenState extends ConsumerState<ScanCodeScreen>
    with WidgetsBindingObserver {
  CameraController? _camera;
  bool _closed = false;
  bool _reading = false;
  final _interval = Stopwatch();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_open());
  }

  Future<void> _open() async {
    try {
      final cameras = await availableCameras();
      if (_closed) return;
      if (cameras.isEmpty) return _unavailable();
      final camera = _camera = CameraController(
        cameras.firstWhere(
          (c) => c.lensDirection == CameraLensDirection.back,
          orElse: () => cameras.first,
        ),
        ResolutionPreset.medium,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.yuv420,
      );
      await camera.initialize();
      if (_closed) return;
      camera.addListener(_onCameraChanged);
      await camera.startImageStream(_frame);
      if (!_closed) setState(() {});
    } on CameraException catch (e) {
      _unavailable(switch (e.code) {
        'CameraAccessDenied' ||
        'CameraAccessDeniedWithoutPrompt' => _CameraIssue.denied,
        'CameraAccessRestricted' => _CameraIssue.restricted,
        _ => _CameraIssue.unavailable,
      });
    } on Object {
      _unavailable();
    }
  }

  void _onCameraChanged() {
    if (_camera?.value.hasError ?? false) _unavailable();
  }

  void _unavailable([_CameraIssue issue = _CameraIssue.unavailable]) {
    if (_closed || !mounted) return;
    final notice = issue.guidance(
      Theme.of(context).platform,
      WidgetsBinding.instance.platformDispatcher.locales,
    );
    _finish((address: null, notice: notice));
  }

  void _frame(CameraImage image) {
    if (_closed ||
        _reading ||
        (_interval.isRunning && _interval.elapsedMilliseconds < 250)) {
      return;
    }
    _interval
      ..reset()
      ..start();
    // Both platforms provide YUV420. Decode only the luminance plane, honoring
    // per-row padding. Never queue another frame while decoding.
    final plane = image.planes.first;
    _reading = true;
    unawaited(
      _decode((
        bytes: plane.bytes,
        stride: plane.bytesPerRow,
        width: image.width,
        height: image.height,
      )),
    );
  }

  Future<void> _decode(_Luma image) async {
    try {
      final codes = await compute(_readCodes, image);
      if (_closed || codes.isEmpty) return;
      final address = codes.length == 1
          ? ServiceRadarApi.normalizeServerAddress(codes.single, scanned: true)
          : null;
      _finish((
        address: address,
        notice: address == null
            ? 'Scan one HTTPS address from Mobile Devices or enter the address manually.'
            : null,
      ));
    } on Object {
      _unavailable();
    } finally {
      _reading = false;
    }
  }

  void _finish([ScanResult? result]) {
    if (_closed || !mounted) return;
    // Remove the preview during the exit animation before disposal.
    setState(_stop);
    final route = ModalRoute.of(context);
    if (route != null && route.isCurrent) Navigator.of(context).pop(result);
  }

  void _stop() {
    _closed = true;
    final camera = _camera;
    _camera = null;
    if (camera != null) {
      camera.removeListener(_onCameraChanged);
      unawaited(_release(camera));
    }
  }

  Future<void> _release(CameraController camera) async {
    try {
      if (camera.value.isStreamingImages) await camera.stopImageStream();
    } on CameraException {
      // The OS may have stopped the session during backgrounding.
    } finally {
      await camera.dispose();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // A permission prompt itself can make the app inactive.
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _finish();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(appLockStateProvider, (_, lock) {
      if (lock.isLocked) _finish();
    });
    final camera = _camera;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Scan a code'),
        automaticallyImplyLeading: false,
        actions: [
          TextButton(
            onPressed: _finish,
            child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                'Point your camera at the code in Settings > Mobile Devices > Add a phone. You can review the address before connecting.',
              ),
            ),
            Expanded(
              child: Center(
                child: camera != null && camera.value.isStreamingImages
                    ? ExcludeSemantics(child: CameraPreview(camera))
                    : const CircularProgressIndicator(
                        semanticsLabel: 'Starting camera',
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
