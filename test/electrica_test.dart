import 'package:flutter_test/flutter_test.dart';
import 'package:portofel/services/electrica_api.dart';

void main() {
  test('contract without consumption place keeps its own address', () {
    final api = ElectricaApi();
    final client = {
      'ClientCode': '1',
      'to_ContContract': [
        {
          'ContractAccount': 'A',
          'Street': 'BISTRA',
          'HouseNumber': '7',
          'City': 'BISTRA',
          'to_LocConsum': [
            {'IdLocConsum': '100', 'Street': 'BISTRA', 'City': 'BISTRA'},
          ],
        },
        {
          'ContractAccount': 'B',
          'Street': 'APALINEI',
          'HouseNumber': '9',
          'City': 'REGHIN',
          'to_LocConsum': <Map>[],
        },
      ],
    };
    final invoices = {
      'body': {
        'response': [
          {
            'ContractAccount': 'A',
            'FiscalNumber': 'F1',
            'IssueDate': '2026-12-01',
            'TotalAmount': '67.72',
            'UnpaidValue': '67.72',
            'nlcField': '100',
          },
          {
            'ContractAccount': 'B',
            'FiscalNumber': 'F2',
            'IssueDate': '2026-12-01',
            'TotalAmount': '0.00',
            'UnpaidValue': '0.00',
            'nlcField': '200',
          },
        ],
      },
    };
    final bills = api.parseClient(
      client,
      invoices,
      sinceDefault: DateTime(2026, 11, 1),
    );
    api.close();
    final byNumber = {for (final b in bills) b.invoiceNumber: b};
    expect(byNumber['F1']!.contractCode, '100');
    expect(byNumber['F2']!.contractCode, '200');
    expect(byNumber['F2']!.address, 'Apalinei 9, Reghin');
    expect(byNumber['F2']!.amount, 0);
  });
}
