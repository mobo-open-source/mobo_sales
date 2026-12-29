import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:hugeicons/hugeicons.dart';
import 'package:loading_animation_widget/loading_animation_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../services/session_service.dart';
import '../../services/odoo_session_manager.dart';
import '../../services/odoo_api_service.dart';
import '../../services/odoo_server_database.dart';
import 'login_layout.dart'
    show
        LoginLayout,
        LoginTextField,
        LoginButton,
        LoginErrorDisplay,
        LoginUrlTextField,
        LoginDropdownField,
        LoginUrlAutocompleteField;
import '../../widgets/custom_snackbar.dart';
import 'totp_page.dart';
import '../../widgets/access_denied_dialog.dart';
import '../../utils/database_expiry.dart';

/// The steps of adding an account.
enum AddAccountStep { server, credentials }

/// Adds another account next to the one in use.
class AddAccountScreen extends StatefulWidget {
  const AddAccountScreen({super.key});

  @override
  State<AddAccountScreen> createState() => _AddAccountScreenState();
}

class _AddAccountScreenState extends State<AddAccountScreen> {
  final _formKey = GlobalKey<FormState>();
  final _urlController = TextEditingController();
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  final _emailFocus = FocusNode();
  final _passwordFocus = FocusNode();

  AddAccountStep _currentStep = AddAccountStep.server;
  bool _obscurePassword = true;
  bool _isLoading = false;
  bool _isLoadingDatabases = false;
  bool _shouldValidate = false;
  bool _urlHasError = false;
  bool _dbHasError = false;
  bool _emailHasError = false;
  bool _passwordHasError = false;
  String? _inlineError;
  String? _errorMessage;
  String? _dbInfoMessage;

  String _selectedProtocol = 'https://';
  String? _selectedDatabase;

  /// The server hides its database list (`list_db = False`) but picks its own
  /// database (`db_name` / `dbfilter`): there is nothing to choose, and
  /// [_addAccount] learns the name.
  bool _serverPicksDatabase = false;

  /// The server hides its database list and the database is settled without
  /// the user: its own ([_serverPicksDatabase], or a detected name) or the
  /// one last signed into on it. The database field stays hidden then.
  bool _databaseSettled = false;
  List<String> _databases = [];
  List<String> _urlHistory = [];
  Timer? _debounceTimer;

  /// The database of the account in use, or the one chosen last: selected
  /// again if the server that is checked lists it.
  String? _preferredDatabase;

  /// Counts the server checks, and the edits that outdate one. The address is
  /// checked while it is being typed, and a check of a half-typed one can fail
  /// long after the full address was found: only the latest may report.
  int _serverCheck = 0;

  @override
  void initState() {
    super.initState();
    _loadCurrentSessionInfo();
  }

  Future<void> _loadCurrentSessionInfo() async {
    final sessionService = SessionService.instance;
    final currentSession = sessionService.currentSession;
    final prefs = await SharedPreferences.getInstance();

    final urlHistoryList = prefs.getStringList('previous_server_urls') ?? [];

    if (mounted) {
      setState(() {
        _urlHistory = urlHistoryList;
      });
    }

    // Not over an address that was typed while the settings were read.
    if (currentSession != null && mounted && _urlController.text.isEmpty) {
      String cleanUrl = currentSession.serverUrl;
      String protocol = 'https://';

      if (cleanUrl.startsWith('https://')) {
        protocol = 'https://';
        cleanUrl = cleanUrl.substring(8);
      } else if (cleanUrl.startsWith('http://')) {
        protocol = 'http://';
        cleanUrl = cleanUrl.substring(7);
      }

      setState(() {
        _selectedProtocol = protocol;
        _urlController.text = cleanUrl;
        _preferredDatabase = currentSession.database;
      });

      _validateUrlAndFetchDatabases();
    }
  }

  /// Call on every edit of the address and on every http/https change: what was
  /// found for the address before no longer counts, nor does a check that is
  /// still running for it. Next stays off until the new address is found.
  void _clearCheckedServer() {
    _debounceTimer?.cancel();
    _serverCheck++;
    setState(() {
      _isLoadingDatabases = false;
      _databases = [];
      _selectedDatabase = null;
      _serverPicksDatabase = false;
      _databaseSettled = false;
      _dbInfoMessage = null;
      _dbHasError = false;
      _errorMessage = null;
      _inlineError = null;
    });
  }

  @override
  void dispose() {
    _urlController.dispose();
    _emailController.dispose();
    _passwordController.dispose();
    _emailFocus.dispose();
    _passwordFocus.dispose();
    _debounceTimer?.cancel();
    super.dispose();
  }

  String _extractProtocol(String fullUrl) {
    if (fullUrl.startsWith('https://')) return 'https://';
    if (fullUrl.startsWith('http://')) return 'http://';
    return _selectedProtocol;
  }

  String _extractDomain(String fullUrl) {
    if (fullUrl.startsWith('https://')) return fullUrl.substring(8);
    if (fullUrl.startsWith('http://')) return fullUrl.substring(7);
    return fullUrl;
  }

  void _setUrlFromFullUrl(String fullUrl) {
    final protocol = _extractProtocol(fullUrl);
    final domain = _extractDomain(fullUrl);
    _clearCheckedServer();
    setState(() {
      _selectedProtocol = protocol;
      _urlController.text = domain;
      _urlHasError = domain.trim().isEmpty;
      _shouldValidate = false;
    });
    if (domain.trim().isNotEmpty && _isValidUrl(domain.trim())) {
      _validateUrlAndFetchDatabases();
    }
  }

  bool _isValidUrl(String url) {
    try {
      String urlToValidate = url.trim();
      if (urlToValidate.isEmpty) return false;

      if (!urlToValidate.startsWith('http://') &&
          !urlToValidate.startsWith('https://')) {
        urlToValidate = '$_selectedProtocol$urlToValidate';
      }

      final uri = Uri.parse(urlToValidate);
      if (!uri.hasScheme || uri.host.isEmpty) {
        return false;
      }
      if (uri.path.isNotEmpty && uri.path != '/') {
        return false;
      }
      if (uri.query.isNotEmpty || uri.fragment.isNotEmpty) {
        return false;
      }

      final host = uri.host.toLowerCase();
      if (host.contains(' ') || host.startsWith('.') || host.endsWith('.')) {
        return false;
      }

      final validHostPattern = RegExp(r'^[a-zA-Z0-9.-]+$');
      if (!validHostPattern.hasMatch(host)) {
        return false;
      }

      return true;
    } catch (e) {
      return false;
    }
  }

  String _normalizeUrl(String url) {
    String normalizedUrl = url.trim();

    if (!normalizedUrl.startsWith('http://') &&
        !normalizedUrl.startsWith('https://')) {
      normalizedUrl = '$_selectedProtocol$normalizedUrl';
    }

    try {
      final uri = Uri.parse(normalizedUrl);
      final origin = Uri(
        scheme: uri.scheme,
        host: uri.host,
        port: uri.hasPort ? uri.port : 0,
      );
      final originStr = origin.hasPort && origin.port != 0
          ? '${origin.scheme}://${origin.host}:${origin.port}'
          : '${origin.scheme}://${origin.host}';
      return originStr;
    } catch (_) {
      if (normalizedUrl.endsWith('/')) {
        normalizedUrl = normalizedUrl.substring(0, normalizedUrl.length - 1);
      }
      return normalizedUrl;
    }
  }

  Future<void> _validateUrlAndFetchDatabases() async {
    if (!mounted) return;
    _clearCheckedServer();
    final check = _serverCheck;
    bool outdated() => !mounted || check != _serverCheck;
    final trimmedUrl = _urlController.text.trim();

    if (trimmedUrl.isEmpty) return;

    if (!_isValidUrl(trimmedUrl)) {
      setState(() => _errorMessage = 'Please enter a valid server URL');
      return;
    }

    setState(() => _isLoadingDatabases = true);
    final baseUrl = _normalizeUrl(trimmedUrl);

    try {
      final databases = await OdooApiService().listDatabasesForUrl(baseUrl);
      if (outdated()) return;

      if (databases.isEmpty) {
        await _findHiddenDatabase(
          baseUrl,
          'This server does not expose the database list and no default database could be detected.',
          outdated,
        );
        return;
      }

      setState(() {
        _databases = databases;
        _isLoadingDatabases = false;
        _urlHasError = false;
        _selectedDatabase = databases.contains(_preferredDatabase)
            ? _preferredDatabase
            : databases.first;
      });
    } catch (e) {
      if (outdated()) return;
      if (e.toString().contains('ACCESS_DENIED_DB_LIST')) {
        await _findHiddenDatabase(
          baseUrl,
          // Odoo's own words for a hidden list with no database it picks.
          'The database manager has been disabled by the administrator',
          outdated,
        );
      } else if (e is http.ClientException && e is! SocketException) {
        // The connection was dropped, as some proxies do for the database
        // pages only: the sign-in page may still answer.
        await _findHiddenDatabase(baseUrl, _describeServerError(e), outdated);
      } else {
        setState(() {
          _isLoadingDatabases = false;
          _errorMessage = _describeServerError(e);
        });
      }
    }
  }

  /// What to tell the user about a server that could not be reached.
  String _describeServerError(Object error) {
    if (error is TimeoutException) {
      return 'Connection timeout. Please check your internet connection and try again.';
    }
    if (error is TlsException) {
      // Most often https:// for a server that only speaks http.
      return 'SSL connection failed. Try using HTTP instead of HTTPS or contact your administrator.';
    }
    final text = error.toString().toLowerCase();
    if (text.contains('failed host lookup') ||
        text.contains('nodename nor servname') ||
        text.contains('no address associated')) {
      return 'Server not found. Please check the server address for typos.';
    }
    if (error is SocketException) {
      return 'Unable to connect to server. Check URL and network connection.';
    }
    return 'Could not connect to server. Please check the URL and try again.';
  }

  /// Looks for the database of a server that hides its list or sends an empty
  /// one: its name if the server gives it away, the server's own choice, or the
  /// one last signed into on it. Says [otherwise] when there is none, and
  /// nothing at all once the check is [outdated].
  Future<void> _findHiddenDatabase(
    String baseUrl,
    String otherwise,
    bool Function() outdated,
  ) async {
    // Checked over the same client the sign-in itself uses, so this mode is
    // only offered where that sign-in can go through.
    final serverPicks = OdooServerDatabase.serverPicksDatabase(
      baseUrl,
      client: OdooSessionManager.ioClient,
    );
    final defaultDb = await OdooApiService.findHiddenDatabase(
      baseUrl,
      serverPicks,
    );
    if (outdated()) return;
    if (defaultDb != null && defaultDb.isNotEmpty) {
      setState(() {
        _isLoadingDatabases = false;
        _databases = [defaultDb];
        _selectedDatabase = defaultDb;
        _databaseSettled = true;
      });
      return;
    }
    if (await _useServerPickedDatabase(serverPicks, outdated) ||
        await _useRememberedDatabase(baseUrl, outdated)) {
      return;
    }
    if (outdated()) return;
    setState(() {
      _isLoadingDatabases = false;
      _errorMessage = otherwise;
    });
  }

  /// Hides the database field when [serverPicks] says that the server picks its
  /// own database although it hides the list, unless the check is [outdated] by
  /// then: the one for the new address decides. Returns whether it picks one.
  Future<bool> _useServerPickedDatabase(
    Future<bool> serverPicks,
    bool Function() outdated,
  ) async {
    if (!await serverPicks) return false;
    if (outdated()) return true;
    setState(() {
      _isLoadingDatabases = false;
      _databases.clear();
      _selectedDatabase = null;
      _serverPicksDatabase = true;
      _databaseSettled = true;
      _errorMessage = null;
      _dbInfoMessage = null;
    });
    return true;
  }

  /// Settles on the database last signed into on [baseUrl]'s server, as a
  /// browser falls back to the one in its session cookie. Only for a server
  /// that hides its list and picks no database itself. Returns whether there
  /// was one; once the check is [outdated], the one for the new address
  /// decides.
  Future<bool> _useRememberedDatabase(
    String baseUrl,
    bool Function() outdated,
  ) async {
    final remembered = await OdooServerDatabase.rememberedDatabase(baseUrl);
    if (remembered == null) return false;
    if (outdated()) return true;
    setState(() {
      _isLoadingDatabases = false;
      _databases = [remembered];
      _selectedDatabase = remembered;
      _serverPicksDatabase = false;
      _databaseSettled = true;
      _errorMessage = null;
      _dbInfoMessage = null;
    });
    return true;
  }

  String _getFullUrl() {
    final url = _urlController.text.trim();
    if (url.isEmpty) return '';

    if (url.startsWith('http://') || url.startsWith('https://')) {
      return url;
    }

    return '$_selectedProtocol$url';
  }

  /// Signs in and stores an additional account.
  ///
  /// Authenticates directly rather than through `loginAndSaveSession`, so the
  /// expiry guard there does not cover this path and is repeated below —
  /// without it an expired database could be added through the switcher.
  ///
  /// Host-lookup failures are named separately from connection failures: a
  /// name that does not resolve is a typo, not a network fault.
  Future<void> _addAccount() async {
    final fullUrl = _getFullUrl();
    var finalDb = _selectedDatabase ?? '';
    if (fullUrl.isEmpty || (finalDb.isEmpty && !_serverPicksDatabase)) {
      setState(() {
        _errorMessage = 'Please configure server and database first.';
        _isLoading = false;
      });
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final OdooSessionModel? newSession;
      if (finalDb.isEmpty) {
        newSession = await OdooSessionManager.signInOnServerDatabase(
          serverUrl: fullUrl,
          username: _emailController.text.trim(),
          password: _passwordController.text,
        );
        finalDb = newSession.database;
      } else {
        newSession = await OdooSessionManager.authenticate(
          serverUrl: fullUrl,
          database: finalDb,
          username: _emailController.text.trim(),
          password: _passwordController.text,
        );
      }

      if (newSession == null) {
        setState(() {
          _errorMessage =
              'Authentication failed. Please check your credentials.';
          _isLoading = false;
        });
        return;
      }

      final sessionService = SessionService.instance;
      await sessionService.storeAccount(newSession, _passwordController.text);

      try {
        final prefs = await SharedPreferences.getInstance();
        List<String> urls = prefs.getStringList('previous_server_urls') ?? [];
        urls.removeWhere((u) => u == fullUrl);
        urls.insert(0, fullUrl);
        if (urls.length > 10) {
          urls = urls.take(10).toList();
        }
        await prefs.setStringList('previous_server_urls', urls);
      } catch (_) {}

      await sessionService.switchToAccount(newSession);

      if (!mounted) return;

      setState(() {
        _isLoading = false;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!context.mounted) return;
        CustomSnackbar.showSuccess(
          context,
          'Account added and switched successfully',
        );
      });
    } catch (e) {
      // An expired database is not added either, and the sign-in screen says
      // so where it says "wrong password".
      if (e is DatabaseExpiredException) {
        if (mounted) {
          setState(() {
            _errorMessage = DatabaseExpiredException.message;
            _isLoading = false;
          });
        }
        return;
      }

      // An account without Sales access is not added: nothing was stored, and
      // the session the user is signed in with stays as it was. OK on the popup
      // takes the user back to Configuration.
      if (mounted &&
          await AccessDeniedDialog.showIfAccessError(
            context,
            e,
            buttonLabel: 'OK',
          )) {
        _backToConfiguration();
        return;
      }

      final errorStr = e.toString().toLowerCase();
      if (e is ServerDatabaseTwoFactorRequired ||
          errorStr.contains('mfa') ||
          errorStr.contains('two factor') ||
          errorStr.contains('2fa') ||
          errorStr.contains('totp') ||
          errorStr.contains('verification code required')) {
        if (mounted) {
          final result = await Navigator.push(
            context,
            MaterialPageRoute(
              builder: (context) => TotpPage(
                serverUrl: fullUrl,
                database: finalDb,
                username: _emailController.text.trim(),
                password: _passwordController.text,
                protocol: _selectedProtocol,
                isAddingAccount: true,
              ),
            ),
          );

          if (result == true) {
            try {
              final session = await OdooSessionManager.getCurrentSession();
              if (session != null) {
                final sessionService = SessionService.instance;
                await sessionService.storeAccount(
                  session,
                  _passwordController.text,
                );

                try {
                  final prefs = await SharedPreferences.getInstance();
                  List<String> urls =
                      prefs.getStringList('previous_server_urls') ?? [];
                  urls.removeWhere((u) => u == fullUrl);
                  urls.insert(0, fullUrl);
                  if (urls.length > 10) {
                    urls = urls.take(10).toList();
                  }
                  await prefs.setStringList('previous_server_urls', urls);
                } catch (_) {}

                await sessionService.switchToAccount(session);
                if (!mounted) return;
                setState(() {
                  _isLoading = false;
                });
                CustomSnackbar.showSuccess(
                  context,
                  'Account added and switched successfully',
                );
                Navigator.of(
                  context,
                ).pushNamedAndRemoveUntil('/app', (route) => false);
                return;
              }
            } catch (e) {}
          }

          // The code was right but the account may not use the app: TotpPage
          // said why in its popup and closed with `false`.
          if (result == false) {
            _backToConfiguration();
            return;
          }

          setState(() {
            _isLoading = false;
          });
          return;
        }
      }

      setState(() {
        _errorMessage = e is ServerDatabaseSignInException
            ? e.message
            : _parseLoginError(e.toString());
        _isLoading = false;
      });
    }
  }

  /// The account was refused (no Sales access, no Sales module, a portal user,
  /// an access check that could not be made) and the popup has been answered:
  /// leave Add Account for the screen it was opened from. The screen stays
  /// busy while it slides away, so nothing can be tapped twice.
  void _backToConfiguration() {
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  String _parseLoginError(String error) {
    final errorLower = error.toLowerCase();

    if (errorLower.contains('access denied') ||
        errorLower.contains('invalid login') ||
        errorLower.contains('authentication failed') ||
        errorLower.contains('wrong login/password') ||
        errorLower.contains('invalid username or password') ||
        errorLower.contains('login failed')) {
      return 'Invalid username or password. Please check your credentials and try again.';
    }

    if ((errorLower.contains('database') && errorLower.contains('not found')) ||
        (errorLower.contains('database') &&
            errorLower.contains('does not exist')) ||
        (errorLower.contains('psycopg2.operationalerror') &&
            errorLower.contains('does not exist')) ||
        (errorLower.contains('fatal:') &&
            errorLower.contains('does not exist'))) {
      final dbNameMatch = RegExp(
        r'database\s+"?([A-Za-z0-9_\-]+)"?\s+does not exist',
      ).firstMatch(error);
      final dbName = dbNameMatch?.group(1);
      if (dbName != null && dbName.isNotEmpty) {
        return 'The database "$dbName" does not exist on this server. Please verify the name or contact your administrator.';
      }
      return 'The specified database does not exist on this server. Please verify the name or contact your administrator.';
    }

    if (errorLower.contains('failed host lookup') ||
        errorLower.contains('nodename nor servname') ||
        errorLower.contains('no address associated')) {
      return 'Server not found. Please check the server address for typos.';
    }

    if (errorLower.contains('connection refused')) {
      return 'Server is not responding. Please verify the server address and '
          'port, and that Odoo is running.';
    }

    if (errorLower.contains('connection') ||
        errorLower.contains('network') ||
        errorLower.contains('timeout') ||
        errorLower.contains('unreachable')) {
      return 'Unable to connect to server. Please check your internet connection and server URL.';
    }

    if (errorLower.contains('500') ||
        errorLower.contains('internal server error')) {
      return 'Server error occurred. Please try again later or contact your administrator.';
    }

    return 'Failed to add account: $error';
  }

  @override
  Widget build(BuildContext context) {
    if (_errorMessage != _inlineError) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() {
          _inlineError = _errorMessage;
        });
      });
    }

    return LoginLayout(
      title: 'Add Account',
      subtitle: _currentStep == AddAccountStep.server
          ? 'Configure your server connection'
          : 'Enter your credentials',
      backButton: Positioned(
        top: 24,
        left: 0,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: () {
              if (_currentStep == AddAccountStep.credentials) {
                setState(() {
                  _currentStep = AddAccountStep.server;
                  _errorMessage = null;
                  _inlineError = null;
                });
              } else {
                Navigator.of(context).pop();
              }
            },
            borderRadius: BorderRadius.circular(32),
            child: Container(
              height: 64,
              width: 64,
              alignment: Alignment.center,
              child: const HugeIcon(
                icon: HugeIcons.strokeRoundedArrowLeft01,
                color: Colors.white,
                size: 24,
              ),
            ),
          ),
        ),
      ),
      child: Form(
        key: _formKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_currentStep == AddAccountStep.server) ...[
              LoginUrlAutocompleteField(
                controller: _urlController,
                suggestions: _urlHistory,
                onSuggestionSelected: (selection) =>
                    _setUrlFromFullUrl(selection),
                child: LoginUrlTextField(
                  controller: _urlController,
                  hint: 'Server Address',
                  prefixIcon: HugeIcons.strokeRoundedServerStack01,
                  enabled: !_isLoading,
                  hasError: _urlHasError,
                  selectedProtocol: _selectedProtocol,
                  isLoading: _isLoadingDatabases,
                  autovalidateMode: _shouldValidate
                      ? AutovalidateMode.onUserInteraction
                      : AutovalidateMode.disabled,
                  validator: (value) {
                    if (!_shouldValidate) return null;
                    if (value == null || value.isEmpty) {
                      return 'Server URL is required';
                    }
                    return null;
                  },
                  onProtocolChanged: (protocol) {
                    setState(() {
                      _selectedProtocol = protocol;
                    });
                    _validateUrlAndFetchDatabases();
                  },
                  onChanged: (value) {
                    // An edit takes effect at once: Next must never go on with
                    // the server before.
                    _clearCheckedServer();
                    setState(() {
                      _urlHasError = false;
                    });

                    _debounceTimer = Timer(
                      const Duration(milliseconds: 700),
                      () {
                        if (mounted) {
                          _validateUrlAndFetchDatabases();
                        }
                      },
                    );
                  },
                ),
              ),
              const SizedBox(height: 16),
              if (!_databaseSettled &&
                  (_databases.isNotEmpty || _isLoadingDatabases)) ...[
                LoginDropdownField(
                  hint: _isLoadingDatabases ? 'Loading...' : 'Database',
                  value: _selectedDatabase,
                  items: _databases,
                  onChanged: _isLoading || _isLoadingDatabases
                      ? null
                      : (String? newValue) {
                          setState(() {
                            _selectedDatabase = newValue;
                            _preferredDatabase = newValue;
                            _dbHasError =
                                (newValue == null || newValue.isEmpty);
                            _errorMessage = null;
                          });
                        },
                  validator: (value) {
                    if (!_shouldValidate) return null;
                    if (value == null || value.isEmpty) {
                      return 'Database is required';
                    }
                    return null;
                  },
                  hasError: _dbHasError,
                  autovalidateMode: _shouldValidate
                      ? AutovalidateMode.onUserInteraction
                      : AutovalidateMode.disabled,
                ),
                const SizedBox(height: 16),
                if (_dbInfoMessage != null) ...[
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8.0),
                    child: Text(
                      _dbInfoMessage!,
                      style: GoogleFonts.manrope(
                        color: Colors.white70,
                        fontSize: 12,
                        fontWeight: FontWeight.w400,
                      ),
                    ),
                  ),
                ],
              ],

              LoginErrorDisplay(error: _inlineError),

              LoginButton(
                text: 'Next',
                isLoading: _isLoadingDatabases,
                onPressed:
                    (!_isLoadingDatabases) &&
                        (_selectedDatabase != null || _serverPicksDatabase)
                    ? () {
                        setState(() {
                          _shouldValidate = true;
                        });
                        final canProceed =
                            _selectedDatabase != null || _serverPicksDatabase;
                        if (canProceed) {
                          setState(() {
                            _currentStep = AddAccountStep.credentials;
                            _shouldValidate = false;
                            _errorMessage = null;
                            _inlineError = null;
                          });
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (mounted) {
                              FocusScope.of(context).requestFocus(_emailFocus);
                            }
                          });
                        }
                      }
                    : null,
              ),
            ] else ...[
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  LoginTextField(
                    controller: _emailController,
                    hint: 'Email / Username',
                    prefixIcon: HugeIcons.strokeRoundedMail01,
                    keyboardType: TextInputType.emailAddress,
                    enabled: !_isLoading,
                    focusNode: _emailFocus,
                    hasError: _emailHasError,
                    autovalidateMode: _shouldValidate
                        ? AutovalidateMode.onUserInteraction
                        : AutovalidateMode.disabled,
                    validator: (value) {
                      if (!_shouldValidate) return null;
                      if (value == null || value.isEmpty) {
                        return 'Email is required';
                      }
                      return null;
                    },
                    onChanged: (val) {
                      setState(() {
                        _emailHasError = val.isEmpty;
                        if (_inlineError != null) {
                          _inlineError = null;
                        }
                      });
                    },
                  ),
                  const SizedBox(height: 16),

                  LoginTextField(
                    controller: _passwordController,
                    hint: 'Password',
                    prefixIcon: HugeIcons.strokeRoundedLockPassword,
                    obscureText: _obscurePassword,
                    enabled: !_isLoading,
                    focusNode: _passwordFocus,
                    hasError: _passwordHasError,
                    autovalidateMode: _shouldValidate
                        ? AutovalidateMode.onUserInteraction
                        : AutovalidateMode.disabled,
                    validator: (value) {
                      if (!_shouldValidate) return null;
                      if (value == null || value.isEmpty) {
                        return 'Password is required';
                      }
                      return null;
                    },
                    suffixIcon: IconButton(
                      icon: Icon(
                        _obscurePassword
                            ? HugeIcons.strokeRoundedView
                            : HugeIcons.strokeRoundedViewOff,
                        size: 20,
                        color: Colors.black54,
                      ),
                      onPressed: () {
                        setState(() {
                          _obscurePassword = !_obscurePassword;
                        });
                      },
                    ),
                    onChanged: (val) {
                      setState(() {
                        _passwordHasError = val.isEmpty;
                        if (_inlineError != null) {
                          _inlineError = null;
                        }
                      });
                    },
                  ),
                ],
              ),
              const SizedBox(height: 16),

              LoginErrorDisplay(error: _inlineError),

              LoginButton(
                text: 'Add Account',
                isLoading: _isLoading,
                loadingWidget: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      'Adding Account',
                      style: GoogleFonts.manrope(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 12),
                    LoadingAnimationWidget.staggeredDotsWave(
                      color: Colors.white,
                      size: 28,
                    ),
                  ],
                ),
                onPressed: _isLoading
                    ? null
                    : () async {
                        FocusScope.of(context).unfocus();
                        setState(() {
                          _shouldValidate = true;
                        });

                        final formValid =
                            _formKey.currentState?.validate() ?? false;
                        setState(() {
                          _emailHasError = _emailController.text.isEmpty;
                          final pwd = _passwordController.text;
                          _passwordHasError = pwd.isEmpty;
                          _inlineError = null;
                        });

                        if (!formValid) {
                          await HapticFeedback.lightImpact();
                          return;
                        }

                        await _addAccount();

                        if (!mounted) return;
                        if (_errorMessage != null) {
                          await HapticFeedback.heavyImpact();
                          setState(() {
                            _inlineError = _errorMessage;
                          });
                        }
                      },
              ),
            ],
          ],
        ),
      ),
    );
  }
}
