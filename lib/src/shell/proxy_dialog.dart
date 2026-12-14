import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/generated/app_localizations.dart';
import '../network_proxy.dart';
import 'components.dart';
import 'design.dart';
import 'lyrics_view.dart' show SoneSegmentedTabs;
import 'model.dart';

String proxySummaryLabel(AppLocalizations l10n, NetworkProxyPrefs prefs) {
  if (!prefs.isValid) return l10n.proxySubtitleEmpty;
  final base = prefs.hasCredentials
      ? '${prefs.summaryLabel} · ${l10n.proxyAuthBadge}'
      : prefs.summaryLabel;
  return prefs.enabled ? base : l10n.proxySubtitleDisabled(base);
}

Future<void> showProxySettingsSheet(
  BuildContext context, {
  required ShellController model,
  NetworkProxyChecker checker = const SocketNetworkProxyChecker(),
}) {
  final wide = MediaQuery.sizeOf(context).width >= 640;
  if (wide) {
    return showDialog<void>(
      context: context,
      builder: (context) => Dialog(
        backgroundColor: SonePalette.surface,
        elevation: 0,
        insetPadding: const EdgeInsets.all(SoneSpace.lg),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(SoneRadius.panel),
          side: const BorderSide(color: SonePalette.border),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: _ProxySettingsContent(
            model: model,
            checker: checker,
            showClose: true,
            onClose: () => Navigator.pop(context),
          ),
        ),
      ),
    );
  }
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: SonePalette.surface,
    elevation: 0,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (context) => SafeArea(
      top: false,
      child: _ProxySettingsContent(
        model: model,
        checker: checker,
        showClose: false,
        onClose: () => Navigator.pop(context),
      ),
    ),
  );
}

final class _ProxySettingsContent extends StatefulWidget {
  const _ProxySettingsContent({
    required this.model,
    required this.checker,
    required this.showClose,
    required this.onClose,
  });

  final ShellController model;
  final NetworkProxyChecker checker;
  final bool showClose;
  final VoidCallback onClose;

  @override
  State<_ProxySettingsContent> createState() => _ProxySettingsContentState();
}

final class _ProxySettingsContentState extends State<_ProxySettingsContent> {
  late bool _enabled;
  late NetworkProxyType _type;
  late final TextEditingController _hostController;
  late final TextEditingController _portController;
  late final TextEditingController _userController;
  late final TextEditingController _passController;

  bool _obscurePassword = true;
  bool _checking = false;
  bool _validationFailed = false;
  ProxyCheckResult? _checkResult;
  int _checkGen = 0;

  @override
  void initState() {
    super.initState();
    final initial = widget.model.networkProxy.value;
    _enabled = initial.enabled;
    _type = initial.type;
    _hostController = TextEditingController(text: initial.host);
    _portController = TextEditingController(
      text: initial.port > 0
          ? '${initial.port}'
          : '${NetworkProxyPrefs.defaultSocks5Port}',
    );
    _userController = TextEditingController(text: initial.username);
    _passController = TextEditingController(text: initial.password);
  }

  @override
  void dispose() {
    _checkGen++;
    _hostController.dispose();
    _portController.dispose();
    _userController.dispose();
    _passController.dispose();
    super.dispose();
  }

  NetworkProxyPrefs _buildDraft({bool? enabledOverride}) {
    final rawPort = int.tryParse(_portController.text.trim());
    final fallbackPort = _type == NetworkProxyType.http
        ? NetworkProxyPrefs.defaultHttpPort
        : NetworkProxyPrefs.defaultSocks5Port;
    return NetworkProxyPrefs(
      enabled: enabledOverride ?? _enabled,
      type: _type,
      host: _hostController.text,
      port:
          rawPort ??
          (rawPort == null && _portController.text.trim().isNotEmpty
              ? 0
              : fallbackPort),
      username: _userController.text,
      password: _passController.text,
    ).normalized();
  }

  void _onTypeChanged(NetworkProxyType next) {
    if (next == _type) return;
    setState(() {
      _type = next;
      final portText = _portController.text.trim();
      if (next == NetworkProxyType.http &&
          portText == '${NetworkProxyPrefs.defaultSocks5Port}') {
        _portController.text = '${NetworkProxyPrefs.defaultHttpPort}';
      } else if (next == NetworkProxyType.socks5 &&
          portText == '${NetworkProxyPrefs.defaultHttpPort}') {
        _portController.text = '${NetworkProxyPrefs.defaultSocks5Port}';
      }
      _checkResult = null;
      _validationFailed = false;
    });
  }

  void _onHostChanged(String value) {
    final trimmed = value.trim();
    if (trimmed.contains('://')) {
      final parsed = Uri.tryParse(trimmed);
      if (parsed != null && parsed.host.isNotEmpty) {
        final nextType = parsed.scheme.toLowerCase().startsWith('http')
            ? NetworkProxyType.http
            : parsed.scheme.toLowerCase().startsWith('socks5')
            ? NetworkProxyType.socks5
            : null;
        if (nextType != null) {
          _type = nextType;
          _hostController.text = parsed.host;
          if (parsed.hasPort && parsed.port > 0) {
            _portController.text = '${parsed.port}';
          } else {
            _portController.text = nextType == NetworkProxyType.http
                ? '${NetworkProxyPrefs.defaultHttpPort}'
                : '${NetworkProxyPrefs.defaultSocks5Port}';
          }
          if (parsed.userInfo.isNotEmpty) {
            final idx = parsed.userInfo.indexOf(':');
            if (idx >= 0) {
              _userController.text = Uri.decodeComponent(
                parsed.userInfo.substring(0, idx),
              );
              _passController.text = Uri.decodeComponent(
                parsed.userInfo.substring(idx + 1),
              );
            } else {
              _userController.text = Uri.decodeComponent(parsed.userInfo);
            }
          }
        }
      }
    }
    _invalidateCheck();
  }

  void _invalidateCheck() {
    if (_checkResult != null || _validationFailed) {
      setState(() {
        _checkResult = null;
        _validationFailed = false;
      });
    }
  }

  Future<void> _runCheck() async {
    final draft = _buildDraft(enabledOverride: true);
    if (!draft.isValid) {
      setState(() {
        _validationFailed = true;
        _checkResult = const ProxyCheckResult(
          ok: false,
          problem: ProxyCheckProblem.invalidConfig,
        );
      });
      return;
    }

    final gen = ++_checkGen;
    setState(() {
      _checking = true;
      _validationFailed = false;
      _checkResult = null;
    });

    final result = await widget.checker.check(draft);
    if (!mounted || gen != _checkGen) return;
    setState(() {
      _checking = false;
      _checkResult = result;
    });
  }

  void _clear() {
    _checkGen++;
    setState(() {
      _checking = false;
      _enabled = false;
      _type = NetworkProxyType.socks5;
      _hostController.clear();
      _portController.text = '${NetworkProxyPrefs.defaultSocks5Port}';
      _userController.clear();
      _passController.clear();
      _checkResult = null;
      _validationFailed = false;
    });
    widget.model.setNetworkProxy(const NetworkProxyPrefs());
    widget.onClose();
  }

  void _save() {
    final portText = _portController.text.trim();
    final parsedPort = int.tryParse(portText);
    if (_enabled &&
        (_hostController.text.trim().isEmpty ||
            parsedPort == null ||
            parsedPort < 1 ||
            parsedPort > 65535 ||
            !_buildDraft().isValid)) {
      setState(() => _validationFailed = true);
      return;
    }

    final next = NetworkProxyPrefs(
      enabled: _enabled,
      type: _type,
      host: _hostController.text,
      port: parsedPort != null && parsedPort >= 1 && parsedPort <= 65535
          ? parsedPort
          : (_type == NetworkProxyType.http
                ? NetworkProxyPrefs.defaultHttpPort
                : NetworkProxyPrefs.defaultSocks5Port),
      username: _userController.text,
      password: _passController.text,
    ).normalized();

    widget.model.setNetworkProxy(next);
    widget.onClose();
  }

  InputDecoration _inputDecoration(
    BuildContext context, {
    required String label,
    String? hint,
    Widget? suffixIcon,
  }) {
    final accent = SonePalette.of(context).accent;
    return InputDecoration(
      labelText: label,
      hintText: hint,
      suffixIcon: suffixIcon,
      filled: true,
      fillColor: SonePalette.background,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(
        horizontal: SoneSpace.md,
        vertical: SoneSpace.sm + 4,
      ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(SoneRadius.control),
        borderSide: const BorderSide(color: SonePalette.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(SoneRadius.control),
        borderSide: const BorderSide(color: SonePalette.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(SoneRadius.control),
        borderSide: BorderSide(color: accent, width: 1.4),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final accent = SonePalette.of(context);
    final viewInsets = MediaQuery.viewInsetsOf(context).bottom;

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        SoneSpace.lg,
        widget.showClose ? SoneSpace.lg : SoneSpace.xs,
        SoneSpace.lg,
        SoneSpace.lg + viewInsets,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: SoneSpace.md,
        children: [
          Row(
            spacing: SoneSpace.sm,
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: _enabled
                      ? accent.accent.withValues(alpha: 0.14)
                      : SonePalette.elevated,
                  borderRadius: BorderRadius.circular(SoneRadius.control),
                  border: Border.all(
                    color: _enabled
                        ? accent.accent.withValues(alpha: 0.35)
                        : SonePalette.border,
                  ),
                ),
                alignment: Alignment.center,
                child: Icon(
                  Icons.hub_outlined,
                  size: 18,
                  color: _enabled ? accent.accent : SonePalette.muted,
                ),
              ),
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    l10n.proxyTitle,
                    style: SoneType.title.copyWith(fontSize: 17),
                  ),
                ),
              ),
              if (widget.showClose)
                SoneIconButton(
                  icon: Icons.close_rounded,
                  tooltip: l10n.close,
                  onPressed: widget.onClose,
                  size: 32,
                  iconSize: 18,
                ),
            ],
          ),
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: SoneSpace.md,
              vertical: SoneSpace.sm,
            ),
            decoration: BoxDecoration(
              color: SonePalette.background,
              borderRadius: BorderRadius.circular(SoneRadius.control),
              border: Border.all(color: SonePalette.border),
            ),
            child: Row(
              spacing: SoneSpace.md,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 2,
                    children: [
                      Text(
                        l10n.proxyEnableTitle,
                        style: SoneType.body.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(l10n.proxyEnableHint, style: SoneType.caption),
                    ],
                  ),
                ),
                Switch(
                  key: const ValueKey('proxy-dialog-enabled-switch'),
                  value: _enabled,
                  onChanged: (value) => setState(() {
                    _enabled = value;
                    if (!value) _validationFailed = false;
                  }),
                ),
              ],
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: SoneSpace.xs,
            children: [
              Text(l10n.proxyProtocolLabel, style: SoneType.caption),
              SoneSegmentedTabs<NetworkProxyType>(
                options: [
                  (
                    value: NetworkProxyType.socks5,
                    label: l10n.proxyTypeSocks5,
                    key: const ValueKey('proxy-type-socks5'),
                  ),
                  (
                    value: NetworkProxyType.http,
                    label: l10n.proxyTypeHttp,
                    key: const ValueKey('proxy-type-http'),
                  ),
                ],
                selected: _type,
                onSelect: _onTypeChanged,
              ),
            ],
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: SoneSpace.sm,
            children: [
              Expanded(
                flex: 3,
                child: TextField(
                  key: const ValueKey('proxy-host-field'),
                  controller: _hostController,
                  onChanged: _onHostChanged,
                  decoration: _inputDecoration(
                    context,
                    label: l10n.proxyHostLabel,
                    hint: '127.0.0.1',
                  ),
                ),
              ),
              SizedBox(
                width: 112,
                child: TextField(
                  key: const ValueKey('proxy-port-field'),
                  controller: _portController,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  onChanged: (_) => _invalidateCheck(),
                  decoration: _inputDecoration(
                    context,
                    label: l10n.proxyPortLabel,
                    hint: _type == NetworkProxyType.http ? '8080' : '1080',
                  ),
                ),
              ),
            ],
          ),
          LayoutBuilder(
            builder: (context, constraints) {
              final userField = TextField(
                key: const ValueKey('proxy-username-field'),
                controller: _userController,
                onChanged: (_) => _invalidateCheck(),
                decoration: _inputDecoration(
                  context,
                  label: l10n.proxyUsernameLabel,
                ),
              );
              final passField = TextField(
                key: const ValueKey('proxy-password-field'),
                controller: _passController,
                obscureText: _obscurePassword,
                onChanged: (_) => _invalidateCheck(),
                decoration: _inputDecoration(
                  context,
                  label: l10n.proxyPasswordLabel,
                  suffixIcon: IconButton(
                    icon: Icon(
                      _obscurePassword
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                      size: 18,
                    ),
                    onPressed: () =>
                        setState(() => _obscurePassword = !_obscurePassword),
                  ),
                ),
              );
              if (constraints.maxWidth < 400) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: SoneSpace.sm,
                  children: [userField, passField],
                );
              }
              return Row(
                spacing: SoneSpace.sm,
                children: [
                  Expanded(child: userField),
                  Expanded(child: passField),
                ],
              );
            },
          ),
          if (_validationFailed)
            Text(
              l10n.proxyCheckInvalid,
              style: SoneType.caption.copyWith(
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          if (_checkResult != null || _checking)
            _ProxyCheckStatusBanner(checking: _checking, result: _checkResult),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: SoneSpace.sm,
            runSpacing: SoneSpace.sm,
            children: [
              OutlinedButton.icon(
                key: const ValueKey('proxy-check-button'),
                onPressed: _checking ? null : _runCheck,
                icon: _checking
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.network_check_rounded, size: 17),
                label: Text(
                  _checking ? l10n.proxyChecking : l10n.proxyCheckButton,
                ),
                style: OutlinedButton.styleFrom(
                  foregroundColor: SonePalette.foreground,
                  side: const BorderSide(color: SonePalette.border),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(SoneRadius.control),
                  ),
                ),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: SoneSpace.sm,
                children: [
                  TextButton(
                    key: const ValueKey('proxy-clear-button'),
                    onPressed: _clear,
                    child: Text(l10n.proxyClear),
                  ),
                  FilledButton(
                    key: const ValueKey('proxy-save-button'),
                    onPressed: _save,
                    style: FilledButton.styleFrom(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(SoneRadius.control),
                      ),
                    ),
                    child: Text(l10n.proxySave),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}

final class _ProxyCheckStatusBanner extends StatelessWidget {
  const _ProxyCheckStatusBanner({required this.checking, required this.result});

  final bool checking;
  final ProxyCheckResult? result;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final colors = Theme.of(context).colorScheme;
    final current = result;

    final Color fg;
    final IconData icon;
    final String text;
    if (checking || current == null) {
      fg = SonePalette.muted;
      icon = Icons.sync_rounded;
      text = l10n.proxyChecking;
    } else if (current.ok) {
      fg = const Color(0xFF4ADE80);
      icon = Icons.check_circle_outline_rounded;
      final ms = current.latency?.inMilliseconds ?? 0;
      text = l10n.proxyCheckAlive(ms);
    } else {
      fg = colors.error;
      icon = Icons.error_outline_rounded;
      final base = switch (current.problem) {
        ProxyCheckProblem.invalidConfig => l10n.proxyCheckInvalid,
        ProxyCheckProblem.unreachable => l10n.proxyCheckUnreachable,
        ProxyCheckProblem.timeout => l10n.proxyCheckTimeout,
        ProxyCheckProblem.authRequired => l10n.proxyCheckAuthRequired,
        ProxyCheckProblem.authFailed => l10n.proxyCheckAuthFailed,
        ProxyCheckProblem.tunnelFailed => l10n.proxyCheckTunnelFailed,
        ProxyCheckProblem.targetUnreachable => l10n.proxyCheckTargetFailed,
        null => l10n.proxyCheckTunnelFailed,
      };
      final detail = current.detail?.trim();
      text = detail != null && detail.isNotEmpty ? '$base ($detail)' : base;
    }

    return Semantics(
      liveRegion: true,
      child: Container(
        key: const ValueKey('proxy-check-status'),
        padding: const EdgeInsets.symmetric(
          horizontal: SoneSpace.md,
          vertical: SoneSpace.sm,
        ),
        decoration: BoxDecoration(
          color: fg.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(SoneRadius.control),
          border: Border.all(color: fg.withValues(alpha: 0.35)),
        ),
        child: Row(
          spacing: SoneSpace.sm,
          children: [
            Icon(icon, size: 17, color: fg),
            Expanded(
              child: Text(text, style: SoneType.caption.copyWith(color: fg)),
            ),
          ],
        ),
      ),
    );
  }
}
