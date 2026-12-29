import 'dart:async';

import 'package:flutter/widgets.dart';

import '../main.dart' show navigatorKey;
import '../widgets/custom_snackbar.dart';
import 'odoo_session_manager.dart';
import 'session_service.dart';

/// Signs out of an account whose session the server has ended, and asks the
/// server about the session each time the app comes back from the background.
///
/// Odoo ends a session when the user logs the device out (Preferences →
/// Devices → Log out), changes the password, or when `db_name` moves the
/// server to another database. The app must not carry on with it, nor sign
/// in again with the saved password: it lands on the sign-in screen and says
/// why, as it does for an expired database.
class SessionEndedGuard with WidgetsBindingObserver {
  SessionEndedGuard({Future<void> Function()? verify})
    : _verify = verify ?? OdooSessionManager.verifySession;

  /// The one the app runs.
  static final SessionEndedGuard instance = SessionEndedGuard();

  final Future<void> Function() _verify;

  bool _started = false;
  bool _wasBackgrounded = false;

  /// Registers the sign-out and starts watching the app's lifecycle. Safe to
  /// call twice.
  void start() {
    if (_started) return;
    _started = true;
    OdooSessionManager.onSessionEnded = signOutAndExplain;
    WidgetsBinding.instance.addObserver(this);
  }

  void stop() {
    if (!_started) return;
    _started = false;
    OdooSessionManager.onSessionEnded = null;
    WidgetsBinding.instance.removeObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) _wasBackgrounded = true;
    if (state == AppLifecycleState.resumed && _wasBackgrounded) {
      _wasBackgrounded = false;
      // The session may have been ended in Odoo while the app was away; land
      // on sign-in now rather than at the next refresh. Unreachable changes
      // nothing.
      unawaited(_verify());
    }
  }

  /// Ends the current account's session — the other saved accounts stay —
  /// lands on the sign-in screen and says why once its first frame is up.
  ///
  /// Nothing is ended on the server: it already did that.
  static Future<void> signOutAndExplain() async {
    await SessionService.instance.endSessionKeepingAccounts(showNotice: false);
    navigatorKey.currentState?.pushNamedAndRemoveUntil(
      '/login',
      (route) => false,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = navigatorKey.currentContext;
      if (target != null && target.mounted) {
        CustomSnackbar.showError(target, SessionEndedException.userMessage);
      }
    });
  }
}
