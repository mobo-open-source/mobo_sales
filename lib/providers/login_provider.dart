import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:odoo_rpc/odoo_rpc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/session_service.dart';
import '../services/auth_service.dart';
import '../services/odoo_api_service.dart';
import '../services/odoo_server_database.dart';
import '../services/odoo_session_manager.dart';
import '../screens/login/totp_page.dart';
import '../services/sales_access.dart';
import '../widgets/access_denied_dialog.dart';
import '../utils/database_expiry.dart';

/// Manages user login form state, database discovery, and authentication flow.
class LoginProvider with ChangeNotifier {
  final GlobalKey<FormState> formKey = GlobalKey<FormState>();
  bool urlCheck = false;
  bool disableFields = false;
  String? database;
  String? errorMessage;

  /// Whether the last sign-in was refused because the database has expired. The
  /// credentials screen reads it to go back to the server screen, which is where
  /// that message is shown.
  bool databaseExpired = false;

  /// Whether the last sign-in was refused because the account may not use the
  /// app (no Sales access, no Sales module, a portal user, access that could not
  /// be checked) and the popup saying so has been answered. The credentials
  /// screen reads it to go back to the server (URL) screen.
  bool accessRefused = false;
  bool isLoading = false;
  bool isLoadingDatabases = false;
  List<String> dropdownItems = [];

  /// The server hides its database list (`list_db = False`) but picks its own
  /// database (`db_name` / `dbfilter`): there is nothing to choose, and
  /// [login] signs in on it through [signInOnServerDatabase].
  bool serverPicksDatabase = false;

  /// The server hides its database list and the database is settled without
  /// the user: its own ([serverPicksDatabase], or a detected name) or the one
  /// last signed into on it. The server screen shows no database field then.
  bool databaseSettled = false;

  OdooClient? client;
  bool obscurePassword = true;
  List<String> _previousUrls = [];
  List<String> get previousUrls => _previousUrls;
  bool _disposed = false;

  /// Counts the lookups, and the edits that outdate one. The address is looked
  /// up while it is being typed, and the lookup of a half-typed one can fail
  /// long after the full address was found: only the latest may report.
  int _databaseCheck = 0;
  String _selectedProtocol = 'https://';
  String get selectedProtocol => _selectedProtocol;

  final TextEditingController urlController = TextEditingController();
  final TextEditingController emailController = TextEditingController();
  final TextEditingController passwordController = TextEditingController();

  final AuthService _authService;

  LoginProvider({AuthService? authService})
    : _authService = authService ?? AuthService() {
    _loadSavedCredentials();
  }

  @override
  void dispose() {
    _disposed = true;
    urlController.dispose();
    emailController.dispose();
    passwordController.dispose();
    super.dispose();
  }

  void _safeNotifyListeners() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  /// Toggles the password field's visibility between hidden and visible.
  void togglePasswordVisibility() {
    obscurePassword = !obscurePassword;
    notifyListeners();
  }

  /// Sets the URL protocol (e.g. `https://` or `http://`) for subsequent requests.
  void setProtocol(String protocol) {
    _selectedProtocol = protocol;
    notifyListeners();
  }

  Future<void> _loadSavedCredentials() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final urls = prefs.getStringList('previous_server_urls') ?? [];
      _previousUrls = urls;

      _safeNotifyListeners();
    } catch (e) {}
  }

  Future<void> _saveCredentials() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final fullUrl = getFullUrl();

      List<String> urls = prefs.getStringList('previous_server_urls') ?? [];
      if (fullUrl.isNotEmpty && !urls.contains(fullUrl)) {
        urls.insert(0, fullUrl);

        if (urls.length > 10) {
          urls = urls.take(10).toList();
        }
        await prefs.setStringList('previous_server_urls', urls);
        _previousUrls = urls;
      }
    } catch (e) {}
  }

  String _normalizeUrl(String url) {
    String normalizedUrl = url.trim();

    if (!normalizedUrl.startsWith('http://') &&
        !normalizedUrl.startsWith('https://')) {
      normalizedUrl = '$_selectedProtocol$normalizedUrl';
    }

    if (normalizedUrl.endsWith('/')) {
      normalizedUrl = normalizedUrl.substring(0, normalizedUrl.length - 1);
    }

    return normalizedUrl;
  }

  /// Returns the full URL combining the selected protocol and the URL field text.
  String getFullUrl() {
    final url = urlController.text.trim();
    if (url.isEmpty) return '';

    if (url.startsWith('http://') || url.startsWith('https://')) {
      return url;
    }

    return '$_selectedProtocol$url';
  }

  /// Extracts the protocol prefix (`https://` or `http://`) from [fullUrl].
  String extractProtocol(String fullUrl) {
    if (fullUrl.startsWith('https://')) {
      return 'https://';
    } else if (fullUrl.startsWith('http://')) {
      return 'http://';
    }
    return _selectedProtocol;
  }

  /// Strips the protocol prefix from [fullUrl] and returns only the domain portion.
  String extractDomain(String fullUrl) {
    if (fullUrl.startsWith('https://')) {
      return fullUrl.substring(8);
    } else if (fullUrl.startsWith('http://')) {
      return fullUrl.substring(7);
    }
    return fullUrl;
  }

  /// Parses [fullUrl] and populates the URL controller and protocol accordingly.
  void setUrlFromFullUrl(String fullUrl) {
    final protocol = extractProtocol(fullUrl);
    final domain = extractDomain(fullUrl);

    _selectedProtocol = protocol;

    urlController.text = domain;
  }

  /// Clears all form fields and resets state.
  void clearForm() {
    _databaseCheck++;
    urlController.clear();
    emailController.clear();
    passwordController.clear();
    database = null;
    dropdownItems.clear();
    serverPicksDatabase = false;
    databaseSettled = false;
    urlCheck = false;
    errorMessage = null;
    isLoading = false;
    isLoadingDatabases = false;
    disableFields = false;
    notifyListeners();
  }

  /// Fetches the list of databases available at the entered server URL.
  Future<void> fetchDatabaseList() async {
    final check = ++_databaseCheck;
    bool outdated() => _disposed || check != _databaseCheck;

    if (urlController.text.trim().isEmpty) {
      isLoadingDatabases = false;
      errorMessage = null;
      _resetDatabaseState();
      _safeNotifyListeners();
      return;
    }

    isLoadingDatabases = true;
    urlCheck = false;
    serverPicksDatabase = false;
    // A database settled by the last check stays hidden while this one runs.
    if (databaseSettled) _resetDatabaseState();
    _safeNotifyListeners();

    final baseUrl = _normalizeUrl(urlController.text);

    // [serverReachable] is false after a network or TLS failure or a timeout.
    // Asking the server anything more would only add to the wait, and a
    // database remembered for it would hide the reason.
    Future<void> attemptFallback(
      String defaultError, {
      bool serverReachable = true,
    }) async {
      try {
        if (serverReachable) {
          final serverPicks = _picksItsOwn(baseUrl);
          final defaultDb = await OdooApiService.findHiddenDatabase(
            baseUrl,
            serverPicks,
          );
          if (outdated()) return;
          if (defaultDb != null && defaultDb.isNotEmpty) {
            database = defaultDb;
            dropdownItems = [defaultDb];
            urlCheck = true;
            databaseSettled = true;
            errorMessage = null;
            return;
          }
          if (await _serverPicksDatabase(serverPicks, outdated) ||
              await _useRememberedDatabase(baseUrl, outdated)) {
            return;
          }
        }
        if (outdated()) return;
        _resetDatabaseState();
        errorMessage = defaultError;
      } catch (_) {
        if (outdated()) return;
        _resetDatabaseState();
        errorMessage = defaultError;
      }
    }

    try {
      final dbList = await _authService.fetchDatabaseList(baseUrl);
      if (outdated()) return;

      if (dbList.isEmpty) {
        await attemptFallback('No databases found on this server.');
      } else {
        final uniqueDbList = dbList.toSet().toList();
        uniqueDbList.sort((a, b) => a.toString().compareTo(b.toString()));

        dropdownItems = uniqueDbList.map((db) => db.toString()).toList();

        urlCheck = true;
        errorMessage = null;

        // Also in place of one kept from another server that this one lacks.
        if (!dropdownItems.contains(database)) database = dropdownItems.first;
      }
    } on SocketException catch (e) {
      if (outdated()) return;
      final detail = e.toString().toLowerCase();
      String msg =
          'Network error occurred. Please check your internet connection and server URL.';
      if (detail.contains('failed host lookup') ||
          detail.contains('nodename nor servname') ||
          detail.contains('no address associated')) {
        msg = 'Server not found. Please check the server address for typos.';
      } else if (detail.contains('network is unreachable')) {
        msg =
            'No internet connection. Please check your network settings and try again.';
      } else if (detail.contains('connection refused')) {
        msg =
            'Server is not responding. Please verify the server address and port, '
            'and that Odoo is running.';
      }
      await attemptFallback(msg, serverReachable: false);
    } on TimeoutException catch (_) {
      if (outdated()) return;
      await attemptFallback(
        'Connection timed out. The server may be slow or unreachable. Please try again.',
        serverReachable: false,
      );
    } on TlsException catch (_) {
      if (outdated()) return;
      // Most often https:// for a server that only speaks http.
      await attemptFallback(
        'SSL connection failed. Try using HTTP instead of HTTPS or contact your administrator.',
        serverReachable: false,
      );
    } on OdooException catch (e) {
      if (outdated()) return;
      await attemptFallback(
        _isListAccessDenied(e) ? _listHiddenMessage : _formatOdooError(e),
      );
    } on FormatException catch (e) {
      if (outdated()) return;
      String msg =
          'Server sent invalid data format. Please verify this is an Odoo server.';
      if (e.toString().toLowerCase().contains('html')) {
        msg =
            'Invalid server response. This may not be an Odoo server or the URL path is incorrect.';
      }
      await attemptFallback(msg);
    } catch (e) {
      if (outdated()) return;
      final errorStr = e.toString().toLowerCase();
      String msg =
          'Unable to connect to server. Please verify the server URL is correct.';
      if (errorStr.contains('handshake')) {
        msg =
            'SSL connection failed. Try using HTTP instead of HTTPS or contact your administrator.';
      } else if (errorStr.contains('certificate')) {
        msg =
            'SSL certificate error. The server certificate may be invalid or expired.';
      } else if (errorStr.contains('host')) {
        msg =
            'Cannot reach server. Please check the server URL and your internet connection.';
      } else if (errorStr.contains('access_denied_db_list')) {
        msg = _listHiddenMessage;
      }
      await attemptFallback(msg);
    } finally {
      if (!outdated()) {
        isLoadingDatabases = false;
        _safeNotifyListeners();
      }
    }
  }

  /// Odoo's own words for a hidden list with no database it picks.
  static const _listHiddenMessage =
      'The database manager has been disabled by the administrator';

  /// Whether [error] is Odoo's refusal to list its databases
  /// (`list_db = False`).
  static bool _isListAccessDenied(OdooException error) {
    final message = error.message.toLowerCase();
    return message.contains('odoo.exceptions.accessdenied') ||
        message.contains('database management functions blocked');
  }

  /// Names the actual cause of a [SocketException] instead of blaming the
  /// user's connection for every one of them.
  static String _formatSocketError(SocketException error) {
    final detail = error.toString().toLowerCase();
    if (detail.contains('failed host lookup') ||
        detail.contains('nodename nor servname') ||
        detail.contains('no address associated')) {
      return 'Server not found. Please check the server address for typos.';
    }
    if (detail.contains('connection refused')) {
      return 'Server is not responding. Please verify the server address and '
          'port, and that Odoo is running.';
    }
    if (detail.contains('network is unreachable')) {
      return 'No internet connection. Please check your network settings and '
          'try again.';
    }
    return 'Network connection failed. Please check your internet connection.';
  }

  void _resetDatabaseState() {
    database = null;
    urlCheck = false;
    dropdownItems.clear();
    serverPicksDatabase = false;
    databaseSettled = false;
  }

  /// Call on every edit of the address and on every http/https change: what was
  /// found for the address before no longer counts, nor does a lookup that is
  /// still running for it.
  void clearSettledDatabase() {
    _databaseCheck++;
    isLoadingDatabases = false;
    // Next stays off until the new address is found.
    urlCheck = false;
    errorMessage = null;
    if (databaseSettled) _resetDatabaseState();
    _safeNotifyListeners();
  }

  /// Whether the server, whose list is hidden or empty, picks its own database.
  // Checked over the same client the sign-in itself uses, so this mode is only
  // offered where that sign-in can go through.
  Future<bool> _picksItsOwn(String baseUrl) =>
      OdooServerDatabase.serverPicksDatabase(
        baseUrl,
        client: OdooSessionManager.ioClient,
      );

  /// Switches to [serverPicksDatabase] when [serverPicks] says that the server
  /// picks its own database, unless the lookup is [outdated] by then: the one
  /// for the new address decides. Returns whether it picks one.
  Future<bool> _serverPicksDatabase(
    Future<bool> serverPicks,
    bool Function() outdated,
  ) async {
    if (!await serverPicks) return false;
    if (outdated()) return true;
    _resetDatabaseState();
    serverPicksDatabase = true;
    urlCheck = true;
    databaseSettled = true;
    errorMessage = null;
    return true;
  }

  /// Settles on the database last signed into on [baseUrl]'s server, as a
  /// browser falls back to the one in its session cookie. Only for a server
  /// that hides its list and picks no database itself. Returns whether there
  /// was one; once the lookup is [outdated], the one for the new address
  /// decides.
  Future<bool> _useRememberedDatabase(
    String baseUrl,
    bool Function() outdated,
  ) async {
    final remembered = await OdooServerDatabase.rememberedDatabase(baseUrl);
    if (remembered == null) return false;
    if (outdated()) return true;
    database = remembered;
    dropdownItems = [remembered];
    serverPicksDatabase = false;
    urlCheck = true;
    databaseSettled = true;
    errorMessage = null;
    return true;
  }

  /// Signs in on the database a [serverPicksDatabase] server picks, through
  /// Odoo's login form, and returns that session: the sign-in itself, not to
  /// be repeated by name (see [OdooServerDatabase.signInOnServerDatabase] for
  /// what it throws).
  Future<ServerDatabaseSession> signInOnServerDatabase({
    required String serverUrl,
    required String login,
    required String password,
  }) {
    return OdooServerDatabase.signInOnServerDatabase(
      serverUrl: serverUrl,
      login: login,
      password: password,
      client: OdooSessionManager.ioClient,
    );
  }

  String _formatOdooError(OdooException e) {
    final message = e.message.toLowerCase();

    if (message.contains('404') || message.contains('not found')) {
      return 'Server not found. Please verify your server URL is correct and the server is running.';
    } else if (message.contains('403') || message.contains('forbidden')) {
      return 'Access denied. The server may not allow database listing or requires authentication.';
    } else if (message.contains('500') ||
        message.contains('internal server error')) {
      return 'Server error occurred. Please contact your system administrator or try again later.';
    } else if (message.contains('timeout') || message.contains('timed out')) {
      return 'Connection timed out. Please check your internet connection and try again.';
    } else if (message.contains('ssl') || message.contains('certificate')) {
      return 'SSL certificate error. Try using HTTP instead of HTTPS, or contact your administrator.';
    } else if (message.contains('connection refused') ||
        message.contains('refused')) {
      return 'Connection refused. Please verify the server URL and port number are correct.';
    } else {
      return 'Unable to connect to server. Please check your server URL and internet connection.';
    }
  }

  /// Sets the currently selected [value] database, clearing any error.
  ///
  /// An error belongs to the database that produced it, so choosing another
  /// clears it. It has to be cleared here rather than on the screen, which
  /// re-syncs from this value on its next build.
  void setDatabase(String? value) {
    database = value;
    errorMessage = null;
    notifyListeners();
  }

  /// Turns a raw sign-in failure into wording that names its actual cause.
  ///
  /// Branch order matters: a DNS failure is itself a [SocketException], so
  /// the host-lookup cases have to be tested before the generic socket case
  /// or a mistyped address is reported as a broken connection.
  String _formatLoginError(dynamic error) {
    final errorStr = error.toString().toLowerCase();

    if (errorStr.contains('html instead of json') ||
        errorStr.contains('formatexception')) {
      return 'Server configuration issue. This may not be an Odoo server or the URL is incorrect.';
    } else if (errorStr.contains('invalid login') ||
        errorStr.contains('wrong credentials')) {
      return 'Incorrect email or password. Please check your login credentials.';
    } else if (errorStr.contains('user not found') ||
        errorStr.contains('no such user')) {
      return 'User account not found. Please check your email address or contact your administrator.';
    } else if (errorStr.contains('database') &&
        errorStr.contains('not found')) {
      return 'Selected database is not available. Please choose a different database.';
    } else if (errorStr.contains('failed host lookup') ||
        errorStr.contains('nodename nor servname') ||
        errorStr.contains('no address associated')) {
      return 'Server not found. Please check the server address for typos.';
    } else if (errorStr.contains('connection refused')) {
      return 'Server is not responding. Please verify the server address and '
          'port, and that Odoo is running.';
    } else if (errorStr.contains('network') || errorStr.contains('socket')) {
      return 'Network connection failed. Please check your internet connection.';
    } else if (errorStr.contains('timeout')) {
      return 'Connection timed out. The server may be slow or unreachable.';
    } else if (errorStr.contains('unauthorized') || errorStr.contains('403')) {
      return 'Access denied. Your account may not have permission to access this database.';
    } else if (errorStr.contains('server') || errorStr.contains('500')) {
      return 'Server error occurred. Please try again later or contact your administrator.';
    } else if (errorStr.contains('ssl') || errorStr.contains('certificate')) {
      return 'SSL connection failed. Try using HTTP instead of HTTPS.';
    } else if (errorStr.contains('connection refused')) {
      return 'Server is not responding. Please verify the server URL and try again.';
    } else {
      return 'Login failed. Please check your credentials and server settings.';
    }
  }

  /// Attempts to log in with the current form values and navigates on success.
  Future<bool> login(BuildContext context) async {
    if (formKey.currentState != null && !formKey.currentState!.validate()) {
      return false;
    }

    if (!serverPicksDatabase && (database == null || database!.isEmpty)) {
      errorMessage = 'Please select a database first.';
      _safeNotifyListeners();
      return false;
    }

    isLoading = true;
    errorMessage = null;
    databaseExpired = false;
    accessRefused = false;
    disableFields = true;
    _safeNotifyListeners();

    try {
      final serverUrl = _normalizeUrl(urlController.text);
      final userLogin = emailController.text.trim();
      final password = passwordController.text.trim();

      if (serverUrl.isEmpty || userLogin.isEmpty || password.isEmpty) {
        throw Exception('Please fill in all required fields.');
      }

      // A server that hides its database list names the database it picks
      // only to a signed-in user: the session its login form opens is the
      // sign-in, taken up as the two-factor page takes up its session.
      final bool loginSuccess;
      if (serverPicksDatabase && (database == null || database!.isEmpty)) {
        final signedIn = await signInOnServerDatabase(
          serverUrl: serverUrl,
          login: userLogin,
          password: password,
        );
        database = signedIn.database;
        loginSuccess = await _authService.loginWithSessionId(
          serverUrl: serverUrl,
          database: signedIn.database,
          userLogin: userLogin,
          password: password,
          sessionId: signedIn.sessionId,
        );
      } else {
        loginSuccess = await _authService.loginAndSaveSession(
          serverUrl: serverUrl,
          database: database!,
          userLogin: userLogin,
          password: password,
        );
      }

      if (loginSuccess) {
        await _saveCredentials();

        await _setAuthenticationTimestamp();

        try {
          final sessionService = SessionService();
          await sessionService.updateAccountCredentials(userLogin, password);
        } catch (e) {}

        return true;
      } else {
        errorMessage = 'Login failed. Please check your credentials.';
        return false;
      }
    } on SalesAccessException catch (e) {
      // Nothing was saved: the sign-in stopped before a session existed. The
      // popup says why; the button on it takes the user back to the server
      // screen (the credentials screen does that on `accessRefused`).
      isLoading = false;
      disableFields = false;
      errorMessage = null;
      _safeNotifyListeners();
      if (context.mounted) await AccessDeniedDialog.showFor(context, e);
      accessRefused = true;
      return false;
    } on DatabaseExpiredException {
      // Nothing was saved. Tested by type, before any wording is looked at:
      // the message mentions "database" and must not read as a wrong one.
      errorMessage = DatabaseExpiredException.message;
      databaseExpired = true;
      return false;
    } on ServerDatabaseSignInException catch (e) {
      errorMessage = e.message;
      return false;
    } on SocketException catch (e) {
      errorMessage = _formatSocketError(e);
      return false;
    } on TimeoutException {
      errorMessage =
          'Connection timed out. The server may be slow or unreachable.';
      return false;
    } on OdooException catch (e) {
      errorMessage = _formatOdooError(e);
      return false;
    } catch (e) {
      final errorStr = e.toString().toLowerCase();
      if (e is ServerDatabaseTwoFactorRequired ||
          errorStr.contains('mfa') ||
          errorStr.contains('two-factor') ||
          errorStr.contains('two factor') ||
          errorStr.contains('2fa') ||
          errorStr.contains('totp') ||
          errorStr.contains('verification code required')) {
        if (context.mounted) {
          final serverUrl = _normalizeUrl(urlController.text);
          final userLogin = emailController.text.trim();
          final password = passwordController.text.trim();

          if (context.mounted) {
            final result = await Navigator.push(
              context,
              MaterialPageRoute(
                builder: (context) => TotpPage(
                  serverUrl: serverUrl,
                  // Empty for a server that picks its own database: the code
                  // page signs in through the login form, which needs none.
                  database: database ?? '',
                  username: userLogin,
                  password: password,
                  protocol: _selectedProtocol,
                  isAddingAccount: false,
                ),
              ),
            );

            if (result == true) {
              await _saveCredentials();
              await _setAuthenticationTimestamp();
              return true;
            }
            // The code was right but the account may not use the app: TotpPage
            // said why in its popup and closed with `false`.
            if (result == false) accessRefused = true;
          }
        }
        return false;
      }

      errorMessage = _formatLoginError(e);
      return false;
    } finally {
      isLoading = false;
      disableFields = false;
      _safeNotifyListeners();
    }
  }

  Future<void> _setAuthenticationTimestamp() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final currentTime = DateTime.now().millisecondsSinceEpoch;
      await prefs.setInt('lastSuccessfulAuth', currentTime);
    } catch (e) {}
  }

  /// Returns `true` if [url] is a syntactically valid HTTP(S) URL.
  bool isValidUrl(String url) {
    try {
      String urlToValidate = url.trim();
      if (!urlToValidate.startsWith('http://') &&
          !urlToValidate.startsWith('https://')) {
        urlToValidate = '$_selectedProtocol$urlToValidate';
      }

      final uri = Uri.parse(urlToValidate);
      return uri.hasScheme && uri.host.isNotEmpty;
    } catch (e) {
      return false;
    }
  }

  bool get isFormReady {
    return urlController.text.trim().isNotEmpty &&
        emailController.text.trim().isNotEmpty &&
        passwordController.text.trim().isNotEmpty &&
        (serverPicksDatabase || (database != null && database!.isNotEmpty)) &&
        !isLoading &&
        !isLoadingDatabases;
  }
}
