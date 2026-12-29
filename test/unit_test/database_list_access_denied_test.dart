import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobo_sales/services/odoo_api_service.dart';

/// Odoo's answer to `/web/database/list` with `list_db = False`.
const _accessDenied =
    '{"jsonrpc": "2.0", "id": null, "error": {"code": 200, '
    '"message": "Odoo Server Error", "data": '
    '{"name": "odoo.exceptions.AccessDenied", "message": '
    '"Database management functions blocked, admin disabled database '
    'listing."}}}';

/// Answers every request with [body], as a server would with HTTP 200.
///
/// The app keeps one client for all its requests, so the answer is read for each
/// request and not when the client is made.
class _Server extends HttpOverrides {
  static String body = '';

  @override
  HttpClient createHttpClient(SecurityContext? context) => _Client();
}

class _Client implements HttpClient {
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _Request(_Server.body);

  /// The rest is property setters and `close()`, none of which matter here.
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Request implements HttpClientRequest {
  _Request(this.body);

  final String body;

  @override
  final HttpHeaders headers = _Headers();

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.drain<void>();

  @override
  Future<HttpClientResponse> close() async => _Response(body);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Headers implements HttpHeaders {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Response extends Stream<List<int>> implements HttpClientResponse {
  _Response(this.body);

  final String body;

  @override
  int get statusCode => 200;

  @override
  String get reasonPhrase => 'OK';

  @override
  int get contentLength => -1;

  @override
  bool get isRedirect => false;

  @override
  List<RedirectInfo> get redirects => const [];

  @override
  bool get persistentConnection => false;

  @override
  final HttpHeaders headers = _Headers();

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream.value(utf8.encode(body)).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  HttpOverrides? previousOverrides;

  setUp(() {
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = _Server();
  });
  tearDown(() => HttpOverrides.global = previousOverrides);

  group('OdooApiService.listDatabasesForUrl', () {
    test('reads a hidden list (`list_db = False`) as access denied', () async {
      _Server.body = _accessDenied;

      await expectLater(
        OdooApiService().listDatabasesForUrl('https://erp.example.com'),
        throwsA(
          predicate((e) => e.toString().contains('ACCESS_DENIED_DB_LIST')),
        ),
      );
    });

    test('still reads a server without databases as an empty list', () async {
      _Server.body = '{"jsonrpc": "2.0", "id": null, "result": []}';

      expect(
        await OdooApiService().listDatabasesForUrl('https://erp.example.com'),
        isEmpty,
      );
    });
  });
}
