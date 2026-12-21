import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:odoo_rpc/odoo_rpc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'package:flutter_inappwebview/flutter_inappwebview.dart' as webview;
import '../utils/odoo_binary.dart';
import '../utils/odoo_version.dart';
import '../utils/database_expiry.dart';
import 'device_user_agent.dart';
import 'odoo_server_database.dart';
import 'sales_access.dart';

/// Value object that holds all data for an active Odoo user session.
class OdooSessionModel {
  final String sessionId;
  final String userLogin;
  final String password;
  final String serverUrl;
  final String database;
  final int? userId;
  final String? userName;
  final DateTime? expiresAt;
  final int? selectedCompanyId;
  final List<int> allowedCompanyIds;
  final String? serverVersion;

  OdooSessionModel({
    required this.sessionId,
    required this.userLogin,
    required this.password,
    required this.serverUrl,
    required this.database,
    this.userId,
    this.userName,
    this.expiresAt,
    this.selectedCompanyId,
    this.allowedCompanyIds = const [],
    this.serverVersion,
  });

  /// Whether this session knows its user and its Odoo version — everything
  /// the app needs to tell whose session it is and which Odoo it talks to.
  /// Every sign-in sets both; a session missing either was stored incompletely.
  bool get isComplete =>
      userId != null && serverVersion != null && serverVersion!.isNotEmpty;

  OdooSession get odooSession {
    return OdooSession(
      id: sessionId,
      userId: userId ?? 0,
      partnerId: 0,
      userLogin: userLogin,
      userName: userName ?? '',
      userLang: '',
      userTz: '',
      isSystem: false,
      dbName: database,
      serverVersion: serverVersion ?? '',
      companyId: selectedCompanyId ?? 0,
      allowedCompanies: allowedCompanyIds
          .map((id) => Company(id: id, name: 'Company $id'))
          .toList(),
    );
  }

  factory OdooSessionModel.fromOdooSession(
    OdooSession session,
    String userLogin,
    String password,
    String serverUrl,
    String database,
  ) {
    return OdooSessionModel(
      sessionId: session.id,
      userLogin: userLogin,
      password: password,
      serverUrl: serverUrl,
      database: database,
      userId: session.userId,
      userName: session.userName,

      expiresAt: DateTime.now().add(const Duration(hours: 24)),
      serverVersion: session.serverVersion,
    );
  }

  /// Returns a copy of this session with the specified fields replaced.
  OdooSessionModel copyWith({
    String? sessionId,
    String? userLogin,
    String? password,
    String? serverUrl,
    String? database,
    int? userId,
    String? userName,
    DateTime? expiresAt,
    int? selectedCompanyId,
    List<int>? allowedCompanyIds,
    String? serverVersion,
  }) {
    return OdooSessionModel(
      sessionId: sessionId ?? this.sessionId,
      userLogin: userLogin ?? this.userLogin,
      password: password ?? this.password,
      serverUrl: serverUrl ?? this.serverUrl,
      database: database ?? this.database,
      userId: userId ?? this.userId,
      userName: userName ?? this.userName,
      expiresAt: expiresAt ?? this.expiresAt,
      selectedCompanyId: selectedCompanyId ?? this.selectedCompanyId,
      allowedCompanyIds: allowedCompanyIds ?? this.allowedCompanyIds,
      serverVersion: serverVersion ?? this.serverVersion,
    );
  }

  /// Persists this session to `SharedPreferences`.
  ///
  /// A session without its user never overwrites the stored user id: such an
  /// object can only have been read back while another save was half-way
  /// through, and writing it would delete the id that save had just stored.
  /// Signing out removes the id (see [OdooSessionManager.logout]).
  Future<void> saveToPrefs() async {
    final prefs = await SharedPreferences.getInstance();

    final biometricEnabled = prefs.getBool('biometric_enabled');

    await prefs.setString('sessionId', sessionId);
    await prefs.setString('userLogin', userLogin);
    await prefs.setString('password', password);
    await prefs.setString('database', database);
    await prefs.setString('serverUrl', serverUrl);
    if (userId != null) {
      await prefs.setInt('userId', userId!);
    }
    if (userName != null) {
      await prefs.setString('userName', userName!);
    }
    if (expiresAt != null) {
      await prefs.setString('expiresAt', expiresAt!.toIso8601String());
    }
    if (serverVersion != null) {
      await prefs.setString('serverVersion', serverVersion!);
    }
    if (selectedCompanyId != null) {
      await prefs.setInt('selected_company_id', selectedCompanyId!);
    }
    await prefs.setStringList(
      'selected_allowed_company_ids',
      allowedCompanyIds.map((e) => e.toString()).toList(),
    );
    await prefs.setBool('isLoggedIn', true);

    if (biometricEnabled != null) {
      await prefs.setBool('biometric_enabled', biometricEnabled);
    }
  }

  /// Restores a session from `SharedPreferences`, or returns `null` if none exists.
  static Future<OdooSessionModel?> fromPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final isLoggedIn = prefs.getBool('isLoggedIn') ?? false;

    if (!isLoggedIn) {
      return null;
    }

    final sessionId = prefs.getString('sessionId');
    final userLogin = prefs.getString('userLogin');
    final password = prefs.getString('password');
    final rawServerUrl = prefs.getString('serverUrl');
    final database = prefs.getString('database');
    final userId = prefs.getInt('userId');
    final userName = prefs.getString('userName');
    final expiresAtStr = prefs.getString('expiresAt');
    final serverVersion = prefs.getString('serverVersion');
    final selectedCompanyId = prefs.getInt('selected_company_id');
    final allowedCompanyIds =
        prefs
            .getStringList('selected_allowed_company_ids')
            ?.map((e) => int.tryParse(e) ?? -1)
            .where((e) => e > 0)
            .toList() ??
        [];

    if ([
      sessionId,
      userLogin,
      password,
      rawServerUrl,
      database,
    ].contains(null)) {
      return null;
    }

    String serverUrl = rawServerUrl!.trim();
    while (serverUrl.endsWith('/')) {
      serverUrl = serverUrl.substring(0, serverUrl.length - 1);
    }
    if (!serverUrl.startsWith('http://') && !serverUrl.startsWith('https://')) {
      serverUrl = 'https://$serverUrl';
    }

    final model = OdooSessionModel(
      sessionId: sessionId!,
      userLogin: userLogin!,
      password: password!,
      serverUrl: serverUrl,
      database: database!,
      userId: userId,
      userName: userName,
      expiresAt: expiresAtStr != null ? DateTime.tryParse(expiresAtStr) : null,
      selectedCompanyId: selectedCompanyId,
      allowedCompanyIds: allowedCompanyIds,
      serverVersion: serverVersion,
    );

    return model;
  }
}

/// HTTP client wrapper that enforces an overall timeout on every request,
/// bounding the wait for the server's response (which `connectionTimeout`
/// alone does not) so a stalled response can never hang the UI indefinitely.
///
/// It also sends [DeviceUserAgent.value] as `User-Agent`, so Odoo's Devices
/// list names this phone ("Android Mozilla") as one row rather than
/// "Unknown Unknown".
class _TimeoutHttpClient extends http.BaseClient {
  _TimeoutHttpClient(this._inner, this._timeout);

  final http.Client _inner;
  final Duration _timeout;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    request.headers['User-Agent'] = DeviceUserAgent.value;
    if (OdooSessionManager.shouldSkipSessionRotation(
      OdooSessionManager.cachedServerGeneration,
    )) {
      request.headers.putIfAbsent(
        OdooSessionManager.skipSessionRotationHeader,
        () => '1',
      );
    }

    final response = await _inner.send(request).timeout(_timeout);

    final guarded = http.StreamedResponse(
      response.stream.timeout(
        _timeout,
        onTimeout: (sink) => sink.addError(
          TimeoutException('The server stopped responding', _timeout),
        ),
      ),
      response.statusCode,
      contentLength: response.contentLength,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );

    // Every RPC of the app, whichever helper makes it, passes through here, so
    // this is the one place where Odoo 20's image objects can be turned back
    // into the base64 text the rest of the app reads. See odoo_binary.dart.
    if (_mayCarryBinaryObjects(request, response)) {
      return flattenOdooBinaryResponse(guarded);
    }
    return guarded;
  }

  static bool _mayCarryBinaryObjects(
    http.BaseRequest request,
    http.StreamedResponse response,
  ) {
    return odooResponseMayCarryBinaryObjects(
      method: request.method,
      url: request.url,
      statusCode: response.statusCode,
      generation: OdooSessionManager.cachedServerGeneration,
    );
  }

  /// Deliberately does nothing.
  ///
  /// [OdooSessionManager.ioClient] is a single process-wide transport shared
  /// by every `OdooClient` the app builds, and `OdooClient.close()` closes
  /// whatever http client it was handed. Closing it on behalf of one
  /// discarded client would disable every other caller for the rest of the
  /// process, with each later request failing as
  /// `ClientException: HTTP request failed. Client is already closed.` — a
  /// message that reads like a transport fault and sends everyone off to
  /// check a healthy network. The shared transport's lifetime is the
  /// process's. Clients that build their own http client still close it;
  /// only this shared one is exempt.
  @override
  void close() {}
}

/// The server no longer accepts the active session: it was logged out in
/// Odoo (Preferences → Devices), the password changed, or `db_name` moved the
/// server to another database.
class SessionEndedException implements Exception {
  /// What the user is told.
  static const String userMessage =
      'Your session has expired. Please sign in again.';

  @override
  String toString() => userMessage;
}

/// Manages the low-level Odoo RPC client, session caching, and authentication.
///
/// A session the server has ended is never recovered by signing in again
/// with the saved password: the app signs out instead ([onSessionEnded]).
class OdooSessionManager {
  static final http.BaseClient ioClient = _getHttpClient();

  /// Maximum time to wait for a server response before failing with a
  /// [TimeoutException]. Kept generous because creating a `sale.order` is a
  /// heavy server-side operation, but bounded so the UI never hangs forever.
  static const Duration _requestTimeout = Duration(seconds: 60);

  /// Maximum time to wait while establishing the TCP connection.
  static const Duration _connectionTimeout = Duration(seconds: 30);

  static http.BaseClient _getHttpClient() {
    final HttpClient client = HttpClient()
      ..connectionTimeout = _connectionTimeout
      ..badCertificateCallback =
          ((X509Certificate cert, String host, int port) => true);
    return _TimeoutHttpClient(IOClient(client), _requestTimeout);
  }

  /// The header with which an Odoo 20 client opts out of session rotation.
  ///
  /// Odoo 19 and 20 move a logged-in session to a new id every three hours and
  /// delete the old one two minutes later (`SESSION_ROTATION_INTERVAL` and
  /// `SESSION_DELETION_TIMER`). The new id arrives only in a `Set-Cookie` that
  /// this app, which keeps its own copy of the id, never reads, so the session
  /// would die three hours after login and need a fresh sign-in, which a user
  /// with two-factor authentication cannot do silently. Odoo 20 added this
  /// request header for exactly such clients
  /// (`SESSION_ROTATION_INTERVAL_HEADER_SKIP` in odoo/http/session.py,
  /// "used by the mobile app", per its test). Odoo 19 and older ignore it.
  static const String skipSessionRotationHeader =
      'X-Odoo-Skip-Session-Rotation-Interval';

  /// Whether requests to a server of [generation] should carry
  /// [skipSessionRotationHeader]: Odoo 20 and later, and a server whose version
  /// is not known yet (the header is ignored where it means nothing).
  static bool shouldSkipSessionRotation(int generation) =>
      generation == 0 || generation >= 20;

  /// The desktop Chrome user agent of the two-factor WebView, which signs in
  /// through Odoo's browser login page. Requests the app itself sends carry
  /// [DeviceUserAgent.value] instead.
  static const String USER_AGENT =
      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36";
  static const int _maxAttempts = 3;
  static const Duration _baseDelay = Duration(milliseconds: 500);

  static OdooClient? _cachedClient;
  static OdooSessionModel? _cachedSession;
  static DateTime? _lastAuthTime;
  static const Duration _cacheValidDuration = Duration(minutes: 5);

  static Function(OdooSessionModel)? _onSessionUpdated;
  static Function()? _onSessionCleared;
  static Function(OdooSessionModel)? _onSessionRotated;

  /// Called once the server has ended the active session, to sign the user
  /// out and show the sign-in screen. Registered by the app at start-up.
  static Future<void> Function()? onSessionEnded;

  /// Shared in-flight check, so concurrent failures ask the server once.
  static Future<bool>? _check;

  /// Shared in-flight sign-out, so concurrent failures sign out once.
  static Future<void>? _ending;

  static bool _isRetryableError(Object e) {
    if (e is SocketException) return true;
    if (e is TimeoutException) return true;
    if (e is http.ClientException) return true;

    final es = e.toString().toLowerCase();
    return es.contains('connection reset') ||
        es.contains('timed out') ||
        es.contains('connection refused');
  }

  /// Registers callbacks for session update and clear events.
  ///
  /// [onSessionRotated] gets the active session under the id Odoo rotated it
  /// to: the same account, so nothing has to reload.
  static void setSessionCallbacks({
    Function(OdooSessionModel)? onSessionUpdated,
    Function()? onSessionCleared,
    Function(OdooSessionModel)? onSessionRotated,
  }) {
    _onSessionUpdated = onSessionUpdated;
    _onSessionCleared = onSessionCleared;
    _onSessionRotated = onSessionRotated;
  }

  /// Returns the in-memory session without touching `SharedPreferences`.
  ///
  /// Null until a session has been loaded, so callers that need certainty must
  /// still use [getCurrentSession]; this exists for widgets that have to render
  /// synchronously and can fall back gracefully.
  static OdooSessionModel? get cachedSession => _cachedSession;

  /// Bumped whenever the session in memory is replaced or dropped, so a load
  /// from storage that started earlier cannot put an older session back.
  static int _sessionEpoch = 0;

  /// Makes [session] the one in memory before it is written anywhere.
  ///
  /// A session is saved one preference at a time. Anything that read storage
  /// part-way through a save found the new session id but none of the user,
  /// company or version, kept that, and later saved it over the complete one.
  /// With the complete session in memory first, nothing reads storage while
  /// it is being written.
  static void _adopt(OdooSessionModel session) {
    _sessionEpoch++;
    _cachedSession = session;
  }

  /// Returns the current session from cache or `SharedPreferences`.
  static Future<OdooSessionModel?> getCurrentSession() async {
    final cached = _cachedSession;
    if (cached != null) return cached;
    return _loadSession();
  }

  /// The session stored on the device.
  ///
  /// One stored without its user or version — by an older version of the app,
  /// or by a save interrupted as described at [_adopt] — is completed from the
  /// server with the session it already holds: no password, no second factor.
  /// When the server cannot say, it is used as stored. A load that finishes
  /// after a sign-in, sign-out or switch returns what is in memory instead of
  /// putting the older session back.
  static Future<OdooSessionModel?> _loadSession() async {
    final epoch = _sessionEpoch;
    var session = await OdooSessionModel.fromPrefs();

    OdooSessionModel? completed;
    if (session != null && !session.isComplete) {
      completed = await _completeFromServer(session);
      if (completed != null) session = completed;
    }

    if (epoch != _sessionEpoch) return _cachedSession ?? session;

    _cachedSession = session;
    if (completed != null) {
      try {
        await completed.saveToPrefs();
      } catch (_) {}
    }
    return session;
  }

  /// [stored] with its user, name and Odoo version read from the server, or
  /// null when the server cannot say (offline, or the session has ended).
  static Future<OdooSessionModel?> _completeFromServer(
    OdooSessionModel stored,
  ) async {
    try {
      final info = await getSessionInfo(stored.serverUrl, stored.sessionId);
      final uid = info['uid'];
      if (uid is! int || uid <= 0) return null;

      final version = info['server_version'];
      final name = info['name'];
      int? companyId = stored.selectedCompanyId;
      final companies = info['user_companies'];
      if (companyId == null && companies is Map) {
        final current = companies['current_company'];
        if (current is int) companyId = current;
      }

      return OdooSessionModel(
        sessionId: stored.sessionId,
        userLogin: stored.userLogin,
        password: stored.password,
        serverUrl: stored.serverUrl,
        database: stored.database,
        userId: uid,
        userName: stored.userName ?? (name is String ? name : null),
        expiresAt:
            stored.expiresAt ?? DateTime.now().add(const Duration(hours: 24)),
        selectedCompanyId: companyId,
        allowedCompanyIds: stored.allowedCompanyIds,
        serverVersion: version is String && version.isNotEmpty
            ? version
            : stored.serverVersion,
      );
    } catch (_) {
      return null;
    }
  }

  /// The Odoo generation of the connected server (see [odooGeneration]), or 0
  /// when there is no session or the version cannot be read.
  ///
  /// This is what a capability check such as `odooUsesFormattedReadGroup`
  /// wants: it counts an Odoo 20 pre-release (`19.5a1`) as 20.
  static Future<int> serverGeneration() async {
    final session = await getCurrentSession();
    return odooGeneration(session?.serverVersion);
  }

  /// [serverGeneration] from the session already in memory, for code that
  /// cannot await. 0 until a session has been loaded.
  static int get cachedServerGeneration =>
      odooGeneration(_cachedSession?.serverVersion);

  /// Returns an authenticated `OdooClient`, building one from the cached session if needed.
  static Future<OdooClient?> getClient() async {
    final session = await getCurrentSession();
    if (session == null) {
      return null;
    }

    if (_cachedClient != null &&
        _lastAuthTime != null &&
        DateTime.now().difference(_lastAuthTime!) < _cacheValidDuration) {
      return _cachedClient;
    }

    final client = OdooClient(
      session.serverUrl,
      httpClient: ioClient,
      sessionId: session.odooSession,
    );

    bool sessionRestored = session.sessionId.isNotEmpty;
    if (sessionRestored) {}

    try {
      if (!sessionRestored && session.sessionId.isEmpty) {
        for (int attempt = 1; attempt <= _maxAttempts; attempt++) {
          try {
            await client.authenticate(
              session.database,
              session.userLogin,
              session.password,
            );
            break;
          } catch (e) {
            if (e is FormatException && e.toString().contains('<html>')) {
              throw Exception(
                'Server returned HTML instead of JSON. Please check server URL and ensure Odoo is running.',
              );
            }

            if (attempt >= _maxAttempts || !_isRetryableError(e)) rethrow;
            final delay = _baseDelay * attempt;
            await Future.delayed(delay);
          }
        }
      } else {
        if (!sessionRestored) {
        } else {}
      }

      if (client.sessionId != null) {}

      _cachedClient = client;
      _lastAuthTime = DateTime.now();

      return client;
    } catch (e) {
      _cachedClient = null;
      _lastAuthTime = null;

      if (e.toString().contains(
        "type 'Null' is not a subtype of type 'Map<String, dynamic>'",
      )) {
        return client;
      }

      rethrow;
    }
  }

  /// Authenticates with credentials and saves the session to preferences.
  static Future<bool> loginAndSaveSession({
    required String serverUrl,
    required String database,
    required String userLogin,
    required String password,
  }) async {
    if (!serverUrl.startsWith('http://') && !serverUrl.startsWith('https://')) {
      throw Exception(
        'Invalid server URL format. Please include http:// or https://',
      );
    }

    try {
      final sessionModel = await authenticate(
        serverUrl: serverUrl,
        database: database,
        username: userLogin,
        password: password,
      );

      if (sessionModel == null) {
        return false;
      }

      _adopt(sessionModel);
      await sessionModel.saveToPrefs();

      if (_onSessionUpdated != null) {
        _onSessionUpdated!(sessionModel);
      }

      return true;
    } on DatabaseExpiredException {
      rethrow;
    } catch (e) {
      if (e is DatabaseExpiredException) rethrow;

      if (e is FormatException && e.toString().contains('<html>')) {
        throw Exception(
          'Server returned HTML instead of JSON. Please check server URL and ensure Odoo is running.',
        );
      }

      if (e is SalesAccessException) rethrow;

      final errorStr = e.toString().toLowerCase();
      if (errorStr.contains('mfa') ||
          errorStr.contains('two factor') ||
          errorStr.contains('2fa') ||
          errorStr.contains('totp') ||
          errorStr.contains('verification code required')) {
        rethrow;
      }

      return false;
    }
  }

  /// Clears all session preferences and invalidates the cached client.
  static Future<void> logout() async {
    final prefs = await SharedPreferences.getInstance();

    const keysToRemove = <String>[
      'isLoggedIn',
      'sessionId',
      'userLogin',
      'password',
      'serverUrl',
      'database',
      'userId',
      'userName',
      'expiresAt',
      'serverVersion',
    ];
    for (final k in keysToRemove) {
      await prefs.remove(k);
    }

    try {
      await webview.CookieManager.instance().deleteAllCookies().timeout(
        const Duration(seconds: 3),
      );
    } catch (e) {}

    clearClientCache();
    _cachedSession = null;

    if (_onSessionCleared != null) {
      _onSessionCleared!();
    }
  }

  /// Invalidates the in-memory client and session cache, so that a load from
  /// storage already under way does not bring the session back.
  static void clearClientCache() {
    _cachedClient = null;
    _lastAuthTime = null;
    _cachedSession = null;
    _check = null;
    _ending = null;
    _sessionEpoch++;
  }

  /// Saves [sessionModel] to preferences and resets the client cache.
  ///
  /// The session is in memory before it is written, so nothing reads storage
  /// part-way through the save.
  static Future<void> updateSession(OdooSessionModel sessionModel) async {
    try {
      clearClientCache();
      _adopt(sessionModel);

      await sessionModel.saveToPrefs();

      if (_onSessionUpdated != null) {
        _onSessionUpdated!(sessionModel);
      }
    } catch (e) {
      rethrow;
    }
  }

  /// Authenticates using an existing [sessionId] without re-entering credentials.
  ///
  /// False when the server does not accept [sessionId]; throws when the
  /// server cannot be reached.
  static Future<bool> loginWithSessionId({
    required String serverUrl,
    required String database,
    required String userLogin,
    required String password,
    required String sessionId,
    Map<String, dynamic>? sessionInfo,
  }) async {
    try {
      String normalizedUrl = serverUrl.trim();
      if (!normalizedUrl.startsWith('http://') &&
          !normalizedUrl.startsWith('https://')) {
        normalizedUrl = 'https://$normalizedUrl';
      }
      if (normalizedUrl.endsWith('/')) {
        normalizedUrl = normalizedUrl.substring(0, normalizedUrl.length - 1);
      }
      if (normalizedUrl.endsWith('/odoo')) {
        normalizedUrl = normalizedUrl.substring(0, normalizedUrl.length - 5);
      }

      final Map<String, dynamic> info =
          sessionInfo ?? await getSessionInfo(normalizedUrl, sessionId);

      if (info['uid'] == null || info['uid'] is bool) {
        throw Exception('Failed to get valid session info');
      }

      // The session info is in hand (the web view's, after a code was
      // accepted, or the one just fetched): the expiry is read from it, with no
      // request of its own, before anything is saved or cached.
      if (DatabaseExpiry.hasExpired(info['expiration_date'])) {
        throw const DatabaseExpiredException();
      }

      final int userId = info['uid'] is int
          ? info['uid']
          : int.parse(info['uid'].toString());
      final String serverVersion = info['server_version']?.toString() ?? '17.0';

      // Before a session is saved: a user without Sales access leaves no trace.
      await requireSalesAccess(
        url: normalizedUrl,
        sessionId: sessionId,
        database: database,
        userId: userId,
        serverVersion: serverVersion,
      );

      final userInfo = await _fetchUserCompanies(
        userId,
        url: normalizedUrl,
        sessionId: sessionId,
        database: database,
      );
      int? selectedCompanyId = userInfo['company_id'];
      List<int> allowedCompanyIds =
          (userInfo['company_ids'] as List<int>?) ?? [];

      selectedCompanyId ??= info['company_id'];
      if (allowedCompanyIds.isEmpty) {
        allowedCompanyIds = [selectedCompanyId ?? 1];
      }

      final client = OdooClient(
        normalizedUrl,
        httpClient: ioClient,
        sessionId: OdooSession(
          id: sessionId,
          userId: userId,
          partnerId: 0,
          userLogin: userLogin,
          userName: info['name'] ?? userLogin,
          userLang: '',
          userTz: '',
          isSystem: false,
          dbName: database,
          serverVersion: serverVersion,
          companyId: selectedCompanyId ?? 0,
          allowedCompanies: [],
        ),
      );

      final sessionModel = OdooSessionModel(
        sessionId: sessionId,
        userLogin: userLogin,
        password: password,
        serverUrl: normalizedUrl,
        database: database,
        userId: userId,
        userName: info['name'] ?? userLogin,
        expiresAt: DateTime.now().add(const Duration(hours: 24)),
        selectedCompanyId: selectedCompanyId,
        allowedCompanyIds: allowedCompanyIds,
        serverVersion: serverVersion,
      );

      _adopt(sessionModel);
      _cachedClient = client;
      _lastAuthTime = DateTime.now();
      await sessionModel.saveToPrefs();

      _onSessionUpdated?.call(sessionModel);

      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('isLoggedIn', true);
      await OdooServerDatabase.rememberDatabase(normalizedUrl, database);

      return true;
    } catch (e) {
      if (e is DatabaseExpiredException) rethrow;
      if (e is SalesAccessException) rethrow;
      // Unreachable says nothing about the session: the caller reports it
      // rather than asking for a new sign-in.
      if (_isUnreachable(e)) rethrow;
      return false;
    }
  }

  /// A [SalesRpc] that talks to [url] as [sessionId]: one POST per call, the
  /// whole JSON-RPC reply handed back — including an `error`, which carries the
  /// server's own exception name and message — and a throw only when the server
  /// cannot be reached.
  static SalesRpc _salesRpc(String url, String sessionId) {
    return (model, method, args) async {
      final res = await ioClient
          .post(
            Uri.parse('$url/web/dataset/call_kw'),
            headers: {
              'Content-Type': 'application/json',
              'Accept': 'application/json',
              'X-Requested-With': 'XMLHttpRequest',
              'User-Agent': DeviceUserAgent.value,
              'Origin': url,
              'Referer': '$url/web',
              'Cookie': 'session_id=$sessionId',
              'X-Openerp-Session-Id': sessionId,
            },
            body: jsonEncode(
              jsonRpcEnvelope({
                'model': model,
                'method': method,
                'args': args,
                'kwargs': <String, dynamic>{},
              }),
            ),
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) {
        throw Exception('RPC Session Error ${res.statusCode}');
      }
      final body = jsonDecode(res.body);
      return body is Map<String, dynamic> ? body : <String, dynamic>{};
    };
  }

  /// Throws a [SalesAccessException] unless the Sales module is installed on
  /// the server and the user [userId], signed in with [sessionId], belongs to
  /// the Sales group (see [SalesAccess]).
  ///
  /// [SalesAccessStatus.unverified] throws too, so an account is never let in
  /// on a guess.
  static Future<void> requireSalesAccess({
    required String url,
    required String sessionId,
    required String database,
    required int userId,
    required String serverVersion,
  }) async {
    final status = await SalesAccess.check(
      majorVersion: parseMajorVersion(serverVersion),
      userId: userId,
      rpc: _salesRpc(url, sessionId),
    ).catchError((_) => SalesAccessStatus.unverified);
    final problem = SalesAccessException.from(status);
    if (problem != null) throw problem;
  }

  /// Why the session saved on this device may no longer use the app, or null
  /// when it may.
  ///
  /// For the app start, where a user whose Sales access was taken away since
  /// the last sign-in — or whose database lost the Sales module — must not
  /// walk straight back in. Only a definite answer is a problem: no network,
  /// an expired session or a server error returns null and leaves the user
  /// where they were, as the app does offline everywhere else.
  static Future<SalesAccessException?> currentSessionAccessProblem({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    try {
      final session = await getCurrentSession();
      final userId = session?.userId;
      if (session == null || userId == null) return null;
      final status = await SalesAccess.check(
        majorVersion: parseMajorVersion(session.serverVersion ?? ''),
        userId: userId,
        rpc: _salesRpc(session.serverUrl, session.sessionId),
      ).timeout(timeout);
      if (status == SalesAccessStatus.unverified) return null;
      return SalesAccessException.from(status);
    } catch (_) {
      return null;
    }
  }

  /// Whether the database behind the session saved on this device has expired.
  ///
  /// For the app start and the return to the app, where a subscription that
  /// ran out since the last sign-in must not be walked straight back into. Only
  /// a definite "expired" is true: no session, no network, a slow server or an
  /// answer nobody expected is false and leaves the user where they were.
  static Future<bool> currentSessionDatabaseExpired({
    Duration timeout = DatabaseExpiry.probeTimeout,
  }) async {
    try {
      final session = await getCurrentSession();
      final userId = session?.userId;
      if (session == null || userId == null) return false;
      final client = OdooClient(
        session.serverUrl,
        httpClient: ioClient,
        sessionId: OdooSession(
          id: session.sessionId,
          userId: userId,
          partnerId: 0,
          userLogin: session.userLogin,
          userName: session.userName ?? session.userLogin,
          userLang: '',
          userTz: '',
          isSystem: false,
          dbName: session.database,
          serverVersion: session.serverVersion ?? '',
          companyId: session.selectedCompanyId ?? 0,
          allowedCompanies: [],
        ),
      );
      return await DatabaseExpiry.isExpired(client, timeout: timeout);
    } catch (_) {
      return false;
    }
  }

  /// Fetches session metadata from the Odoo server for the given [sessionId].
  static Future<Map<String, dynamic>> getSessionInfo(
    String url,
    String sessionId,
  ) async {
    for (int attempt = 1; attempt <= _maxAttempts; attempt++) {
      try {
        final response = await ioClient.post(
          Uri.parse('$url/web/session/get_session_info'),
          headers: {
            'Content-Type': 'application/json',
            'Accept': 'application/json',
            'X-Requested-With': 'XMLHttpRequest',
            'User-Agent': DeviceUserAgent.value,
            'Origin': url,
            'Referer': '$url/web',
            'Cookie': 'session_id=$sessionId',
          },
          body: jsonEncode({
            "jsonrpc": "2.0",
            "method": "call",
            "params": {},
            "id": 1,
          }),
        );

        if (response.statusCode != 200) {
          throw Exception('Failed to get session info: ${response.statusCode}');
        }

        final data = jsonDecode(response.body);
        if (data['error'] != null) {
          throw Exception(data['error']['message'] ?? 'Session info error');
        }
        return Map<String, dynamic>.from(data['result']);
      } catch (e) {
        if (attempt >= _maxAttempts || !_isRetryableError(e)) rethrow;
        await Future.delayed(_baseDelay * attempt);
      }
    }
    throw Exception('getSessionInfo failed after $_maxAttempts attempts');
  }

  /// Executes an RPC `call_kw` request authenticated by [sessionId].
  /// [payload] as the body Odoo's `/web/dataset/call_kw` accepts.
  ///
  /// The route reads its arguments from the `params` of a JSON-RPC request, so
  /// a bare `{model, method, args, kwargs}` reaches it with no arguments at all
  /// and fails. A payload that already carries `params` is a whole request and
  /// is sent as it is.
  @visibleForTesting
  static Map<String, dynamic> jsonRpcEnvelope(Map<String, dynamic> payload) {
    if (payload.containsKey('params')) return payload;
    return {
      'jsonrpc': '2.0',
      'method': 'call',
      'params': payload,
      'id': DateTime.now().millisecondsSinceEpoch,
    };
  }

  static Future<dynamic> callKwWithSession({
    required String url,
    required String sessionId,
    required Map<String, dynamic> payload,
  }) async {
    for (int attempt = 1; attempt <= _maxAttempts; attempt++) {
      try {
        final res = await ioClient.post(
          Uri.parse('$url/web/dataset/call_kw'),
          headers: {
            'Content-Type': 'application/json',
            'Accept': 'application/json',
            'X-Requested-With': 'XMLHttpRequest',
            'User-Agent': DeviceUserAgent.value,
            'Origin': url,
            'Referer': '$url/web',
            'Cookie': 'session_id=$sessionId',
            'X-Openerp-Session-Id': sessionId,
          },
          body: jsonEncode(jsonRpcEnvelope(payload)),
        );

        if (res.statusCode != 200) {
          throw Exception('RPC Session Error ${res.statusCode}: ${res.body}');
        }

        final data = jsonDecode(res.body);
        if (data['error'] != null) {
          throw Exception(data['error']['message'] ?? 'RPC Session Error');
        }
        return data['result'];
      } catch (e) {
        if (attempt >= _maxAttempts || !_isRetryableError(e)) rethrow;
        await Future.delayed(_baseDelay * attempt);
      }
    }
    throw Exception('callKwWithSession failed after $_maxAttempts attempts');
  }

  /// Parses the major version number from an Odoo [version] string.
  static int parseMajorVersion(String version) => odooMajorVersion(version);

  /// Whether the version odoo_rpc [reported] has lost what [odooGeneration]
  /// needs.
  ///
  /// `OdooSession.serverVersion` is only the first element of the server's
  /// `server_version_info`, as text. An Odoo 20 pre-release, which identifies
  /// itself as `19.5a1`, therefore arrives as `19` and would be taken for Odoo
  /// 19. Only 19 is ambiguous: 17 and 18 have no point release that changes what
  /// the app may call, and 20 and later report themselves whole.
  static bool serverVersionNeedsRefinement(String reported) =>
      odooMajorVersion(reported) == 19 && !reported.contains('.');

  /// The version string in a `/web/webclient/version_info` reply (`19.5a1`),
  /// the release series (`19.5`) when the string is missing, or null.
  static String? parseVersionInfoReply(dynamic reply) {
    final result = reply is Map ? reply['result'] : null;
    if (result is! Map) return null;
    for (final key in const ['server_version', 'server_serie']) {
      final value = result[key];
      if (value is String && value.trim().isNotEmpty) return value.trim();
    }
    return null;
  }

  /// The server's full version string, or [reported] when it is already good
  /// enough or the server does not say. See [serverVersionNeedsRefinement].
  ///
  /// `/web/webclient/version_info` needs no session and exists, unchanged, from
  /// Odoo 17 to 20.
  static Future<String> _refineServerVersion(
    String url,
    String reported,
  ) async {
    if (!serverVersionNeedsRefinement(reported)) return reported;
    try {
      final response = await ioClient
          .post(
            Uri.parse('$url/web/webclient/version_info'),
            headers: {
              'Content-Type': 'application/json',
              'Accept': 'application/json',
              'User-Agent': DeviceUserAgent.value,
            },
            body: jsonEncode({
              'jsonrpc': '2.0',
              'method': 'call',
              'params': {},
              'id': 1,
            }),
          )
          .timeout(const Duration(seconds: 10));
      if (response.statusCode == 200) {
        final full = parseVersionInfoReply(jsonDecode(response.body));
        if (full != null) return full;
      }
    } catch (_) {}
    return reported;
  }

  /// Authenticates against Odoo and returns a populated [OdooSessionModel].
  ///
  /// The database-expiry check lives here rather than in
  /// `loginAndSaveSession`, because adding and switching accounts
  /// authenticate directly; guarding only the former would let an expired
  /// database back in through the account switcher.
  static Future<OdooSessionModel?> authenticate({
    required String serverUrl,
    required String database,
    required String username,
    required String password,
    bool autoLoadCompanies = true,
  }) async {
    if (serverUrl.isEmpty || database.isEmpty || username.isEmpty) {
      throw Exception('Invalid login parameters');
    }

    String normalizedUrl = serverUrl.trim();
    if (!normalizedUrl.startsWith('http://') &&
        !normalizedUrl.startsWith('https://')) {
      normalizedUrl = 'https://$normalizedUrl';
    }
    if (normalizedUrl.endsWith('/')) {
      normalizedUrl = normalizedUrl.substring(0, normalizedUrl.length - 1);
    }
    if (normalizedUrl.endsWith('/odoo')) {
      normalizedUrl = normalizedUrl.substring(0, normalizedUrl.length - 5);
    }

    final client = OdooClient(normalizedUrl, httpClient: ioClient);

    for (int attempt = 1; attempt <= _maxAttempts; attempt++) {
      try {
        OdooSession? odooSession;
        try {
          odooSession = await client.authenticate(database, username, password);
        } catch (e) {
          if (e.toString().contains(
            "type 'Null' is not a subtype of type 'Map<String, dynamic>'",
          )) {
            try {
              // Reached when odoo_rpc cannot read the reply: Odoo answers
              // `{'uid': None}` (no `user_context`) to a user who still owes a
              // second factor, which is Odoo 19 and 20 behaviour alike. Goes
              // through ioClient like every other call, so a self-signed
              // certificate that the first attempt accepted is accepted here.
              final uri = Uri.parse('$normalizedUrl/web/session/authenticate');
              final response = await ioClient
                  .post(
                    uri,
                    headers: {'Content-Type': 'application/json'},
                    body: jsonEncode({
                      'jsonrpc': '2.0',
                      'method': 'call',
                      'params': {
                        'db': database,
                        'login': username,
                        'password': password,
                      },
                      'id': DateTime.now().millisecondsSinceEpoch,
                    }),
                  )
                  .timeout(_requestTimeout);

              if (response.statusCode == 200) {
                final authBody = jsonDecode(response.body);
                final result = authBody['result'];
                final error = authBody['error'];

                if (error != null) {
                  throw Exception(error['message'] ?? 'Authentication error');
                }

                if (result != null) {
                  var uid = result['uid'];
                  if (uid is bool) uid = null;

                  // No uid, and no error: the password was right but the user
                  // still owes a second factor. Said before looking for a
                  // session cookie, so the login screens always get the
                  // "two factor" signal they route to the TOTP page on.
                  if (uid == null) {
                    throw Exception('two factor authentication required');
                  }

                  String? sessionId;
                  if (result['session_id'] != null) {
                    sessionId = result['session_id'];
                  } else if (response.headers['set-cookie'] != null) {
                    final cookies = response.headers['set-cookie']!;
                    final sessionMatch = RegExp(
                      r'session_id=([^;]+)',
                    ).firstMatch(cookies);
                    sessionId = sessionMatch?.group(1);
                  }

                  if (sessionId != null) {
                    odooSession = OdooSession(
                      id: sessionId,
                      userId: uid,
                      partnerId: result['partner_id'] ?? 0,
                      userLogin: result['username'] ?? username,
                      userName: result['name'] ?? '',
                      userLang: result['user_context']?['lang'] ?? 'en_US',
                      userTz: result['user_context']?['tz'] ?? 'UTC',
                      isSystem: result['is_system'] ?? false,
                      dbName: result['db'] ?? database,
                      serverVersion: result['server_version'] ?? '',
                      companyId: result['company_id'] ?? 0,
                      allowedCompanies: [],
                    );
                  } else {
                    throw Exception('No session_id found in auth response');
                  }
                } else {
                  throw Exception('Authentication returned null result');
                }
              }
            } catch (manualEx) {
              rethrow;
            }
          }

          if (odooSession == null) rethrow;
        }

        return await _signedInSessionModel(
          normalizedUrl: normalizedUrl,
          database: database,
          username: username,
          password: password,
          odooSession: odooSession,
          autoLoadCompanies: autoLoadCompanies,
        );
      } on DatabaseExpiredException {
        rethrow;
      } catch (e) {
        // Neither retried nor read as anything else: it is a definite answer.
        if (e is DatabaseExpiredException) rethrow;
        if (e is SalesAccessException) rethrow;

        if (e is FormatException && e.toString().contains('<html>')) {
          throw Exception(
            'Server returned HTML instead of JSON. Please check server URL.',
          );
        }

        if (e.toString().toLowerCase().contains('access denied') ||
            e.toString().toLowerCase().contains('wrong login/password') ||
            e.toString().toLowerCase().contains('invalid database')) {
          rethrow;
        }

        if (attempt < _maxAttempts && _isRetryableError(e)) {
          final delay = _baseDelay * attempt;
          await Future.delayed(delay);
          continue;
        }

        rethrow;
      }
    }
    throw Exception('Authentication failed after $_maxAttempts attempts');
  }

  /// What [authenticate] does once Odoo has accepted the password and
  /// [odooSession] is signed in: the expiry check, companies, the full server
  /// version and the Sales access check, then the session model, which is
  /// not made current.
  static Future<OdooSessionModel> _signedInSessionModel({
    required String normalizedUrl,
    required String database,
    required String username,
    required String password,
    required OdooSession odooSession,
    required bool autoLoadCompanies,
  }) async {
    // The first thing after the password is accepted: an expired database
    // is refused before a company is loaded, a session is built or the
    // caller can store, save or switch to anything.
    final signedIn = OdooClient(
      normalizedUrl,
      httpClient: ioClient,
      sessionId: odooSession,
    );
    if (await DatabaseExpiry.isExpired(signedIn)) {
      throw const DatabaseExpiredException();
    }

    int? selectedCompanyId;
    List<int> allowedCompanyIds = [];

    if (autoLoadCompanies) {
      try {
        final userInfo = await _fetchUserCompanies(
          odooSession.userId,
          url: normalizedUrl,
          sessionId: odooSession.id,
          database: database,
        );
        selectedCompanyId = userInfo['company_id'];
        allowedCompanyIds = (userInfo['company_ids'] as List<int>?) ?? [];

        if (selectedCompanyId != null &&
            !allowedCompanyIds.contains(selectedCompanyId)) {
          allowedCompanyIds.add(selectedCompanyId);
        }
      } catch (e) {
        selectedCompanyId = odooSession.companyId;
        allowedCompanyIds = [selectedCompanyId ?? 1];
      }
    }

    // odoo_rpc keeps only the major number; the generation checks need the
    // whole string (see serverVersionNeedsRefinement).
    final serverVersion = await _refineServerVersion(
      normalizedUrl,
      odooSession.serverVersion,
    );

    // Nothing leaves here for an account that may not use the app: no
    // session model for the caller to store, switch to or save.
    await requireSalesAccess(
      url: normalizedUrl,
      sessionId: odooSession.id,
      database: database,
      userId: odooSession.userId,
      serverVersion: serverVersion,
    );

    final sessionData = OdooSessionModel(
      sessionId: odooSession.id,
      userLogin: username,
      password: password,
      serverUrl: normalizedUrl,
      database: database,
      userId: odooSession.userId,
      userName: odooSession.userName,
      expiresAt: DateTime.now().add(const Duration(hours: 24)),
      selectedCompanyId: selectedCompanyId,
      allowedCompanyIds: allowedCompanyIds,
      serverVersion: serverVersion,
    );
    await OdooServerDatabase.rememberDatabase(normalizedUrl, database);

    return sessionData;
  }

  /// Signs in on the database [serverUrl] picks for itself (`list_db = False`
  /// with `db_name` or a single-database `dbfilter`) and returns the session
  /// Odoo's login form opened, checked and built as [authenticate] does and,
  /// like it, not made current. Signing in again by name would leave a second
  /// session in Odoo's Devices list.
  ///
  /// Throws as [OdooServerDatabase.signInOnServerDatabase] does, then as
  /// [authenticate] does for a signed-in account.
  static Future<OdooSessionModel> signInOnServerDatabase({
    required String serverUrl,
    required String username,
    required String password,
  }) async {
    String normalizedUrl = serverUrl.trim();
    if (!normalizedUrl.startsWith('http://') &&
        !normalizedUrl.startsWith('https://')) {
      normalizedUrl = 'https://$normalizedUrl';
    }
    if (normalizedUrl.endsWith('/')) {
      normalizedUrl = normalizedUrl.substring(0, normalizedUrl.length - 1);
    }
    if (normalizedUrl.endsWith('/odoo')) {
      normalizedUrl = normalizedUrl.substring(0, normalizedUrl.length - 5);
    }

    final signedIn = await OdooServerDatabase.signInOnServerDatabase(
      serverUrl: normalizedUrl,
      login: username,
      password: password,
      client: ioClient,
    );
    final info = await getSessionInfo(normalizedUrl, signedIn.sessionId);
    // The reply `/web/session/authenticate` gives odoo_rpc, read the same way.
    final odooSession = OdooSession.fromSessionInfo({
      ...info,
      'id': signedIn.sessionId,
    });
    return _signedInSessionModel(
      normalizedUrl: normalizedUrl,
      database: signedIn.database,
      username: username,
      password: password,
      odooSession: odooSession,
      autoLoadCompanies: true,
    );
  }

  /// Executes an RPC call with the current company context injected into kwargs.
  ///
  /// A failure is reported with the detail Odoo nests under
  /// `error.data.message`. The top-level message is the generic
  /// "Odoo Server Error", which hides what actually went wrong.
  static Future<dynamic> callKwWithCompany(Map<String, dynamic> payload) async {
    final session = await getCurrentSession();
    if (session == null) {
      throw StateError('No Odoo session available. Please login.');
    }

    final kwargs = Map<String, dynamic>.from(payload['kwargs'] ?? {});
    final context = Map<String, dynamic>.from(kwargs['context'] ?? {});

    final selectedCompany = session.selectedCompanyId;
    final hasSelection = selectedCompany != null && selectedCompany != 0;

    if (hasSelection) {
      context['company_id'] = selectedCompany;
    }

    if (session.allowedCompanyIds.isNotEmpty) {
      if (hasSelection && session.allowedCompanyIds.contains(selectedCompany)) {
        final rest = {...session.allowedCompanyIds}..remove(selectedCompany);
        context['allowed_company_ids'] = <int>[selectedCompany, ...rest];
      } else {
        context['allowed_company_ids'] = session.allowedCompanyIds;
      }
    }

    context['db'] = session.database;

    kwargs['context'] = context;
    final newPayload = Map<String, dynamic>.from(payload);
    newPayload['kwargs'] = kwargs;

    return _callKw(newPayload);
  }

  /// The message for an exception raised from an Odoo JSON-RPC `error`
  /// object.
  ///
  /// Odoo puts the sentence it wants the user to read in `data.message` and
  /// the exception's class in `data.name`. Keeping only the sentence leaves
  /// nothing downstream able to tell a rule Odoo enforces on purpose from the
  /// app falling over, so the class name goes in front; [OdooErrorHandler]
  /// strips it again before anything is shown.
  static String describeRpcError(dynamic error) {
    if (error is! Map) return error?.toString() ?? 'RPC Error';
    final data = error['data'];
    final name = data is Map ? data['name']?.toString() : null;
    final sentence = data is Map
        ? (data['message']?.toString() ?? '')
        : (data?.toString() ?? '');
    final fallback = error['message']?.toString() ?? 'RPC Error';

    if (sentence.trim().isEmpty) {
      return name == null || name.isEmpty ? fallback : '$name: $fallback';
    }
    return name == null || name.isEmpty
        ? '$fallback: $sentence'
        : '$name: $sentence';
  }

  static Future<dynamic> safeCallKw(Map<String, dynamic> payload) {
    return callKwWithCompany(payload);
  }

  static Future<dynamic> safeCallKwWithoutCompany(
    Map<String, dynamic> payload,
  ) => _callKw(payload, httpErrorPrefix: 'RPC HTTP ');

  /// Runs `call_kw` with the active session.
  ///
  /// A reply that looks like a dead session is settled by asking the server
  /// ([_sessionStillValid]) rather than by signing in again with the saved
  /// password. A session the user or the server ended has to stay ended, as
  /// it does in the browser:
  /// - the session is gone: the app signs out and opens sign-in
  ///   ([onSessionEnded]), and the call throws [SessionEndedException];
  /// - the server cannot be reached: that error is thrown, and the user stays
  ///   signed in;
  /// - the session holds: the call is retried once, and a second failure is
  ///   an ordinary error.
  static Future<dynamic> _callKw(
    Map<String, dynamic> params, {
    String httpErrorPrefix = '',
  }) async {
    final session = await getCurrentSession();
    if (session == null) {
      throw StateError('No Odoo session available. Please login.');
    }
    try {
      return await _sendCallKw(session, params, httpErrorPrefix);
    } on _DeadSessionReply catch (e) {
      if (session.sessionId.isEmpty) throw e.error;
    }
    if (!await _checkSessionOnce(session)) {
      await _endSession(session);
      throw SessionEndedException();
    }
    try {
      return await _sendCallKw(
        await getCurrentSession() ?? session,
        params,
        httpErrorPrefix,
      );
    } on _DeadSessionReply catch (e) {
      throw e.error;
    }
  }

  /// One `call_kw` request under [session]'s cookie, on the `/odoo` route
  /// too when the plain one is not found. Throws [_DeadSessionReply] for an
  /// answer a dead session gets: Odoo's session-expired fault, an HTML page
  /// where JSON was due (its login page, or a 404 once `db_name` has moved
  /// the server to another database), or a 401/403.
  static Future<dynamic> _sendCallKw(
    OdooSessionModel session,
    Map<String, dynamic> params,
    String httpErrorPrefix,
  ) async {
    final response = await _postCallKw(session, params);
    if (response.statusCode != 200) {
      final error = Exception(
        '$httpErrorPrefix${response.statusCode}: ${response.reasonPhrase} - ${response.body}',
      );
      if (const {401, 403, 404}.contains(response.statusCode)) {
        throw _DeadSessionReply(error);
      }
      throw error;
    }

    final dynamic data;
    try {
      data = jsonDecode(response.body);
    } on FormatException catch (e) {
      throw _DeadSessionReply(e);
    }
    final error = data['error'];
    if (error != null) {
      final message =
          (error is Map ? error['message']?.toString() : null) ?? 'RPC Error';
      final lower = message.toLowerCase();
      if ((error is Map && error['code'] == 100) ||
          lower.contains('session expired') ||
          lower.contains('session_expired')) {
        throw _DeadSessionReply(Exception(describeRpcError(error)));
      }
      await _adoptRotatedSessionId(session, response);
      throw Exception(describeRpcError(error));
    }
    await _adoptRotatedSessionId(session, response);
    return data['result'];
  }

  static Future<http.Response> _postCallKw(
    OdooSessionModel session,
    Map<String, dynamic> params,
  ) async {
    Future<http.Response> send(String path) => ioClient.post(
      Uri.parse('${session.serverUrl}$path/web/dataset/call_kw'),
      headers: {
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'X-Requested-With': 'XMLHttpRequest',
        'User-Agent': DeviceUserAgent.value,
        'Origin': session.serverUrl,
        'Referer': '${session.serverUrl}$path/web',
        'Cookie': 'session_id=${session.sessionId}',
        'X-Openerp-Session-Id': session.sessionId,
      },
      body: jsonEncode({
        'jsonrpc': '2.0',
        'method': 'call',
        'params': params,
        'id': DateTime.now().millisecondsSinceEpoch,
      }),
    );

    for (int attempt = 1; attempt <= _maxAttempts; attempt++) {
      try {
        final response = await send('');
        if (response.statusCode == 404) return await send('/odoo');
        return response;
      } catch (e) {
        if (attempt >= _maxAttempts || !_isRetryableError(e)) rethrow;
        await Future.delayed(_baseDelay * attempt);
      }
    }
    throw Exception('RPC call_kw failed after $_maxAttempts attempts');
  }

  /// Asks the server whether the active session still holds, and signs out
  /// if it does not.
  ///
  /// For moments with no call to fail, such as the app coming back to the
  /// foreground after the user logged the device out in Odoo. An unreachable
  /// server, or no one signed in, changes nothing.
  static Future<void> verifySession() async {
    try {
      final session = await getCurrentSession();
      if (session == null || session.sessionId.isEmpty) return;
      if (!await _checkSessionOnce(session)) await _endSession(session);
    } catch (_) {
      // Unreachable is not ended; the next call will tell.
    }
  }

  static Future<bool> _checkSessionOnce(OdooSessionModel session) =>
      _check ??= _sessionStillValid(session).whenComplete(() => _check = null);

  /// Asks Odoo who [session]'s id belongs to.
  ///
  /// Throws when the server cannot be reached; any answer that is not the
  /// signed-in user's live session means the session is gone. A session
  /// saved before its user id was known accepts any signed-in user.
  static Future<bool> _sessionStillValid(OdooSessionModel session) async {
    try {
      final info = await getSessionInfo(session.serverUrl, session.sessionId);
      final uid = int.tryParse('${info['uid']}') ?? 0;
      final known = session.userId ?? 0;
      return uid > 0 && (known <= 0 || uid == known);
    } catch (e) {
      if (_isUnreachable(e)) rethrow;
      return false;
    }
  }

  static bool _isUnreachable(Object e) =>
      e is IOException || e is TimeoutException || e is http.ClientException;

  /// Signs out of [session], once however many calls found it ended.
  static Future<void> _endSession(OdooSessionModel session) =>
      _ending ??= Future(() async {
        // A late failure, after the sign-out or from an account already
        // switched away from, ends nothing.
        final current = await getCurrentSession();
        if (current == null || current.sessionId != session.sessionId) return;
        await onSessionEnded?.call();
      }).whenComplete(() => _ending = null);

  /// Stores the id Odoo rotated [session] to, as [response]'s cookie names it.
  ///
  /// Odoo 19 rotates the id every three hours and deletes the old one two
  /// minutes later (Odoo 20 is asked not to, see [skipSessionRotationHeader]),
  /// so the next launch and the logout have to use the new one. Kept only
  /// while [session] is still the active one.
  static Future<void> _adoptRotatedSessionId(
    OdooSessionModel session,
    http.Response response,
  ) async {
    final cookie = response.headers['set-cookie'];
    if (cookie == null) return;
    final id = RegExp(r'session_id=([^;,\s]+)').firstMatch(cookie)?.group(1);
    if (id == null || id == session.sessionId) return;
    final current = _cachedSession;
    if (current == null ||
        current.sessionId != session.sessionId ||
        current.serverUrl != session.serverUrl ||
        current.database != session.database) {
      return;
    }
    final rotated = current.copyWith(sessionId: id);
    _cachedSession = rotated;
    _cachedClient = null;
    _lastAuthTime = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('sessionId', id);
    _onSessionRotated?.call(rotated);
  }

  /// Ends [sessionId] on the server at [url]. Best effort: the local sign-out
  /// is what signs the user out, so this never throws.
  static Future<void> endServerSession({
    required String url,
    required String sessionId,
  }) async {
    if (url.isEmpty || sessionId.isEmpty) return;
    try {
      await ioClient
          .post(
            Uri.parse('$url/web/session/destroy'),
            headers: {
              'Content-Type': 'application/json',
              'X-Requested-With': 'XMLHttpRequest',
              'User-Agent': DeviceUserAgent.value,
              'Origin': url,
              'Cookie': 'session_id=$sessionId',
            },
            body: jsonEncode({
              'jsonrpc': '2.0',
              'method': 'call',
              'params': {},
              'id': 1,
            }),
          )
          .timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  /// Updates the active company selection in the session and persists the change.
  static Future<void> updateCompanySelection({
    required int companyId,
    required List<int> allowedCompanyIds,
  }) async {
    final session = await getCurrentSession();
    if (session == null) return;

    final updatedSession = session.copyWith(
      selectedCompanyId: companyId,
      allowedCompanyIds: allowedCompanyIds,
    );

    _adopt(updatedSession);
    await updatedSession.saveToPrefs();
    _onSessionUpdated?.call(updatedSession);
  }

  static Future<bool> restoreSession({required int companyId}) async {
    final session = await getCurrentSession();
    if (session == null) return false;

    await refreshSession();
    return true;
  }

  static Future<List<Map<String, dynamic>>> getAllowedCompaniesList() async {
    final session = await getCurrentSession();
    if (session == null) return [];

    int effectiveUserId = session.userId ?? 0;

    if (effectiveUserId == 0) {
      try {
        final info = await getSessionInfo(session.serverUrl, session.sessionId);
        if (info['uid'] != null) {
          final recoveredId = info['uid'] is int
              ? info['uid']
              : int.tryParse(info['uid'].toString()) ?? 0;
          if (recoveredId > 0) {
            effectiveUserId = recoveredId;

            await updateSession(session.copyWith(userId: effectiveUserId));
          }
        }
      } catch (e) {}
    }

    final info = await _fetchUserCompanies(effectiveUserId);
    final ids = (info['company_ids'] as List<int>? ?? []);
    if (ids.isEmpty) return [];

    final companiesRes = await safeCallKwWithoutCompany({
      'model': 'res.company',
      'method': 'search_read',
      'args': [
        [
          ['id', 'in', ids],
        ],
      ],
      'kwargs': {
        'fields': ['id', 'name'],
        'order': 'name asc',
      },
    });

    if (companiesRes is List) {
      return companiesRes.cast<Map<String, dynamic>>();
    }
    return [];
  }

  static Future<Map<String, dynamic>> _fetchUserCompanies(
    int userId, {
    String? url,
    String? sessionId,
    String? database,
  }) async {
    try {
      dynamic result;
      if (url != null && sessionId != null) {
        result = await callKwWithSession(
          url: url,
          sessionId: sessionId,
          payload: {
            'jsonrpc': '2.0',
            'method': 'call',
            'params': {
              'db': database,
              'model': 'res.users',
              'method': 'read',
              'args': [
                [userId],
                ['company_id', 'company_ids'],
              ],
              'kwargs': {},
            },
            'id': DateTime.now().millisecondsSinceEpoch,
          },
        );
      } else {
        result = await safeCallKwWithoutCompany({
          'model': 'res.users',
          'method': 'read',
          'args': [
            [userId],
            ['company_id', 'company_ids'],
          ],
          'kwargs': {},
        });
      }

      if (result is List && result.isNotEmpty) {
        final userData = result[0];

        int? companyId;
        if (userData['company_id'] is int) {
          companyId = userData['company_id'];
        } else if (userData['company_id'] is List &&
            userData['company_id'].isNotEmpty) {
          companyId = userData['company_id'][0];
        }

        List<int> companyIds = [];
        if (userData['company_ids'] is List) {
          companyIds = (userData['company_ids'] as List)
              .map((e) => e is int ? e : null)
              .whereType<int>()
              .toList();
        }

        return {'company_id': companyId, 'company_ids': companyIds};
      }

      return {};
    } catch (e) {
      return {};
    }
  }

  /// Checks the current session with the server.
  ///
  /// Never signs in again with the saved password: a session the server has
  /// ended (Odoo's Preferences → Devices → Log out, a password change,
  /// `db_name` moving to another database) signs the user out instead
  /// ([onSessionEnded]). False when the session is gone or the server cannot
  /// be reached.
  static Future<bool> refreshSession() async {
    final session = await getCurrentSession();
    if (session == null) return false;
    try {
      if (!await _checkSessionOnce(session)) {
        await _endSession(session);
        return false;
      }
    } catch (_) {
      return false;
    }
    _lastAuthTime = DateTime.now();
    return true;
  }

  static Future<OdooClient?> getClientEnsured() async {
    return getClient();
  }

  static Future<http.Response> makeAuthenticatedRequest(
    String url, {
    Map<String, String>? headers,
    Object? body,
    Duration? timeout,
    int maxRetries = 3,
  }) async {
    final session = await getCurrentSession();
    if (session == null) {
      throw StateError('No active session');
    }

    await getClientEnsured();

    final uri = Uri.parse(url);
    final requestHeaders = {
      'Cookie': 'session_id=${session.sessionId}',
      'User-Agent': DeviceUserAgent.value,
      if (shouldSkipSessionRotation(odooGeneration(session.serverVersion)))
        skipSessionRotationHeader: '1',
      ...?headers,
    };

    Exception? lastError;

    for (int attempt = 1; attempt <= maxRetries; attempt++) {
      try {
        final client = http.Client();
        try {
          final response = await client
              .get(uri, headers: requestHeaders)
              .timeout(timeout ?? const Duration(seconds: 30));

          return response;
        } finally {
          client.close();
        }
      } catch (e) {
        lastError = e is Exception ? e : Exception(e.toString());
        if (attempt < maxRetries && _isRetryableError(e)) {
          await Future.delayed(_baseDelay * attempt);
          continue;
        }
        rethrow;
      }
    }

    throw lastError ?? Exception('Request failed');
  }
}

/// A `call_kw` answer that looks like a dead session; [error] is what the call
/// throws if the session turns out to hold.
class _DeadSessionReply implements Exception {
  _DeadSessionReply(this.error);

  final Object error;
}
