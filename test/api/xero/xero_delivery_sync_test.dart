import 'dart:convert';

import 'package:hmb/api/xero/xero_delivery_sync.dart';
import 'package:hmb/util/dart/exceptions.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

void main() {
  const id = 'linked-id';
  late Map<String, Object> remote;
  late List<Map<String, Object>> writes;
  late int statusCode;

  setUp(() {
    remote = {'InvoiceID': id, 'Status': 'AUTHORISED'};
    writes = [];
    statusCode = 200;
  });

  http.Response snapshot() => http.Response(
    jsonEncode({
      'Invoices': [remote],
    }),
    200,
  );

  Future<void> sync() => syncXeroDelivery(
    invoiceId: id,
    read: (_) async => snapshot(),
    update: (fields) async {
      writes.add(fields);
      if (statusCode != 200 && fields.containsKey('SentToContact')) {
        return http.Response('private invoice details', statusCode);
      }
      remote.addAll(fields);
      return snapshot();
    },
  );

  test('authorised invoice only needs its sent flag updated once', () async {
    await sync();
    await sync();
    expect(writes, [
      {'InvoiceID': id, 'SentToContact': true},
    ]);
  });

  for (final status in ['DRAFT', 'SUBMITTED']) {
    test('retry after partial success skips approval for $status', () async {
      remote['Status'] = status;
      statusCode = 429;
      await expectLater(
        sync(),
        throwsA(
          isA<XeroException>().having(
            (e) => e.message,
            'safe diagnostic',
            'Xero delivery update (HTTP 429). Rate limit reached. '
                'Try again later.',
          ),
        ),
      );
      statusCode = 200;
      await sync();
      expect(writes, [
        {'InvoiceID': id, 'Status': 'AUTHORISED'},
        {'InvoiceID': id, 'SentToContact': true},
        {'InvoiceID': id, 'SentToContact': true},
      ]);
    });
  }

  test('paid invoice already marked sent needs no update', () async {
    remote.addAll({'Status': 'PAID', 'SentToContact': true});
    await sync();
    expect(writes, isEmpty);
  });

  for (final status in ['VOIDED', 'DELETED', 'PAID']) {
    test('does not modify $status invoice', () async {
      remote['Status'] = status;
      await expectLater(sync(), throwsA(isA<XeroException>()));
      expect(writes, isEmpty);
    });
  }

  test('rejects a lookup for a different invoice before writing', () async {
    remote['InvoiceID'] = 'other-id';
    await expectLater(sync(), throwsA(isA<XeroException>()));
    expect(writes, isEmpty);
  });
}
