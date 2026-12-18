import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/account.dart';
import '../models/bill.dart';
import '../providers/bills_provider.dart';
import '../services/bill_http.dart';
import '../utils/card_styles.dart';
import '../utils/formatters.dart';
import 'bill_pdf_screen.dart';

const _months = [
  'Ianuarie',
  'Februarie',
  'Martie',
  'Aprilie',
  'Mai',
  'Iunie',
  'Iulie',
  'August',
  'Septembrie',
  'Octombrie',
  'Noiembrie',
  'Decembrie',
];

String _lei(double v) => formatAmount(v, AccountCurrency.ron);

DateTime _thisMonth() {
  final now = DateTime.now();
  return DateTime(now.year, now.month);
}

/// Deschide WhatsApp cu [text] gata de trimis (contactul se alege acolo).
Future<bool> _sendOnWhatsApp(String text) => launchUrl(
  Uri.parse('https://wa.me/?text=${Uri.encodeComponent(text)}'),
  mode: LaunchMode.externalApplication,
);

/// Nota unei chirii pentru o lună: luna din titlu e cea dinaintea lunii
/// [issueMonth], în care se emit facturile de gaz și curent.
class RentNote {
  final Rent rent;
  final DateTime issueMonth;
  final double? intretinere;

  /// Lista de plată e-bloc a lunii pentru apartamentul chiriei.
  final List<Bill> ebloc;

  /// Întreținerea a fost trecută manual (altfel vine din e-bloc).
  final bool intretinereManual;
  final List<Bill> gas;
  final List<Bill> power;
  final List<(RentExtra, double?)> extraValues;

  RentNote(BillsProvider provider, this.rent, this.issueMonth)
    : intretinereManual = provider.rentIntretinere(rent, issueMonth) != null,
      ebloc = provider.rentBills(rent, BillProvider.ebloc, issueMonth),
      intretinere =
          provider.rentIntretinere(rent, issueMonth) ??
          _sum(provider.rentBills(rent, BillProvider.ebloc, issueMonth)),
      extraValues = [
        for (final e in rent.extras)
          (e, e.fixed ?? provider.rentValue(rent, e.id, issueMonth)),
      ],
      gas = provider.rentBills(rent, BillProvider.eon, issueMonth),
      power = provider.rentBills(rent, BillProvider.hidroelectrica, issueMonth);

  String get monthName =>
      _months[DateTime(issueMonth.year, issueMonth.month - 1).month - 1];

  static double? _sum(List<Bill> bills) =>
      bills.isEmpty ? null : bills.fold<double>(0, (s, b) => s + b.amount);

  double? get gasTotal => _sum(gas);
  double? get powerTotal => _sum(power);

  double _if(String item, double? v) => rent.shows(item) ? (v ?? 0) : 0;

  double get total =>
      _if('gunoi', rent.garbage) +
      _if('intretinere', intretinere) +
      _if('gaz', gasTotal) +
      _if('curent', powerTotal) +
      extraValues.fold<double>(0, (s, e) => s + (e.$2 ?? 0));

  String get title => 'Cheltuieli luna $monthName';

  List<String> get lines {
    String v(double? x) => x == null ? 'încă nedisponibil' : _lei(x);
    return [
      if (rent.shows('gunoi'))
        '• ${rent.label('gunoi')}: '
            '${rent.garbageNote.isEmpty ? '' : '${rent.garbageNote} = '}'
            '${_lei(rent.garbage)}',
      if (rent.shows('intretinere'))
        '• ${rent.label('intretinere')}: ${v(intretinere)}',
      if (rent.shows('gaz')) '• ${rent.label('gaz')}: ${v(gasTotal)}',
      if (rent.shows('curent')) '• ${rent.label('curent')}: ${v(powerTotal)}',
      for (final (e, value) in extraValues) '• ${e.name}: ${v(value)}',
    ];
  }

  /// Facturile marcajelor afișate (gaz, curent), care se anexează la
  /// trimitere, cu numele marcajului fiecăreia.
  List<(String, Bill)> get attachments => [
    if (rent.shows('gaz'))
      for (final b in gas) (rent.label('gaz'), b),
    if (rent.shows('curent'))
      for (final b in power) (rent.label('curent'), b),
  ];

  String get totalLine =>
      'Total cheltuieli întreținere, luna $monthName: ${_lei(total)}';

  String get message => [title, '', ...lines, '', totalLine].join('\n');
}

// ─────────────────────────── Lista chiriilor ───────────────────────────

/// Lista chiriilor, cu totalul lunii curente și adăugarea uneia noi.
class RentListScreen extends StatelessWidget {
  const RentListScreen({super.key});

  Future<void> _add(BuildContext context) async {
    final provider = context.read<BillsProvider>();
    final name = await _askText(
      context,
      'Chirie nouă',
      'Nume (ex. Chirie Adi)',
    );
    if (name == null || name.trim().isEmpty || !context.mounted) return;
    final rent = await provider.addRent(name);
    if (!context.mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => RentScreen(rentId: rent.id)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<BillsProvider>();
    final month = _thisMonth();

    return Scaffold(
      backgroundColor: billsPageBackground(context),
      appBar: AppBar(
        backgroundColor: billsPageBackground(context),
        title: const Text('Chirii'),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _add(context),
        icon: const Icon(Icons.add),
        label: const Text('Chirie nouă'),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
        children: [
          for (final rent in provider.rents)
            Card(
              child: ListTile(
                leading: const Icon(Icons.home_work_outlined),
                title: Text(
                  rent.name,
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                subtitle: Builder(
                  builder: (_) {
                    final note = RentNote(provider, rent, month);
                    return Text('${note.title}: ${_lei(note.total)}');
                  },
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => RentScreen(rentId: rent.id),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

Future<String?> _askText(
  BuildContext context,
  String title,
  String label, {
  String initial = '',
}) {
  final controller = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: controller,
        autofocus: true,
        textCapitalization: TextCapitalization.sentences,
        decoration: InputDecoration(
          labelText: label,
          border: const OutlineInputBorder(),
        ),
        onSubmitted: (v) => Navigator.pop(ctx, v),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('Renunță'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, controller.text),
          child: const Text('Salvează'),
        ),
      ],
    ),
  );
}

double? _parseLei(String text) {
  final t = text.trim().replaceAll(' ', '').replaceAll(',', '.');
  return t.isEmpty ? null : double.tryParse(t);
}

// ─────────────────────────── O chirie ───────────────────────────

/// Nota lunară a unei chirii, cu trimiterea pe WhatsApp.
class RentScreen extends StatefulWidget {
  final String rentId;

  const RentScreen({super.key, required this.rentId});

  @override
  State<RentScreen> createState() => _RentScreenState();
}

class _RentScreenState extends State<RentScreen> {
  DateTime _issueMonth = _thisMonth();

  void _shiftMonth(int delta) => setState(
    () => _issueMonth = DateTime(_issueMonth.year, _issueMonth.month + delta),
  );

  Future<void> _refresh() => context.read<BillsProvider>().refresh(
    askMfaCode: (challenge, username) =>
        mounted ? askEonMfaCode(context, challenge, username) : Future.value(),
  );

  Future<void> _editIntretinere(RentNote note) async {
    final provider = context.read<BillsProvider>();
    final value = await _askText(
      context,
      'Întreținere — ${note.monthName}',
      'Suma (lei)',
      initial: note.intretinere == null
          ? ''
          : note.intretinere!.toStringAsFixed(2).replaceAll('.', ','),
    );
    if (value == null) return;
    await provider.setRentValue(
      note.rent,
      'intretinere',
      _issueMonth,
      _parseLei(value),
    );
  }

  Future<void> _editExtraValue(RentNote note, RentExtra extra) async {
    final provider = context.read<BillsProvider>();
    final current = provider.rentValue(note.rent, extra.id, _issueMonth);
    final value = await _askText(
      context,
      '${extra.name} — ${note.monthName}',
      'Suma (lei)',
      initial: current == null
          ? ''
          : current.toStringAsFixed(2).replaceAll('.', ','),
    );
    if (value == null) return;
    await provider.setRentValue(
      note.rent,
      extra.id,
      _issueMonth,
      _parseLei(value),
    );
  }

  /// Adaugă un marcaj nou sau, cu [extra], îl modifică / șterge.
  Future<void> _editExtra(Rent rent, {RentExtra? extra}) async {
    final provider = context.read<BillsProvider>();
    final name = TextEditingController(text: extra?.name ?? '');
    final amount = TextEditingController(
      text: extra?.fixed == null
          ? ''
          : extra!.fixed!.toStringAsFixed(2).replaceAll('.', ','),
    );
    var fixed = extra?.fixed != null;
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text(extra == null ? 'Marcaj nou' : 'Marcaj'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: name,
                autofocus: extra == null,
                textCapitalization: TextCapitalization.sentences,
                decoration: const InputDecoration(
                  labelText: 'Nume (ex. Internet)',
                  border: OutlineInputBorder(),
                ),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: const Text('Aceeași sumă în fiecare lună'),
                value: fixed,
                onChanged: (v) => setLocal(() => fixed = v ?? false),
              ),
              if (fixed)
                TextField(
                  controller: amount,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(
                    labelText: 'Suma pe lună (lei)',
                    border: OutlineInputBorder(),
                  ),
                )
              else
                const Text('Suma o treci în fiecare lună, ca la întreținere.'),
            ],
          ),
          actions: [
            if (extra != null)
              TextButton(
                onPressed: () => Navigator.pop(ctx, 'delete'),
                child: const Text('Șterge'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Renunță'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, 'save'),
              child: const Text('Salvează'),
            ),
          ],
        ),
      ),
    );
    if (action == null) return;
    final list = List.of(rent.extras);
    if (action == 'delete') {
      list.removeWhere((e) => e.id == extra!.id);
    } else {
      if (name.text.trim().isEmpty) return;
      final updated = RentExtra(
        id: extra?.id ?? DateTime.now().microsecondsSinceEpoch.toString(),
        name: name.text.trim(),
        fixed: fixed ? (_parseLei(amount.text) ?? 0) : null,
      );
      final i = list.indexWhere((e) => e.id == updated.id);
      i < 0 ? list.add(updated) : list[i] = updated;
    }
    await provider.updateRent(rent.copyWith(extras: list));
  }

  Future<void> _editGarbage(Rent rent) async {
    final provider = context.read<BillsProvider>();
    final amount = TextEditingController(
      text: rent.garbage.toStringAsFixed(2).replaceAll('.', ','),
    );
    final note = TextEditingController(text: rent.garbageNote);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(rent.label('gunoi')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: note,
              decoration: const InputDecoration(
                labelText: 'Calcul (ex. (155 × 2) = 310 / 12)',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: amount,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              decoration: const InputDecoration(
                labelText: 'Suma pe lună (lei)',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Renunță'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Salvează'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await provider.updateRent(
      rent.copyWith(
        garbage: _parseLei(amount.text) ?? 0,
        garbageNote: note.text.trim(),
      ),
    );
  }

  Future<void> _chooseAddress(Rent rent, BillProvider p) async {
    final provider = context.read<BillsProvider>();
    final current = provider.rentLocationKey(rent, p);
    final locations = provider.locationsFor(p);
    final code = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(switch (p) {
          BillProvider.eon => 'Adresa pentru gaz (E.ON)',
          BillProvider.hidroelectrica =>
            'Adresa pentru curent (Hidroelectrica)',
          _ => 'Apartamentul pentru întreținere (e-bloc)',
        }),
        children: [
          if (locations.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'Nu se cunosc încă adresele. Actualizează facturile, apoi '
                'revino aici.',
              ),
            ),
          for (final (c, address) in locations)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, c),
              child: Row(
                children: [
                  Icon(
                    BillsProvider.locationKey(p, c) == current
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                    size: 20,
                  ),
                  const SizedBox(width: 12),
                  Expanded(child: Text(address.isEmpty ? 'Cod $c' : address)),
                ],
              ),
            ),
        ],
      ),
    );
    if (code != null) await provider.setRentLocation(rent, p, code);
  }

  /// Meniul unui marcaj: acțiunile date, fiecare cu iconiță și text.
  Future<void> _actions(
    String title,
    List<(IconData, String, Future<void> Function())> options,
  ) async {
    final chosen = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(title, style: Theme.of(ctx).textTheme.titleLarge),
            ),
            for (final (i, (icon, label, _)) in options.indexed)
              ListTile(
                leading: Icon(
                  icon,
                  color: icon == Icons.delete_outline
                      ? Theme.of(ctx).colorScheme.error
                      : null,
                ),
                title: Text(label),
                onTap: () => Navigator.pop(ctx, i),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (chosen != null && mounted) await options[chosen].$3();
  }

  /// Opțiunile unui marcaj de bază: [extra] (ex. modifică suma), apoi
  /// redenumire și ștergere.
  Future<void> _builtinMenu(
    Rent rent,
    String item,
    List<(IconData, String, Future<void> Function())> extra,
  ) => _actions(rent.label(item), [
    ...extra,
    (
      Icons.drive_file_rename_outline,
      'Redenumește',
      () => _renameItem(rent, item),
    ),
    (Icons.delete_outline, 'Șterge marcajul', () => _removeItem(rent, item)),
  ]);

  Future<void> _renameItem(Rent rent, String item) async {
    final provider = context.read<BillsProvider>();
    final name = await _askText(
      context,
      'Redenumește marcajul',
      'Nume',
      initial: rent.label(item),
    );
    if (name == null) return;
    final labels = Map.of(rent.labels);
    final clean = name.trim();
    if (clean.isEmpty || clean == Rent.builtinItems[item]) {
      labels.remove(item);
    } else {
      labels[item] = clean;
    }
    await provider.updateRent(rent.copyWith(labels: labels));
  }

  Future<void> _removeItem(Rent rent, String item) async {
    final provider = context.read<BillsProvider>();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Ștergi marcajul „${rent.label(item)}”?'),
        content: const Text(
          'Nu mai apare în notă și nu intră în total. Îl poți pune la loc '
          'din „Adaugă marcaj”.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Renunță'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Șterge'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await provider.updateRent(rent.copyWith(removed: {...rent.removed, item}));
  }

  Future<void> _deleteExtra(Rent rent, RentExtra extra) async {
    final provider = context.read<BillsProvider>();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Ștergi marcajul „${extra.name}”?'),
        content: const Text('Nu mai apare în notă și nu intră în total.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Renunță'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Șterge'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await provider.updateRent(
      rent.copyWith(
        extras: [
          for (final e in rent.extras)
            if (e.id != extra.id) e,
        ],
      ),
    );
  }

  /// „Adaugă marcaj”: un marcaj nou sau, dacă au fost șterse, unul de bază
  /// pus la loc.
  Future<void> _addItem(Rent rent) async {
    final gone = [
      for (final item in Rent.builtinItems.keys)
        if (!rent.shows(item)) item,
    ];
    if (gone.isEmpty) return _editExtra(rent);
    final provider = context.read<BillsProvider>();
    await _actions('Adaugă marcaj', [
      (Icons.add, 'Marcaj nou', () => _editExtra(rent)),
      for (final item in gone)
        (
          Icons.restore,
          'Pune la loc: ${rent.label(item)}',
          () => provider.updateRent(
            rent.copyWith(removed: {...rent.removed}..remove(item)),
          ),
        ),
    ]);
  }

  Future<void> _rename(Rent rent) async {
    final provider = context.read<BillsProvider>();
    final name = await _askText(
      context,
      'Redenumește chiria',
      'Nume',
      initial: rent.name,
    );
    if (name == null || name.trim().isEmpty) return;
    await provider.updateRent(rent.copyWith(name: name.trim()));
  }

  Future<void> _delete(Rent rent) async {
    final provider = context.read<BillsProvider>();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Ștergi chiria „${rent.name}”?'),
        content: const Text(
          'Se șterg și sumele de întreținere trecute la ea. Facturile nu se '
          'ating.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Renunță'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Șterge'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    Navigator.pop(context);
    await provider.deleteRent(rent.id);
  }

  Future<void> _send(RentNote note) async {
    final provider = context.read<BillsProvider>();
    await provider.saveRentMonth(
      note.rent,
      note.issueMonth,
      title: note.title,
      lines: note.lines,
      total: note.total,
    );
    final ok = await _sendOnWhatsApp(note.message);
    if (!mounted) return;
    setState(() => _textSentFor = note.issueMonth);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? 'Luna ${note.monthName} a fost salvată în istoricul chiriei.'
              : 'Salvată în istoric, dar WhatsApp nu a putut fi deschis.',
        ),
      ),
    );
  }

  /// Luna al cărei text a fost deja trimis: abia apoi butonul facturilor
  /// devine pasul principal.
  DateTime? _textSentFor;
  bool _sharing = false;

  /// Pasul 2: descarcă PDF-urile facturilor anexate și deschide meniul de
  /// partajare cu toate, ca să fie trimise în aceeași conversație.
  Future<void> _sendInvoices(RentNote note, Rect? origin) async {
    final provider = context.read<BillsProvider>();
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _sharing = true);
    final files = <XFile>[];
    final failed = <String>[];
    try {
      final dir = await Directory(
        '${(await getTemporaryDirectory()).path}/facturi_chirie',
      ).create(recursive: true);
      for (final (label, bill) in note.attachments) {
        try {
          final pdf = await provider.fetchPdf(
            bill,
            askMfaCode: (challenge, username) => mounted
                ? askEonMfaCode(context, challenge, username)
                : Future.value(),
          );
          final nr = bill.invoiceNumber.isEmpty
              ? bill.id.hashCode.toString()
              : bill.invoiceNumber.replaceAll(RegExp(r'[^A-Za-z0-9-]'), '_');
          final file = File('${dir.path}/${label}_${note.monthName}_$nr.pdf');
          await file.writeAsBytes(pdf);
          files.add(XFile(file.path, mimeType: 'application/pdf'));
        } on BillFetchException {
          failed.add(label.toLowerCase());
        } catch (_) {
          failed.add(label.toLowerCase());
        }
      }
      if (files.isNotEmpty) {
        await Share.shareXFiles(
          files,
          subject: 'Facturi ${note.monthName}',
          sharePositionOrigin: origin,
        );
      }
      if (failed.isNotEmpty) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              'Nu am putut descărca factura pentru ${failed.join(', ')}.',
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<BillsProvider>();
    final rent = provider.rentById(widget.rentId);
    if (rent == null) return const Scaffold();
    final note = RentNote(provider, rent, _issueMonth);
    final isCurrent = _issueMonth == _thisMonth();
    final textTheme = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final missing = [
      if (rent.shows('intretinere') && note.intretinere == null)
        rent.label('intretinere').toLowerCase(),
      if (rent.shows('gaz') && note.gasTotal == null)
        rent.label('gaz').toLowerCase(),
      if (rent.shows('curent') && note.powerTotal == null)
        rent.label('curent').toLowerCase(),
      for (final (e, v) in note.extraValues)
        if (v == null) e.name.toLowerCase(),
    ];
    final issued = 'facturi emise în ${_months[_issueMonth.month - 1]}';

    String? place(BillProvider p) {
      final key = provider.rentLocationKey(rent, p);
      if (key == null) return 'adresă nealeasă';
      for (final (c, address) in provider.locationsFor(p)) {
        if (BillsProvider.locationKey(p, c) == key) return address;
      }
      return null;
    }

    Widget item(
      String label,
      String value, {
      String? detail,
      VoidCallback? onTap,
      bool pending = false,
    }) => InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Padding(
              padding: EdgeInsets.only(top: 6, right: 10),
              child: Icon(Icons.circle, size: 9),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: textTheme.titleMedium),
                  if (detail != null)
                    Text(
                      detail,
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Text(
              value,
              style: textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.bold,
                color: pending ? scheme.onSurfaceVariant : null,
              ),
            ),
            if (onTap != null) ...[
              const SizedBox(width: 6),
              Icon(Icons.edit_outlined, size: 18, color: scheme.primary),
            ],
          ],
        ),
      ),
    );

    String billValue(double? v) => v == null ? 'neemisă' : _lei(v);

    return Scaffold(
      backgroundColor: billsPageBackground(context),
      appBar: AppBar(
        backgroundColor: billsPageBackground(context),
        title: Text(rent.name),
        actions: [
          if (provider.refreshing)
            const Padding(
              padding: EdgeInsets.all(14),
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          else
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: 'Actualizează facturile',
              onPressed: provider.hasAnyAccount ? _refresh : null,
            ),
          IconButton(
            style: provider.rentHistory(rent).isEmpty
                ? null
                : IconButton.styleFrom(
                    backgroundColor: Colors.green.shade600,
                    foregroundColor: Colors.white,
                  ),
            icon: const Icon(Icons.history),
            tooltip: 'Istoricul chiriei',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => RentHistoryScreen(rentId: rent.id),
              ),
            ),
          ),
          PopupMenuButton<String>(
            onSelected: (v) => switch (v) {
              'gas' => _chooseAddress(rent, BillProvider.eon),
              'power' => _chooseAddress(rent, BillProvider.hidroelectrica),
              'ebloc' => _chooseAddress(rent, BillProvider.ebloc),
              'rename' => _rename(rent),
              _ => _delete(rent),
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'gas', child: Text('Adresa pentru gaz')),
              PopupMenuItem(
                value: 'power',
                child: Text('Adresa pentru curent'),
              ),
              PopupMenuItem(
                value: 'ebloc',
                child: Text('Apartamentul din e-bloc'),
              ),
              PopupMenuItem(value: 'rename', child: Text('Redenumește')),
              PopupMenuItem(value: 'delete', child: Text('Șterge chiria')),
            ],
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          Row(
            children: [
              IconButton(
                icon: const Icon(Icons.chevron_left),
                tooltip: 'Luna anterioară',
                onPressed: () => _shiftMonth(-1),
              ),
              Expanded(
                child: Text(
                  note.title,
                  textAlign: TextAlign.center,
                  style: textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.chevron_right),
                tooltip: 'Luna următoare',
                onPressed: isCurrent ? null : () => _shiftMonth(1),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (rent.shows('gunoi'))
                    item(
                      rent.label('gunoi'),
                      _lei(rent.garbage),
                      detail: rent.garbageNote.isEmpty
                          ? null
                          : rent.garbageNote,
                      onTap: () => _builtinMenu(rent, 'gunoi', [
                        (
                          Icons.edit_outlined,
                          'Modifică suma',
                          () => _editGarbage(rent),
                        ),
                      ]),
                    ),
                  if (rent.shows('intretinere'))
                    item(
                      rent.label('intretinere'),
                      note.intretinere == null
                          ? 'de completat'
                          : _lei(note.intretinere!),
                      detail: note.intretinereManual
                          ? 'trecută manual'
                          : note.ebloc.isNotEmpty
                          ? 'din e-bloc'
                          : provider.rentLocationKey(
                                  rent,
                                  BillProvider.ebloc,
                                ) ==
                                null
                          ? null
                          : 'lista din e-bloc nu e publicată încă',
                      onTap: () => _builtinMenu(rent, 'intretinere', [
                        (
                          Icons.edit_outlined,
                          'Modifică suma lunii',
                          () => _editIntretinere(note),
                        ),
                        (
                          Icons.apartment_outlined,
                          'Apartamentul din e-bloc',
                          () => _chooseAddress(rent, BillProvider.ebloc),
                        ),
                      ]),
                      pending: note.intretinere == null,
                    ),
                  if (rent.shows('gaz'))
                    item(
                      rent.label('gaz'),
                      billValue(note.gasTotal),
                      detail: [
                        'E.ON',
                        ?place(BillProvider.eon),
                        issued,
                      ].join(' · '),
                      onTap: () => _builtinMenu(rent, 'gaz', [
                        (
                          Icons.place_outlined,
                          'Adresa pentru gaz',
                          () => _chooseAddress(rent, BillProvider.eon),
                        ),
                      ]),
                      pending: note.gasTotal == null,
                    ),
                  if (rent.shows('curent'))
                    item(
                      rent.label('curent'),
                      billValue(note.powerTotal),
                      detail: [
                        'Hidroelectrica',
                        ?place(BillProvider.hidroelectrica),
                        issued,
                      ].join(' · '),
                      onTap: () => _builtinMenu(rent, 'curent', [
                        (
                          Icons.place_outlined,
                          'Adresa pentru curent',
                          () =>
                              _chooseAddress(rent, BillProvider.hidroelectrica),
                        ),
                      ]),
                      pending: note.powerTotal == null,
                    ),
                  for (final (e, value) in note.extraValues)
                    item(
                      e.name,
                      value == null ? 'de completat' : _lei(value),
                      detail: e.fixed != null ? 'sumă fixă' : null,
                      onTap: () => _actions(e.name, [
                        if (e.fixed == null)
                          (
                            Icons.edit_outlined,
                            'Modifică suma lunii',
                            () => _editExtraValue(note, e),
                          ),
                        (
                          Icons.tune,
                          'Modifică marcajul (nume, sumă fixă)',
                          () => _editExtra(rent, extra: e),
                        ),
                        (
                          Icons.delete_outline,
                          'Șterge marcajul',
                          () => _deleteExtra(rent, e),
                        ),
                      ]),
                      pending: value == null,
                    ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: () => _addItem(rent),
                      icon: const Icon(Icons.add),
                      label: const Text('Adaugă marcaj'),
                    ),
                  ),
                  const Divider(height: 24),
                  Text(
                    'Total cheltuieli întreținere, luna ${note.monthName}',
                    style: textTheme.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _lei(note.total),
                    style: textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (missing.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              'Lipsește încă ${missing.join(', ')}; totalul se completează '
              'când apar.',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
          if (note.attachments.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text('Facturi anexate', style: textTheme.titleMedium),
            const SizedBox(height: 4),
            Card(
              child: Column(
                children: [
                  for (final (label, bill) in note.attachments)
                    ListTile(
                      leading: const Icon(Icons.picture_as_pdf_outlined),
                      title: Text(
                        '$label · ${billProviderLabel(bill.provider)}',
                      ),
                      subtitle: Text(
                        [
                          if (bill.invoiceNumber.isNotEmpty)
                            'Nr. ${bill.invoiceNumber}',
                          ?(bill.issueDate == null
                              ? null
                              : billDatesLine(bill).replaceAll('\n', ' · ')),
                        ].join(' · '),
                      ),
                      trailing: Text(
                        _lei(bill.amount),
                        style: textTheme.titleSmall,
                      ),
                      onTap: () => openBillPdf(context, bill),
                    ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 20),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF25D366),
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(vertical: 14),
            ),
            onPressed: () => _send(note),
            icon: const Icon(Icons.send),
            label: Text(
              note.attachments.isEmpty
                  ? 'Trimite cheltuielile pe WhatsApp'
                  : '1. Trimite cheltuielile pe WhatsApp',
            ),
          ),
          if (note.attachments.isNotEmpty) ...[
            const SizedBox(height: 10),
            Builder(
              builder: (btnContext) {
                final sent = _textSentFor == _issueMonth;
                final label = Text(
                  '2. Trimite și facturile (${note.attachments.length})',
                );
                final icon = _sharing
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.attach_file);
                void onPressed() {
                  final box = btnContext.findRenderObject() as RenderBox?;
                  _sendInvoices(
                    note,
                    box == null
                        ? null
                        : box.localToGlobal(Offset.zero) & box.size,
                  );
                }

                final style = ButtonStyle(
                  padding: const WidgetStatePropertyAll(
                    EdgeInsets.symmetric(vertical: 14),
                  ),
                );
                return sent
                    ? FilledButton.icon(
                        style: style,
                        onPressed: _sharing ? null : onPressed,
                        icon: icon,
                        label: label,
                      )
                    : OutlinedButton.icon(
                        style: style,
                        onPressed: _sharing ? null : onPressed,
                        icon: icon,
                        label: label,
                      );
              },
            ),
            const SizedBox(height: 6),
            Text(
              'După text, apasă aici și alege aceeași conversație în '
              'WhatsApp.',
              textAlign: TextAlign.center,
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ─────────────────────────── Istoricul unei chirii ───────────────────────────

/// Lunile trimise ale unei chirii, cu sumele din momentul trimiterii.
class RentHistoryScreen extends StatelessWidget {
  final String rentId;

  const RentHistoryScreen({super.key, required this.rentId});

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<BillsProvider>();
    final rent = provider.rentById(rentId);
    if (rent == null) return const Scaffold();
    final months = provider.rentHistory(rent);
    final textTheme = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: billsPageBackground(context),
      appBar: AppBar(
        backgroundColor: billsPageBackground(context),
        title: Text('Istoric ${rent.name}'),
      ),
      body: months.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                  'Nicio lună salvată încă. O lună intră aici când îi trimiți '
                  'cheltuielile pe WhatsApp.',
                  textAlign: TextAlign.center,
                  style: textTheme.bodyLarge?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            )
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
              children: [
                for (final m in months)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 4, 12),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${m['title']}',
                                  style: textTheme.titleMedium?.copyWith(
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                for (final line
                                    in (m['lines'] as List? ?? const []))
                                  Text('$line'),
                                const SizedBox(height: 6),
                                Text(
                                  'Total: ${_lei((m['total'] as num?)?.toDouble() ?? 0)}',
                                  style: textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                if (DateTime.tryParse('${m['savedAt']}')
                                    case final saved?)
                                  Text(
                                    'Trimisă ${dateTimeFormat.format(saved)}',
                                    style: textTheme.bodySmall?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          PopupMenuButton<String>(
                            onSelected: (v) async {
                              if (v == 'send') {
                                final total =
                                    (m['total'] as num?)?.toDouble() ?? 0;
                                final monthName = '${m['title']}'.replaceFirst(
                                  'Cheltuieli luna ',
                                  '',
                                );
                                await _sendOnWhatsApp(
                                  [
                                    '${m['title']}',
                                    '',
                                    for (final line
                                        in (m['lines'] as List? ?? const []))
                                      '$line',
                                    '',
                                    'Total cheltuieli întreținere, luna '
                                        '$monthName: ${_lei(total)}',
                                  ].join('\n'),
                                );
                              } else {
                                await provider.deleteRentMonth(
                                  rent,
                                  '${m['month']}',
                                );
                              }
                            },
                            itemBuilder: (_) => const [
                              PopupMenuItem(
                                value: 'send',
                                child: Text('Retrimite pe WhatsApp'),
                              ),
                              PopupMenuItem(
                                value: 'delete',
                                child: Text('Șterge din istoric'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
    );
  }
}
