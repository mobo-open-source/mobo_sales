import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobo_sales/providers/login_provider.dart';
import 'package:mobo_sales/services/auth_service.dart';
import 'package:mobo_sales/services/odoo_server_database.dart';
import 'package:mobo_sales/services/odoo_session_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// An Odoo server that hides its database list but picks a database itself
/// (`db_name`, single-database `dbfilter`): its login form signs anyone in on
/// `picked`, as user 7.
class _FakeOdoo {
  bool refuse = false;
  bool twoFactor = false;

  late HttpServer _server;

  /// `METHOD path` of every request, in order.
  final requests = <String>[];

  /// `Cookie` header of every `get_session_info` request.
  final sessionInfoCookies = <String?>[];

  String get url => 'http://127.0.0.1:${_server.port}';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    unawaited(_server.forEach(_handle));
  }

  Future<void> stop() => _server.close(force: true);

  int count(String request) => requests.where((r) => r == request).length;

  Future<void> _handle(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();
    final path = request.uri.path;
    requests.add('${request.method} $path');
    final response = request.response;

    if (path == '/web/login') {
      if (request.method == 'GET') {
        response
          ..headers.contentType = ContentType.html
          ..headers.add('set-cookie', 'session_id=page-sid; Path=/')
          ..write(
            '<form><input type="hidden" name="csrf_token" value="tok"/></form>',
          );
      } else if (refuse) {
        response
          ..headers.contentType = ContentType.html
          ..write('<p class="alert alert-danger">Wrong login/password</p>');
      } else {
        response
          ..statusCode = HttpStatus.seeOther
          ..headers.set('location', twoFactor ? '/web/login/totp' : '/odoo')
          ..headers.add('set-cookie', 'session_id=form-sid; Path=/');
      }
      await response.close();
      return;
    }

    final json = body.isEmpty ? <String, dynamic>{} : jsonDecode(body);
    final params = (json is Map ? json['params'] : null) as Map? ?? {};
    dynamic result;
    switch (path) {
      case '/web/session/get_session_info':
        sessionInfoCookies.add(request.headers.value('cookie'));
        result = {
          'uid': 7,
          'is_system': false,
          'user_context': {'lang': 'en_US', 'tz': 'UTC'},
          'db': 'picked',
          'server_version': '18.0',
          'server_version_info': [18, 0, 0],
          'name': 'Light',
          'username': 'light',
          'partner_id': 9,
          'company_id': 1,
        };
      case '/web/webclient/version_info':
        result = {
          'server_version': '18.0',
          'server_version_info': [18, 0, 0, 'final', 0, ''],
        };
      case '/web/dataset/call_kw':
        final model = params['model'];
        final method = params['method'];
        if (model == 'ir.model.data' && method == 'check_object_reference') {
          result = ['ir.ui.menu', 42];
        } else if (model == 'res.users' && method == 'has_group') {
          result = true;
        } else if (model == 'res.users' && method == 'read') {
          result = [
            {
              'id': 7,
              'company_id': [1, 'Co'],
              'company_ids': [1],
            },
          ];
        } else if (model == 'ir.config_parameter') {
          result = false;
        } else {
          result = [];
        }
      default:
        result = {};
    }

    response
      ..headers.contentType = ContentType.json
      ..write(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': json is Map ? json['id'] : null,
          'result': result,
        }),
      );
    await response.close();
  }
}

class _NoContext extends Fake implements BuildContext {}

/// A server that picks its own database is signed into once: the session its
/// login form opens is the app's sign-in. Signing in again by name would show
/// the phone twice in Odoo's Devices list.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The test binding answers every HTTP request with 400; these tests talk to a
  // server on the loopback interface.
  setUpAll(() => HttpOverrides.global = null);

  late _FakeOdoo odoo;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    OdooSessionManager.clearClientCache();
    odoo = _FakeOdoo();
    await odoo.start();
  });
  tearDown(() => odoo.stop());

  LoginProvider provider() => LoginProvider(authService: AuthService())
    ..urlController.text = odoo.url
    ..emailController.text = 'light'
    ..passwordController.text = 'secret'
    ..serverPicksDatabase = true;

  group('login on a server that picks its own database', () {
    test(
      'signs in once, through the login form, and keeps that session',
      () async {
        final login = provider();

        expect(await login.login(_NoContext()), isTrue);

        expect(odoo.count('POST /web/login'), 1);
        expect(odoo.count('POST /web/session/authenticate'), 0);
        expect(odoo.count('POST /web/session/destroy'), 0);
        expect(
          odoo.sessionInfoCookies,
          everyElement(contains('session_id=form-sid')),
        );

        expect(login.database, 'picked');
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('sessionId'), 'form-sid');
        expect(prefs.getString('database'), 'picked');
        final session = await OdooSessionManager.getCurrentSession();
        expect(session?.sessionId, 'form-sid');
        expect(session?.database, 'picked');
        expect(await OdooServerDatabase.rememberedDatabase(odoo.url), 'picked');
      },
    );

    test("shows Odoo's refusal", () async {
      odoo.refuse = true;
      final login = provider();

      expect(await login.login(_NoContext()), isFalse);

      expect(
        login.errorMessage,
        'Incorrect email or password. Please check your login credentials.',
      );
      expect(odoo.count('POST /web/session/authenticate'), 0);
      expect(await OdooSessionManager.getCurrentSession(), isNull);
    });

    test(
      'asks for the two-factor code on the half-signed-in session',
      () async {
        odoo.twoFactor = true;

        await expectLater(
          provider().signInOnServerDatabase(
            serverUrl: odoo.url,
            login: 'light',
            password: 'secret',
          ),
          throwsA(
            isA<ServerDatabaseTwoFactorRequired>().having(
              (e) => e.sessionId,
              'sessionId',
              'form-sid',
            ),
          ),
        );
        expect(odoo.count('POST /web/session/destroy'), 0);
      },
    );
  });

  group('adding an account on a server that picks its own database', () {
    test(
      'keeps the login-form session and leaves the current account',
      () async {
        SharedPreferences.setMockInitialValues({
          'isLoggedIn': true,
          'sessionId': 'current-sid',
          'userLogin': 'current',
          'password': 'pw',
          'serverUrl': 'https://other.example.com',
          'database': 'other',
          'userId': 2,
        });

        final added = await OdooSessionManager.signInOnServerDatabase(
          serverUrl: odoo.url,
          username: 'light',
          password: 'secret',
        );

        expect(added.sessionId, 'form-sid');
        expect(added.database, 'picked');
        expect(added.userId, 7);
        expect(added.userName, 'Light');
        expect(added.password, 'secret');
        expect(added.selectedCompanyId, 1);
        // As a sign-in by name reports it: odoo_rpc keeps the major number.
        expect(added.serverVersion, '18');

        expect(odoo.count('POST /web/login'), 1);
        expect(odoo.count('POST /web/session/authenticate'), 0);
        expect(odoo.count('POST /web/session/destroy'), 0);
        expect(await OdooServerDatabase.rememberedDatabase(odoo.url), 'picked');

        final current = await OdooSessionManager.getCurrentSession();
        expect(current?.sessionId, 'current-sid');
      },
    );
  });
}
