import 'dart:convert';

import '../models/bill.dart';
import 'bill_http.dart';

/// Preia lista de plată a întreținerii din e-bloc.ro, prin portalul web
/// (logare cu utilizator și parolă, apoi cereri `ajax` cu sesiunea din
/// cookie-uri), după integrarea open-source HAForgeLabs/utilitati_romania.
///
/// Fiecare apartament devine un „loc de consum”, iar lista lunii o factură
/// emisă la începutul lunii următoare (lista pe noiembrie apare în
/// decembrie), ca să se potrivească logicii de la Chirie.
class EblocApi {
  static const _base = 'https://www.e-bloc.ro';
  static const _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/147.0.0.0 Safari/537.36';

  final JsonHttp _http = JsonHttp();

  /// Apartamentele contului (`asociație:apartament` → descriere), cunoscute
  /// după [fetchOpenBills].
  final Map<String, String> locations = {};

  Future<void> login(String username, String password) async {
    final resp = await _http.send(
      'POST',
      '$_base/index.php?profil=0',
      headers: const {
        'User-Agent': _userAgent,
        'Origin': _base,
        'Referer': '$_base/',
      },
      form: {'pUser': username, 'pPass': password},
    );
    final text = utf8.decode(resp.bytes, allowMalformed: true);
    final lower = text.toLowerCase();
    final stillLoginForm =
        text.contains('pUser') &&
        text.contains('pPass') &&
        !lower.contains('iesire') &&
        !lower.contains('logout');
    if (resp.status >= 400 || (resp.status == 200 && stillLoginForm)) {
      throw BillFetchException(
        'e-bloc: autentificare eșuată. Verifică utilizatorul și parola.',
      );
    }
  }

  Future<String> _page(String path) async {
    final resp = await _http.send(
      'GET',
      '$_base/$path',
      headers: const {'User-Agent': _userAgent, 'Referer': '$_base/'},
    );
    return utf8.decode(resp.bytes, allowMalformed: true);
  }

  Future<Map<String, dynamic>> _ajax(
    String endpoint,
    Map<String, String> params,
  ) async {
    final resp = await _http.send(
      'POST',
      '$_base/ajax/$endpoint',
      headers: const {
        'User-Agent': _userAgent,
        'Accept': 'application/json, text/javascript, */*; q=0.01',
        'Origin': _base,
        'Referer': '$_base/index.php?page=10',
        'X-Requested-With': 'XMLHttpRequest',
      },
      form: params,
    );
    if (resp.status != 200) return const {};
    final body = resp.body;
    if (body is Map) return Map<String, dynamic>.from(body);
    if (body is List) return {'data': body};
    return const {};
  }

  /// Vectorii JS din pagină, de forma `gInfoAp[0]["id_ap"] = "123";`.
  static List<Map<String, String>> _jsArray(String html, String name) {
    final rows = <int, Map<String, String>>{};
    final pattern = RegExp(
      '${RegExp.escape(name)}\\s*\\[\\s*(\\d+)\\s*\\]\\s*\\[\\s*["\']([^"\']+)'
      '["\']\\s*\\]\\s*=\\s*(["\'])(.*?)\\3\\s*;',
      dotAll: true,
    );
    for (final m in pattern.allMatches(html)) {
      rows.putIfAbsent(int.parse(m.group(1)!), () => {})[m.group(2)!] = m
          .group(4)!
          .replaceAll(r'\"', '"')
          .replaceAll(r"\'", "'")
          .replaceAll(r'\/', '/')
          .trim();
    }
    final keys = rows.keys.toList()..sort();
    return [for (final k in keys) rows[k]!];
  }

  /// Prima intrare de tip hartă dintr-un răspuns (`{"1": {...}}` ș.a.).
  static Map _first(Map data) {
    for (final v in data.values) {
      if (v is Map) return v;
      if (v is List && v.isNotEmpty && v.first is Map) return v.first as Map;
    }
    return data;
  }

  /// Sumele e-bloc vin uneori în bani (întregi): 12345 = 123,45 lei.
  static double? _money(dynamic v, {bool intInBani = true}) {
    if (v == null || '$v'.trim().isEmpty) return null;
    final text = '$v'.trim();
    final hasDecimal = text.contains(',') || text.contains('.');
    final n = parseAmount(text);
    if (!hasDecimal && n == n.roundToDouble()) {
      if (intInBani && n.abs() >= 100) return n / 100;
      if (n.abs() >= 10000) return n / 100;
    }
    return n;
  }

  static double? _firstMoney(Map source, List<String> keys) {
    for (final k in keys) {
      final v = _money(source[k]);
      if (v != null) return v;
    }
    return null;
  }

  static const _monthNames = [
    'ianuarie',
    'februarie',
    'martie',
    'aprilie',
    'mai',
    'iunie',
    'iulie',
    'august',
    'septembrie',
    'octombrie',
    'noiembrie',
    'decembrie',
  ];

  /// Luna listei, în formatele întâlnite: `2026-11`, `202611`, `11/2026`,
  /// `noiembrie 2026`.
  static DateTime? parseMonth(dynamic raw) {
    final s = '${raw ?? ''}'.trim().toLowerCase();
    if (s.isEmpty) return null;
    var m = RegExp(r'^(\d{4})[-/.]?(\d{1,2})(?:\D|$)').firstMatch(s);
    if (m != null) {
      final month = int.parse(m.group(2)!);
      if (month >= 1 && month <= 12) {
        return DateTime(int.parse(m.group(1)!), month);
      }
    }
    m = RegExp(r'^(\d{1,2})[-/.](\d{4})').firstMatch(s);
    if (m != null) {
      return DateTime(int.parse(m.group(2)!), int.parse(m.group(1)!));
    }
    for (var i = 0; i < 12; i++) {
      if (s.contains(_monthNames[i])) {
        final year = RegExp(r'\d{4}').firstMatch(s);
        if (year != null) return DateTime(int.parse(year.group(0)!), i + 1);
      }
    }
    return null;
  }

  static String? _findMonth(dynamic node) {
    if (node is Map) {
      for (final k in const [
        'luna_afisata',
        'luna',
        'luna_curenta',
        'luna_lista',
        'luna_plata',
      ]) {
        final v = node[k];
        if (v != null && '$v'.trim().isNotEmpty) return '$v';
      }
      for (final v in node.values) {
        final found = _findMonth(v);
        if (found != null) return found;
      }
    } else if (node is List) {
      for (final v in node) {
        final found = _findMonth(v);
        if (found != null) return found;
      }
    }
    return null;
  }

  /// Valoarea listei de plată: un câmp de total sau suma rândurilor ei.
  static double? _listValue(Map data) {
    const keys = [
      'valoare_lista_plata',
      'suma_lista_plata',
      'total_lista_plata',
      'total_lista',
      'total_intretinere',
      'total_luna',
      'total_de_plata_luna',
      'valoare_intretinere',
      'suma_intretinere',
      'intretinere_luna',
    ];
    final direct = _firstMoney(_first(data), keys) ?? _firstMoney(data, keys);
    if (direct != null && direct >= 0 && direct < 10000) return direct;
    for (final k in const [
      'aListaPlata',
      'lista_plata',
      'aFacturi',
      'facturi',
      'cheltuieli',
      'data',
    ]) {
      final list = data[k];
      if (list is! List) continue;
      var total = 0.0;
      var found = false;
      for (final item in list.whereType<Map>()) {
        final v = _firstMoney(item, [...keys, 'valoare', 'suma', 'total']);
        if (v != null && v >= 0 && v < 10000) {
          total += v;
          found = true;
        }
      }
      if (found) return total;
    }
    return null;
  }

  /// Lista de plată curentă a fiecărui apartament, ca factură. Apartamentele
  /// din [skip] sunt ignorate. Apelează [login] înainte.
  Future<List<Bill>> fetchOpenBills({Set<String> skip = const {}}) async {
    final associations = <String, String>{};
    final apartments = <Map<String, String>>[];
    for (final path in const [
      'index.php?page=19',
      'index.php?page=10',
      'index.php?page=11',
    ]) {
      final html = await _page(path);
      for (final a in _jsArray(html, 'gInfoAsoc')) {
        final id = a['id_asoc'] ?? a['id'] ?? '';
        if (id.isNotEmpty) {
          associations[id] = a['nume'] ?? a['denumire'] ?? a['asoc'] ?? '';
        }
      }
      for (final ap in _jsArray(html, 'gInfoAp')) {
        final id = ap['id_ap'] ?? ap['id'] ?? '';
        if (id.isEmpty || id == '0' || (ap['id_asoc'] ?? '').isEmpty) continue;
        if (!apartments.any(
          (x) => x['id_asoc'] == ap['id_asoc'] && x['id_ap'] == id,
        )) {
          apartments.add({...ap, 'id_ap': id});
        }
      }
      if (apartments.isNotEmpty) break;
    }
    if (apartments.isEmpty) {
      throw BillFetchException(
        'e-bloc: nu am găsit niciun apartament în cont.',
      );
    }

    final bills = <Bill>[];
    final now = DateTime.now();
    for (final ap in apartments) {
      final asoc = ap['id_asoc']!;
      final idAp = ap['id_ap']!;
      final code = '$asoc:$idAp';
      final number = ap['ap'] ?? ap['apartament'] ?? ap['nr_ap'] ?? idAp;
      final assocName = associations[asoc] ?? '';
      locations[code] = [
        'Ap. $number',
        if ((ap['nume'] ?? '').isNotEmpty) ap['nume']!,
        if (assocName.isNotEmpty) assocName,
      ].join(' · ');
      if (skip.contains(code)) continue;

      final params = {'pIdAsoc': asoc, 'pIdAp': idAp};
      final info = await _ajax('AjaxGetHomeApInfo.php', params);
      final debts = await _ajax('AjaxGetPlatiDatorii.php', params);

      final month =
          parseMonth(_findMonth(_first(info))) ?? parseMonth(_findMonth(debts));
      final value = _listValue(debts) ?? _listValue(info);
      const balanceKeys = [
        'suma_de_plata',
        'suma_plata',
        'total_de_plata',
        'de_plata',
        'rest_plata',
        'rest_de_plata',
        'sold_curent',
        'sold',
        'datorie',
      ];
      final balance =
          _firstMoney(_first(info), balanceKeys) ??
          _firstMoney(_first(debts), balanceKeys);
      final amount = value ?? balance;
      if (month == null || amount == null || amount <= 0) continue;

      final monthKey =
          '${month.year}-${month.month.toString().padLeft(2, '0')}';
      bills.add(
        Bill(
          id: Bill.buildId(BillProvider.ebloc, code, monthKey),
          provider: BillProvider.ebloc,
          contractCode: code,
          address: locations[code]!,
          invoiceNumber: '',
          amount: amount,
          balance: (balance ?? amount) > 0 ? (balance ?? amount) : amount,
          // Lista pe o lună apare în luna următoare.
          issueDate: DateTime(month.year, month.month + 1),
          fetchedAt: now,
          openAtProvider: (balance ?? 0) > 0,
        ),
      );
    }
    return bills;
  }

  void close() => _http.close();
}
