import 'package:flutter/foundation.dart';

import '../library.dart';

enum SessionStage {
  disconnected,
  starting,
  credentials,
  authorizing,
  ready,
  signingOut,
  failed,
}

enum AuthInput { apiId, apiHash, phone, code, password, email, emailCode }

enum AuthCodeChannel {
  telegram,
  sms,
  voiceCall,
  flashCall,
  missedCall,
  fragment,
  firebaseSms,
  email,
  unknown,
}

final class AuthCodeDelivery {
  const AuthCodeDelivery({
    required this.channel,
    this.destination,
    this.codeLength,
    this.nextChannel,
    this.resendAt,
  });

  final AuthCodeChannel channel;
  final String? destination;
  final int? codeLength;
  final AuthCodeChannel? nextChannel;
  final DateTime? resendAt;

  int get resendSeconds {
    final deadline = resendAt;
    if (nextChannel == null || deadline == null) return 0;
    final remaining = deadline.difference(DateTime.now()).inMicroseconds;
    return remaining <= 0
        ? 0
        : (remaining + Duration.microsecondsPerSecond - 1) ~/
              Duration.microsecondsPerSecond;
  }

  bool get canResend => nextChannel != null && resendSeconds == 0;
}

enum AuthResendFailure { unavailable, rateLimited, failed }

final class AuthPrompt {
  const AuthPrompt({
    required this.input,
    this.rejected = false,
    this.errorCode,
    this.delivery,
    this.resendFailure,
  });

  final AuthInput input;
  final bool rejected;
  final int? errorCode;
  final AuthCodeDelivery? delivery;
  final AuthResendFailure? resendFailure;

  bool get canResend =>
      resendFailure != AuthResendFailure.rateLimited &&
      delivery?.canResend == true;

  bool get canChangePhoneNumber => switch (input) {
    AuthInput.code ||
    AuthInput.email ||
    AuthInput.emailCode ||
    AuthInput.password => true,
    _ => false,
  };
}

sealed class AuthAction {
  const AuthAction();
}

final class SubmitAuthValue extends AuthAction {
  const SubmitAuthValue(this.value);
  final String value;
}

final class ResendAuthCode extends AuthAction {
  const ResendAuthCode();
}

final class ChangeAuthPhoneNumber extends AuthAction {
  const ChangeAuthPhoneNumber();
}

typedef ReadAuthAction = Future<AuthAction> Function(AuthPrompt prompt);
typedef ReadAuthInput = Future<String> Function(AuthPrompt prompt);

enum SessionProblem {
  profile,
  telegram,
  authorization,
  authorizationUnsupported,
  catalog,
  credentials,
  signOut,
}

abstract class MusicSession extends ChangeNotifier {
  SessionStage get stage;
  AuthPrompt? get prompt;
  SessionProblem? get problem;
  int? get errorCode;
  SourceChat? get selectedChat;
  List<Track> get tracks;
  bool get syncing;
  bool get syncFailed;

  Future<void> start({bool replaceCredentials = false});
  void submit(String value);
  void resendCode();
  void changePhoneNumber();
  Future<void> signOut();
  Future<List<SourceChat>> chats(String query);
  Future<void> selectChat(SourceChat chat);
  Future<void> sync();
  Future<String> download(Track track);

  /// Cancels outstanding work, closes native/local resources, and disposes.
  Future<void> close();
}
