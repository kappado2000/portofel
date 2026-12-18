enum BillProvider { hidroelectrica, eon, electrica, ebloc, digi, aquaserv }

String billProviderLabel(BillProvider p) => switch (p) {
  BillProvider.hidroelectrica => 'Hidroelectrica',
  BillProvider.eon => 'E.ON',
  BillProvider.electrica => 'Electrica',
  BillProvider.ebloc => 'e-bloc',
  BillProvider.digi => 'Digi',
  BillProvider.aquaserv => 'Aquaserv',
};

/// Rândurile care repetă suma a două alte facturi ale aceluiași loc de consum
/// (emise la cel mult 62 de zile distanță). Istoricul Hidroelectrica le
/// întoarce printre facturi (ex. 392,94 = 196,35 + 196,59), dar nu sunt
/// facturi separate și ar dubla totalul.
List<Bill> sumRows(Iterable<Bill> bills) {
  int cents(Bill b) => (b.amount * 100).round();
  DateTime? day(Bill b) => b.issueDate ?? b.dueDate;
  bool near(Bill a, Bill b) {
    final x = day(a), y = day(b);
    return x != null && y != null && x.difference(y).inDays.abs() <= 62;
  }

  final all = bills.toList();
  return [
    for (final total in all)
      if (all.any(
        (a) =>
            !identical(a, total) &&
            cents(a) > 0 &&
            a.contractCode == total.contractCode &&
            near(a, total) &&
            all.any(
              (b) =>
                  !identical(b, total) &&
                  !identical(b, a) &&
                  cents(b) > 0 &&
                  b.contractCode == total.contractCode &&
                  near(b, total) &&
                  cents(a) + cents(b) == cents(total),
            ),
      ))
        total,
  ];
}

/// O factură preluată de la un furnizor. [amount] e valoarea facturii;
/// [balance] și [openAtProvider] reflectă plata reală la furnizor, la
/// ultima actualizare. [paid] e bifa pusă manual de utilizator (evidența
/// lui proprie) și nu e niciodată modificată de actualizare.
/// O factură cu [archived] a fost salvată în istoricul facturilor achitate.
/// [indexFrom]–[indexTo] e intervalul de index facturat, cu [readingType]
/// (citit / estimat), atunci când furnizorul îl pune la dispoziție.
class Bill {
  final String id;
  final BillProvider provider;
  final String contractCode;

  /// Contul de furnizor din care a fost preluată (vezi `BillAccount`).
  String accountId;
  String address;
  String invoiceNumber;
  double amount;
  double balance;
  DateTime? issueDate;
  DateTime? dueDate;
  bool paid;
  DateTime? paidAt;
  DateTime fetchedAt;
  bool openAtProvider;
  bool archived;
  double? indexFrom;
  double? indexTo;
  String readingType;
  String indexPeriod;

  Bill({
    required this.id,
    required this.provider,
    required this.contractCode,
    this.accountId = '',
    this.address = '',
    this.invoiceNumber = '',
    required this.amount,
    required this.balance,
    this.issueDate,
    this.dueDate,
    this.paid = false,
    this.paidAt,
    required this.fetchedAt,
    this.openAtProvider = true,
    this.archived = false,
    this.indexFrom,
    this.indexTo,
    this.readingType = '',
    this.indexPeriod = '',
  });

  static String buildId(
    BillProvider provider,
    String contractCode,
    String invoiceNumber,
  ) => '${provider.name}|$contractCode|$invoiceNumber';

  /// Restantă la furnizor: încă neplătită acolo, cu scadența depășită.
  /// Nu depinde de bifă — bifa ține evidența utilizatorului, nu plata reală.
  bool get isOverdue {
    final due = dueDate;
    if (!openAtProvider || due == null) return false;
    final now = DateTime.now();
    return due.isBefore(DateTime(now.year, now.month, now.day));
  }

  Map<String, dynamic> toMap() => {
    'id': id,
    'provider': provider.name,
    'contractCode': contractCode,
    'accountId': accountId,
    'address': address,
    'invoiceNumber': invoiceNumber,
    'amount': amount,
    'balance': balance,
    'issueDate': issueDate?.toIso8601String(),
    'dueDate': dueDate?.toIso8601String(),
    'paid': paid,
    'paidAt': paidAt?.toIso8601String(),
    'fetchedAt': fetchedAt.toIso8601String(),
    'openAtProvider': openAtProvider,
    'archived': archived,
    'indexFrom': indexFrom,
    'indexTo': indexTo,
    'readingType': readingType,
    'indexPeriod': indexPeriod,
  };

  factory Bill.fromMap(Map map) => Bill(
    id: map['id'] as String,
    provider: BillProvider.values.firstWhere(
      (p) => p.name == map['provider'],
      orElse: () => BillProvider.hidroelectrica,
    ),
    contractCode: map['contractCode'] as String? ?? '',
    accountId: map['accountId'] as String? ?? '',
    address: map['address'] as String? ?? '',
    invoiceNumber: map['invoiceNumber'] as String? ?? '',
    amount: (map['amount'] as num?)?.toDouble() ?? 0,
    balance: (map['balance'] as num?)?.toDouble() ?? 0,
    issueDate: _date(map['issueDate']),
    dueDate: _date(map['dueDate']),
    paid: map['paid'] as bool? ?? false,
    paidAt: _date(map['paidAt']),
    fetchedAt: _date(map['fetchedAt']) ?? DateTime.now(),
    openAtProvider: map['openAtProvider'] as bool? ?? true,
    archived: map['archived'] as bool? ?? false,
    indexFrom: (map['indexFrom'] as num?)?.toDouble(),
    indexTo: (map['indexTo'] as num?)?.toDouble(),
    readingType: map['readingType'] as String? ?? '',
    indexPeriod: map['indexPeriod'] as String? ?? '',
  );

  static DateTime? _date(dynamic v) =>
      v is String && v.isNotEmpty ? DateTime.tryParse(v) : null;
}
