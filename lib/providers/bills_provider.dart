import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../models/bill.dart';
import '../services/bill_http.dart';
import '../services/electrica_api.dart';
import '../services/aquaserv_api.dart';
import '../services/digi_api.dart';
import '../services/ebloc_api.dart';
import '../services/eon_api.dart';
import '../services/hidroelectrica_api.dart';
import '../services/overdue_notifier.dart';

/// Cere utilizatorului codul de verificare trimis de E.ON pentru contul
/// [username]. Întoarce `null` dacă utilizatorul renunță.
typedef MfaCodePrompt = Future<String?> Function(
  MfaRequired challenge,
  String username,
);

/// Un cont de furnizor conectat. Parola nu se ține în memorie; se citește
/// din stocarea securizată doar când e nevoie.
class BillAccount {
  final String id;
  final BillProvider provider;
  final String username;

  const BillAccount(this.id, this.provider, this.username);
}

/// O pagină de facturi cu nume propriu (ex. „Tata”), care adună anumite
/// adrese din toate conturile. O adresă pusă pe o pagină apare doar acolo,
/// nu și pe pagina principală.
class BillPage {
  final String id;
  String name;

  /// Cheile adreselor (vezi [BillsProvider.locationKey]).
  final Set<String> locations;

  BillPage(this.id, this.name, this.locations);

  Map<String, dynamic> toMap() => {
    'id': id,
    'name': name,
    'locations': locations.toList(),
  };
}

/// Un marcaj adăugat de utilizator la o chirie (ex. „Internet”): cu sumă
/// fixă pe lună ([fixed]) sau trecută în fiecare lună.
class RentExtra {
  final String id;
  final String name;
  final double? fixed;

  const RentExtra({required this.id, required this.name, this.fixed});

  Map<String, dynamic> toMap() => {'id': id, 'name': name, 'fixed': fixed};

  factory RentExtra.fromMap(Map m) => RentExtra(
    id: '${m['id']}',
    name: '${m['name'] ?? ''}',
    fixed: (m['fixed'] as num?)?.toDouble(),
  );
}

/// O chirie: nota lunară cu gunoiul, întreținerea, gazul (E.ON) și
/// curentul (Hidroelectrica) de la o adresă.
class Rent {
  final String id;
  final String name;
  final double garbage;
  final String garbageNote;

  /// Adresa aleasă pe furnizor: numele furnizorului → cheia adresei.
  final Map<String, String> locations;

  /// Pentru prima chirie: cuvintele după care se găsește singură adresa,
  /// cât timp nu a fost aleasă alta.
  final String? match;

  /// Marcajele adăugate de utilizator, în ordinea afișării.
  final List<RentExtra> extras;

  /// Numele date de utilizator marcajelor de bază ([builtinItems] → nume).
  final Map<String, String> labels;

  /// Marcajele de bază șterse de utilizator.
  final Set<String> removed;

  /// Marcajele de bază ale oricărei chirii, cu numele lor implicite.
  static const builtinItems = {
    'gunoi': 'Gunoiul',
    'intretinere': 'Întreținere',
    'gaz': 'Gaz',
    'curent': 'Curent',
  };

  const Rent({
    required this.id,
    required this.name,
    this.garbage = 0,
    this.garbageNote = '',
    this.locations = const {},
    this.match,
    this.extras = const [],
    this.labels = const {},
    this.removed = const {},
  });

  /// Numele afișat al marcajului de bază [item].
  String label(String item) => labels[item] ?? builtinItems[item] ?? item;

  bool shows(String item) => !removed.contains(item);

  Rent copyWith({
    String? name,
    double? garbage,
    String? garbageNote,
    Map<String, String>? locations,
    List<RentExtra>? extras,
    Map<String, String>? labels,
    Set<String>? removed,
  }) => Rent(
    id: id,
    name: name ?? this.name,
    garbage: garbage ?? this.garbage,
    garbageNote: garbageNote ?? this.garbageNote,
    locations: locations ?? this.locations,
    match: match,
    extras: extras ?? this.extras,
    labels: labels ?? this.labels,
    removed: removed ?? this.removed,
  );

  Map<String, dynamic> toMap() => {
    'id': id,
    'name': name,
    'garbage': garbage,
    'garbageNote': garbageNote,
    'locations': locations,
    'match': match,
    'extras': [for (final e in extras) e.toMap()],
    'labels': labels,
    'removed': removed.toList(),
  };

  factory Rent.fromMap(Map m) => Rent(
    id: '${m['id']}',
    name: '${m['name'] ?? 'Chirie'}',
    garbage: (m['garbage'] as num?)?.toDouble() ?? 0,
    garbageNote: '${m['garbageNote'] ?? ''}',
    locations: {
      if (m['locations'] is Map)
        for (final e in (m['locations'] as Map).entries)
          '${e.key}': '${e.value}',
    },
    match: m['match'] as String?,
    extras: [
      if (m['extras'] is List)
        for (final e in (m['extras'] as List).whereType<Map>())
          RentExtra.fromMap(e),
    ],
    labels: {
      if (m['labels'] is Map)
        for (final e in (m['labels'] as Map).entries) '${e.key}': '${e.value}',
    },
    removed: {
      if (m['removed'] is List)
        for (final e in m['removed'] as List) '$e',
    },
  );
}

/// Facturile de utilități ale profilului activ. Facturile stau într-o cutie
/// Hive per profil; datele de logare la furnizori stau în stocarea securizată
/// a sistemului (Keychain / Keystore), nu în Hive.
class BillsProvider extends ChangeNotifier {
  /// Datele de logare se pot citi și cu telefonul blocat (după prima
  /// deblocare de la pornire), pentru verificarea din fundal.
  static const _storage = FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
  );

  /// Actualizare pornită de sistem în fundal: fără logare nouă la E.ON
  /// (ar trimite un cod prin SMS pe care nu-l poate introduce nimeni).
  bool _background = false;

  Box? _billsBox;
  Box? _metaBox;
  String? _profileId;

  List<Bill> _bills = [];
  List<BillAccount> _accounts = [];
  final Map<String, String> _errors = {};
  final Set<String> _hidden = {};
  List<BillPage> _pages = [];
  bool _refreshing = false;

  bool get refreshing => _refreshing;
  bool get hasAnyAccount => _accounts.isNotEmpty;
  List<BillAccount> get accounts => List.unmodifiable(_accounts);
  List<BillAccount> accountsFor(BillProvider p) =>
      _accounts.where((a) => a.provider == p).toList();
  bool isConnected(BillProvider p) => _accounts.any((a) => a.provider == p);

  /// Eroarea ultimei actualizări a unui cont, dacă a avut.
  String? accountError(String accountId) => _errors[accountId];

  /// Când s-au adus ultima dată facturile unui cont.
  DateTime? accountUpdated(String accountId) {
    final v = _metaBox?.get('updated_$accountId');
    return v is String ? DateTime.tryParse(v) : null;
  }

  /// Câte locuri de consum are un cont (după ultima actualizare).
  int accountLocationCount(String accountId) {
    final raw = _metaBox?.get('locations_$accountId');
    return raw is Map ? raw.length : 0;
  }

  /// Erorile ultimei actualizări pentru conturile unui furnizor. Când are
  /// mai multe conturi, fiecare mesaj începe cu utilizatorul contului.
  List<String> errorsFor(BillProvider p) {
    final list = accountsFor(p);
    return [
      for (final a in list)
        if (_errors[a.id] case final e?)
          list.length > 1 ? '${a.username}: $e' : e,
    ];
  }

  /// Momentul de când toate conturile furnizorului sunt la zi (cea mai
  /// veche actualizare dintre ele), sau `null` dacă vreunul nu a fost
  /// actualizat niciodată.
  DateTime? lastUpdated(BillProvider p) {
    DateTime? oldest;
    for (final a in accountsFor(p)) {
      final v = _metaBox?.get('updated_${a.id}');
      final d = v is String ? DateTime.tryParse(v) : null;
      if (d == null) return null;
      if (oldest == null || d.isBefore(oldest)) oldest = d;
    }
    return oldest;
  }

  /// Paginile cu nume propriu, în ordinea creării.
  List<BillPage> get pages => List.unmodifiable(_pages);

  BillPage? pageById(String? id) =>
      id == null ? null : _pages.where((g) => g.id == id).firstOrNull;

  /// Pagina pe care a fost pusă o adresă, sau `null` dacă e pe cea
  /// principală.
  BillPage? pageOfLocation(String key) =>
      _pages.where((g) => g.locations.contains(key)).firstOrNull;

  /// Dacă o adresă aparține paginii [page] (`null` = pagina principală:
  /// adresele alese pentru afișare care nu sunt pe nicio altă pagină).
  bool _inScope(BillProvider p, String code, String? page) {
    final key = _locKey(p, code);
    if (page != null) return pageById(page)?.locations.contains(key) ?? false;
    return !_hidden.contains(key) && pageOfLocation(key) == null;
  }

  Iterable<Bill> _activeIn(String? page) => _bills.where(
    (b) => !b.archived && _inScope(b.provider, b.contractCode, page),
  );

  Future<void> _savePages() async {
    await _metaBox?.put('pages', [for (final g in _pages) g.toMap()]);
    notifyListeners();
  }

  Future<BillPage> addPage(String name) async {
    final page = BillPage(const Uuid().v4(), name.trim(), {});
    _pages.add(page);
    await _savePages();
    return page;
  }

  Future<void> renamePage(String id, String name) async {
    pageById(id)?.name = name.trim();
    await _savePages();
  }

  /// Șterge pagina; adresele ei revin pe pagina principală.
  Future<void> deletePage(String id) async {
    _pages.removeWhere((g) => g.id == id);
    await _savePages();
  }

  /// Stabilește adresele unei pagini. O adresă poate sta pe o singură
  /// pagină, deci cele alese aici sunt scoase de pe celelalte.
  Future<void> setPageLocations(String id, Set<String> keys) async {
    for (final g in _pages) {
      if (g.id == id) {
        g.locations
          ..clear()
          ..addAll(keys);
      } else {
        g.locations.removeAll(keys);
      }
    }
    await _savePages();
  }

  static String _locKey(BillProvider p, String code) => '${p.name}|$code';

  /// Locurile de consum cunoscute ale unui furnizor, din toate conturile
  /// lui, ca (cod, adresă).
  List<(String, String)> locationsFor(BillProvider p) {
    final merged = <String, String>{};
    for (final a in accountsFor(p)) {
      final raw = _metaBox?.get('locations_${a.id}');
      if (raw is Map) raw.forEach((k, v) => merged['$k'] = '$v');
    }
    final list = [for (final e in merged.entries) (e.key, e.value)];
    list.sort((a, b) => a.$2.compareTo(b.$2));
    return list;
  }

  /// Adresele alese pentru afișare ale unui furnizor, ca (cod, adresă):
  /// cele cunoscute de la furnizor plus cele care apar doar pe facturi.
  List<(String, String)> visibleLocationsFor(BillProvider p, [String? page]) {
    final list = locationsFor(p).where((l) => _inScope(p, l.$1, page)).toList();
    final known = {for (final l in list) l.$1};
    for (final b in _activeIn(page).where((b) => b.provider == p)) {
      if (known.add(b.contractCode)) list.add((b.contractCode, b.address));
    }
    return list;
  }

  bool isLocationVisible(BillProvider p, String code) =>
      !_hidden.contains(_locKey(p, code));

  bool get hasHiddenLocations => _hidden.isNotEmpty;

  /// Stabilește exact ce locuri de consum rămân ascunse (chei din
  /// [locationKey]). O mulțime goală le afișează pe toate.
  Future<void> setHiddenLocations(Set<String> hidden) async {
    _hidden
      ..clear()
      ..addAll(hidden);
    await _metaBox?.put('hidden_locations', _hidden.toList());
    notifyListeners();
  }

  Set<String> get hiddenLocations => Set.of(_hidden);

  static String locationKey(BillProvider p, String code) => _locKey(p, code);

  /// Facturile se cer „emise după” această dată, deci cu o zi înainte de
  /// [startDate], ca ziua aleasă să fie inclusă.
  DateTime get _sinceDefault {
    final d = startDate;
    return DateTime(d.year, d.month, d.day).subtract(const Duration(days: 1));
  }

  // ── Chirii ──

  List<Rent> _rents = [];

  /// Chiriile, în ordinea creării. Prima („Chirie”, Cutezanței 43, gunoi
  /// 25 lei) se creează automat.
  List<Rent> get rents => List.unmodifiable(_rents);

  Rent? rentById(String id) => _rents.where((r) => r.id == id).firstOrNull;

  void _loadRents() {
    final raw = _metaBox?.get('rents');
    _rents = [
      if (raw is List)
        for (final m in raw.whereType<Map>()) Rent.fromMap(m),
    ];
    if (_rents.isEmpty) {
      _rents.add(
        Rent(
          id: 'chirie',
          name: 'Chirie',
          garbage: 25,
          garbageNote: '(155 × 2) = 310 / 12',
          match: 'cutezan|43',
        ),
      );
    }
  }

  Future<void> _saveRents() async {
    await _metaBox?.put('rents', [for (final r in _rents) r.toMap()]);
    notifyListeners();
  }

  Future<Rent> addRent(String name) async {
    final rent = Rent(id: const Uuid().v4(), name: name.trim());
    _rents.add(rent);
    await _saveRents();
    return rent;
  }

  Future<void> updateRent(Rent rent) async {
    final i = _rents.indexWhere((r) => r.id == rent.id);
    if (i >= 0) _rents[i] = rent;
    await _saveRents();
  }

  Future<void> deleteRent(String id) async {
    _rents.removeWhere((r) => r.id == id);
    await _saveRents();
  }

  /// Cheia adresei chiriei pentru furnizorul [p] (gaz = E.ON, curent =
  /// Hidroelectrica): cea aleasă sau, la prima chirie, adresa din
  /// Cutezanței 43, găsită după text.
  String? rentLocationKey(Rent rent, BillProvider p) {
    final saved = rent.locations[p.name];
    if (saved != null && saved.isNotEmpty) return saved;
    final match = rent.match;
    if (match == null) return null;
    final words = match.split('|');
    for (final (code, address) in locationsFor(p)) {
      final a = address.toLowerCase();
      if (words.every((w) => RegExp('\\b${RegExp.escape(w)}').hasMatch(a))) {
        return _locKey(p, code);
      }
    }
    return null;
  }

  Future<void> setRentLocation(Rent rent, BillProvider p, String code) =>
      updateRent(
        rent.copyWith(locations: {...rent.locations, p.name: _locKey(p, code)}),
      );

  static String _monthKey(DateTime m) =>
      '${m.year}-${m.month.toString().padLeft(2, '0')}';

  /// Suma trecută de utilizator pentru luna [issueMonth]: întreținerea
  /// ([item] = `intretinere`) sau un marcaj cu sumă lunară ([item] = id-ul
  /// lui).
  double? rentValue(Rent rent, String item, DateTime issueMonth) {
    final map = _metaBox?.get('rent_intretinere');
    final key = item == 'intretinere'
        ? '${rent.id}|${_monthKey(issueMonth)}'
        : '${rent.id}|$item|${_monthKey(issueMonth)}';
    final v = map is Map ? map[key] : null;
    return v is num ? v.toDouble() : null;
  }

  Future<void> setRentValue(
    Rent rent,
    String item,
    DateTime issueMonth,
    double? value,
  ) async {
    final raw = _metaBox?.get('rent_intretinere');
    final map = <String, double>{
      if (raw is Map)
        for (final e in raw.entries)
          if (e.value is num) '${e.key}': (e.value as num).toDouble(),
    };
    final key = item == 'intretinere'
        ? '${rent.id}|${_monthKey(issueMonth)}'
        : '${rent.id}|$item|${_monthKey(issueMonth)}';
    value == null ? map.remove(key) : map[key] = value;
    await _metaBox?.put('rent_intretinere', map);
    notifyListeners();
  }

  double? rentIntretinere(Rent rent, DateTime issueMonth) =>
      rentValue(rent, 'intretinere', issueMonth);

  /// Lunile salvate în istoricul chiriei, cele mai noi primele. Fiecare e
  /// o hartă cu `month` (yyyy-MM, luna emiterii facturilor), `title`,
  /// `lines` (rândurile notei), `total` și `savedAt`.
  List<Map<String, dynamic>> rentHistory(Rent rent) {
    final raw = _metaBox?.get('rent_history_${rent.id}');
    final list = [
      if (raw is List)
        for (final m in raw.whereType<Map>()) Map<String, dynamic>.from(m),
    ];
    list.sort((a, b) => '${b['month']}'.compareTo('${a['month']}'));
    return list;
  }

  /// Salvează (sau înlocuiește) luna [issueMonth] în istoricul chiriei.
  Future<void> saveRentMonth(
    Rent rent,
    DateTime issueMonth, {
    required String title,
    required List<String> lines,
    required double total,
  }) async {
    final key = _monthKey(issueMonth);
    final list = rentHistory(rent)..removeWhere((m) => m['month'] == key);
    list.add({
      'month': key,
      'title': title,
      'lines': lines,
      'total': total,
      'savedAt': DateTime.now().toIso8601String(),
    });
    await _metaBox?.put('rent_history_${rent.id}', list);
    notifyListeners();
  }

  Future<void> deleteRentMonth(Rent rent, String monthKey) async {
    final list = rentHistory(rent)..removeWhere((m) => m['month'] == monthKey);
    await _metaBox?.put('rent_history_${rent.id}', list);
    notifyListeners();
  }

  /// Facturile furnizorului [p] de la adresa chiriei, emise în luna
  /// [issueMonth] — inclusiv cele bifate sau trecute în istoric.
  List<Bill> rentBills(Rent rent, BillProvider p, DateTime issueMonth) {
    final key = rentLocationKey(rent, p);
    if (key == null) return const [];
    return _bills
        .where(
          (b) =>
              _locKey(b.provider, b.contractCode) == key &&
              b.issueDate?.year == issueMonth.year &&
              b.issueDate?.month == issueMonth.month,
        )
        .toList();
  }

  /// Adresele care nu se interoghează: cele ascunse de pe pagina
  /// principală, dacă nu au fost puse pe o altă pagină.
  Set<String> _skipFor(BillProvider p) => {
    for (final key in _hidden)
      if (key.startsWith('${p.name}|') &&
          pageOfLocation(key) == null &&
          !_rents.any((r) => rentLocationKey(r, p) == key))
        key.substring(p.name.length + 1),
  };

  /// Facturile salvate în istoric, cele mai recent achitate primele — doar
  /// ale adreselor alese pentru afișare, la fel ca lista de facturi.
  List<Bill> archivedBills([String? page]) {
    final list = _bills
        .where((b) => b.archived && _inScope(b.provider, b.contractCode, page))
        .toList();
    list.sort(
      (a, b) => (b.paidAt ?? b.fetchedAt).compareTo(a.paidAt ?? a.fetchedAt),
    );
    return list;
  }

  /// Facturile unui furnizor: întâi cele nebifate, apoi după scadență.
  List<Bill> billsFor(BillProvider p, [String? page]) {
    final list = _activeIn(page).where((b) => b.provider == p).toList();
    list.sort((a, b) {
      if (a.paid != b.paid) return a.paid ? 1 : -1;
      final ad = a.dueDate ?? DateTime(9999);
      final bd = b.dueDate ?? DateTime(9999);
      return ad.compareTo(bd);
    });
    return list;
  }

  double _sum(Iterable<Bill> bills) => bills.fold(0, (s, b) => s + b.amount);

  /// Data de la care se afișează facturile emise, pentru adresele care nu
  /// au încă nimic în istoric. Implicit, cu 60 de zile înainte de prima
  /// folosire.
  DateTime get startDate {
    final v = _metaBox?.get('start_date');
    return (v is String ? DateTime.tryParse(v) : null) ??
        DateTime.now().subtract(const Duration(days: 60));
  }

  Future<void> setStartDate(DateTime date) async {
    await _metaBox?.put('start_date', date.toIso8601String());
    notifyListeners();
  }

  /// Facturile restante la furnizor (neplătite acolo, cu scadența
  /// depășită), inclusiv cele bifate sau deja trecute în istoric.
  List<Bill> overdueBills([String? page]) => _bills
      .where((b) => b.isOverdue && _inScope(b.provider, b.contractCode, page))
      .toList();

  // ── Notificarea zilnică pentru restanțe ──

  /// Cheia paginii principale în lista paginilor urmărite.
  static const mainPageKey = 'main';

  bool get notifyOn => _metaBox?.get('notify_on') == true;

  /// Ora notificării, în minute de la miezul nopții (implicit 08:00).
  int get notifyMinutes => (_metaBox?.get('notify_minutes') as int?) ?? 480;

  /// Paginile urmărite ([mainPageKey] = pagina principală); implicit toate.
  Set<String> get notifyPages {
    final raw = _metaBox?.get('notify_pages');
    if (raw is List) return {for (final e in raw) '$e'};
    return {mainPageKey, for (final g in _pages) g.id};
  }

  Future<void> setNotify({
    required bool on,
    required int minutes,
    required Set<String> pages,
  }) async {
    await _metaBox?.put('notify_on', on);
    await _metaBox?.put('notify_minutes', minutes);
    await _metaBox?.put('notify_pages', pages.toList());
    notifyListeners();
  }

  /// Textul notificării: restanțele din paginile urmărite, sau `null`.
  String? get overdueNotice {
    final parts = <String>[];
    for (final key in notifyPages) {
      final page = key == mainPageKey ? null : key;
      if (page != null && pageById(page) == null) continue;
      final list = overdueBills(page);
      if (list.isEmpty) continue;
      final sum = list.fold<double>(0, (s, b) => s + b.balance);
      final name = page == null ? 'Facturi' : pageById(page)!.name;
      parts.add('$name: ${sum.toStringAsFixed(2).replaceAll('.', ',')} lei');
    }
    return parts.isEmpty
        ? null
        : 'Restanțe la furnizori — ${parts.join(' · ')}';
  }

  /// Reprogramează notificarea zilnică după restanțele cunoscute acum.
  Future<void> syncNotification() async {
    if (_profileId == null) return;
    await OverdueNotifier.schedule(
      hour: notifyMinutes ~/ 60,
      minute: notifyMinutes % 60,
      body: notifyOn ? overdueNotice : null,
    );
  }

  @override
  void notifyListeners() {
    super.notifyListeners();
    syncNotification();
  }

  /// Restanțele de pe pagina principală și din toate paginile (dosarele).
  List<Bill> get allOverdueBills => [
    ...overdueBills(),
    for (final g in _pages) ...overdueBills(g.id),
  ];

  /// Totalul facturilor nebifate (opțional, doar ale unui furnizor),
  /// indiferent dacă sunt sau nu plătite la furnizor.
  double unpaidTotal({BillProvider? p, String? page}) => _sum(
    _activeIn(page).where((b) => !b.paid && (p == null || b.provider == p)),
  );

  /// Pentru fiecare loc de consum al unui furnizor, data de emitere a
  /// ultimei facturi salvate în istoric: de acolo încolo se afișează toate
  /// facturile, nu doar cele neachitate.
  Map<String, DateTime> _sinceFor(BillProvider p) {
    final since = <String, DateTime>{};
    for (final b in _bills.where((b) => b.archived && b.provider == p)) {
      final date = b.issueDate ?? b.dueDate;
      if (date == null) continue;
      final current = since[b.contractCode];
      if (current == null || date.isAfter(current)) {
        since[b.contractCode] = date;
      }
    }
    return since;
  }

  /// Totalul facturilor bifate (opțional, doar ale unui furnizor).
  double paidTotal({BillProvider? p, String? page}) => _sum(
    _activeIn(page).where((b) => b.paid && (p == null || b.provider == p)),
  );

  int paidCount([String? page]) => _activeIn(page).where((b) => b.paid).length;

  /// Numărul facturilor nebifate de pe o pagină.
  int unpaidCount([String? page]) =>
      _activeIn(page).where((b) => !b.paid).length;

  /// Restanțele grupate pe pagini: (numele paginii, suma restantă). Pagina
  /// principală apare cu numele `null`.
  List<(String?, double)> get overdueByPage => [
    for (final (name, id) in [
      (null, null),
      for (final g in _pages) (g.name, g.id),
    ])
      if (overdueBills(id).isNotEmpty)
        (name, overdueBills(id).fold<double>(0, (s, b) => s + b.balance)),
  ];

  String get _accountsKey => 'bills_${_profileId}_accounts';
  String _sessionKey(String accountId) =>
      'bills_${_profileId}_eon_session_$accountId';

  Future<void> loadProfile(String profileId) async {
    if (_profileId == profileId) return;
    await _billsBox?.close();
    await _metaBox?.close();
    _billsBox = await Hive.openBox('bills_$profileId');
    _metaBox = await Hive.openBox('bills_meta_$profileId');
    _profileId = profileId;
    _bills = _billsBox!.values.map((m) => Bill.fromMap(Map.from(m))).toList();
    _hidden
      ..clear()
      ..addAll(
        (_metaBox!.get('hidden_locations') as List? ?? []).map((e) => '$e'),
      );
    _pages = [
      for (final m in (_metaBox!.get('pages') as List? ?? []))
        BillPage('${(m as Map)['id']}', '${m['name']}', {
          for (final k in (m['locations'] as List? ?? [])) '$k',
        }),
    ];
    if (_metaBox!.get('start_date') == null) {
      await _metaBox!.put('start_date', startDate.toIso8601String());
    }
    _errors.clear();
    await _migrateSingleAccounts();
    await _migrateKeychainAccess();
    _loadRents();
    _accounts = [
      for (final m in await _readAccounts())
        BillAccount('${m['id']}', _providerOf(m), '${m['u']}'),
    ];
    // Facturile salvate înainte de conturile multiple nu au cont: îl primesc
    // pe primul al furnizorului lor.
    for (final b in _bills.where((b) => b.accountId.isEmpty)) {
      final account = accountsFor(b.provider).firstOrNull;
      if (account == null) continue;
      b.accountId = account.id;
      await _billsBox!.put(b.id, b.toMap());
    }
    notifyListeners();
  }

  static BillProvider _providerOf(Map m) => BillProvider.values.firstWhere(
    (p) => p.name == m['provider'],
    orElse: () => BillProvider.hidroelectrica,
  );

  /// Conturile salvate, cu tot cu parolă: `{id, provider, u, p}`.
  Future<List<Map<String, dynamic>>> _readAccounts() async {
    try {
      final raw = await _storage.read(key: _accountsKey);
      if (raw == null) return [];
      return [
        for (final m in jsonDecode(raw) as List)
          Map<String, dynamic>.from(m as Map),
      ];
    } catch (_) {
      return [];
    }
  }

  Future<void> _writeAccounts(List<Map<String, dynamic>> list) =>
      _storage.write(key: _accountsKey, value: jsonEncode(list));

  /// Trece datele din vechea formă (un singur cont per furnizor) în lista
  /// de conturi. Rulează o singură dată.
  Future<void> _migrateSingleAccounts() async {
    if (await _storage.read(key: _accountsKey) != null) return;
    final list = <Map<String, dynamic>>[];
    for (final p in BillProvider.values) {
      final oldKey = 'bills_${_profileId}_${p.name}';
      try {
        final raw = await _storage.read(key: oldKey);
        if (raw == null) continue;
        final map = jsonDecode(raw) as Map;
        final id = 'main_${p.name}';
        list.add({'id': id, 'provider': p.name, 'u': map['u'], 'p': map['p']});
        for (final key in const ['locations', 'updated']) {
          final value = _metaBox!.get('${key}_${p.name}');
          if (value != null) await _metaBox!.put('${key}_$id', value);
        }
        if (p == BillProvider.eon) {
          final oldSession = 'bills_${_profileId}_eon_session';
          final session = await _storage.read(key: oldSession);
          if (session != null) {
            await _storage.write(key: _sessionKey(id), value: session);
            await _storage.delete(key: oldSession);
          }
        }
        await _storage.delete(key: oldKey);
      } catch (_) {
        // Date vechi ilizibile: contul se reintroduce manual.
      }
    }
    if (list.isNotEmpty) await _writeAccounts(list);
  }

  Future<(String, String)?> _readCreds(String accountId) async {
    final m = (await _readAccounts())
        .where((m) => m['id'] == accountId)
        .firstOrNull;
    return m == null ? null : ('${m['u']}', '${m['p']}');
  }

  /// Parola salvată a unui cont, pentru precompletarea formularului.
  Future<String?> passwordFor(String accountId) async =>
      (await _readCreds(accountId))?.$2;

  /// Adaugă un cont nou sau, cu [id], îl modifică pe cel existent.
  Future<void> saveAccount({
    String? id,
    required BillProvider provider,
    required String username,
    required String password,
  }) async {
    final list = await _readAccounts();
    final accountId = id ?? const Uuid().v4();
    final entry = {
      'id': accountId,
      'provider': provider.name,
      'u': username.trim(),
      'p': password,
    };
    final index = list.indexWhere((m) => m['id'] == accountId);
    index < 0 ? list.add(entry) : list[index] = entry;
    await _writeAccounts(list);
    await _storage.delete(key: _sessionKey(accountId));
    final account = BillAccount(accountId, provider, username.trim());
    final at = _accounts.indexWhere((a) => a.id == accountId);
    at < 0 ? _accounts.add(account) : _accounts[at] = account;
    _errors.remove(accountId);
    notifyListeners();
  }

  /// Deconectează un cont și șterge facturile lui nebifate. Cele bifate și
  /// cele din istoric rămân.
  Future<void> removeAccount(String accountId) async {
    final list = await _readAccounts()
      ..removeWhere((m) => m['id'] == accountId);
    await _writeAccounts(list);
    await _storage.delete(key: _sessionKey(accountId));
    _accounts.removeWhere((a) => a.id == accountId);
    _errors.remove(accountId);
    final gone = _bills
        .where((b) => b.accountId == accountId && !b.paid && !b.archived)
        .toList();
    for (final b in gone) {
      _bills.remove(b);
      await _billsBox?.delete(b.id);
    }
    await _metaBox?.delete('updated_$accountId');
    await _metaBox?.delete('locations_$accountId');
    notifyListeners();
  }

  /// Actualizează facturile din toate conturile conectate. Erorile sunt
  /// reținute per cont (vezi [errorsFor]) — un cont căzut nu le blochează
  /// pe celelalte.
  /// Datele salvate înainte de verificarea din fundal erau accesibile doar
  /// cu telefonul deblocat; se rescriu o dată cu accesul nou (citirea le
  /// găsește indiferent de nivel, ștergerea le șterge pe toate).
  Future<void> _migrateKeychainAccess() async {
    if (_metaBox?.get('keychain_first_unlock') == true || _background) return;
    try {
      final keys = [
        _accountsKey,
        for (final m in await _readAccounts()) _sessionKey('${m['id']}'),
      ];
      for (final key in keys) {
        final value = await _storage.read(key: key);
        if (value == null) continue;
        await _storage.delete(key: key);
        try {
          await _storage.write(key: key, value: value);
        } catch (_) {
          // Nu se pierde nimic: se pune la loc cu accesul vechi.
          await const FlutterSecureStorage().write(key: key, value: value);
          rethrow;
        }
      }
      await _metaBox?.put('keychain_first_unlock', true);
    } catch (_) {
      // Se reîncearcă la următoarea pornire.
    }
  }

  /// Verificarea din fundal: actualizează facturile fără să ceară nimic
  /// utilizatorului și reprogramează notificarea de restanțe.
  Future<void> backgroundRefresh() async {
    _background = true;
    try {
      await refresh(askMfaCode: (_, _) async => null);
    } finally {
      _background = false;
    }
    await syncNotification();
  }

  /// Reîncarcă facturile de pe disc (după o verificare făcută în fundal).
  Future<void> reloadFromDisk() async {
    final id = _profileId;
    if (id == null || _refreshing) return;
    _profileId = null;
    await loadProfile(id);
    notifyListeners();
  }

  Future<void> refresh({required MfaCodePrompt askMfaCode}) async {
    if (_refreshing || _profileId == null) return;
    _refreshing = true;
    _errors.clear();
    notifyListeners();
    try {
      for (final account in List.of(_accounts)) {
        final creds = await _readCreds(account.id);
        if (creds == null) continue;
        final p = account.provider;
        try {
          final fetched = switch (p) {
            BillProvider.hidroelectrica => await _fetchHidro(creds),
            BillProvider.eon => await _fetchEon(account.id, creds, askMfaCode),
            BillProvider.electrica => await _fetchElectrica(creds),
            BillProvider.ebloc => await _fetchEbloc(creds),
            BillProvider.digi => await _fetchDigi(
              account.id,
              creds,
              askMfaCode,
            ),
            BillProvider.aquaserv => await _fetchAquaserv(creds),
          };
          if (fetched == null) {
            _errors[account.id] =
                'Actualizare anulată: lipsește codul de verificare.';
            continue;
          }
          await _merge(account, fetched.$1);
          if (fetched.$2.isNotEmpty) {
            await _metaBox?.put('locations_${account.id}', fetched.$2);
          }
          await _metaBox?.put(
            'updated_${account.id}',
            DateTime.now().toIso8601String(),
          );
        } on BillFetchException catch (e) {
          _errors[account.id] = e.message;
        } catch (_) {
          _errors[account.id] =
              '${billProviderLabel(p)}: răspuns neașteptat de la furnizor.';
        }
        notifyListeners();
      }
    } finally {
      _refreshing = false;
      notifyListeners();
    }
  }

  Future<(List<Bill>, Map<String, String>)> _fetchHidro(
    (String, String) creds,
  ) async {
    final api = HidroelectricaApi();
    try {
      await api.login(creds.$1, creds.$2);
      final bills = await api.fetchOpenBills(
        since: _sinceFor(BillProvider.hidroelectrica),
        sinceDefault: _sinceDefault,
        skip: _skipFor(BillProvider.hidroelectrica),
      );
      return (bills, api.locations);
    } finally {
      api.close();
    }
  }

  Future<(List<Bill>, Map<String, String>)> _fetchElectrica(
    (String, String) creds,
  ) async {
    final api = ElectricaApi();
    try {
      await api.login(creds.$1, creds.$2);
      final bills = await api.fetchOpenBills(
        since: _sinceFor(BillProvider.electrica),
        sinceDefault: _sinceDefault,
        skip: _skipFor(BillProvider.electrica),
      );
      return (bills, api.locations);
    } finally {
      api.close();
    }
  }

  Future<(List<Bill>, Map<String, String>)> _fetchAquaserv(
    (String, String) creds,
  ) async {
    final api = AquaservApi();
    try {
      await api.login(creds.$1, creds.$2);
      final bills = api.fetchOpenBills(
        since: _sinceFor(BillProvider.aquaserv),
        sinceDefault: _sinceDefault,
        skip: _skipFor(BillProvider.aquaserv),
      );
      return (bills, api.locations);
    } finally {
      api.close();
    }
  }

  Future<(List<Bill>, Map<String, String>)> _fetchEbloc(
    (String, String) creds,
  ) async {
    final api = EblocApi();
    try {
      await api.login(creds.$1, creds.$2);
      final bills = await api.fetchOpenBills(
        skip: _skipFor(BillProvider.ebloc),
      );
      return (bills, api.locations);
    } finally {
      api.close();
    }
  }

  /// Deschide o sesiune E.ON (cea salvată, sau logare cu cod de verificare
  /// dacă e cazul), rulează [action] și salvează sesiunea. Întoarce `null`
  /// dacă utilizatorul renunță la introducerea codului.
  Future<T?> _withEon<T>(
    String accountId,
    (String, String) creds,
    MfaCodePrompt askMfaCode,
    Future<T> Function(EonApi api) action,
  ) => _withSession(accountId, creds, askMfaCode, EonApi(), action);

  Future<T?> _withDigi<T>(
    String accountId,
    (String, String) creds,
    MfaCodePrompt askMfaCode,
    Future<T> Function(DigiApi api) action,
  ) => _withSession(accountId, creds, askMfaCode, DigiApi(), action);

  /// Sesiune salvată + cod de verificare la nevoie, pentru [api] (E.ON,
  /// Digi). Întoarce `null` dacă utilizatorul renunță la cod.
  Future<T?> _withSession<A extends MfaSessionApi, T>(
    String accountId,
    (String, String) creds,
    MfaCodePrompt askMfaCode,
    A api,
    Future<T> Function(A api) action,
  ) async {
    api.allowLogin = !_background;
    try {
      try {
        final raw = await _storage.read(key: _sessionKey(accountId));
        if (raw != null) {
          api.restoreSession(Map<String, dynamic>.from(jsonDecode(raw) as Map));
        }
      } catch (_) {
        // Sesiune salvată coruptă: se face logare completă.
      }
      T result;
      try {
        result = await action(api);
      } on MfaRequired catch (challenge) {
        challenge.resend = (type) => api.resendMfa(challenge, type);
        await api.startMfa(challenge);
        // Codul se poate reintroduce (sau retrimite) de câteva ori, fără o
        // nouă logare cu parola, care ar bloca temporar contul.
        for (var attempt = 1; ; attempt++) {
          final code = await askMfaCode(challenge, creds.$1);
          if (code == null || code.trim().isEmpty) return null;
          try {
            await api.completeMfa(challenge.uuid, code);
            break;
          } on BillFetchException catch (e) {
            if (attempt >= 5) rethrow;
            challenge.error = e.message;
          }
        }
        result = await action(api);
      }
      final session = api.exportSession();
      if (session != null) {
        await _storage.write(
          key: _sessionKey(accountId),
          value: jsonEncode(session),
        );
      }
      return result;
    } finally {
      api.close();
    }
  }

  Future<(List<Bill>, Map<String, String>)?> _fetchEon(
    String accountId,
    (String, String) creds,
    MfaCodePrompt askMfaCode,
  ) {
    final since = _sinceFor(BillProvider.eon);
    final skip = _skipFor(BillProvider.eon);
    return _withEon(accountId, creds, askMfaCode, (api) async {
      final bills = await api.fetchOpenBills(
        creds.$1,
        creds.$2,
        since: since,
        sinceDefault: _sinceDefault,
        skip: skip,
      );
      return (bills, api.locations);
    });
  }

  Future<(List<Bill>, Map<String, String>)?> _fetchDigi(
    String accountId,
    (String, String) creds,
    MfaCodePrompt askMfaCode,
  ) {
    final since = _sinceFor(BillProvider.digi);
    final skip = _skipFor(BillProvider.digi);
    return _withDigi(accountId, creds, askMfaCode, (api) async {
      final bills = await api.fetchOpenBills(
        creds.$1,
        creds.$2,
        since: since,
        sinceDefault: _sinceDefault,
        skip: skip,
      );
      return (bills, api.locations);
    });
  }

  /// Descarcă PDF-ul unei facturi de la furnizor. Aruncă
  /// [BillFetchException] cu un mesaj afișabil dacă nu se poate.
  Future<Uint8List> fetchPdf(
    Bill bill, {
    required MfaCodePrompt askMfaCode,
  }) async {
    final account =
        _accounts.where((a) => a.id == bill.accountId).firstOrNull ??
        accountsFor(bill.provider).firstOrNull;
    final creds = account == null ? null : await _readCreds(account.id);
    final name = billProviderLabel(bill.provider);
    if (account == null || creds == null) {
      throw BillFetchException('Contul $name nu mai este conectat.');
    }
    Uint8List? pdf;
    if (bill.provider == BillProvider.electrica ||
        bill.provider == BillProvider.ebloc) {
      throw BillFetchException(
        'Deschiderea facturii nu e disponibilă pentru '
        '${billProviderLabel(bill.provider)}.',
      );
    }
    if (bill.provider == BillProvider.hidroelectrica) {
      final api = HidroelectricaApi();
      final log = StringBuffer();
      try {
        await api.login(creds.$1, creds.$2);
        pdf = await api.fetchBillPdf(
          bill.contractCode,
          bill.invoiceNumber,
          log,
        );
      } finally {
        api.close();
        // TEMPORAR: jurnalul încercărilor, până se confirmă cererea corectă.
        try {
          final dir = await getApplicationDocumentsDirectory();
          await File(
            '${dir.path}${Platform.pathSeparator}portofel_hidro_diag.txt',
          ).writeAsString(log.toString());
        } catch (_) {
          // Jurnalul e opțional.
        }
      }
    } else if (bill.provider == BillProvider.aquaserv) {
      final api = AquaservApi();
      try {
        await api.login(creds.$1, creds.$2);
        pdf = await api.fetchInvoicePdf(bill.contractCode, bill.invoiceNumber);
      } finally {
        api.close();
      }
    } else if (bill.provider == BillProvider.digi) {
      pdf = await _withDigi<Uint8List?>(
        account.id,
        creds,
        askMfaCode,
        (api) =>
            api.fetchInvoicePdf(bill.id.split('|').last, creds.$1, creds.$2),
      );
    } else {
      if (bill.invoiceNumber.isEmpty) {
        throw BillFetchException('Factura nu are număr, nu poate fi deschisă.');
      }
      pdf = await _withEon<Uint8List?>(
        account.id,
        creds,
        askMfaCode,
        (api) => api.fetchInvoicePdf(bill.invoiceNumber, creds.$1, creds.$2),
      );
    }
    if (pdf == null) {
      throw BillFetchException('$name nu a oferit PDF-ul acestei facturi.');
    }
    return pdf;
  }

  Future<void> _merge(BillAccount account, List<Bill> fetched) async {
    final fetchedIds = <String>{};
    for (final f in fetched) {
      f.accountId = account.id;
      fetchedIds.add(f.id);
      final existing = _bills.where((b) => b.id == f.id).firstOrNull;
      if (existing == null) {
        // Aceeași factură salvată înainte la alt loc de consum (ex. Electrica
        // punea contractele fără loc de consum la prima adresă): se mută la
        // locul corect, cu bifa și starea din istoric.
        final moved = f.invoiceNumber.isEmpty
            ? null
            : _bills
                  .where(
                    (b) =>
                        b.provider == f.provider &&
                        b.accountId == account.id &&
                        b.invoiceNumber == f.invoiceNumber &&
                        b.contractCode != f.contractCode,
                  )
                  .firstOrNull;
        if (moved != null) {
          f
            ..paid = moved.paid
            ..paidAt = moved.paidAt
            ..archived = moved.archived;
          _bills.remove(moved);
          await _billsBox?.delete(moved.id);
        }
        _bills.add(f);
        await _billsBox?.put(f.id, f.toMap());
      } else {
        // Plata reală la furnizor se urmărește și pentru facturile din
        // istoric, ca o restanță să nu treacă neobservată.
        existing
          ..accountId = account.id
          ..balance = f.balance
          ..openAtProvider = f.openAtProvider
          ..fetchedAt = f.fetchedAt;
        if (!existing.archived) {
          existing
            ..invoiceNumber = f.invoiceNumber
            ..amount = f.amount
            ..address = f.address
            ..issueDate = f.issueDate ?? existing.issueDate
            ..dueDate = f.dueDate ?? existing.dueDate
            ..indexFrom = f.indexFrom ?? existing.indexFrom
            ..indexTo = f.indexTo ?? existing.indexTo
            ..readingType = f.readingType.isEmpty
                ? existing.readingType
                : f.readingType
            ..indexPeriod = f.indexPeriod.isEmpty
                ? existing.indexPeriod
                : f.indexPeriod;
          // La Hidroelectrica indexul se recalculează la fiecare actualizare;
          // lipsa lui înseamnă că cel vechi nu se potrivea facturii.
          if (f.provider == BillProvider.hidroelectrica) {
            existing
              ..indexFrom = f.indexFrom
              ..indexTo = f.indexTo
              ..readingType = f.readingType
              ..indexPeriod = f.indexPeriod;
          }
        }
        await _billsBox?.put(existing.id, existing.toMap());
      }
    }
    // Facturile care nu mai apar la furnizor ca neachitate rămân în listă,
    // marcate ca plătite la furnizor.
    for (final b in _bills.where(
      (b) =>
          b.accountId == account.id &&
          b.openAtProvider &&
          !_skipFor(b.provider).contains(b.contractCode) &&
          !fetchedIds.contains(b.id),
    )) {
      b.openAtProvider = false;
      await _billsBox?.put(b.id, b.toMap());
    }
    // Totalurile din istoricul Hidroelectrica nu sunt facturi: se scot (și
    // cele salvate mai demult), dacă nu au fost bifate sau puse în istoric.
    final sums = sumRows(
      _bills.where((b) => b.provider == BillProvider.hidroelectrica),
    ).where((b) => !b.paid && !b.archived && !b.openAtProvider).toList();
    for (final b in sums) {
      _bills.remove(b);
      await _billsBox?.delete(b.id);
    }
  }

  Future<void> setPaid(Bill bill, bool paid) async {
    bill
      ..paid = paid
      ..paidAt = paid ? DateTime.now() : null;
    await _billsBox?.put(bill.id, bill.toMap());
    notifyListeners();
  }

  /// Bifează sau debifează toate facturile unui furnizor.
  Future<void> setSectionPaid(BillProvider p, bool paid, [String? page]) async {
    final now = DateTime.now();
    for (final b in _activeIn(
      page,
    ).where((b) => b.provider == p && b.paid != paid)) {
      b
        ..paid = paid
        ..paidAt = paid ? now : null;
      await _billsBox?.put(b.id, b.toMap());
    }
    notifyListeners();
  }

  /// Șterge din listă toate facturile bifate (fără a le salva în istoric).
  Future<void> removePaid([String? page]) async {
    final gone = _activeIn(page).where((b) => b.paid).toList();
    for (final b in gone) {
      _bills.remove(b);
      await _billsBox?.delete(b.id);
    }
    notifyListeners();
  }

  /// Mută facturile bifate în istoric. Data achitării este data salvării
  /// în istoric, nu cea la care a fost pusă bifa.
  Future<void> archivePaid([String? page]) async {
    final now = DateTime.now();
    for (final b in _activeIn(page).where((b) => b.paid).toList()) {
      b
        ..archived = true
        ..paidAt = now;
      await _billsBox?.put(b.id, b.toMap());
    }
    notifyListeners();
  }

  /// Întoarce o factură din istoric în lista de facturi, nebifată (ca și
  /// cum nu ar fi fost achitată).
  Future<void> restoreFromHistory(Bill bill) async {
    bill
      ..archived = false
      ..paid = false
      ..paidAt = null;
    await _billsBox?.put(bill.id, bill.toMap());
    notifyListeners();
  }

  Future<void> deleteFromHistory(Bill bill) async {
    _bills.remove(bill);
    await _billsBox?.delete(bill.id);
    notifyListeners();
  }
}
