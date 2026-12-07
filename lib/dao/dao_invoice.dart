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

import 'package:money2/money2.dart';
import 'package:sqflite_common/sqlite_api.dart';
import 'package:strings/strings.dart';

import '../api/accounting/accounting_adaptor.dart';
import '../entity/entity.g.dart';
import '../util/dart/exceptions.dart';
import '../util/dart/money_ex.dart';
import 'dao.dart';
import 'dao_contact.dart';
import 'dao_invoice_line.dart';
import 'dao_invoice_line_group.dart';
import 'dao_job.dart';
import 'invoice_lifecycle_service.dart';
import 'job_billing_contact.dart';

class DaoInvoice extends Dao<Invoice> {
  static const tableName = 'invoice ';
  static const discountGroupName = 'Discounts';
  DaoInvoice() : super(tableName);

  @override
  Future<int> insert(Invoice entity, [Transaction? transaction]) async {
    if (transaction == null) {
      return db.transaction((txn) => insert(entity, txn));
    }
    final job = await DaoJob().getById(entity.jobId, transaction);
    if (job != null) {
      entity.billingCustomerId ??= job.billingCustomerId;
      entity.billingContactId ??= (await resolveJobBillingContact(
        job,
        transaction,
      )).contact?.id;
    }
    return super.insert(entity, transaction);
  }

  @override
  Invoice fromMap(Map<String, dynamic> map) => Invoice.fromMap(map);

  @override
  Future<int> update(Invoice entity, [Transaction? transaction]) async {
    if (transaction == null) {
      return await db.transaction((txn) => update(entity, txn));
    }
    await InvoiceLifecycleService().validateInvoiceEdit(transaction, entity);
    return await super.update(entity, transaction);
  }

  @override
  Future<List<Invoice>> getAll({String? orderByClause}) async {
    final db = withoutTransaction();
    return toList(await db.query(tableName, orderBy: 'modified_date desc'));
  }

  Future<List<Invoice>> getByJobId(int jobId) async {
    final db = withoutTransaction();
    return toList(
      await db.query(
        tableName,
        where: 'job_id = ?',
        whereArgs: [jobId],
        orderBy: 'id desc',
      ),
    );
  }

  Future<List<Invoice>> getUnsent({int? jobId}) async {
    final db = withoutTransaction();
    final where = jobId == null
        ? '''
sent = 0
AND IFNULL(paid, 0) = 0
AND IFNULL(external_sync_status, 0) NOT IN (
  ${InvoiceExternalSyncStatus.deleted.ordinal},
  ${InvoiceExternalSyncStatus.voided.ordinal}
)
'''
        : '''
sent = 0
AND IFNULL(paid, 0) = 0
AND IFNULL(external_sync_status, 0) NOT IN (
  ${InvoiceExternalSyncStatus.deleted.ordinal},
  ${InvoiceExternalSyncStatus.voided.ordinal}
)
AND job_id = ?
''';
    final args = jobId == null ? <Object?>[] : <Object?>[jobId];
    return toList(
      await db.query(
        tableName,
        where: where,
        whereArgs: args,
        orderBy: 'modified_date desc',
      ),
    );
  }

  Future<bool> hasUnsentForJob(int jobId) async =>
      (await getUnsent(jobId: jobId)).isNotEmpty;

  Future<List<Invoice>> getByFilter(
    String? filter, {
    bool includePaid = false,
    DateTime? paidSince,
    bool includeDeletedOrVoided = false,
  }) async {
    final db = withoutTransaction();
    final where = <String>[];
    final whereArgs = <Object?>[];

    if (!includeDeletedOrVoided) {
      where.add(
        'IFNULL(i.external_sync_status, 0) NOT IN ('
        '${InvoiceExternalSyncStatus.deleted.ordinal}, '
        '${InvoiceExternalSyncStatus.voided.ordinal})',
      );
    }

    if (!includePaid) {
      where.add('IFNULL(i.paid, 0) = 0');
    } else if (paidSince != null) {
      where.add('''
(IFNULL(i.paid, 0) = 0
 OR (IFNULL(i.paid, 0) = 1 AND i.paid_date >= ?))
''');
      whereArgs.add(paidSince.toIso8601String());
    }

    if (Strings.isNotBlank(filter)) {
      where.add('''
(
      i.invoice_num LIKE ?
   OR i.external_invoice_id LIKE ?
   OR CAST(i.id AS TEXT) LIKE ?
   OR CAST(j.id AS TEXT) LIKE ?
   OR j.summary LIKE ?
   OR j.description LIKE ?
   OR c.name LIKE ?
   OR bill.firstName LIKE ?
   OR bill.surname LIKE ?
   OR TRIM(bill.firstName || ' ' || bill.surname) LIKE ?
   OR jobContact.firstName LIKE ?
   OR jobContact.surname LIKE ?
   OR TRIM(jobContact.firstName || ' ' || jobContact.surname) LIKE ?
   OR EXISTS (
        SELECT 1
        FROM customer_contact cc
        JOIN contact customerContact ON customerContact.id = cc.contact_id
        WHERE cc.customer_id = c.id
          AND (
               customerContact.firstName LIKE ?
            OR customerContact.surname LIKE ?
            OR TRIM(
                 customerContact.firstName || ' ' || customerContact.surname
               ) LIKE ?
          )
      )
)
''');
      whereArgs.addAll([
        '%$filter%',
        '%$filter%',
        '%$filter%',
        '%$filter%',
        '%$filter%',
        '%$filter%',
        '%$filter%',
        '%$filter%',
        '%$filter%',
        '%$filter%',
        '%$filter%',
        '%$filter%',
        '%$filter%',
        '%$filter%',
        '%$filter%',
        '%$filter%',
      ]);
    }

    final whereClause = where.isEmpty ? '' : "WHERE ${where.join(' AND ')}";

    return toList(
      await db.rawQuery('''
    SELECT i.*
    FROM invoice i
    LEFT JOIN job j ON i.job_id = j.id
    LEFT JOIN customer c ON j.customer_id = c.id
    LEFT JOIN contact bill ON i.billing_contact_id = bill.id
    LEFT JOIN contact jobContact ON j.contact_id = jobContact.id
    $whereClause
    ORDER BY
      CASE
        WHEN IFNULL(i.paid, 0) = 0 AND IFNULL(i.sent, 0) = 0 THEN 0
        WHEN IFNULL(i.paid, 0) = 0 THEN 1
        ELSE 2
      END ASC,
      CASE WHEN IFNULL(i.paid, 0) = 0 THEN 0 ELSE 1 END ASC,
      CASE
        WHEN IFNULL(i.paid, 0) = 0 THEN IFNULL(i.due_date, i.created_date)
        ELSE NULL
      END ASC,
      i.modified_date DESC
''', whereArgs),
    );
  }

  Future<List<Invoice>> getUploadedUnpaid() async {
    final db = withoutTransaction();
    return toList(
      await db.rawQuery('''
SELECT *
FROM invoice
WHERE external_invoice_id IS NOT NULL
  AND external_invoice_id != ''
  AND (
    IFNULL(paid, 0) = 0
    OR (
      NOT EXISTS (
        SELECT 1 FROM debtor_payment_allocation pa
        WHERE pa.invoice_id = invoice.id
      )
      AND NOT EXISTS (
        SELECT 1 FROM credit_allocation ca
        WHERE ca.invoice_id = invoice.id
      )
      AND NOT EXISTS (
        SELECT 1 FROM debtor_adjustment da
        WHERE da.invoice_id = invoice.id
      )
    )
  )
  AND IFNULL(external_sync_status, 0) NOT IN (
    ${InvoiceExternalSyncStatus.deleted.ordinal},
    ${InvoiceExternalSyncStatus.voided.ordinal}
  )
ORDER BY modified_date DESC
'''),
    );
  }

  Future<bool> hasXeroVoidConfirmation(Invoice invoice) async =>
      (await db.query(
        'invoice_xero_void_confirmation',
        columns: ['invoice_id'],
        where: 'invoice_id = ? AND external_invoice_id = ?',
        whereArgs: [invoice.id, invoice.externalInvoiceId],
        limit: 1,
      )).isNotEmpty;

  Future<List<Invoice>> getUnconfirmedXeroVoids() async => toList(
    await db.rawQuery(
      '''
SELECT i.* FROM invoice i
WHERE i.external_sync_status = ?
  AND i.paid = 0 AND i.paid_date IS NULL
  AND NULLIF(TRIM(i.external_invoice_id), '') IS NOT NULL
  AND NOT EXISTS (
    SELECT 1 FROM invoice_xero_void_confirmation x
    WHERE x.invoice_id = i.id AND x.external_invoice_id = i.external_invoice_id
  )
  AND NOT EXISTS (SELECT 1 FROM debtor_payment_allocation p WHERE p.invoice_id = i.id)
  AND NOT EXISTS (SELECT 1 FROM credit_allocation c WHERE c.invoice_id = i.id)
  AND NOT EXISTS (SELECT 1 FROM debtor_adjustment a WHERE a.invoice_id = i.id)
  AND NOT EXISTS (SELECT 1 FROM quickbooks_invoice_export e WHERE e.invoice_id = i.id)
''',
      [InvoiceExternalSyncStatus.voided.ordinal],
    ),
  );

  Future<List<Invoice>> getUploadedMissingInvoiceNumber() async {
    final db = withoutTransaction();
    return toList(
      await db.rawQuery('''
SELECT *
FROM invoice
WHERE external_invoice_id IS NOT NULL
  AND external_invoice_id != ''
  AND (invoice_num IS NULL OR TRIM(invoice_num) = '')
  AND IFNULL(external_sync_status, 0) NOT IN (
    ${InvoiceExternalSyncStatus.deleted.ordinal},
    ${InvoiceExternalSyncStatus.voided.ordinal}
  )
ORDER BY modified_date DESC
'''),
    );
  }

  Future<void> markPaidManually(int invoiceId, {DateTime? paidDate}) async {
    final invoice = await getById(invoiceId);
    if (invoice == null) {
      return;
    }
    await update(
      invoice.copyWith(
        paid: true,
        paidDate: paidDate ?? DateTime.now(),
        paymentSource: InvoicePaymentSource.manual,
      ),
    );
  }

  Future<void> markPaidFromXero(int invoiceId, {DateTime? paidDate}) async {
    final invoice = await getById(invoiceId);
    if (invoice == null) {
      return;
    }
    await update(
      invoice.copyWith(
        paid: true,
        paidDate: paidDate ?? DateTime.now(),
        paymentSource: InvoicePaymentSource.xero,
        externalSyncStatus: InvoiceExternalSyncStatus.linked,
      ),
    );
  }

  Future<void> updateExternalSyncStatus(
    int invoiceId,
    InvoiceExternalSyncStatus externalSyncStatus,
  ) async {
    final invoice = await getById(invoiceId);
    if (invoice == null) {
      return;
    }
    final paymentSource =
        invoice.isUploaded() ||
            externalSyncStatus != InvoiceExternalSyncStatus.none
        ? InvoicePaymentSource.xero
        : invoice.paymentSource;
    await update(
      invoice.copyWith(
        externalSyncStatus: externalSyncStatus,
        paymentSource: paymentSource,
      ),
    );
  }

  Future<void> markManagedByXero(
    int invoiceId, {
    required String invoiceNum,
    required String externalInvoiceId,
  }) async {
    final invoice = await getById(invoiceId);
    if (invoice == null) {
      return;
    }
    await update(
      invoice.copyWith(
        invoiceNum: invoiceNum,
        externalInvoiceId: externalInvoiceId,
        paymentSource: InvoicePaymentSource.xero,
        externalSyncStatus: InvoiceExternalSyncStatus.linked,
      ),
    );
  }

  Future<void> convertToManualTracking(int invoiceId) async {
    final invoice = await getById(invoiceId);
    if (invoice == null) {
      return;
    }
    await update(invoice.copyWith(paymentSource: InvoicePaymentSource.manual));
  }

  Future<void> updateBillTo({
    required int invoiceId,
    required int customerId,
    required int contactId,
  }) async {
    await db.transaction((txn) async {
      await InvoiceLifecycleService().requireDraft(txn, invoiceId);
      final contacts = await DaoContact().getByCustomer(customerId, txn);
      if (!contacts.any((contact) => contact.id == contactId)) {
        throw InvoiceException('Select a contact for the bill-to customer.');
      }
      await txn.update(
        tableName,
        {
          'billing_customer_id': customerId,
          'billing_contact_id': contactId,
          'modified_date': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [invoiceId],
      );
    });
    Dao.notifier(this, invoiceId);
  }

  Future<void> updateBillingContact(int invoiceId, int contactId) async {
    final invoice = await getById(invoiceId);
    if (invoice == null) {
      throw InvoiceException('Invoice $invoiceId no longer exists.');
    }
    if (!invoice.canChangeBillingContact) {
      throw InvoiceException(
        'The billing contact cannot be changed after an invoice is sent, '
        'uploaded, voided, or deleted.',
      );
    }
    await update(invoice.copyWith(billingContactId: contactId));
  }

  Future<void> voidInvoice({
    required int invoiceId,
    required String description,
    String? confirmedXeroInvoiceId,
  }) async {
    await InvoiceLifecycleService().voidInvoice(
      invoiceId,
      description,
      confirmedXeroInvoiceId: confirmedXeroInvoiceId,
    );
    Dao.notifier(this, invoiceId);
  }

  @override
  Future<int> delete(int id, [Transaction? transaction]) async {
    final count = await InvoiceLifecycleService().deleteDraft(
      id,
      transaction: transaction,
    );
    Dao.notifier(this, id);
    return count;
  }

  Future<void> deleteByJob(int jobId, {Transaction? transaction}) async {
    if (transaction == null) {
      return await db.transaction(
        (txn) => deleteByJob(jobId, transaction: txn),
      );
    }
    for (final invoice in await transaction.query(
      'invoice',
      where: 'job_id = ?',
      whereArgs: [jobId],
    )) {
      await delete(invoice['id']! as int, transaction);
    }
  }

  Future<void> recalculateTotal(
    int invoiceId, [
    Transaction? transaction,
  ]) async {
    if (transaction == null) {
      return await db.transaction((txn) => recalculateTotal(invoiceId, txn));
    }
    final lines = await DaoInvoiceLine().getByInvoiceId(invoiceId, transaction);
    var total = MoneyEx.zero;
    for (final line in lines) {
      final Money lineTotal;
      switch (line.status) {
        case LineChargeableStatus.normal:
          lineTotal = line.lineTotal;
        case LineChargeableStatus.noCharge:
        case LineChargeableStatus.noChargeHidden:
          lineTotal = MoneyEx.zero;
      }
      total += lineTotal;
    }
    final invoice = await DaoInvoice().getById(invoiceId, transaction);
    final updatedInvoice = invoice!.copyWith(totalAmount: total);
    await DaoInvoice().update(updatedInvoice, transaction);
  }

  Future<List<String>> getEmailsByInvoice(Invoice invoice) =>
      DaoJob().getEmailsByJob(invoice.jobId);

  Future<void> markSent(Invoice invoice) async {
    final delivered = await db.transaction((txn) async {
      final current = await getById(invoice.id, txn);
      if (current == null) {
        throw InvoiceException('Invoice no longer exists.');
      }
      if (!current.sent) {
        current.sent = true;
        await update(current, txn);
      }
      return current;
    });
    invoice.sent = true;
    await syncDelivery(delivered);
  }

  Future<void> syncDelivery(Invoice invoice) async {
    if (!invoice.isUploaded()) {
      return;
    }
    try {
      await AccountingAdaptor.get().markSent(invoice);
    } on XeroException {
      rethrow;
    } catch (_) {
      throw XeroException('Could not connect to Xero to sync delivery.');
    }
  }

  Future<InvoiceLine> addDiscountLine({
    required Invoice invoice,
    required Money amount,
    String description = 'Discount',
    Transaction? transaction,
  }) async {
    if (transaction == null) {
      return await db.transaction(
        (txn) => addDiscountLine(
          invoice: invoice,
          amount: amount,
          description: description,
          transaction: txn,
        ),
      );
    }
    await InvoiceLifecycleService().requireDraft(transaction, invoice.id);
    if (!amount.isPositive) {
      throw HMBException('Discount amount must be greater than zero.');
    }

    final existingGroups = await DaoInvoiceLineGroup().getByInvoiceId(
      invoice.id,
      transaction,
    );
    InvoiceLineGroup? discountGroup;
    for (final group in existingGroups) {
      if (group.name == discountGroupName) {
        discountGroup = group;
        break;
      }
    }
    discountGroup ??= InvoiceLineGroup.forInsert(
      invoiceId: invoice.id,
      name: discountGroupName,
    );
    if (discountGroup.id <= 0) {
      await DaoInvoiceLineGroup().insert(discountGroup, transaction);
    }

    final line = InvoiceLine.forInsert(
      invoiceId: invoice.id,
      invoiceLineGroupId: discountGroup.id,
      description: description,
      quantity: Fixed.one,
      unitPrice: -amount,
      lineTotal: -amount,
    );
    await DaoInvoiceLine().insert(line, transaction);
    await recalculateTotal(invoice.id, transaction);
    return line;
  }
}
