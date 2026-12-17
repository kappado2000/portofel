import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../models/bill.dart';
import 'bill_http.dart';

/// Preia facturile din contul Digi (digi.ro › Contul meu). Digi nu are API
/// public: logarea se face prin formularul site-ului, cu cod de verificare
/// prin SMS/email la o sesiune nouă, iar facturile se citesc din pagina de
/// facturi. Sesiunea (cookie-urile) se salvează între porniri.
class DigiApi implements MfaSessionApi {
  /// Digi trimite codul doar la cerere: prin SMS dacă se poate.
  @override
  Future<void> startMfa(MfaRequired challenge) =>
      resendMfa(challenge, challenge.type);

  static const _base = 'https://www.digi.ro';
  static const _ua =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 '
      'Safari/604.1';

  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 20);
  final Map<String, String> cookies = {};

  /// `false` în fundal: fără logare cu parola (Digi ar trimite un cod).
  @override
  bool allowLogin = true;

  /// Contractele (adresele) contului: cheie → adresă.
  final Map<String, String> locations = {};

  /// Metodele de cod găsite pe pagina 2FA: `sms` / `email` → câmpuri.
  Map<String, Map<String, String>> _mfa = {};

  @override
  Map<String, dynamic> exportSession() => {'cookies': Map.of(cookies)};

  @override
  void restoreSession(Map<String, dynamic>? session) {
    final c = session?['cookies'];
    if (c is Map) c.forEach((k, v) => cookies['$k'] = '$v');
  }

  @override
  void close() => _client.close(force: true);

  /// O cerere cu redirecționări urmate manual (Dart nu le urmează după un
  /// POST), păstrând cookie-urile. Întoarce (adresa finală, status, octeți).
  Future<(String, int, Uint8List)> _send(
    String method,
    String url, {
    Map<String, String>? form,
    bool ajax = false,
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
          ..set('Referer', '$_base/')
          ..set('Origin', _base);
        if (ajax) req.headers.set('X-Requested-With', 'XMLHttpRequest');
        if (cookies.isNotEmpty) {
          req.headers.set(
            HttpHeaders.cookieHeader,
            cookies.entries.map((e) => '${e.key}=${e.value}').join('; '),
          );
        }
        if (body != null) {
          req.headers.contentType = ContentType(
            'application',
            'x-www-form-urlencoded',
            charset: 'utf-8',
          );
          req.add(utf8.encode(Uri(queryParameters: body).query));
        }
        final resp = await req.close().timeout(const Duration(seconds: 30));
        for (final c in resp.cookies) {
          cookies[c.name] = c.value;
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
      throw BillFetchException('Digi: prea multe redirecționări.');
    } on SocketException {
      throw BillFetchException('Fără conexiune la internet.');
    } on TimeoutException {
      throw BillFetchException('Digi nu a răspuns la timp.');
    } on HandshakeException {
      throw BillFetchException('Conexiune securizată eșuată cu Digi.');
    } on HttpException {
      throw BillFetchException('Eroare de comunicare cu Digi.');
    }
  }

  static String _text(Uint8List bytes) =>
      utf8.decode(bytes, allowMalformed: true);

  static bool _isAuth(String url) => url.contains('/auth/');

  // ── Logare ──

  /// Logare cu emailul și parola. Aruncă [MfaRequired] dacă Digi cere cod.
  Future<void> login(String email, String password) async {
    if (!allowLogin) {
      throw BillFetchException(
        'Digi: sesiunea a expirat; deschide aplicația pentru cod.',
      );
    }
    cookies.clear();
    final (url, _, bytes) = await _send(
      'POST',
      '$_base/auth/login?redirectTo=%2F',
      form: {
        'signin-input-app': '0',
        'signin-input-email': email.trim(),
        'signin-input-password': password,
        'signin-submit-button': '',
      },
    );
    if (url.contains('/auth/2fa')) {
      _throwMfa(_text(bytes));
    }
    if (url.contains('/auth/login')) {
      throw BillFetchException('Digi: emailul sau parola nu sunt corecte.');
    }
    if (url.contains('/auth/address-select')) {
      await _confirmAddress(_text(bytes));
    }
  }

  Never _throwMfa(String html) {
    _mfa = _parseMfa(html);
    if (_mfa.isEmpty) {
      throw BillFetchException(
        'Digi cere un cod de verificare, dar pagina nu a putut fi citită.',
      );
    }
    final method = _mfa.containsKey('sms') ? 'sms' : 'email';
    throw MfaRequired(
      method,
      method == 'sms' ? 'SMS' : 'EMAIL',
      _mfa[method]?['label'] ?? '',
      provider: 'Digi',
    );
  }

  static final _input = RegExp(r'<input[^>]*>', caseSensitive: false);
  static final _attr = RegExp(
    r'''([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')''',
    caseSensitive: false,
  );
  static final _hex32 = RegExp(r'\b[a-f0-9]{32}\b', caseSensitive: false);

  static Map<String, String> _attrs(String tag) => {
    for (final m in _attr.allMatches(tag))
      m.group(1)!.toLowerCase(): m.group(2) ?? m.group(3) ?? '',
  };

  /// Câmpurile ascunse ale paginii (nume → valoare).
  static Map<String, String> _hidden(String html) => {
    for (final m in _input.allMatches(html))
      if ((_attrs(m.group(0)!)['type'] ?? '').toLowerCase() == 'hidden' &&
          (_attrs(m.group(0)!)['name'] ?? '').isNotEmpty)
        _attrs(m.group(0)!)['name']!: _attrs(m.group(0)!)['value'] ?? '',
  };

  /// Metodele de trimitere a codului de pe pagina 2FA. SMS: identificatorul
  /// telefonului (32 de caractere hex); email: câmpul ascuns cu adresa.
  static Map<String, Map<String, String>> _parseMfa(String html) {
    final hidden = _hidden(html);
    final methods = <String, Map<String, String>>{};
    String? phone;
    for (final e in hidden.entries) {
      final k = e.key.toLowerCase();
      if ((k.contains('phone') || k.contains('telefon')) &&
          _hex32.hasMatch(e.value)) {
        phone = e.value;
        break;
      }
    }
    // Telefonul poate fi și o opțiune într-o listă.
    final option = RegExp(
      r'''<option[^>]*value=["']([a-f0-9]{32})["'][^>]*>(.*?)</option>''',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(html);
    phone ??= option?.group(1);
    if (phone == null && html.toLowerCase().contains('sms')) {
      final tokens = _hex32.allMatches(html).map((m) => m.group(0)!).toSet();
      if (tokens.length == 1) phone = tokens.first;
    }
    if (phone != null) {
      methods['sms'] = {
        'phone': phone,
        'label': option == null ? '' : _clean(option.group(2)!),
      };
    }
    for (final e in hidden.entries) {
      final k = e.key.toLowerCase();
      if (k.contains('mail') && e.value.isNotEmpty) {
        methods['email'] = {'field': e.key, 'value': e.value, 'label': ''};
        break;
      }
    }
    return methods;
  }

  Map<String, String> _mfaFields(String method) {
    final m = _mfa[method] ?? const {};
    return method == 'sms'
        ? {'phone': m['phone'] ?? ''}
        : {if (m['field'] != null) m['field']!: m['value'] ?? ''};
  }

  /// Trimite codul prin metoda aleasă la [challenge] (prima dată și la
  /// „Retrimite”).
  @override
  Future<void> resendMfa(MfaRequired challenge, String type) async {
    final method = type == 'SMS' ? 'sms' : 'email';
    if (!_mfa.containsKey(method)) {
      throw BillFetchException(
        'Digi nu oferă trimiterea codului prin ${type == 'SMS' ? 'SMS' : 'email'}.',
      );
    }
    final (_, status, _) = await _send(
      'POST',
      '$_base/api-post-2fa-send-code',
      form: {'action': 'myAccount2FASend', ..._mfaFields(method)},
      ajax: true,
    );
    if (status >= 400) {
      throw BillFetchException('Digi nu a trimis codul ($status).');
    }
    challenge
      ..uuid = method
      ..type = type
      ..recipient = _mfa[method]?['label'] ?? '';
  }

  /// Confirmă codul primit, apoi alege adresa dacă Digi o cere.
  @override
  Future<void> completeMfa(String method, String code) async {
    final (_, status, bytes) = await _send(
      'POST',
      '$_base/api-post-2fa-validate-code',
      form: {
        'action': 'myAccount2FAVerify',
        ..._mfaFields(method),
        'code': code.trim(),
      },
      ajax: true,
    );
    Map? data;
    try {
      final d = jsonDecode(_text(bytes));
      if (d is Map) data = d;
    } catch (_) {}
    if (status >= 400 || (data != null && data['success'] == false)) {
      final msg = '${data?['message'] ?? ''}'.trim();
      throw BillFetchException(
        'Codul a fost respins${msg.isEmpty || msg.length > 80 ? '' : ': $msg'}.',
      );
    }
    final (url, _, page) = await _send(
      'GET',
      '$_base/auth/address-select?redirectTo=%2F',
    );
    if (url.contains('/auth/address-select')) {
      await _confirmAddress(_text(page));
    }
  }

  /// Digi cere alegerea unei adrese după logare; pagina de facturi le arată
  /// oricum pe toate, așa că se confirmă prima.
  Future<void> _confirmAddress(String html) async {
    String? id;
    for (final m in _input.allMatches(html)) {
      final a = _attrs(m.group(0)!);
      if ((a['type'] ?? '').toLowerCase() == 'radio' &&
          (a['value'] ?? '').isNotEmpty) {
        id = a['value'];
        break;
      }
    }
    if (id == null) return;
    await _send(
      'POST',
      '$_base/store/address-confirm-existing',
      form: {'address': id, 'order-btn-id': ''},
      ajax: true,
    );
  }

  // ── Facturi ──

  static String _clean(String html) => html
      .replaceAll(RegExp(r'<[^>]+>'), ' ')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&period;', '.')
      .replaceAll('&comma;', ',')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  static double? _money(String text) {
    final s = _clean(text).replaceAll(RegExp(r'[^0-9,.\-]'), '');
    if (s.isEmpty) return null;
    return parseAmount(s.contains(',') || s.contains('.') ? s : '$s.00');
  }

  static String _section(String html, String start, String? end) {
    final i = html.indexOf(start);
    if (i < 0) return '';
    final rest = html.substring(i);
    if (end == null) return rest;
    final j = rest.indexOf(end);
    return j < 0 ? rest : rest.substring(0, j);
  }

  static final _row = RegExp(
    r'''<div class=["']my-account-tbl-row["'][^>]*data-invoice-address=["']([^"']+)["'][^>]*>\s*'''
    r'''(?:<div class=["']my-account-tbl-col select check["']>\s*<button[^>]*data-invoices-id=["'](\d+)["'][^>]*>.*?</button>\s*</div>\s*)?'''
    r'''<div class=["']my-account-tbl-col date["']>\s*(.*?)\s*</div>\s*'''
    r'''<div class=["']my-account-tbl-col description["']>\s*(.*?)\s*<span>\s*(.*?)\s*</span>\s*</div>\s*'''
    r'''<div class=["']my-account-tbl-col amount["']>\s*(.*?)\s*</div>''',
    caseSensitive: false,
    dotAll: true,
  );

  /// Pagina de facturi; aruncă [MfaRequired] / cere logare dacă sesiunea a
  /// expirat.
  Future<String> _invoicesPage(String email, String password) async {
    var (url, _, bytes) = await _send('GET', '$_base/my-account/invoices');
    if (_isAuth(url)) {
      await login(email, password);
      (url, _, bytes) = await _send('GET', '$_base/my-account/invoices');
      if (_isAuth(url)) {
        throw BillFetchException('Digi: logarea nu a reușit.');
      }
    }
    return _text(bytes);
  }

  /// Facturile curente (neachitate) și, pentru adresele din [since], cele
  /// achitate emise după data respectivă.
  Future<List<Bill>> fetchOpenBills(
    String email,
    String password, {
    Map<String, DateTime> since = const {},
    DateTime? sinceDefault,
    Set<String> skip = const {},
  }) async {
    final html = await _invoicesPage(email, password);
    for (final m in RegExp(
      r'''<option[^>]+id=["'](address-[^"']+)["'][^>]*>(.*?)</option>''',
      caseSensitive: false,
      dotAll: true,
    ).allMatches(html)) {
      locations[m.group(1)!] = _clean(m.group(2)!);
    }

    // ID-urile tuturor facturilor, în ordinea din pagină (curente, apoi
    // achitate); cele curente au ID-ul și pe rând.
    final cfg = RegExp(
      r'''<script[^>]+id=["']client-invoices-cfg["'][^>]*>(.*?)</script>''',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(html);
    final allIds = <String>[];
    if (cfg != null) {
      try {
        final list = jsonDecode(cfg.group(1)!.replaceAll('&quot;', '"').trim());
        if (list is List) {
          for (final i in list) {
            if (i is Map && i['id'] != null) allIds.add('${i['id']}');
          }
        }
      } catch (_) {}
    }

    final now = DateTime.now();
    final bills = <Bill>[];
    final current = _section(html, 'Facturi curente', 'Facturi achitate');
    final currentIds = <String>[];
    for (final m in _row.allMatches(current)) {
      final id = m.group(2);
      if (id == null) continue;
      currentIds.add(id);
      final code = m.group(1)!;
      if (skip.contains(code)) continue;
      final detail = await _details(id);
      final amount = detail.$2 ?? _money(m.group(6)!) ?? 0;
      bills.add(
        Bill(
          id: Bill.buildId(BillProvider.digi, code, id),
          provider: BillProvider.digi,
          contractCode: code,
          address: locations[code] ?? '',
          invoiceNumber: detail.$1 ?? id,
          amount: amount,
          balance: detail.$3 ?? amount,
          issueDate: parseBillDate(_clean(m.group(3)!)),
          dueDate: parseBillDate(_clean(m.group(5)!)),
          fetchedAt: now,
          openAtProvider: (detail.$3 ?? amount) > 0,
        ),
      );
    }

    final archiveIds = [...allIds];
    for (final id in currentIds) {
      archiveIds.remove(id);
    }
    final archive = _section(html, 'Facturi achitate', null);
    var idx = 0;
    for (final m in _row.allMatches(archive)) {
      if (idx >= archiveIds.length) break;
      final id = archiveIds[idx++];
      final code = m.group(1)!;
      if (skip.contains(code)) continue;
      final issued = parseBillDate(_clean(m.group(3)!));
      final from = since[code] ?? sinceDefault;
      if (issued == null || from == null || !issued.isAfter(from)) continue;
      final amount = _money(m.group(6)!) ?? 0;
      bills.add(
        Bill(
          id: Bill.buildId(BillProvider.digi, code, id),
          provider: BillProvider.digi,
          contractCode: code,
          address: locations[code] ?? '',
          invoiceNumber: id,
          amount: amount,
          balance: 0,
          issueDate: issued,
          dueDate: parseBillDate(_clean(m.group(5)!)),
          fetchedAt: now,
          openAtProvider: false,
        ),
      );
    }
    return bills;
  }

  /// Detaliile unei facturi: (număr, total, rest de plată, adresa PDF).
  Future<(String?, double?, double?, String?)> _details(String id) async {
    try {
      final (_, status, bytes) = await _send(
        'POST',
        '$_base/my-account/invoices/details?invoice_id=$id',
        form: {'url': '/my-account/invoices/details?invoice_id=$id', 'id': id},
        ajax: true,
      );
      if (status >= 400) return (null, null, null, null);
      final html = _text(bytes);
      final text = _clean(html);
      final number =
          RegExp(
                r'Factura\s+#?\s*([A-Z0-9 .]+?)\s+din\s+data',
                caseSensitive: false,
              )
              .firstMatch(text)
              ?.group(1)
              ?.replaceAll(RegExp(r'\bnr\.?\s*', caseSensitive: false), '')
              .trim();
      double? money(String label) {
        final m = RegExp(
          '>\\s*$label\\s*<.*?>\\s*([0-9]+(?:(?:[.,]|&period;)[0-9]{2})?)\\s*LEI',
          caseSensitive: false,
          dotAll: true,
        ).firstMatch(html);
        return m == null ? null : _money(m.group(1)!);
      }

      final pdf = RegExp(
        r'''href=["']([^"']*?/my-account/invoices/pdf-download[^"']+)["']''',
        caseSensitive: false,
      ).firstMatch(html)?.group(1)?.replaceAll('&amp;', '&');
      return (
        number == null || number == id ? null : number,
        money('Total'),
        money('Rest'),
        pdf == null ? null : Uri.parse(_base).resolve(pdf).toString(),
      );
    } on BillFetchException {
      return (null, null, null, null);
    }
  }

  /// PDF-ul facturii cu ID-ul intern [billKey] (ultima parte din id).
  Future<Uint8List?> fetchInvoicePdf(
    String invoiceId,
    String email,
    String password,
  ) async {
    await _invoicesPage(email, password);
    final url = (await _details(invoiceId)).$4;
    if (url == null) return null;
    final (_, _, bytes) = await _send('GET', url);
    return isPdf(bytes) ? bytes : null;
  }
}
