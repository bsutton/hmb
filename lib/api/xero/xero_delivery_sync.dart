import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../util/dart/exceptions.dart';

/// Updates the delivery flag on an existing invoice after email delivery.
Future<void> syncXeroDelivery({
  required String invoiceId,
  required Future<http.Response> Function(String) read,
  required Future<http.Response> Function(Map<String, Object>) update,
}) async {
  final current = _invoice(await read(invoiceId), invoiceId, 'lookup');
  final status = current['Status'];
  if (current['SentToContact'] == true &&
      (status == 'AUTHORISED' || status == 'PAID')) {
    return;
  }
  if (status == 'DRAFT' || status == 'SUBMITTED') {
    final approved = _invoice(
      await update({'InvoiceID': invoiceId, 'Status': 'AUTHORISED'}),
      invoiceId,
      'approval',
    );
    if (approved['Status'] != 'AUTHORISED') {
      throw XeroException('Xero did not confirm invoice approval.');
    }
    if (approved['SentToContact'] == true) {
      return;
    }
  } else if (status != 'AUTHORISED') {
    throw XeroException(
      'The Xero invoice status does not allow a delivery update.',
    );
  }
  final sent = _invoice(
    await update({'InvoiceID': invoiceId, 'SentToContact': true}),
    invoiceId,
    'delivery update',
  );
  if (sent['SentToContact'] != true) {
    throw XeroException('Xero did not confirm the sent flag.');
  }
}

Map<String, Object?> _invoice(http.Response response, String id, String step) {
  final code = response.statusCode;
  if (code != 200) {
    final reason = switch (code) {
      400
          when response.body.contains(
            'Invoice not of valid status for modification',
          ) =>
        'The invoice status prevents modification.',
      400
          when response.body.contains(
            'Only AUTHORISED invoices may have SentToContact updated',
          ) =>
        'Only authorised invoices can be marked sent.',
      400 => 'Xero rejected the invoice update.',
      401 || 403 => 'Check the Xero connection and permissions.',
      404 => 'Invoice missing in the connected organisation.',
      429 => 'Rate limit reached. Try again later.',
      _ => 'Request failed.',
    };
    throw XeroException('Xero $step (HTTP $code). $reason');
  }
  try {
    final body = jsonDecode(response.body) as Object?;
    if (body case {'Invoices': [final Map<String, Object?> invoice]}) {
      final errors = invoice['ValidationErrors'];
      if (invoice['InvoiceID'] case final String remoteId
          when remoteId.toLowerCase() == id.toLowerCase() &&
              invoice['HasErrors'] != true &&
              (errors == null || errors is List && errors.isEmpty)) {
        return invoice;
      }
    }
  } on FormatException {
    // Responses can contain customer data. Report only the operation.
  }
  throw XeroException('Xero $step (HTTP $code) returned an invalid invoice.');
}
