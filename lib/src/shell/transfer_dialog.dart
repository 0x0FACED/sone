import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../l10n/generated/app_localizations.dart';
import '../local/local_library.dart';
import '../transfer/lan_transfer.dart';
import 'components.dart';
import 'design.dart';

typedef LibraryTransferExport = ({
  Stream<List<int>> head,
  Stream<List<int>> Function(Uint8List request) tail,
  Future<LibraryTransferSummary> summary,
});

typedef LibraryTransferImport =
    Future<LibraryTransferSummary> Function(
      Stream<List<int>> head,
      LanExchangeRequestBlobs requestBlobs,
      bool Function() isCancelled, {
      void Function(LibraryTransferProgress progress)? onProgress,
    });

Future<void> showLibraryTransferDialog(
  BuildContext context, {
  required bool receive,
  required LibraryTransferExport Function({
    void Function(LibraryTransferProgress progress)? onProgress,
  })
  exportLibrary,
  required LibraryTransferImport importLibrary,
  bool? allowCamera,
  @visibleForTesting WidgetBuilder? scannerPlaceholderBuilder,
}) async {
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => LibraryTransferDialog(
      receive: receive,
      exportLibrary: exportLibrary,
      importLibrary: importLibrary,
      allowCamera: allowCamera,
      scannerPlaceholderBuilder: scannerPlaceholderBuilder,
    ),
  );
}

enum _Stage {
  preparing,
  waiting,
  scanning,
  enteringCode,
  confirming,
  connecting,
  transferring,
  complete,
  failed,
  cameraFailed,
}

@visibleForTesting
typedef TransferReceiverSession = ({
  String code,
  Future<void> done,
  Future<void> Function() close,
});

final class LibraryTransferDialog extends StatefulWidget {
  const LibraryTransferDialog({
    required this.receive,
    required this.exportLibrary,
    required this.importLibrary,
    this.allowCamera,
    this.allowLoopback = false,
    this.scannerPlaceholderBuilder,
    this.openReceiver,
    super.key,
  });

  final bool receive;
  final LibraryTransferExport Function({
    void Function(LibraryTransferProgress progress)? onProgress,
  })
  exportLibrary;
  final LibraryTransferImport importLibrary;
  final bool? allowCamera;
  @visibleForTesting
  final bool allowLoopback;
  final WidgetBuilder? scannerPlaceholderBuilder;
  @visibleForTesting
  final Future<TransferReceiverSession> Function({
    required LanExchangeReceive receive,
  })?
  openReceiver;

  @override
  State<LibraryTransferDialog> createState() => _LibraryTransferDialogState();
}

class _LibraryTransferDialogState extends State<LibraryTransferDialog> {
  final _cancelConnect = Completer<void>();
  late final TextEditingController _codeController = TextEditingController();
  late final FocusNode _codeFocus = FocusNode();
  late _Stage _stage = widget.receive
      ? _Stage.preparing
      : (_allowCamera ? _Stage.scanning : _Stage.enteringCode);
  Future<void> Function()? _closeReceiver;
  LanSender? _sender;
  Timer? _copiedTimer;
  String? _code;
  LibraryTransferProgress? _progress;
  LibraryTransferSummary? _summary;
  bool _invalidCode = false;
  bool _copied = false;
  bool _dismissed = false;

  bool get _allowCamera =>
      widget.allowCamera ??
      (defaultTargetPlatform == TargetPlatform.android ||
          widget.scannerPlaceholderBuilder != null);

  bool get _active => mounted && !_dismissed;

  static String _normalizeCode(String raw) =>
      raw.replaceAll(RegExp(r'\s+'), '');

  @override
  void initState() {
    super.initState();
    if (widget.receive) unawaited(_receive());
  }

  void _updateProgress(LibraryTransferProgress progress) {
    if (!_active) return;
    setState(() => _progress = progress);
  }

  Future<void> _receive() async {
    try {
      final open =
          widget.openReceiver ??
          ({required LanExchangeReceive receive}) async {
            final receiver = await LanReceiver.openExchange(
              receive: receive,
              loopbackOnly: widget.allowLoopback,
            );
            return (
              code: receiver.code,
              done: receiver.done,
              close: receiver.close,
            );
          };
      final receiver = await open(
        receive: (head, requestBlobs, disconnected) async {
          if (!_active) throw StateError('Transfer dialog was dismissed');
          setState(() {
            _code = null;
            _progress = const LibraryTransferProgress(
              phase: LibraryTransferPhase.receivingManifest,
            );
            _stage = _Stage.transferring;
          });
          final summary = await widget.importLibrary(
            head,
            requestBlobs,
            () => !_active || _stage != _Stage.transferring || disconnected(),
            onProgress: _updateProgress,
          );
          if (_active) setState(() => _summary = summary);
        },
      );
      if (!_active) {
        receiver.done.ignore();
        await _close(receiver.close);
        return;
      }
      _closeReceiver = receiver.close;
      if (_stage == _Stage.preparing) {
        setState(() {
          _code = receiver.code;
          _stage = _Stage.waiting;
        });
      }
      await receiver.done;
      if (_active) {
        setState(() {
          _progress = null;
          _stage = _Stage.complete;
        });
      }
    } catch (_) {
      if (_active) {
        setState(() {
          _progress = null;
          _stage = _Stage.failed;
        });
      }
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
      if (LanSender.acceptsCode(code, allowLoopback: widget.allowLoopback)) {
        setState(() {
          _code = code;
          _invalidCode = false;
          _stage = _Stage.confirming;
        });
        return;
      }
      invalid = true;
    }
    if (invalid && !_invalidCode) setState(() => _invalidCode = true);
  }

  Future<void> _copyCode() async {
    final code = _code;
    if (code == null || !_active) return;
    await Clipboard.setData(ClipboardData(text: code));
    if (!_active) return;
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (_active) setState(() => _copied = false);
    });
  }

  Future<void> _pasteCode() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = data?.text;
    if (!_active || raw == null) return;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return;
    _codeController.value = TextEditingValue(
      text: trimmed,
      selection: TextSelection.collapsed(offset: trimmed.length),
    );
    setState(() => _invalidCode = false);
  }

  void _submitCode() {
    if (!_active || _stage != _Stage.enteringCode) return;
    final normalized = _normalizeCode(_codeController.text);
    if (normalized.isEmpty) return;
    if (LanSender.acceptsCode(
      normalized,
      allowLoopback: widget.allowLoopback,
    )) {
      setState(() {
        _code = normalized;
        _invalidCode = false;
        _stage = _Stage.confirming;
      });
      return;
    }
    setState(() => _invalidCode = true);
  }

  void _switchSendMode({required bool useCode}) {
    if (!_active) return;
    setState(() {
      _invalidCode = false;
      _stage = useCode ? _Stage.enteringCode : _Stage.scanning;
    });
  }

  Future<void> _send() async {
    if (!_active || _stage != _Stage.confirming) return;
    final code = _code!;
    setState(() {
      _code = null;
      _progress = null;
      _stage = _Stage.connecting;
    });
    try {
      final sender = await LanSender.connect(
        code,
        allowLoopback: widget.allowLoopback,
        cancel: _cancelConnect.future,
      );
      if (!_active) {
        await _close(sender.close);
        return;
      }
      _sender = sender;
      setState(() {
        _progress = const LibraryTransferProgress(
          phase: LibraryTransferPhase.preparing,
        );
        _stage = _Stage.transferring;
      });
      final export = widget.exportLibrary(onProgress: _updateProgress);
      await sender.sendExchange(head: export.head, tail: export.tail);
      final summary = await export.summary;
      if (_active) {
        setState(() {
          _summary = summary;
          _progress = null;
          _stage = _Stage.complete;
        });
      }
    } catch (_) {
      if (_active) {
        setState(() {
          _progress = null;
          _stage = _Stage.failed;
        });
      }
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
    final closeReceiver = _closeReceiver;
    final sender = _sender;
    _closeReceiver = null;
    _sender = null;
    if (closeReceiver != null) unawaited(_close(closeReceiver));
    if (sender != null) unawaited(_close(sender.close));
  }

  void _dismiss() {
    _dismissed = true;
    _copiedTimer?.cancel();
    if (!_cancelConnect.isCompleted) _cancelConnect.complete();
    _closeTransport();
  }

  @override
  void dispose() {
    _dismiss();
    _codeController.dispose();
    _codeFocus.dispose();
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
      _Stage.enteringCode => l10n.transferEnterCodePrompt,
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
    final showModeSwitch =
        !receive &&
        _allowCamera &&
        (_stage == _Stage.scanning || _stage == _Stage.enteringCode);
    final canContinue =
        _stage == _Stage.enteringCode &&
        _normalizeCode(_codeController.text).isNotEmpty;
    final errorColor = Theme.of(context).colorScheme.error;
    final viewport = MediaQuery.sizeOf(context);
    final maxDialogHeight = math.max(
      280.0,
      math.min(680.0, viewport.height - 48),
    );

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
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 460,
            maxHeight: maxDialogHeight,
          ),
          child: Padding(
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
                if (showModeSwitch) ...[
                  const SizedBox(height: SoneSpace.md),
                  _TransferModeSwitch(
                    usingCode: _stage == _Stage.enteringCode,
                    onChanged: (useCode) => _switchSendMode(useCode: useCode),
                  ),
                ],
                Flexible(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final availWidth = math.max(0.0, constraints.maxWidth);
                      final availHeight = constraints.maxHeight.isFinite
                          ? constraints.maxHeight
                          : maxDialogHeight;
                      final qrSide = math
                          .min(availWidth, math.min(232.0, availHeight * 0.62))
                          .clamp(132.0, 232.0)
                          .toDouble();
                      final scannerSide = math
                          .min(
                            availWidth,
                            math.max(180.0, math.min(312.0, availHeight - 56)),
                          )
                          .toDouble();

                      return SingleChildScrollView(
                        padding: const EdgeInsets.only(top: SoneSpace.lg),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (busy)
                              _TransferProgressBlock(progress: _progress),
                            if (_stage == _Stage.waiting && _code != null) ...[
                              Center(
                                child: SoneTransferQrCode(
                                  data: _code!,
                                  size: qrSide,
                                  semanticsLabel: l10n.transferQrLabel,
                                ),
                              ),
                              const SizedBox(height: SoneSpace.md),
                              _TransferPairingCodeBox(
                                code: _code!,
                                copied: _copied,
                                onCopy: _copyCode,
                              ),
                            ],
                            if (_stage == _Stage.scanning) ...[
                              Center(
                                child: SizedBox.square(
                                  dimension: scannerSide,
                                  child: SoneTransferScannerFrame(
                                    onDetect: _onDetect,
                                    placeholderBuilder:
                                        widget.scannerPlaceholderBuilder,
                                    onError: () {
                                      if (_active &&
                                          _stage == _Stage.scanning) {
                                        setState(
                                          () => _stage = _Stage.cameraFailed,
                                        );
                                      }
                                    },
                                  ),
                                ),
                              ),
                              const SizedBox(height: SoneSpace.sm),
                              Text(
                                l10n.transferScanFrameHint,
                                textAlign: TextAlign.center,
                                style: SoneType.caption,
                              ),
                              if (_invalidCode) ...[
                                const SizedBox(height: SoneSpace.xs),
                                Semantics(
                                  liveRegion: true,
                                  child: Text(
                                    l10n.transferInvalidCode,
                                    textAlign: TextAlign.center,
                                    style: SoneType.metadata.copyWith(
                                      color: errorColor,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                            if (_stage == _Stage.enteringCode)
                              _TransferCodeEntry(
                                controller: _codeController,
                                focusNode: _codeFocus,
                                invalid: _invalidCode,
                                onChanged: () {
                                  if (!_active) return;
                                  setState(() => _invalidCode = false);
                                },
                                onPaste: _pasteCode,
                                onSubmitted: _submitCode,
                              ),
                            if (_stage == _Stage.complete && _summary != null)
                              _TransferSummaryBlock(summary: _summary!),
                          ],
                        ),
                      );
                    },
                  ),
                ),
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
                    if (_stage == _Stage.cameraFailed)
                      FilledButton.icon(
                        key: const ValueKey('transfer-use-code'),
                        onPressed: () => _switchSendMode(useCode: true),
                        icon: const Icon(Icons.key_rounded, size: 18),
                        label: Text(l10n.transferUseCodeAction),
                      ),
                    if (_stage == _Stage.enteringCode)
                      FilledButton(
                        key: const ValueKey('transfer-continue'),
                        onPressed: canContinue ? _submitCode : null,
                        child: Text(l10n.transferContinueAction),
                      ),
                    if (_stage == _Stage.confirming)
                      FilledButton(
                        key: const ValueKey('transfer-confirm-send'),
                        onPressed: _send,
                        child: Text(l10n.transferSendAction),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

final class _TransferPairingCodeBox extends StatelessWidget {
  const _TransferPairingCodeBox({
    required this.code,
    required this.copied,
    required this.onCopy,
  });

  final String code;
  final bool copied;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final palette = SonePalette.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(
        SoneSpace.md,
        SoneSpace.xs,
        SoneSpace.sm,
        SoneSpace.sm,
      ),
      decoration: BoxDecoration(
        color: SonePalette.background,
        borderRadius: BorderRadius.circular(SoneRadius.control),
        border: Border.all(color: copied ? palette.accent : SonePalette.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  l10n.transferCodeLabel,
                  style: SoneType.caption.copyWith(color: SonePalette.muted),
                ),
              ),
              TextButton.icon(
                key: const ValueKey('transfer-copy-code'),
                onPressed: onCopy,
                style: TextButton.styleFrom(
                  foregroundColor: copied
                      ? palette.accent
                      : SonePalette.foreground,
                  padding: const EdgeInsets.symmetric(
                    horizontal: SoneSpace.sm,
                    vertical: SoneSpace.xs,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: Icon(
                  copied ? Icons.check_rounded : Icons.copy_rounded,
                  size: 16,
                ),
                label: Text(
                  copied ? l10n.transferCodeCopied : l10n.transferCopyCode,
                ),
              ),
            ],
          ),
          const SizedBox(height: SoneSpace.xs),
          SelectableText(
            code,
            key: const ValueKey('transfer-pairing-code'),
            maxLines: 3,
            style: SoneType.caption.copyWith(
              fontFeatures: tabularFigures,
              color: SonePalette.muted,
            ),
          ),
        ],
      ),
    );
  }
}

final class _TransferModeSwitch extends StatelessWidget {
  const _TransferModeSwitch({required this.usingCode, required this.onChanged});

  final bool usingCode;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: SonePalette.background,
        borderRadius: BorderRadius.circular(SoneRadius.control),
        border: Border.all(color: SonePalette.border),
      ),
      child: Row(
        children: [
          Expanded(
            child: _TransferModeSegment(
              key: const ValueKey('transfer-mode-camera'),
              icon: Icons.qr_code_scanner_rounded,
              label: l10n.transferModeCamera,
              selected: !usingCode,
              onTap: () => onChanged(false),
            ),
          ),
          Expanded(
            child: _TransferModeSegment(
              key: const ValueKey('transfer-mode-code'),
              icon: Icons.key_rounded,
              label: l10n.transferModeCode,
              selected: usingCode,
              onTap: () => onChanged(true),
            ),
          ),
        ],
      ),
    );
  }
}

final class _TransferModeSegment extends StatelessWidget {
  const _TransferModeSegment({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    super.key,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = SonePalette.of(context);
    return Material(
      color: selected ? palette.selected : Colors.transparent,
      borderRadius: BorderRadius.circular(SoneRadius.control - 3),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(SoneRadius.control - 3),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: SoneSpace.sm,
            vertical: SoneSpace.sm,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 16,
                color: selected ? palette.accent : SonePalette.muted,
              ),
              const SizedBox(width: SoneSpace.xs),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: SoneType.metadata.copyWith(
                    color: selected
                        ? SonePalette.foreground
                        : SonePalette.muted,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

final class _TransferCodeEntry extends StatelessWidget {
  const _TransferCodeEntry({
    required this.controller,
    required this.focusNode,
    required this.invalid,
    required this.onChanged,
    required this.onPaste,
    required this.onSubmitted,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool invalid;
  final VoidCallback onChanged;
  final VoidCallback onPaste;
  final VoidCallback onSubmitted;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final palette = SonePalette.of(context);
    final errorColor = Theme.of(context).colorScheme.error;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const ValueKey('transfer-code-input'),
          controller: controller,
          focusNode: focusNode,
          minLines: 2,
          maxLines: 3,
          autocorrect: false,
          enableSuggestions: false,
          textInputAction: TextInputAction.done,
          onChanged: (_) => onChanged(),
          onSubmitted: (_) => onSubmitted(),
          style: SoneType.metadata.copyWith(
            fontFeatures: tabularFigures,
            color: SonePalette.foreground,
          ),
          decoration: InputDecoration(
            labelText: l10n.transferCodeLabel,
            hintText: l10n.transferCodeHint,
            alignLabelWithHint: true,
            hintStyle: SoneType.metadata.copyWith(
              fontFeatures: tabularFigures,
              color: SonePalette.dim,
            ),
            filled: true,
            fillColor: SonePalette.background,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(SoneRadius.control),
              borderSide: const BorderSide(color: SonePalette.border),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(SoneRadius.control),
              borderSide: BorderSide(
                color: invalid ? errorColor : SonePalette.border,
              ),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(SoneRadius.control),
              borderSide: BorderSide(
                color: invalid ? errorColor : palette.accent,
              ),
            ),
          ),
        ),
        const SizedBox(height: SoneSpace.sm),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            key: const ValueKey('transfer-paste-code'),
            onPressed: onPaste,
            icon: const Icon(Icons.content_paste_rounded, size: 16),
            label: Text(l10n.transferPasteCode),
          ),
        ),
        if (invalid) ...[
          const SizedBox(height: SoneSpace.sm),
          Semantics(
            liveRegion: true,
            child: Text(
              l10n.transferInvalidCode,
              style: SoneType.metadata.copyWith(color: errorColor),
            ),
          ),
        ],
      ],
    );
  }
}

/// Sone-branded QR code with high error correction and a centered [SoneMark].
final class SoneTransferQrCode extends StatelessWidget {
  const SoneTransferQrCode({
    required this.data,
    required this.size,
    this.semanticsLabel,
    super.key,
  });

  final String data;
  final double size;
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) {
    final badgeSize = (size * 0.22).clamp(36.0, 56.0);
    final markSize = badgeSize - 8;
    final badgeRadius = badgeSize * 56.0 / 256.0 + 3;

    final palette = SonePalette.of(context);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: SonePalette.foreground,
        borderRadius: BorderRadius.circular(SoneRadius.panel),
        border: Border.all(
          color: palette.accent.withValues(alpha: 0.65),
          width: 1.5,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        alignment: Alignment.center,
        children: [
          QrImageView(
            data: data,
            size: size,
            padding: EdgeInsets.all(size * 0.08),
            errorCorrectionLevel: QrErrorCorrectLevel.H,
            backgroundColor: Colors.transparent,
            semanticsLabel: semanticsLabel ?? 'QR code',
            eyeStyle: QrEyeStyle(
              eyeShape: QrEyeShape.circle,
              color: palette.onAccent,
            ),
            dataModuleStyle: QrDataModuleStyle(
              dataModuleShape: QrDataModuleShape.circle,
              color: palette.onAccent,
            ),
          ),
          Container(
            width: badgeSize,
            height: badgeSize,
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
              color: SonePalette.foreground,
              borderRadius: BorderRadius.circular(badgeRadius),
            ),
            child: SoneMark(size: markSize),
          ),
        ],
      ),
    );
  }
}

final class _TransferProgressBlock extends StatelessWidget {
  const _TransferProgressBlock({required this.progress});

  final LibraryTransferProgress? progress;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final current = progress;
    final fraction = current?.fraction;
    final percent = fraction == null ? null : '${(fraction * 100).round()}%';

    final String phaseLabel;
    if (current == null) {
      phaseLabel = l10n.transferPhasePreparing;
    } else if (current.phase == LibraryTransferPhase.transferring &&
        current.totalItems == 0) {
      phaseLabel = l10n.transferPhaseNoNewFiles;
    } else {
      phaseLabel = switch (current.phase) {
        LibraryTransferPhase.preparing => l10n.transferPhasePreparing,
        LibraryTransferPhase.sendingManifest =>
          l10n.transferPhaseSendingManifest,
        LibraryTransferPhase.receivingManifest =>
          l10n.transferPhaseReceivingManifest,
        LibraryTransferPhase.matching => l10n.transferPhaseMatching,
        LibraryTransferPhase.awaitingRequest =>
          l10n.transferPhaseAwaitingRequest,
        LibraryTransferPhase.transferring => l10n.transferPhaseTransferring,
        LibraryTransferPhase.committing => l10n.transferPhaseCommitting,
      };
    }

    String? counters;
    if (current != null) {
      if (current.phase == LibraryTransferPhase.transferring &&
          current.totalBytes > 0) {
        counters =
            '${_formatBytes(current.transferredBytes)} / ${_formatBytes(current.totalBytes)} · ${current.completedItems}/${current.totalItems}';
      } else if ((current.phase == LibraryTransferPhase.preparing ||
              current.phase == LibraryTransferPhase.matching) &&
          current.totalItems > 0) {
        counters = '${current.completedItems} / ${current.totalItems}';
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Expanded(
              child: Text(
                phaseLabel,
                style: SoneType.body,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (percent != null) ...[
              const SizedBox(width: SoneSpace.sm),
              Text(
                percent,
                style: SoneType.title.copyWith(
                  color: SonePalette.of(context).accent,
                  fontFeatures: tabularFigures,
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: SoneSpace.sm),
        ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: LinearProgressIndicator(
            value: fraction,
            minHeight: 6,
            backgroundColor: SonePalette.border,
            color: SonePalette.of(context).accent,
          ),
        ),
        if (counters != null ||
            (current?.currentItem != null &&
                current!.currentItem!.isNotEmpty)) ...[
          const SizedBox(height: SoneSpace.sm),
          Row(
            children: [
              if (current?.currentItem != null &&
                  current!.currentItem!.isNotEmpty)
                Expanded(
                  child: Text(
                    current.currentItem!,
                    style: SoneType.caption,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                )
              else
                const Spacer(),
              if (counters != null) ...[
                if (current?.currentItem != null &&
                    current!.currentItem!.isNotEmpty)
                  const SizedBox(width: SoneSpace.sm),
                Text(counters, style: SoneType.time),
              ],
            ],
          ),
        ],
      ],
    );
  }
}

final class _TransferSummaryBlock extends StatelessWidget {
  const _TransferSummaryBlock({required this.summary});

  final LibraryTransferSummary summary;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final hairline = SonePalette.border.withValues(alpha: 0.6);
    final headlineMetrics = <(String value, String label)>[
      if (summary.received) ...[
        ('${summary.addedTracks}', l10n.transferStatAdded),
        ('${summary.updatedTracks}', l10n.transferStatUpdated),
        ('${summary.skippedFiles}', l10n.transferStatSkipped),
      ] else ...[
        ('${summary.transferredFiles}', l10n.transferStatSentFiles),
        ('${summary.skippedFiles}', l10n.transferStatSkipped),
        ('${summary.playlistsCount}', l10n.transferStatPlaylists),
      ],
    ];

    final details = <String>[
      if (summary.received)
        '${l10n.transferStatDownloadedFiles}:\u00A0${summary.transferredFiles}',
      _formatBytes(summary.transferredBytes),
      if (summary.received && summary.updatedPlaylists > 0)
        '${l10n.transferStatPlaylistsUpdated}:\u00A0${summary.updatedPlaylists}'
      else if (summary.received && summary.playlistsCount > 0)
        '${l10n.transferStatPlaylists}:\u00A0${summary.playlistsCount}',
      if (summary.favoritesCount > 0)
        '${l10n.transferStatFavorites}:\u00A0${summary.favoritesCount}',
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Divider(height: 1, color: hairline),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: SoneSpace.md),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var i = 0; i < headlineMetrics.length; i++) ...[
                if (i > 0) const SizedBox(width: SoneSpace.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        headlineMetrics[i].$1,
                        style: SoneType.sectionTitle.copyWith(
                          fontSize: 20,
                          fontFeatures: tabularFigures,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        headlineMetrics[i].$2,
                        style: SoneType.caption,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        Text(
          details.join(' · '),
          style: SoneType.caption.copyWith(fontFeatures: tabularFigures),
        ),
        if (summary.queueRestored) ...[
          const SizedBox(height: SoneSpace.xs),
          Text(
            l10n.transferQueueRestored,
            style: SoneType.caption.copyWith(
              color: SonePalette.of(context).accent,
            ),
          ),
        ],
        const SizedBox(height: SoneSpace.md),
        Divider(height: 1, color: hairline),
        const SizedBox(height: SoneSpace.md),
        if (summary.changes.isEmpty)
          Text(l10n.transferNoChanges, style: SoneType.caption)
        else ...[
          Text(l10n.transferChangesHeading, style: SoneType.eyebrow),
          const SizedBox(height: SoneSpace.xs),
          for (var i = 0; i < summary.changes.length; i++) ...[
            if (i > 0) Divider(height: 1, color: hairline),
            _TransferChangeRow(change: summary.changes[i]),
          ],
        ],
      ],
    );
  }
}

final class _TransferChangeRow extends StatelessWidget {
  const _TransferChangeRow({required this.change});

  final LibraryTransferChange change;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final accent = SonePalette.of(context).accent;
    final (
      IconData icon,
      Color iconColor,
      String subtitle,
    ) = switch (change.kind) {
      LibraryTransferChangeKind.addedTrack => (
        Icons.add_circle_outline_rounded,
        accent,
        change.detail == null
            ? l10n.transferChangeAddedTrack
            : '${l10n.transferChangeAddedTrack} · ${change.detail}',
      ),
      LibraryTransferChangeKind.updatedTrack => (
        Icons.edit_outlined,
        SonePalette.muted,
        change.detail == null
            ? l10n.transferChangeUpdatedTrack
            : '${l10n.transferChangeUpdatedTrack} · ${change.detail}',
      ),
      LibraryTransferChangeKind.updatedPlaylist => (
        Icons.queue_music_rounded,
        accent,
        l10n.transferChangeUpdatedPlaylist(
          int.tryParse(change.detail ?? '') ?? 0,
        ),
      ),
    };

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: SoneSpace.sm),
      child: Row(
        children: [
          Icon(icon, size: 16, color: iconColor),
          const SizedBox(width: SoneSpace.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  change.title,
                  style: SoneType.body,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 1),
                Text(
                  subtitle,
                  style: SoneType.caption,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

/// Square camera scanner preview with a dark cutout mask and accent corner
/// brackets guiding QR placement.
final class SoneTransferScannerFrame extends StatefulWidget {
  const SoneTransferScannerFrame({
    required this.onDetect,
    required this.onError,
    this.placeholderBuilder,
    super.key,
  });

  final ValueChanged<BarcodeCapture> onDetect;
  final VoidCallback onError;
  final WidgetBuilder? placeholderBuilder;

  @override
  State<SoneTransferScannerFrame> createState() =>
      _SoneTransferScannerFrameState();
}

class _SoneTransferScannerFrameState extends State<SoneTransferScannerFrame>
    with WidgetsBindingObserver {
  MobileScannerController? _camera;
  Future<void> _cameraOperation = Future.value();
  bool _foreground = true;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    if (widget.placeholderBuilder != null) return;
    _camera = MobileScannerController(
      autoStart: false,
      formats: const [BarcodeFormat.qrCode],
      detectionSpeed: DetectionSpeed.noDuplicates,
    );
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
    final camera = _camera;
    if (camera == null) return;
    _cameraOperation = _cameraOperation.then((_) async {
      if (_disposed) return;
      try {
        if (_foreground) {
          await camera.start();
          if (!_disposed && camera.value.error != null) widget.onError();
        } else {
          await camera.stop();
        }
      } catch (_) {
        if (!_disposed) widget.onError();
      }
    });
  }

  @override
  void dispose() {
    _disposed = true;
    final camera = _camera;
    if (camera != null) {
      WidgetsBinding.instance.removeObserver(this);
      unawaited(
        _cameraOperation.whenComplete(() async {
          try {
            await camera.dispose();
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
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final preview = widget.placeholderBuilder != null
        ? widget.placeholderBuilder!(context)
        : MobileScanner(
            controller: _camera!,
            fit: BoxFit.cover,
            onDetect: widget.onDetect,
            placeholderBuilder: (_) => const ColoredBox(
              color: SonePalette.background,
              child: Center(child: CircularProgressIndicator()),
            ),
          );

    return AspectRatio(
      aspectRatio: 1,
      child: Container(
        decoration: BoxDecoration(
          color: SonePalette.background,
          borderRadius: BorderRadius.circular(SoneRadius.panel),
          border: Border.all(color: SonePalette.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            preview,
            IgnorePointer(
              child: CustomPaint(
                painter: _ScannerReticlePainter(SonePalette.of(context).accent),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

final class _ScannerReticlePainter extends CustomPainter {
  const _ScannerReticlePainter(this.accent);

  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final side = size.shortestSide;
    final cutoutSide = side * 0.66;
    const cornerRadius = 16.0;
    final rect = Rect.fromCenter(
      center: Offset(size.width / 2, size.height / 2),
      width: cutoutSide,
      height: cutoutSide,
    );
    final rrect = RRect.fromRectAndRadius(
      rect,
      const Radius.circular(cornerRadius),
    );

    final maskPath = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addRRect(rrect);
    canvas.drawPath(
      maskPath,
      Paint()..color = SonePalette.background.withValues(alpha: 0.46),
    );

    canvas.drawRRect(
      rrect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = SonePalette.foreground.withValues(alpha: 0.22),
    );

    final arm = math.min(26.0, cutoutSide * 0.22);
    final bracketPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = accent;

    void drawCorner(Offset origin, double dx, double dy) {
      final path = Path()
        ..moveTo(origin.dx, origin.dy + dy * arm)
        ..lineTo(origin.dx, origin.dy + dy * cornerRadius)
        ..quadraticBezierTo(
          origin.dx,
          origin.dy,
          origin.dx + dx * cornerRadius,
          origin.dy,
        )
        ..lineTo(origin.dx + dx * arm, origin.dy);
      canvas.drawPath(path, bracketPaint);
    }

    drawCorner(rect.topLeft, 1, 1);
    drawCorner(rect.topRight, -1, 1);
    drawCorner(rect.bottomLeft, 1, -1);
    drawCorner(rect.bottomRight, -1, -1);
  }

  @override
  bool shouldRepaint(covariant _ScannerReticlePainter oldDelegate) =>
      oldDelegate.accent != accent;
}
