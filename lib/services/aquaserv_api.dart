import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../models/bill.dart';
import 'bill_http.dart';

/// Preia facturile de apă-canal din contul AquaOnline (aquaserv.ro, Târgu
/// Mureș). Fără API: logare prin formularul site-ului (utilizator + parolă,
/// fără cod), apoi pagina „Facturi servicii apă-canal”, care conține listele
/// tuturor codurilor de client ale contului.
class AquaservApi {
  static const _base = 'https://aquaserv.ro';
  static const _ua =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 '
      'Safari/604.1';

  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 20);
  final Map<String, String> _cookies = {};

  /// Codurile de client ale contului: cod → denumire client.
  final Map<String, String> locations = {};

  void close() => _client.close(force: true);

  /// Cerere cu redirecționări urmate manual, păstrând cookie-urile.
  Future<(String, int, Uint8List)> _send(
    String method,
    String url, {
    Map<String, String>? form,
  }) async {
    var uri = Uri.parse(url);
    var verb = method;
    Map<String, String>? body = form;
    try {
      for (var hop = 0; hop < 8; hop++) {
        final req = await _client.openUrl(verb, uri);
        req.followRedirects = false;
        req.headers
          ..set(HttpHeaders.userAgentHeader, _ua)
          ..set(HttpHeaders.acceptLanguageHeader, 'ro-RO,ro;q=0.9')
          ..set('Referer', '$_base/login');
        if (_cookies.isNotEmpty) {
          req.headers.set(
            HttpHeaders.cookieHeader,
            _cookies.entries.map((e) => '${e.key}=${e.value}').join('; '),
          );
        }
        if (body != null) {
          req.headers
            ..contentType = ContentType(
              'application',
              'x-www-form-urlencoded',
              charset: 'utf-8',
            )
            ..set('Origin', _base);
          req.add(utf8.encode(Uri(queryParameters: body).query));
        }
        final resp = await req.close().timeout(const Duration(seconds: 30));
        for (final c in resp.cookies) {
          _cookies[c.name] = c.value;
        }
        final location = resp.headers.value(HttpHeaders.locationHeader);
        if (resp.isRedirect || (resp.statusCode >= 300 && location != null)) {
          await resp.drain<void>();
          if (location == null) break;
          uri = uri.resolve(location);
          verb = 'GET';
          body = null;
          continue;
        }
        final builder = BytesBuilder(copy: false);
        await resp.forEach(builder.add).timeout(const Duration(seconds: 60));
        return (uri.toString(), resp.statusCode, builder.takeBytes());
      }
      throw BillFetchException('Aquaserv: prea multe redirecționări.');
    } on SocketException {
      throw BillFetchException('Fără conexiune la internet.');
    } on TimeoutException {
      throw BillFetchException('Aquaserv nu a răspuns la timp.');
    } on HandshakeException {
      throw BillFetchException('Conexiune securizată eșuată cu Aquaserv.');
    } on HttpException {
      throw BillFetchException('Eroare de comunicare cu Aquaserv.');
    }
  }

  static String _text(Uint8List bytes) =>
      utf8.decode(bytes, allowMalformed: true);

  static String _clean(String html) => html
      .replaceAll(RegExp(r'<[^>]+>'), ' ')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  static bool _hasInvoices(String html) =>
      html.contains('select_profile') || html.contains('class="invoices');

  /// Logare cu utilizatorul și parola AquaOnline.
  Future<void> login(String user, String password) async {
    _cookies.clear();
    final (_, _, page) = await _send('GET', '$_base/login');
    final csrf =
        RegExp(r'''name=["']csrf_hash_name["']\s+value=["']([^"']*)["']''')
            .firstMatch(_text(page))
            ?.group(1) ??
        _cookies['default_csrf_cookie_name'] ??
        '';
    await _send(
      'POST',
      '$_base/login',
      form: {
        'csrf_hash_name': csrf,
        'email': user.trim(),
        'password': password,
        'redirect_to': 'istoric-facturi',
      },
    );
    final html = await _invoicesHtml();
    if (html == null) {
      throw BillFetchException(
        'Aquaserv: utilizatorul sau parola nu sunt corecte.',
      );
    }
    _page = html;
  }

  String? _page;

  /// Folosește direct o pagină de facturi deja descărcată (teste).
  void usePage(String html) => _page = html;

  Future<String?> _invoicesHtml() async {
    final (url, status, bytes) = await _send('GET', '$_base/istoric-facturi');
    final html = _text(bytes);
    if (status >= 400 || url.contains('/login') || !_hasInvoices(html)) {
      return null;
    }
    return html;
  }

  static final _list = RegExp(
    r'''<ul[^>]*class=["'][^"']*\binvoices\b[^"']*\bprofile_([A-Z0-9]+)[^"']*["'][^>]*>(.*?)</ul>''',
    caseSensitive: false,
    dotAll: true,
  );
  static final _item = RegExp(
    r'''<li[^>]*data-invoice-number=[^>]*>(.*?)</li>''',
    caseSensitive: false,
    dotAll: true,
  );

  /// Valoarea câmpului cu eticheta [label] dintr-un rând de factură.
  static String _field(String li, String label) => _clean(
    RegExp(
          '<span>\\s*$label\\s*</span>(.*?)</div>',
          caseSensitive: false,
          dotAll: true,
        ).firstMatch(li)?.group(1) ??
        '',
  );

  static double _money(String s) => parseAmount(s);

  /// Rândurile de factură: (cod client, număr, emisă, scadentă, valoare,
  /// rest, link PDF).
  Iterable<(String, String, DateTime?, DateTime?, double, double, String?)>
  _rows(String html) sync* {
    for (final l in _list.allMatches(html)) {
      final code = l.group(1)!;
      for (final m in _item.allMatches(l.group(2)!)) {
        final li = m.group(1)!;
        final number = _field(li, 'Nr\\. Factura');
        if (number.isEmpty) continue;
        final pdf = RegExp(r'''href=["']([^"']*download_pdf[^"']*)["']''')
            .firstMatch(li)
            ?.group(1);
        yield (
          code,
          number,
          parseBillDate(_field(li, 'Data Facturii')),
          parseBillDate(_field(li, 'Data Scadentei')),
          _money(_field(li, 'Valoare Factura')),
          _money(_field(li, 'Rest de Plata')),
          pdf == null ? null : Uri.parse(_base).resolve(pdf).toString(),
        );
      }
    }
  }

  /// Facturile cu rest de plată și, pentru codurile din [since], cele
  /// achitate emise după data respectivă. Necesită [login] înainte.
  List<Bill> fetchOpenBills({
    Map<String, DateTime> since = const {},
    DateTime? sinceDefault,
    Set<String> skip = const {},
  }) {
    final html = _page;
    if (html == null) return const [];
    for (final m in RegExp(
      r'''<option[^>]*value=["']([A-Z0-9]+)["'][^>]*>(.*?)</option>''',
      caseSensitive: false,
      dotAll: true,
    ).allMatches(html)) {
      locations[m.group(1)!] = _clean(m.group(2)!)
          .replaceAll(RegExp(r'\s*CodClient:.*$'), '');
    }
    final now = DateTime.now();
    final bills = <Bill>[];
    final seen = <String>{};
    for (final (code, number, issued, due, amount, rest, _) in _rows(html)) {
      if (skip.contains(code) || !seen.add('$code|$number')) continue;
      final open = rest > 0;
      if (!open) {
        final from = since[code] ?? sinceDefault;
        if (issued == null || from == null || !issued.isAfter(from)) continue;
      }
      bills.add(
        Bill(
          id: Bill.buildId(BillProvider.aquaserv, code, number),
          provider: BillProvider.aquaserv,
          contractCode: code,
          address: locations[code] ?? '',
          invoiceNumber: number,
          amount: amount,
          balance: rest,
          issueDate: issued,
          dueDate: due,
          fetchedAt: now,
          openAtProvider: open,
        ),
      );
    }
    return bills;
  }

  /// PDF-ul facturii [invoiceNumber] a clientului [code]. Necesită [login].
  Future<Uint8List?> fetchInvoicePdf(String code, String invoiceNumber) async {
    final html = _page;
    if (html == null) return null;
    final url = _rows(html)
        .where((r) => r.$1 == code && r.$2 == invoiceNumber)
        .firstOrNull
        ?.$7;
    if (url == null) return null;
    final (_, _, bytes) = await _send('GET', url);
    return isPdf(bytes) ? bytes : null;
  }
}
