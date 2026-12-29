import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mobo_sales/services/odoo_session_manager.dart';
import 'package:mobo_sales/services/session_ended_guard.dart';
import 'package:mobo_sales/services/session_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// How the stand-in server answers a request.
enum _Answer { ok, sessionExpired, notFoundPage, htmlOnce, serverError, drop }

/// A stand-in for an Odoo server whose answers each test sets, and which notes
/// every path asked for and every session ended.
class _FakeOdoo {
  _Answer callKw = _Answer.ok;
  _Answer sessionInfo = _Answer.ok;

  /// Whether `/web/health` says the server and its database are up.
  bool healthy = true;

  /// `Set-Cookie` header for `call_kw` answers.
  String? setCookie;

  final paths = <String>[];

  /// `Cookie` header of every `/web/session/destroy` request.
  final destroyed = <String?>[];

  late HttpServer _server;
  String get url => 'http://127.0.0.1:${_server.port}';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    unawaited(_server.forEach(_handle));
  }

  Future<void> stop() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    await utf8.decoder.bind(request).join();
    final path = request.uri.path;
    paths.add(path);

    if (path == '/web/session/destroy') {
      destroyed.add(request.headers.value('cookie'));
      return _json(request, {'result': null});
    }
    if (path == '/web/session/get_session_info') {
      return _answer(request, sessionInfo, {
        'uid': 2,
        'db': 'demo',
        'name': 'Sales User',
        'server_version': '19.0',
      });
    }
    if (path == '/web/health') {
      if (healthy) return _json(request, {'status': 'pass'});
      request.response.statusCode = 500;
      return request.response.close();
    }
    if (path.endsWith('/web/dataset/call_kw')) {
      final answer = callKw;
      if (answer == _Answer.htmlOnce) callKw = _Answer.ok;
      return _answer(request, answer, [
        {'id': 2},
      ], setCookie: setCookie);
    }
    request.response.statusCode = 404;
    await request.response.close();
  }

  Future<void> _answer(
    HttpRequest request,
    _Answer answer,
    Object result, {
    String? setCookie,
  }) async {
    final response = request.response;
    switch (answer) {
      case _Answer.ok:
        return _json(request, {'result': result}, setCookie: setCookie);
      case _Answer.sessionExpired:
        return _json(request, {
          'error': {'code': 100, 'message': 'Odoo Session Expired'},
        }, setCookie: 'session_id=anonymous-sid; HttpOnly; Path=/');
      case _Answer.notFoundPage:
        response
          ..statusCode = 404
          ..headers.contentType = ContentType.html
          ..write('<html><body>404 Not Found</body></html>');
        await response.close();
      case _Answer.htmlOnce:
        response
          ..headers.contentType = ContentType.html
          ..write('<html><body>Login</body></html>');
        await response.close();
      case _Answer.serverError:
        return _json(request, {
          'error': {
            'code': 200,
            'message': 'Odoo Server Error',
            'data': {
              'name': 'odoo.exceptions.UserError',
              'message': 'You can only enter positive quantities.',
            },
          },
        });
      case _Answer.drop:
        // The connection goes before any answer: the server is unreachable.
        final socket = await response.detachSocket(writeHeaders: false);
        socket.destroy();
    }
  }

  Future<void> _json(
    HttpRequest request,
    Map<String, dynamic> body, {
    String? setCookie,
  }) async {
    final response = request.response..headers.contentType = ContentType.json;
    if (setCookie != null) response.headers.add('set-cookie', setCookie);
    response.write(jsonEncode({'jsonrpc': '2.0', 'id': 1, ...body}));
    await response.close();
  }
}

/// A session Odoo has ended must stay ended in the app.
///
/// Odoo's Preferences → Devices → Log out deletes the device's session, and a
/// new `db_name` makes the server drop sessions of the old database. The app
/// used to answer the resulting failure by signing in again with the saved
/// password, so the browser was logged out and the app carried on.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => HttpOverrides.global = null);

  late _FakeOdoo odoo;
  late int endedCalls;

  setUp(() async {
    odoo = _FakeOdoo();
    await odoo.start();
    // A password is saved, so a quiet re-login would be possible. It must not
    // happen.
    SharedPreferences.setMockInitialValues({
      'isLoggedIn': true,
      'sessionId': 'old-sid',
      'userLogin': 'sales@example.com',
      'password': 'secret',
      'serverUrl': odoo.url,
      'database': 'demo',
      'userId': 2,
      'serverVersion': '19.0',
    });
    OdooSessionManager.clearClientCache();
    endedCalls = 0;
    // As the app does: the sign-out clears the session.
    OdooSessionManager.onSessionEnded = () async {
      endedCalls++;
      await OdooSessionManager.logout();
    };
  });

  tearDown(() async {
    OdooSessionManager.onSessionEnded = null;
    await odoo.stop();
  });

  Future<dynamic> readUser() => OdooSessionManager.callKwWithCompany({
    'model': 'res.users',
    'method': 'read',
    'args': [
      [2],
      ['id'],
    ],
    'kwargs': {},
  });

  /// Gives the fire-and-forget requests time to reach the server.
  Future<void> settle({int expected = 0}) async {
    for (var i = 0; i < 100 && odoo.destroyed.length < expected; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }

  Future<String?> storedSessionId() async =>
      (await SharedPreferences.getInstance()).getString('sessionId');

  group('a call on a session the server ended', () {
    test('signs out, and never signs in again by password', () async {
      odoo.callKw = _Answer.sessionExpired;
      odoo.sessionInfo = _Answer.sessionExpired;

      await expectLater(readUser(), throwsA(isA<SessionEndedException>()));

      expect(endedCalls, 1);
      expect(odoo.paths, isNot(contains('/web/session/authenticate')));
      expect(
        SessionEndedException().toString(),
        'Your session has expired. Please sign in again.',
      );
    });

    test(
      'a 404 page once db_name moved the server is an ended session',
      () async {
        odoo.callKw = _Answer.notFoundPage;
        odoo.sessionInfo = _Answer.notFoundPage;

        await expectLater(
          OdooSessionManager.safeCallKwWithoutCompany({
            'model': 'res.users',
            'method': 'read',
            'args': [
              [2],
              ['id'],
            ],
            'kwargs': {},
          }),
          throwsA(isA<SessionEndedException>()),
        );
        expect(endedCalls, 1);
      },
    );

    test('a 404 page while the database server is down keeps the user in',
        () async {
      odoo.callKw = _Answer.notFoundPage;
      odoo.sessionInfo = _Answer.notFoundPage;
      odoo.healthy = false;

      await expectLater(
        OdooSessionManager.safeCallKwWithoutCompany({
          'model': 'res.users',
          'method': 'read',
          'args': [
            [2],
            ['id'],
          ],
          'kwargs': {},
        }),
        throwsA(isA<http.ClientException>()),
      );
      expect(endedCalls, 0);
    });

    test('concurrent failures ask the server once and sign out once', () async {
      odoo.callKw = _Answer.sessionExpired;
      odoo.sessionInfo = _Answer.sessionExpired;

      await Future.wait([
        for (var i = 0; i < 3; i++)
          expectLater(readUser(), throwsA(isA<SessionEndedException>())),
      ]);
      expect(endedCalls, 1);
      expect(
        odoo.paths.where((p) => p == '/web/session/get_session_info'),
        hasLength(1),
      );
    });

    test('a rotated id is not taken from a dead session\'s answer', () async {
      odoo.callKw = _Answer.sessionExpired;
      odoo.sessionInfo = _Answer.sessionExpired;
      // Not signed out here, so what is stored can be read afterwards.
      OdooSessionManager.onSessionEnded = null;

      await expectLater(readUser(), throwsA(isA<SessionEndedException>()));
      expect(await storedSessionId(), 'old-sid');
    });

    test('the session check behind a company switch signs out too', () async {
      odoo.sessionInfo = _Answer.sessionExpired;

      expect(await OdooSessionManager.refreshSession(), isFalse);
      expect(endedCalls, 1);
      expect(odoo.paths, isNot(contains('/web/session/authenticate')));
    });
  });

  group('a call that only looked like an ended session', () {
    test('retries once when the session still holds', () async {
      odoo.callKw = _Answer.htmlOnce;

      expect(await readUser(), [
        {'id': 2},
      ]);
      expect(endedCalls, 0);
    });

    test('an unreachable server keeps the session', () async {
      odoo.callKw = _Answer.sessionExpired;
      odoo.sessionInfo = _Answer.drop;

      await expectLater(readUser(), throwsA(isA<http.ClientException>()));
      expect(endedCalls, 0);
      expect(await OdooSessionManager.getCurrentSession(), isNotNull);
    });

    test('an ordinary server error is not a session problem', () async {
      odoo.callKw = _Answer.serverError;

      await expectLater(
        readUser(),
        throwsA(predicate((e) => '$e'.contains('You can only enter positive'))),
      );
      expect(odoo.paths, isNot(contains('/web/session/get_session_info')));
      expect(endedCalls, 0);
    });
  });

  group('verifySession, for the app coming back to the foreground', () {
    test('signs out when the session was ended', () async {
      odoo.sessionInfo = _Answer.sessionExpired;

      await OdooSessionManager.verifySession();
      expect(endedCalls, 1);
    });

    test('does nothing while the session holds', () async {
      await OdooSessionManager.verifySession();
      expect(endedCalls, 0);
    });

    test('does nothing when the server cannot be reached', () async {
      odoo.sessionInfo = _Answer.drop;

      await OdooSessionManager.verifySession();
      expect(endedCalls, 0);
    });

    test('does nothing when no one is signed in', () async {
      SharedPreferences.setMockInitialValues({});
      OdooSessionManager.clearClientCache();

      await OdooSessionManager.verifySession();
      expect(odoo.paths, isEmpty);
      expect(endedCalls, 0);
    });

    test('is asked for on a return from the background only', () {
      var checks = 0;
      final guard = SessionEndedGuard(verify: () async => checks++);

      guard.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(checks, 0);
      guard.didChangeAppLifecycleState(AppLifecycleState.paused);
      guard.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(checks, 1);
    });
  });

  group('the saved accounts', () {
    late SessionService service;

    Map<String, dynamic> account(String database, String sessionId) => {
      'userId': '2',
      'userName': 'Sales User',
      'username': 'sales@example.com',
      'serverUrl': odoo.url,
      'database': database,
      'password': 'secret',
      'sessionId': sessionId,
    };

    setUp(() async {
      service = SessionService.instance;
      service.seedStoredAccountsForTesting([
        account('demo', 'old-sid'),
        account('other', 'other-sid'),
      ]);
      service.setCurrentSessionForTesting(
        await OdooSessionManager.getCurrentSession(),
      );
    });

    test('switching to one whose session the server ended fails, and asks '
        'for a sign-in rather than using the password', () async {
      odoo.sessionInfo = _Answer.sessionExpired;

      await expectLater(
        service.switchToStoredAccount(1),
        throwsA(predicate((e) => '$e'.contains('re-authentication'))),
      );
      expect(odoo.paths, isNot(contains('/web/session/authenticate')));
      expect(service.storedAccounts[1]['needsReauth'], 'true');
      expect(await storedSessionId(), 'old-sid');
      expect(endedCalls, 0);
    });

    test('logout ends the active session under the id Odoo rotated it to, '
        'and the saved accounts it forgets', () async {
      odoo.setCookie = 'session_id=new-sid; HttpOnly; Path=/';
      await readUser();
      odoo.setCookie = null;
      expect(await storedSessionId(), 'new-sid');

      await service.logout(showNotice: false);
      await settle(expected: 2);

      expect(
        odoo.destroyed,
        unorderedEquals(['session_id=new-sid', 'session_id=other-sid']),
      );
      expect(service.storedAccounts, isEmpty);
    });

    test('removing a saved account ends its session', () async {
      await service.removeStoredAccount(1);
      await settle(expected: 1);

      expect(odoo.destroyed, ['session_id=other-sid']);
    });

    test('the sign-out for an ended session ends nothing on the server and '
        'keeps the saved accounts', () async {
      await SessionEndedGuard.signOutAndExplain();
      await settle();

      expect(odoo.destroyed, isEmpty);
      expect(await OdooSessionManager.getCurrentSession(), isNull);
      expect(service.currentSession, isNull);
      expect(service.storedAccounts, hasLength(2));
    });
  });
}
