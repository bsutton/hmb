// ignore_for_file: async_return_with_no_await

/*
 Copyright © OnePub IP Pty Ltd. S. Brett Sutton. All Rights Reserved.

 Note: This software is licensed under the GNU General Public License,
         with the following exceptions:
   • Permitted for internal use within your own business or organization only.
   • Any external distribution, resale, or incorporation into products 
      for third parties is strictly prohibited.

 See the full license on GitHub:
 https://github.com/bsutton/hmb/blob/main/LICENSE
*/

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../entity/invoice.dart';
import '../../util/dart/exceptions.dart';
import '../external_accounting.dart';
import 'models/xero_invoice.dart';
import 'xero_auth.dart';
import 'xero_delivery_sync.dart';
import 'xero_void_confirmation.dart';

class XeroApi {
  Future<http.Response> getInvoiceBatch(List<String> ids) => _getCreditResource(
    'Invoices',
    {'IDs': ids.join(','), 'page': '1', 'pageSize': '100'},
  );

  Future<http.Response> getOverpayments(int page) =>
      _getCreditResource('Overpayments', {
        'where': 'Type=="RECEIVE-OVERPAYMENT"',
        'page': '$page',
        'pageSize': '100',
      });

  Future<http.Response> getPrepayments(int page) => _getCreditResource(
    'Prepayments',
    {'where': 'Type=="RECEIVE-PREPAYMENT"', 'page': '$page', 'pageSize': '100'},
  );

  Future<http.Response> getCustomerCreditNotes(int page) => _getCreditResource(
    'CreditNotes',
    {'where': 'Type=="ACCRECCREDIT"', 'page': '$page', 'pageSize': '100'},
  );

  Future<http.Response> _getCreditResource(
    String resource,
    Map<String, String> query,
  ) async {
    await _checkIntegration();
    final tenant = await getTenantId();
    return http.get(
      Uri.parse('$_baseUrl$resource').replace(queryParameters: query),
      headers: {
        'Authorization': 'Bearer ${xeroAuth.accessToken}',
        'Accept': 'application/json',
        'Xero-tenant-id': tenant,
      },
    );
  }

  static const _baseUrl = 'https://api.xero.com/api.xro/2.0/';
  static final _instance = XeroApi._internal();

  String? _tenantId;

  XeroAuth2 xeroAuth;
  factory XeroApi() => _instance;

  XeroApi._internal() : xeroAuth = XeroAuth2();

  Future<bool> login({bool allowInteractive = true}) async {
    final loggedIn = await xeroAuth.login(allowInteractive: allowInteractive);
    if (!loggedIn) {
      return false;
    }
    await getTenantId();
    return true;
  }

  Future<http.Response> uploadInvoice(XeroInvoice xeroInvoice) async {
    await _checkIntegration();

    final tenantId = await getTenantId();
    final response = await http.post(
      Uri.parse('${_baseUrl}Invoices'),
      headers: {
        'Authorization': 'Bearer ${xeroAuth.accessToken}',
        'Content-Type': 'application/json',
        'Xero-tenant-id': tenantId,
      },
      body: jsonEncode({
        'Invoices': [xeroInvoice.toJson()],
      }),
    );
    return response;
  }

  Future<http.Response> deleteInvoice(Invoice invoice) async {
    await _checkIntegration();

    final tenantId = await getTenantId();
    final response = await http.post(
      Uri.parse('${_baseUrl}Invoices/${invoice.invoiceNum}'),
      headers: {
        'Authorization': 'Bearer ${xeroAuth.accessToken}',
        'Content-Type': 'application/json',
        'Xero-tenant-id': tenantId,
      },
      body:
          '''
{
    "InvoiceNumber": "${invoice.invoiceNum}",
    "Status": "DELETED"
}
''',
    );
    if (response.statusCode != 200) {
      throw Exception('Error voiding invoice: ${response.body}');
    }
    return response;
  }

  /// Invoices which have been authorised cannot be deleted and
  /// instead must be voided.
  Future<String?> voidInvoice(Invoice invoice) async {
    await _checkIntegration();

    final externalId = invoice.externalInvoiceId;
    if (externalId == null || externalId.trim().isEmpty) {
      throw InvoiceException('This invoice is not linked to Xero.');
    }
    final tenantId = await getTenantId();
    final response = await http.post(
      Uri.parse('${_baseUrl}Invoices/${Uri.encodeComponent(externalId)}'),
      headers: {
        'Authorization': 'Bearer ${xeroAuth.accessToken}',
        'Accept': 'application/json',
        'Content-Type': 'application/json',
        'Xero-tenant-id': tenantId,
      },
      body: jsonEncode({'InvoiceID': externalId, 'Status': 'VOIDED'}),
    );
    if (isConfirmedUnpaidVoid(response, externalId)) {
      return externalId;
    }
    try {
      // Also recover when an earlier attempt voided the remote invoice.
      return await confirmInvoiceVoided(externalId);
    } on Exception {
      if (response.statusCode != 200) {
        rethrow;
      }
      // Preserve the previously supported local void after an accepted
      // request. Until verification, cancellation remains blocked.
      return null;
    }
  }

  /// Check the exact linked invoice, not an invoice display number.
  Future<String> confirmInvoiceVoided(String externalId) async {
    final response = await getInvoiceForPaymentSync(externalId.trim());
    final problem = voidConfirmationProblem(response, externalId);
    if (problem != null) {
      throw InvoiceException(problem);
    }
    return externalId;
  }

  Future<http.Response> getInvoiceForPaymentSync(String id) async {
    final detail = await getInvoice(id);
    if (detail.statusCode == 200) {
      try {
        if (needsXeroVoidLookup(jsonDecode(detail.body), id)) {
          return await _getCreditResource('Invoices', {
            'IDs': id,
            'Statuses': 'VOIDED',
          });
        }
      } on FormatException {
        // Keep the original response for the caller's error handling.
      }
    }
    return detail;
  }

  static bool isConfirmedUnpaidVoid(http.Response response, String id) =>
      voidConfirmationProblem(response, id) == null;

  static String? voidConfirmationProblem(http.Response response, String id) {
    if (response.statusCode != 200) {
      return switch (response.statusCode) {
        401 || 403 => 'Reconnect Xero in integration settings and retry.',
        404 => 'Invoice not found in the connected Xero organisation.',
        429 => 'Xero is limiting requests. Try again shortly.',
        _ => 'Xero invoice lookup failed (HTTP ${response.statusCode}).',
      };
    }
    try {
      return xeroVoidProblem(jsonDecode(response.body), id);
    } on FormatException {
      return 'Xero returned an unreadable invoice response.';
    }
  }

  /// Instruct xero to send the invoice to the jobs primary contact.
  Future<http.Response> sendInvoice(Invoice invoice) async {
    await _checkIntegration();

    final tenantId = await getTenantId();

    await markApproved(invoice);
    final response = await http.post(
      Uri.parse('${_baseUrl}Invoices/${invoice.externalInvoiceId}/Email'),
      headers: {
        'Authorization': 'Bearer ${xeroAuth.accessToken}',
        'Content-Type': 'application/json',
        'Xero-tenant-id': tenantId,
      },
      body: '',
    );
    if (response.statusCode != 204) {
      throw Exception('Error sending invoice: ${response.body}');
    }

    await markAsSent(invoice);
    return response;
  }

  /// Instruct xero to send the invoice to the job's primary contact.
  Future<http.Response> markApproved(Invoice invoice) async {
    await _checkIntegration();
    final tenantId = await getTenantId();
    final response = await http.post(
      Uri.parse('${_baseUrl}Invoices/${invoice.externalInvoiceId}'),
      headers: {
        'Authorization': 'Bearer ${xeroAuth.accessToken}',
        'Content-Type': 'application/json',
        'Xero-tenant-id': tenantId,
      },
      body:
          '''
{
    "InvoiceID": "${invoice.externalInvoiceId}",
    "Status": "AUTHORISED"
}
''',
    );
    if (response.statusCode != 200) {
      throw Exception('Error marking invoice as authorised: ${response.body}');
    }
    return response;
  }

  Future<void> syncDelivery(Invoice invoice) async {
    final id = invoice.externalInvoiceId!;
    final tenant = await getTenantId();
    await syncXeroDelivery(
      invoiceId: id,
      read: getInvoice,
      update: (fields) => http.post(
        Uri.parse('${_baseUrl}Invoices/${Uri.encodeComponent(id)}'),
        headers: {
          'Authorization': 'Bearer ${xeroAuth.accessToken}',
          'Xero-tenant-id': tenant,
          'Accept': 'application/json',
          'Content-Type': 'application/json',
        },
        body: jsonEncode(fields),
      ),
    );
  }

  /// Mark the invoice in xero as sent.
  Future<http.Response> markAsSent(Invoice invoice) async {
    await _checkIntegration();
    final tenantId = await getTenantId();
    final response = await http.post(
      Uri.parse('${_baseUrl}Invoices/${invoice.externalInvoiceId}'),
      headers: {
        'Authorization': 'Bearer ${xeroAuth.accessToken}',
        'Content-Type': 'application/json',
        'Xero-tenant-id': tenantId,
      },
      body:
          '''
{
    "InvoiceID": "${invoice.externalInvoiceId}",
    "SentToContact": "true"
}
''',
    );
    if (response.statusCode != 200) {
      throw Exception('Error marking invoice as sent: ${response.body}');
    }
    return response;
  }

  Future<http.Response> getContact(String contactName) async {
    await _checkIntegration();
    final tenantId = await getTenantId();
    final response = await http.get(
      Uri.parse('${_baseUrl}Contacts?where=Name=="$contactName"'),
      headers: {
        'Authorization': 'Bearer ${xeroAuth.accessToken}',
        'Content-Type': 'application/json',
        'Xero-tenant-id': tenantId,
      },
    );
    return response;
  }

  Future<http.Response> createContact(Map<String, dynamic> contact) async {
    await _checkIntegration();
    final tenantId = await getTenantId();
    final response = await http.post(
      Uri.parse('${_baseUrl}Contacts'),
      headers: {
        'Authorization': 'Bearer ${xeroAuth.accessToken}',
        'Content-Type': 'application/json',
        'Xero-tenant-id': tenantId,
      },
      body: jsonEncode({
        'Contacts': [contact],
      }),
    );
    return response;
  }

  Future<http.Response> getInvoice(String externalInvoiceId) async {
    await _checkIntegration();
    final tenantId = await getTenantId();
    return http.get(
      Uri.parse(
        '${_baseUrl}Invoices/${Uri.encodeComponent(externalInvoiceId)}',
      ),
      headers: {
        'Authorization': 'Bearer ${xeroAuth.accessToken}',
        'Accept': 'application/json',
        'Xero-tenant-id': tenantId,
      },
    );
  }

  Future<http.Response> createPayment(Map<String, dynamic> payment) async {
    await _checkIntegration();
    final tenantId = await getTenantId();
    return http.put(
      Uri.parse('${_baseUrl}Payments'),
      headers: {
        'Authorization': 'Bearer ${xeroAuth.accessToken}',
        'Content-Type': 'application/json',
        'Xero-tenant-id': tenantId,
      },
      body: jsonEncode(payment),
    );
  }

  Future<http.Response> deletePayment(String paymentId) async {
    await _checkIntegration();
    final tenantId = await getTenantId();
    return http.post(
      Uri.parse('${_baseUrl}Payments/$paymentId'),
      headers: {
        'Authorization': 'Bearer ${xeroAuth.accessToken}',
        'Content-Type': 'application/json',
        'Xero-tenant-id': tenantId,
      },
      body: jsonEncode({'PaymentID': paymentId, 'Status': 'DELETED'}),
    );
  }

  Future<http.Response> createCreditNote(
    Map<String, dynamic> creditNote,
  ) async {
    await _checkIntegration();
    final tenantId = await getTenantId();
    return http.put(
      Uri.parse('${_baseUrl}CreditNotes'),
      headers: {
        'Authorization': 'Bearer ${xeroAuth.accessToken}',
        'Content-Type': 'application/json',
        'Xero-tenant-id': tenantId,
      },
      body: jsonEncode({
        'CreditNotes': [creditNote],
      }),
    );
  }

  Future<http.Response> allocateCreditNote(
    String creditNoteId,
    Map<String, dynamic> allocation,
  ) async {
    await _checkIntegration();
    final tenantId = await getTenantId();
    return http.put(
      Uri.parse('${_baseUrl}CreditNotes/$creditNoteId/Allocations'),
      headers: {
        'Authorization': 'Bearer ${xeroAuth.accessToken}',
        'Content-Type': 'application/json',
        'Xero-tenant-id': tenantId,
      },
      body: jsonEncode({
        'Allocations': [allocation],
      }),
    );
  }

  Future<String> getTenantId() async {
    await _checkIntegration();
    if (_tenantId != null) {
      return _tenantId!;
    }

    final response = await http.get(
      Uri.parse('https://api.xero.com/connections'),
      headers: {'Authorization': 'Bearer ${xeroAuth.accessToken}'},
    );

    if (response.statusCode == 200) {
      final connections = jsonDecode(response.body) as List<dynamic>;
      if (connections.isNotEmpty) {
        _tenantId =
            // ignore: avoid_dynamic_calls
            connections[0]['tenantId'] as String; // Get the first tenant ID
        return _tenantId!;
      } else {
        throw Exception('No tenant connections found.');
      }
    } else {
      throw Exception('Failed to get tenant ID: ${response.body}');
    }
  }

  Future<void> _checkIntegration() async {
    if (!(await ExternalAccounting().isEnabled())) {
      throw IntegrationDisabledExcpetion(
        'Xero integration is disabled. Check System | Integration',
      );
    }
  }
}
