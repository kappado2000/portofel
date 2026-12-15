import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:portofel/models/bill.dart';
import 'package:portofel/providers/bills_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  Bill bill(String code, String nr, double amount) => Bill(
    id: Bill.buildId(BillProvider.eon, code, nr),
    provider: BillProvider.eon,
    contractCode: code,
    address: 'Adresa $code',
    invoiceNumber: nr,
    amount: amount,
    balance: 0,
    issueDate: DateTime(2026, 11, 20),
    dueDate: DateTime(2026, 12, 10),
    fetchedAt: DateTime(2026, 12, 1),
    openAtProvider: false,
  );

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('bills_hist');
    Hive.init(dir.path);
    final box = await Hive.openBox('bills_p');
    for (final b in [
      bill('main1', 'A1', 50),
      bill('main2', 'A2', 70),
      bill('pat', 'P1', 110),
    ]) {
      await box.put(b.id, b.toMap());
    }
    final meta = await Hive.openBox('bills_meta_p');
    await meta.put('pages', [
      {
        'id': 'g1',
        'name': 'Patiserie',
        'locations': [BillsProvider.locationKey(BillProvider.eon, 'pat')],
      },
    ]);
    await Hive.close();
  });

  tearDown(() async {
    await Hive.close();
    dir.deleteSync(recursive: true);
  });

  test(
    'main page: ticked bills go to main history and survive reopen',
    () async {
      var p = BillsProvider();
      await p.loadProfile('p');
      expect(p.billsFor(BillProvider.eon).length, 2);
      for (final b in p.billsFor(BillProvider.eon)) {
        await p.setPaid(b, true);
      }
      await p.archivePaid();
      expect(p.billsFor(BillProvider.eon), isEmpty);
      expect(p.archivedBills().length, 2);
      expect(p.archivedBills('g1'), isEmpty);

      await Hive.close();
      p = BillsProvider();
      await p.loadProfile('p');
      expect(p.archivedBills().length, 2);
      expect(p.billsFor(BillProvider.eon, 'g1').length, 1);
    },
  );

  test('page: ticked bills go to the page history', () async {
    final p = BillsProvider();
    await p.loadProfile('p');
    final pat = p.billsFor(BillProvider.eon, 'g1').single;
    await p.setPaid(pat, true);
    await p.archivePaid('g1');
    expect(p.archivedBills('g1').single.id, pat.id);
    expect(p.archivedBills().length, 0);
  });
}
