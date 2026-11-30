import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/generated/app_localizations.dart';
import '../library.dart';
import '../session/session.dart';
import 'components.dart';
import 'design.dart';

Future<void> showTelegramConnectDialog(
  BuildContext context,
  MusicSession session, {
  bool replaceCredentials = false,
}) {
  if (session.stage == SessionStage.ready ||
      session.stage == SessionStage.signingOut ||
      (replaceCredentials && session.problem == SessionProblem.signOut)) {
    return Future<void>.value();
  }
  unawaited(session.start(replaceCredentials: replaceCredentials));
  return showDialog<void>(
    context: context,
    builder: (context) => _TelegramConnectDialog(session: session),
  );
}

final class _TelegramConnectDialog extends StatefulWidget {
  const _TelegramConnectDialog({required this.session});

  final MusicSession session;

  @override
  State<_TelegramConnectDialog> createState() => _TelegramConnectDialogState();
}

final class _TelegramConnectDialogState extends State<_TelegramConnectDialog> {
  bool _popped = false;

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_onSession);
    _onSession();
  }

  void _onSession() {
    if (_popped || widget.session.stage != SessionStage.ready) return;
    _popped = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.session.stage == SessionStage.ready &&
          ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop();
      } else {
        _popped = false;
      }
    });
  }

  @override
  void dispose() {
    widget.session.removeListener(_onSession);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return ListenableBuilder(
      listenable: widget.session,
      builder: (context, _) => Dialog(
        backgroundColor: SonePalette.surface,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(SoneRadius.panel)),
        ),
        insetPadding: const EdgeInsets.all(SoneSpace.lg),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(SoneSpace.xl),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: SoneSpace.lg,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Semantics(
                        header: true,
                        child: Text(
                          l10n.connectTelegram,
                          style: SoneType.headline,
                        ),
                      ),
                    ),
                    SoneIconButton(
                      icon: Icons.close_rounded,
                      tooltip: l10n.close,
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
                _SessionBodyWidget(session: widget.session),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

final class _SessionBodyWidget extends StatelessWidget {
  const _SessionBodyWidget({required this.session});

  final MusicSession session;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final prompt = session.prompt;
    return switch (session.stage) {
      SessionStage.ready => const SizedBox.shrink(),
      SessionStage.disconnected => Align(
        alignment: AlignmentDirectional.centerStart,
        child: FilledButton(
          onPressed: () => unawaited(session.start()),
          child: Text(l10n.connectTelegram),
        ),
      ),
      SessionStage.signingOut => _Waiting(label: l10n.telegramSigningOut),
      SessionStage.failed => _ConnectionFailure(session: session),
      SessionStage.credentials ||
      SessionStage.authorizing when prompt != null => _AuthEntry(
        key: ValueKey((session, prompt.input)),
        session: session,
        prompt: prompt,
      ),
      _ => _Waiting(label: l10n.checkingTelegram),
    };
  }
}

final class SessionGate extends StatelessWidget {
  const SessionGate({required this.session, required this.child, super.key});

  final MusicSession session;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session,
    child: child,
    builder: (context, child) {
      final l10n = AppLocalizations.of(context);
      if (session.stage == SessionStage.ready) return child!;
      return Scaffold(
        body: SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) => SingleChildScrollView(
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: constraints.maxHeight),
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(SoneSpace.lg),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 440),
                      child: SoneSurface(
                        child: Padding(
                          padding: const EdgeInsets.all(SoneSpace.xl),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            spacing: SoneSpace.lg,
                            children: [
                              Semantics(
                                header: true,
                                child: Text(
                                  l10n.connectTelegram,
                                  style: SoneType.headline,
                                ),
                              ),
                              _SessionBodyWidget(session: session),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

final class _AuthEntry extends StatefulWidget {
  const _AuthEntry({required this.session, required this.prompt, super.key});

  final MusicSession session;
  final AuthPrompt prompt;

  @override
  State<_AuthEntry> createState() => _AuthEntryState();
}

final class _AuthEntryState extends State<_AuthEntry> {
  static final _resendButtonStyle = TextButton.styleFrom(
    disabledForegroundColor: SonePalette.muted,
  );

  final _controller = TextEditingController();
  Timer? _resendTimer;

  @override
  void initState() {
    super.initState();
    _syncResendTimer();
  }

  @override
  void didUpdateWidget(covariant _AuthEntry oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.prompt.delivery != widget.prompt.delivery) {
      _syncResendTimer();
    }
  }

  void _syncResendTimer() {
    _resendTimer?.cancel();
    _resendTimer = null;
    final delivery = widget.prompt.delivery;
    if (delivery == null ||
        delivery.nextChannel == null ||
        delivery.resendSeconds <= 0) {
      return;
    }
    _resendTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (delivery.resendSeconds <= 0) {
        timer.cancel();
        _resendTimer = null;
      }
      setState(() {});
    });
  }

  void _submit() {
    final value = _controller.text;
    if (value.isEmpty) return;
    _controller.clear();
    widget.session.submit(value);
  }

  @override
  void dispose() {
    _resendTimer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final prompt = widget.prompt;
    final input = prompt.input;
    final delivery = prompt.delivery;
    final enteringCredentials =
        input == AuthInput.apiId || input == AuthInput.apiHash;
    final session = widget.session;
    final label = switch (input) {
      AuthInput.apiId => l10n.telegramApiId,
      AuthInput.apiHash => l10n.telegramApiHash,
      AuthInput.phone => l10n.telegramPhone,
      AuthInput.code => l10n.telegramCode,
      AuthInput.password => l10n.telegramPassword,
      AuthInput.email => l10n.telegramEmail,
      AuthInput.emailCode => l10n.telegramEmailCode,
    };
    final keyboard = switch (input) {
      AuthInput.code when delivery?.channel == AuthCodeChannel.sms =>
        TextInputType.text,
      AuthInput.apiId ||
      AuthInput.code ||
      AuthInput.emailCode => TextInputType.number,
      AuthInput.phone => TextInputType.phone,
      AuthInput.email => TextInputType.emailAddress,
      AuthInput.password => TextInputType.visiblePassword,
      AuthInput.apiHash => TextInputType.text,
    };
    final obscured = switch (input) {
      AuthInput.apiHash ||
      AuthInput.code ||
      AuthInput.password ||
      AuthInput.emailCode => true,
      _ => false,
    };
    final nextChannel = delivery?.nextChannel;
    final resendSeconds = delivery?.resendSeconds ?? 0;
    final resendError = switch (prompt.resendFailure) {
      AuthResendFailure.unavailable => l10n.telegramCodeResendUnavailable,
      AuthResendFailure.rateLimited => l10n.telegramCodeResendRateLimited,
      AuthResendFailure.failed => l10n.telegramCodeResendFailed,
      null => null,
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: SoneSpace.md,
      children: [
        if (enteringCredentials) ...[
          Text(l10n.telegramSetupHint, style: SoneType.body),
          SelectableText(
            l10n.telegramCredentialsHelp,
            style: SoneType.metadata,
          ),
        ],
        if (delivery != null)
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: SoneSpace.xs,
            children: [
              Text(_deliveryGuidance(l10n, delivery), style: SoneType.body),
              if (delivery.destination case final destination?)
                SelectableText(destination, style: SoneType.metadata),
            ],
          ),
        TextField(
          controller: _controller,
          autofocus: true,
          keyboardType: keyboard,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _submit(),
          obscureText: obscured,
          autofillHints: null,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          decoration: InputDecoration(
            labelText: label,
            contentPadding: const EdgeInsets.all(SoneSpace.md),
            errorText: !prompt.rejected
                ? null
                : enteringCredentials
                ? l10n.invalidCredentials
                : l10n.invalidTelegramInput,
            errorMaxLines: 3,
          ),
        ),
        if (prompt.errorCode case final code? when prompt.rejected)
          Text(l10n.telegramErrorCode(code), style: SoneType.caption),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: SoneSpace.sm,
          runSpacing: SoneSpace.xs,
          children: [
            if (prompt.canChangePhoneNumber)
              TextButton(
                onPressed: session.changePhoneNumber,
                child: Text(l10n.telegramChangePhoneNumber),
              ),
            ValueListenableBuilder<TextEditingValue>(
              valueListenable: _controller,
              builder: (context, value, _) => FilledButton(
                onPressed: value.text.isEmpty ? null : _submit,
                child: Text(l10n.continueAction),
              ),
            ),
          ],
        ),
        if (resendError != null)
          Semantics(
            liveRegion: true,
            child: Text(
              resendError,
              style: SoneType.caption.copyWith(
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          ),
        if (nextChannel != null &&
            prompt.resendFailure != AuthResendFailure.rateLimited)
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: SoneSpace.xs,
            children: [
              Text(
                l10n.telegramCodeNextDelivery(_channelName(l10n, nextChannel)),
                style: SoneType.caption,
              ),
              TextButton(
                style: _resendButtonStyle,
                onPressed: prompt.canResend ? session.resendCode : null,
                child: Text(
                  resendSeconds > 0
                      ? l10n.telegramCodeResendIn(resendSeconds)
                      : l10n.telegramCodeResend,
                  style: const TextStyle(fontFeatures: tabularFigures),
                ),
              ),
            ],
          )
        else if (delivery != null && nextChannel == null)
          Text(l10n.telegramCodeNoResend, style: SoneType.caption),
        if (session.stage == SessionStage.authorizing)
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.telegramApiCredentialsReuse, style: SoneType.caption),
              TextButton(
                onPressed: () {
                  if (session.stage == SessionStage.authorizing &&
                      session.prompt != null) {
                    unawaited(session.start(replaceCredentials: true));
                  }
                },
                child: Text(l10n.changeApiCredentials),
              ),
            ],
          ),
      ],
    );
  }
}

String _deliveryGuidance(AppLocalizations l10n, AuthCodeDelivery delivery) =>
    switch (delivery.channel) {
      AuthCodeChannel.telegram => l10n.telegramCodeViaApp,
      AuthCodeChannel.sms => l10n.telegramCodeViaSms,
      AuthCodeChannel.firebaseSms => l10n.telegramCodeViaFirebaseSms,
      AuthCodeChannel.voiceCall => l10n.telegramCodeViaVoiceCall,
      AuthCodeChannel.flashCall => l10n.telegramCodeViaFlashCall,
      AuthCodeChannel.missedCall => switch (delivery.codeLength) {
        final digits? => l10n.telegramCodeViaMissedCallDigits(digits),
        null => l10n.telegramCodeViaMissedCall,
      },
      AuthCodeChannel.fragment => l10n.telegramCodeViaFragment,
      AuthCodeChannel.email => l10n.telegramCodeViaEmail,
      AuthCodeChannel.unknown => l10n.telegramCodeViaUnknown,
    };

String _channelName(AppLocalizations l10n, AuthCodeChannel channel) =>
    switch (channel) {
      AuthCodeChannel.telegram => l10n.telegramCodeChannelApp,
      AuthCodeChannel.sms ||
      AuthCodeChannel.firebaseSms => l10n.telegramCodeChannelSms,
      AuthCodeChannel.voiceCall => l10n.telegramCodeChannelVoiceCall,
      AuthCodeChannel.flashCall => l10n.telegramCodeChannelFlashCall,
      AuthCodeChannel.missedCall => l10n.telegramCodeChannelMissedCall,
      AuthCodeChannel.fragment => l10n.telegramCodeChannelFragment,
      AuthCodeChannel.email => l10n.telegramCodeChannelEmail,
      AuthCodeChannel.unknown => l10n.telegramCodeChannelUnknown,
    };

final class _ConnectionFailure extends StatelessWidget {
  const _ConnectionFailure({required this.session});

  final MusicSession session;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final problem = session.problem;
    final message = switch (problem) {
      SessionProblem.profile => l10n.profileFailed,
      SessionProblem.telegram || null => l10n.telegramFailed,
      SessionProblem.authorization => l10n.authorizationFailed,
      SessionProblem.authorizationUnsupported => l10n.unsupportedAuthorization,
      SessionProblem.catalog => l10n.catalogFailed,
      SessionProblem.credentials => l10n.invalidCredentials,
      SessionProblem.signOut => l10n.telegramSignOutFailed,
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: SoneSpace.md,
      children: [
        Semantics(liveRegion: true, child: Text(message, style: SoneType.body)),
        if (session.errorCode case final code?)
          Text(l10n.telegramErrorCode(code), style: SoneType.caption),
        Wrap(
          spacing: SoneSpace.sm,
          runSpacing: SoneSpace.sm,
          children: [
            FilledButton(
              onPressed: () => unawaited(session.start()),
              child: Text(
                problem == SessionProblem.signOut
                    ? l10n.telegramReconnect
                    : l10n.tryAgain,
              ),
            ),
            if (problem != SessionProblem.profile &&
                problem != SessionProblem.catalog &&
                problem != SessionProblem.signOut)
              TextButton(
                onPressed: () {
                  if (session.stage == SessionStage.failed &&
                      session.problem != SessionProblem.signOut) {
                    unawaited(session.start(replaceCredentials: true));
                  }
                },
                child: Text(l10n.changeApiCredentials),
              ),
          ],
        ),
      ],
    );
  }
}

Future<void> showTelegramSources(BuildContext context, MusicSession session) =>
    showDialog<void>(
      context: context,
      builder: (context) => _SourcePicker(session: session),
    );

final class _SourcePicker extends StatefulWidget {
  const _SourcePicker({required this.session});

  final MusicSession session;

  @override
  State<_SourcePicker> createState() => _SourcePickerState();
}

final class _SourcePickerState extends State<_SourcePicker> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  Timer? _debounce;
  List<SourceChat>? _chats;
  int _request = 0;
  int? _selecting;
  int? _failedChat;
  bool _chatsFailed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load('', _request));
  }

  Future<void> _load(String query, int request) async {
    try {
      final chats = await widget.session.chats(query.trim());
      if (mounted && request == _request) setState(() => _chats = chats);
    } catch (_) {
      if (mounted && request == _request) setState(() => _chatsFailed = true);
    }
  }

  void _search(String query, {bool debounce = true}) {
    if (_selecting != null) return;
    _debounce?.cancel();
    final request = ++_request;
    setState(() {
      _chats = null;
      _failedChat = null;
      _chatsFailed = false;
    });
    if (debounce) {
      _debounce = Timer(
        const Duration(milliseconds: 300),
        () => unawaited(_load(query, request)),
      );
    } else {
      unawaited(_load(query, request));
    }
  }

  Future<void> _select(SourceChat chat) async {
    if (_selecting != null) return;
    _focus.unfocus();
    setState(() {
      _selecting = chat.id;
      _failedChat = null;
    });
    try {
      await widget.session.selectChat(chat);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _selecting = null;
        _failedChat = chat.id;
      });
      return;
    }
    if (!mounted) return;
    if (ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop();
    } else {
      setState(() => _selecting = null);
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  Widget _results(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    if (_chatsFailed) {
      return SliverToBoxAdapter(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(liveRegion: true, child: Text(l10n.chatsFailed)),
            TextButton(
              onPressed: () => _search(_controller.text, debounce: false),
              child: Text(l10n.tryAgain),
            ),
          ],
        ),
      );
    }
    final chats = _chats;
    if (chats == null) {
      return SliverToBoxAdapter(child: _Waiting(label: l10n.loadingChats));
    }
    if (chats.isEmpty) {
      return SliverToBoxAdapter(
        child: Semantics(
          liveRegion: true,
          child: Text(l10n.noChats, style: SoneType.metadata),
        ),
      );
    }
    final selected = widget.session.selectedChat?.id;
    return SliverList.builder(
      itemCount: chats.length,
      itemBuilder: (context, index) {
        final chat = chats[index];
        return ListTile(
          shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(SoneRadius.control)),
          ),
          leading: Icon(
            chat.isSavedMessages
                ? Icons.bookmark_border_rounded
                : Icons.forum_outlined,
          ),
          title: Text(
            chat.isSavedMessages ? l10n.savedMessages : chat.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: chat.id == _failedChat
              ? Semantics(
                  liveRegion: true,
                  child: Text(l10n.catalogFailed, style: SoneType.metadata),
                )
              : null,
          selected: chat.id == selected,
          trailing: chat.id == _selecting
              ? const _PendingIcon()
              : chat.id == selected
              ? const Icon(Icons.check_rounded)
              : null,
          onTap: _selecting == null ? () => unawaited(_select(chat)) : null,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final selecting = _selecting != null;
    return PopScope(
      canPop: !selecting,
      child: Dialog(
        backgroundColor: SonePalette.surface,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(SoneRadius.panel)),
        ),
        insetPadding: const EdgeInsets.all(SoneSpace.lg),
        child: Container(
          width: 500,
          height: 540,
          padding: const EdgeInsets.all(SoneSpace.lg),
          child: CustomScrollView(
            primary: false,
            slivers: [
              SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: SoneSpace.sm,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Semantics(
                            header: true,
                            child: Text(
                              l10n.chooseTelegramChat,
                              style: SoneType.sectionTitle,
                            ),
                          ),
                        ),
                        SoneIconButton(
                          icon: Icons.close_rounded,
                          tooltip: l10n.close,
                          onPressed: selecting
                              ? null
                              : () => Navigator.of(context).pop(),
                        ),
                      ],
                    ),
                    ExcludeFocus(
                      excluding: selecting,
                      child: IgnorePointer(
                        ignoring: selecting,
                        child: SoneSearchField(
                          controller: _controller,
                          focusNode: _focus,
                          hint: l10n.searchTelegramChats,
                          label: l10n.searchTelegramChats,
                          clearLabel: l10n.clearSearch,
                          onChanged: _search,
                        ),
                      ),
                    ),
                    const SizedBox(height: SoneSpace.xs),
                  ],
                ),
              ),
              _results(context),
            ],
          ),
        ),
      ),
    );
  }
}

final class SyncNotice extends StatelessWidget {
  const SyncNotice({required this.session, super.key});

  final MusicSession session;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: session,
    builder: (context, _) {
      final syncing = session.syncing;
      if (!syncing && !session.syncFailed) return const SizedBox.shrink();
      final l10n = AppLocalizations.of(context);
      return SoneSurface(
        color: SonePalette.elevated,
        radius: SoneRadius.control,
        child: Padding(
          padding: const EdgeInsets.all(SoneSpace.md),
          child: Row(
            spacing: SoneSpace.sm,
            children: [
              if (syncing)
                const _PendingIcon()
              else
                const Icon(Icons.error_outline_rounded, size: 18),
              Expanded(
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    syncing ? l10n.syncingTelegram : l10n.syncFailed,
                    style: SoneType.metadata,
                  ),
                ),
              ),
              if (!syncing)
                TextButton(
                  onPressed: () => unawaited(session.sync()),
                  child: Text(l10n.tryAgain),
                ),
            ],
          ),
        ),
      );
    },
  );
}

final class _Waiting extends StatelessWidget {
  const _Waiting({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Row(
      spacing: SoneSpace.md,
      children: [
        const _PendingIcon(),
        Expanded(child: Text(label, style: SoneType.metadata)),
      ],
    ),
  );
}

final class _PendingIcon extends StatelessWidget {
  const _PendingIcon();

  @override
  Widget build(BuildContext context) => const SizedBox.square(
    dimension: 18,
    child: CircularProgressIndicator(strokeWidth: 2),
  );
}
