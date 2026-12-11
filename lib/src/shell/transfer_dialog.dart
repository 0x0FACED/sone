import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../l10n/generated/app_localizations.dart';
import '../transfer/lan_transfer.dart';
import 'components.dart';
import 'design.dart';

typedef LibraryTransferExport = ({
  Stream<List<int>> head,
  Stream<List<int>> Function(Uint8List request) tail,
});

typedef LibraryTransferImport =
    Future<void> Function(
      Stream<List<int>> head,
      LanExchangeRequestBlobs requestBlobs,
      bool Function() isCancelled,
    );

Future<void> showLibraryTransferDialog(
  BuildContext context, {
  required bool receive,
  required LibraryTransferExport Function() exportLibrary,
  required LibraryTransferImport importLibrary,
}) async {
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _LibraryTransferDialog(
      receive: receive,
      exportLibrary: exportLibrary,
      importLibrary: importLibrary,
    ),
  );
}

enum _Stage {
  preparing,
  waiting,
  scanning,
  confirming,
  connecting,
  transferring,
  complete,
  failed,
  cameraFailed,
}

class _LibraryTransferDialog extends StatefulWidget {
  const _LibraryTransferDialog({
    required this.receive,
    required this.exportLibrary,
    required this.importLibrary,
  });

  final bool receive;
  final LibraryTransferExport Function() exportLibrary;
  final LibraryTransferImport importLibrary;

  @override
  State<_LibraryTransferDialog> createState() => _LibraryTransferDialogState();
}

class _LibraryTransferDialogState extends State<_LibraryTransferDialog> {
  final _cancelConnect = Completer<void>();
  late _Stage _stage = widget.receive ? _Stage.preparing : _Stage.scanning;
  LanReceiver? _receiver;
  LanSender? _sender;
  String? _code;
  bool _invalidCode = false;
  bool _dismissed = false;

  bool get _active => mounted && !_dismissed;

  @override
  void initState() {
    super.initState();
    if (widget.receive) unawaited(_receive());
  }

  Future<void> _receive() async {
    try {
      final receiver = await LanReceiver.openExchange(
        receive: (head, requestBlobs, disconnected) {
          if (!_active) throw StateError('Transfer dialog was dismissed');
          setState(() {
            _code = null;
            _stage = _Stage.transferring;
          });
          return widget.importLibrary(
            head,
            requestBlobs,
            () => !_active || _stage != _Stage.transferring || disconnected(),
          );
        },
      );
      if (!_active) {
        receiver.done.ignore();
        await _close(receiver.close);
        return;
      }
      _receiver = receiver;
      if (_stage == _Stage.preparing) {
        setState(() {
          _code = receiver.code;
          _stage = _Stage.waiting;
        });
      }
      await receiver.done;
      if (_active) setState(() => _stage = _Stage.complete);
    } catch (_) {
      if (_active) setState(() => _stage = _Stage.failed);
    } finally {
      _closeTransport();
    }
  }

  void _onDetect(BarcodeCapture capture) {
    if (!_active || _stage != _Stage.scanning) return;
    var invalid = false;
    for (final barcode in capture.barcodes) {
      final code = barcode.rawValue;
      if (barcode.format != BarcodeFormat.qrCode || code == null) continue;
      if (LanSender.acceptsCode(code)) {
        setState(() {
          _code = code;
          _stage = _Stage.confirming;
        });
        return;
      }
      invalid = true;
    }
    if (invalid && !_invalidCode) setState(() => _invalidCode = true);
  }

  Future<void> _send() async {
    if (!_active || _stage != _Stage.confirming) return;
    final code = _code!;
    setState(() {
      _code = null;
      _stage = _Stage.connecting;
    });
    try {
      final sender = await LanSender.connect(
        code,
        cancel: _cancelConnect.future,
      );
      if (!_active) {
        await _close(sender.close);
        return;
      }
      _sender = sender;
      setState(() => _stage = _Stage.transferring);
      final export = widget.exportLibrary();
      await sender.sendExchange(head: export.head, tail: export.tail);
      if (_active) setState(() => _stage = _Stage.complete);
    } catch (_) {
      if (_active) setState(() => _stage = _Stage.failed);
    } finally {
      _closeTransport();
    }
  }

  // Cleanup errors must not replace the outcome reported by the transfer.
  static Future<void> _close(FutureOr<void> Function() close) async {
    try {
      await close();
    } catch (_) {}
  }

  void _closeTransport() {
    final receiver = _receiver;
    final sender = _sender;
    _receiver = null;
    _sender = null;
    if (receiver != null) unawaited(_close(receiver.close));
    if (sender != null) unawaited(_close(sender.close));
  }

  void _dismiss() {
    _dismissed = true;
    if (!_cancelConnect.isCompleted) _cancelConnect.complete();
    _closeTransport();
  }

  @override
  void dispose() {
    _dismiss();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final receive = widget.receive;
    final title = receive ? l10n.transferReceiveTitle : l10n.transferSendTitle;
    final message = switch (_stage) {
      _Stage.preparing => l10n.transferPreparing,
      _Stage.waiting => l10n.transferReceivePrompt,
      _Stage.scanning => l10n.transferScanPrompt,
      _Stage.confirming => l10n.transferConfirm,
      _Stage.connecting => l10n.transferConnecting,
      _Stage.transferring =>
        receive ? l10n.transferReceiving : l10n.transferSending,
      _Stage.complete => receive ? l10n.transferReceived : l10n.transferSent,
      _Stage.failed =>
        receive ? l10n.transferReceiveError : l10n.transferSendError,
      _Stage.cameraFailed => l10n.transferCameraError,
    };
    final failed = _stage == _Stage.failed || _stage == _Stage.cameraFailed;
    final finished = failed || _stage == _Stage.complete;
    final closeLabel = finished
        ? l10n.close
        : MaterialLocalizations.of(context).cancelButtonLabel;
    final busy =
        _stage == _Stage.preparing ||
        _stage == _Stage.connecting ||
        _stage == _Stage.transferring;
    final errorColor = Theme.of(context).colorScheme.error;
    return PopScope<void>(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _dismiss();
      },
      child: Dialog(
        insetPadding: const EdgeInsets.all(SoneSpace.lg),
        backgroundColor: SonePalette.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(SoneRadius.panel),
          side: const BorderSide(color: SonePalette.border),
        ),
        child: SizedBox(
          width: 440,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final mediaHeight = (constraints.maxHeight * 0.53)
                  .clamp(128.0, 232.0)
                  .toDouble();
              final qrSize = math.min(
                mediaHeight,
                math.max(0.0, constraints.maxWidth - 2 * SoneSpace.lg),
              );
              return SingleChildScrollView(
                padding: const EdgeInsets.all(SoneSpace.lg),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(title, style: SoneType.sectionTitle),
                    ),
                    const SizedBox(height: SoneSpace.sm),
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        message,
                        style: failed
                            ? SoneType.metadata.copyWith(color: errorColor)
                            : SoneType.metadata,
                      ),
                    ),
                    if (busy) ...[
                      const SizedBox(height: SoneSpace.lg),
                      const LinearProgressIndicator(),
                    ],
                    if (_stage == _Stage.waiting) ...[
                      const SizedBox(height: SoneSpace.lg),
                      Center(
                        child: SoneSurface(
                          color: Colors.white,
                          radius: SoneRadius.artwork,
                          child: QrImageView(
                            data: _code!,
                            size: qrSize,
                            padding: EdgeInsets.all(qrSize * 0.08),
                            semanticsLabel: l10n.transferQrLabel,
                          ),
                        ),
                      ),
                    ],
                    if (_stage == _Stage.scanning) ...[
                      const SizedBox(height: SoneSpace.lg),
                      SizedBox(
                        height: mediaHeight,
                        child: _TransferScanner(
                          onDetect: _onDetect,
                          onError: () {
                            if (_active && _stage == _Stage.scanning) {
                              setState(() => _stage = _Stage.cameraFailed);
                            }
                          },
                        ),
                      ),
                      if (_invalidCode) ...[
                        const SizedBox(height: SoneSpace.sm),
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            l10n.transferInvalidCode,
                            style: SoneType.metadata.copyWith(
                              color: errorColor,
                            ),
                          ),
                        ),
                      ],
                    ],
                    const SizedBox(height: SoneSpace.md),
                    OverflowBar(
                      alignment: MainAxisAlignment.end,
                      spacing: SoneSpace.sm,
                      overflowSpacing: SoneSpace.sm,
                      children: [
                        TextButton(
                          onPressed: () => Navigator.of(context).pop(),
                          child: Text(closeLabel),
                        ),
                        if (_stage == _Stage.confirming)
                          FilledButton(
                            onPressed: _send,
                            child: Text(l10n.transferSendAction),
                          ),
                      ],
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _TransferScanner extends StatefulWidget {
  const _TransferScanner({required this.onDetect, required this.onError});

  final ValueChanged<BarcodeCapture> onDetect;
  final VoidCallback onError;

  @override
  State<_TransferScanner> createState() => _TransferScannerState();
}

class _TransferScannerState extends State<_TransferScanner>
    with WidgetsBindingObserver {
  final _camera = MobileScannerController(
    autoStart: false,
    formats: const [BarcodeFormat.qrCode],
    detectionSpeed: DetectionSpeed.noDuplicates,
  );
  Future<void> _cameraOperation = Future.value();
  bool _foreground = true;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    final binding = WidgetsBinding.instance;
    final lifecycle = binding.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    binding.addObserver(this);
    _updateCamera();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    if (_foreground == foreground) return;
    _foreground = foreground;
    _updateCamera();
  }

  // A lifecycle event can arrive while Android is asking for permission.
  // Serialize camera operations so a stop or dispose cannot race a start.
  void _updateCamera() {
    _cameraOperation = _cameraOperation.then((_) async {
      if (_disposed) return;
      try {
        if (_foreground) {
          await _camera.start();
          if (!_disposed && _camera.value.error != null) widget.onError();
        } else {
          await _camera.stop();
        }
      } catch (_) {
        if (!_disposed) widget.onError();
      }
    });
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    unawaited(
      _cameraOperation.whenComplete(() async {
        try {
          await _camera.dispose();
        } catch (error, stack) {
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              stack: stack,
              library: 'library transfer camera',
            ),
          );
        }
      }),
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(SoneRadius.control),
    child: MobileScanner(
      controller: _camera,
      onDetect: widget.onDetect,
      placeholderBuilder: (_) => const ColoredBox(
        color: SonePalette.background,
        child: Center(child: CircularProgressIndicator()),
      ),
    ),
  );
}
