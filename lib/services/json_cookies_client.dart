import 'package:http/http.dart' as http;

/// Drops the cookies of answers that are not JSON.
///
/// `odoo_rpc` takes any `session_id` cookie for the user's new session, also
/// one on the error page of a proxy or on a Wi-Fi login page that answers in
/// Odoo's place. The user's own id would be lost. Every `OdooClient` of the app
/// gets this client.
///
/// Not for Odoo's own sign-in form: that is a page, and its cookie is needed
/// (see `OdooServerDatabase`).
class JsonCookiesClient extends http.BaseClient {
  JsonCookiesClient(this._inner);

  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await _inner.send(request);
    final headers = response.headers;
    if (headers.containsKey('set-cookie') &&
        !(headers['content-type'] ?? '').contains('json')) {
      headers.remove('set-cookie');
    }
    return response;
  }

  @override
  void close() => _inner.close();
}
