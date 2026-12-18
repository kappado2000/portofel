import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:printing/printing.dart';
import 'package:provider/provider.dart';

import '../models/bill.dart';
import '../providers/bills_provider.dart';
import '../services/bill_http.dart';
import '../utils/formatters.dart';

/// Cere codul de verificare trimis de E.ON. Întoarce `null` la renunțare.
Future<String?> askEonMfaCode(
  BuildContext context,
  MfaRequired challenge,
  String username,
) {
  final controller = TextEditingController();
  var busy = false;
  String? status = challenge.error;
  challenge.error = null;
  return showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) {
        final via = challenge.type == 'SMS' ? 'SMS' : 'email';
        final to = challenge.recipient.isEmpty
            ? ''
            : ' la ${challenge.recipient}';

        Future<void> resend(String type) async {
          final send = challenge.resend;
          if (send == null) return;
          setState(() {
            busy = true;
            status = null;
          });
          try {
            await send(type);
            status = 'Cod nou trimis prin ${type == 'SMS' ? 'SMS' : 'email'}.';
          } on BillFetchException catch (e) {
            status = e.message;
          } catch (_) {
            status = 'Codul nu a putut fi retrimis.';
          }
          if (ctx.mounted) setState(() => busy = false);
        }

        return AlertDialog(
          title: Text('Cod de verificare ${challenge.provider}'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Pentru contul $username, ${challenge.provider} a trimis un cod prin '
                '$via$to. Introdu-l imediat, expiră repede.',
              ),
              if (status != null) ...[
                const SizedBox(height: 8),
                Text(
                  status!,
                  style: TextStyle(
                    color: status!.startsWith('Cod nou')
                        ? Colors.green.shade700
                        : Theme.of(ctx).colorScheme.error,
                  ),
                ),
              ],
              const SizedBox(height: 12),
              TextField(
                controller: controller,
                autofocus: true,
                keyboardType: TextInputType.number,
                autofillHints: const [AutofillHints.oneTimeCode],
                decoration: const InputDecoration(
                  labelText: 'Cod',
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (v) => Navigator.pop(ctx, v),
              ),
              if (challenge.resend != null) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: busy ? null : () => resend('SMS'),
                      icon: const Icon(Icons.sms_outlined, size: 18),
                      label: const Text('Retrimite SMS'),
                    ),
                    OutlinedButton.icon(
                      onPressed: busy ? null : () => resend('EMAIL'),
                      icon: const Icon(Icons.email_outlined, size: 18),
                      label: const Text('Prin email'),
                    ),
                  ],
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Renunță'),
            ),
            FilledButton(
              onPressed: busy
                  ? null
                  : () => Navigator.pop(ctx, controller.text),
              child: const Text('Continuă'),
            ),
          ],
        );
      },
    ),
  );
}

/// Descarcă PDF-ul facturii de la furnizor și îl deschide în aplicație.
Future<void> openBillPdf(BuildContext context, Bill bill) async {
  final provider = context.read<BillsProvider>();
  final navigator = Navigator.of(context);
  final messenger = ScaffoldMessenger.of(context);

  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const Center(child: CircularProgressIndicator()),
  );
  Uint8List? pdf;
  String? error;
  try {
    pdf = await provider.fetchPdf(
      bill,
      askMfaCode: (challenge, username) => context.mounted
          ? askEonMfaCode(context, challenge, username)
          : Future.value(),
    );
  } on BillFetchException catch (e) {
    error = e.message;
  } catch (_) {
    error = 'Factura nu a putut fi descărcată.';
  }
  navigator.pop();

  if (pdf == null) {
    messenger.showSnackBar(SnackBar(content: Text(error ?? '')));
    return;
  }
  final bytes = pdf;
  await navigator.push(
    MaterialPageRoute(
      builder: (_) => BillPdfScreen(bill: bill, pdf: bytes),
    ),
  );
}

class BillPdfScreen extends StatelessWidget {
  final Bill bill;
  final Uint8List pdf;

  const BillPdfScreen({super.key, required this.bill, required this.pdf});

  @override
  Widget build(BuildContext context) {
    final name = billProviderLabel(bill.provider);
    final number = bill.invoiceNumber.isEmpty ? 'factura' : bill.invoiceNumber;
    return Scaffold(
      appBar: AppBar(
        title: Text('$name · ${billDatesLine(bill).replaceAll('\n', ' · ')}'),
      ),
      body: PdfPreview(
        build: (_) async => pdf,
        pdfFileName: '${name}_$number.pdf',
        canChangePageFormat: false,
        canChangeOrientation: false,
        canDebug: false,
      ),
    );
  }
}
