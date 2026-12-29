import 'dart:async';
import 'dart:io';
import '../models/invoice.dart';
import '../models/quote.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:open_file/open_file.dart';
import 'package:share_plus/share_plus.dart';
import '../services/odoo_session_manager.dart';
import 'custom_snackbar.dart';

import '../utils/cancellation_token.dart';

/// Downloads quotation and invoice PDFs from Odoo, and opens or shares
/// them.
class PDFGenerator {
  static const Duration _requestTimeout = Duration(minutes: 8);
  static const Duration _localTimeout = Duration(minutes: 15);
  static const int _maxRetryAttempts = 3;

  static Future<void> generateInvoicePdf(
    BuildContext context,
    Invoice invoice, {
    VoidCallback? onBeforeOpen,
    CancellationToken? cancelToken,
  }) async {
    final odooSession = await OdooSessionManager.getCurrentSession();
    final String odooUrl = odooSession?.serverUrl ?? '';
    final int? invoiceId = invoice.id;
    final String invoiceName = invoice.name;

    const reportNames = [
      'account.report_invoice_with_payments',
      'account.report_invoice',
      'account.account_invoices',

      'account.report_invoice_document',
      'account.account_invoice_report',
    ];

    if (odooUrl.isEmpty || invoiceId == null) {
      if (context.mounted) {
        _showErrorSnackBar(
          context,
          'Unable to generate PDF: Missing required information',
        );
      }
      return;
    }

    try {
      http.Response? successfulResponse;
      Exception? lastError;
      bool isLocalEnvironment = _isLocalEnvironment(odooUrl);
      Duration timeoutDuration = isLocalEnvironment
          ? _localTimeout
          : _requestTimeout;

      for (final reportName in reportNames) {
        if (cancelToken?.isCancelled ?? false) break;
        for (int attempt = 1; attempt <= _maxRetryAttempts; attempt++) {
          if (cancelToken?.isCancelled ?? false) break;
          try {
            final timestamp = DateTime.now().millisecondsSinceEpoch;
            final pdfUrl =
                '$odooUrl/report/pdf/$reportName/$invoiceId?t=$timestamp';

            final response = await _makeRequestWithRetry(
              context,
              () => OdooSessionManager.makeAuthenticatedRequest(pdfUrl),
              reportName: reportName,
              timeout: timeoutDuration,
            );

            if (response.statusCode == 200 &&
                _isPdfContent(response.bodyBytes)) {
              successfulResponse = response;
              break;
            } else if (response.statusCode != 200) {
              lastError = Exception(
                'Report $reportName failed with status ${response.statusCode}',
              );
            }
          } on TimeoutException {
            lastError = TimeoutException(
              'PDF generation is taking longer than expected',
              timeoutDuration,
            );
            if (attempt < _maxRetryAttempts) {
              await Future.delayed(Duration(seconds: 3 * attempt));
            }
          } catch (e) {
            lastError = e is Exception ? e : Exception(e.toString());
            if (attempt < _maxRetryAttempts) {
              await Future.delayed(Duration(seconds: 2 * attempt));
            }
          }
        }
        if (successfulResponse != null) break;
      }

      // The user cancelled. Nothing failed, and they already know
      // what happened, so leave the screen as it is.
      if (cancelToken?.isCancelled ?? false) return;

      if (successfulResponse == null) {
        throw lastError ??
            Exception(
              'Invoice PDF generation failed after multiple attempts. Please check your connection and try again.',
            );
      }

      final tempDir = await getTemporaryDirectory();
      final fileName =
          'Invoice_${invoiceName}_${DateTime.now().millisecondsSinceEpoch}.pdf'
              .replaceAll(RegExp(r'[^a-zA-Z0-9_.-]'), '_');
      final filePath = '${tempDir.path}/$fileName';

      await _cleanUpOldInvoicePdfFiles(tempDir, invoiceName);

      final file = File(filePath);
      await file.writeAsBytes(successfulResponse.bodyBytes);

      if (!await file.exists()) {
        throw Exception(
          'Invoice PDF was generated but failed to save to device',
        );
      }

      if (onBeforeOpen != null) {
        onBeforeOpen();
      }

      final result = await OpenFile.open(filePath);
      if (result.type != ResultType.done && context.mounted) {
        _showErrorSnackBar(
          context,
          'Invoice PDF generated successfully but unable to open: ${result.message}',
        );
      } else if (context.mounted) {
        _showSuccessSnackBar(
          context,
          'Invoice PDF generated and opened successfully',
        );
      }
    } on TimeoutException {
      if (context.mounted) {
        _showErrorSnackBar(
          context,
          'Invoice PDF generation is taking longer than expected. Please try again in a moment.',
        );
      }
    } on SocketException {
      if (context.mounted) {
        _showErrorSnackBar(
          context,
          'Network connection issue. Please check your internet connection and try again.',
        );
      }
    } catch (e) {
      if (context.mounted) {
        _showErrorSnackBar(context, _getUserFriendlyError(e));
      }
    }
  }

  static Future<void> sendInvoiceViaWhatsApp(
    BuildContext context,
    Invoice invoice, {
    CancellationToken? cancelToken,
  }) async {
    final odooSession = await OdooSessionManager.getCurrentSession();
    final String odooUrl = odooSession?.serverUrl ?? '';
    final int? invoiceId = invoice.id;
    final String invoiceName = invoice.name;

    const reportNames = [
      'account.report_invoice_with_payments',
      'account.report_invoice',
      'account.account_invoices',
    ];

    if (odooUrl.isEmpty || invoiceId == null) {
      if (context.mounted) {
        _showErrorSnackBar(
          context,
          'Unable to send invoice: Missing required information',
        );
      }
      return;
    }

    try {
      final filePath = await _generateInvoicePdf(
        context,
        odooUrl,
        invoiceId,
        invoiceName,
        reportNames,
        cancelToken: cancelToken,
      );

      // Cancelled while the document was being built: no share sheet, no
      // error. Opening a share sheet over a screen the user has gone back to
      // is worse than doing nothing.
      if (cancelToken?.isCancelled ?? false) return;

      if (filePath == null) {
        throw Exception('Failed to generate PDF');
      }

      final xFile = XFile(filePath);
      final message =
          'Here is your invoice $invoiceName. Please review and let us know if you have any questions.';

      await _sharePdfWithFallback(context, xFile, message, isInvoice: true);
    } catch (e) {
      if (context.mounted) {
        _showErrorSnackBar(context, _getUserFriendlyError(e));
      }
    }
  }

  static Future<void> _sharePdfWithFallback(
    BuildContext context,
    XFile file,
    String message, {
    bool isInvoice = false,
  }) async {
    try {
      await Share.shareXFiles(
        [file],
        text: message,
        subject: isInvoice ? 'Invoice' : 'Quotation',
        sharePositionOrigin: Rect.fromLTWH(
          0,
          0,
          MediaQuery.of(context).size.width,
          MediaQuery.of(context).size.height / 2,
        ),
      );

      if (context.mounted) {
        _showSuccessSnackBar(
          context,
          isInvoice
              ? 'Invoice shared successfully'
              : 'Quotation shared successfully',
        );
      }
    } catch (e) {
      try {
        await Share.shareXFiles(
          [file],
          sharePositionOrigin: Rect.fromLTWH(
            0,
            0,
            MediaQuery.of(context).size.width,
            MediaQuery.of(context).size.height / 2,
          ),
        );

        if (context.mounted) {
          _showSuccessSnackBar(
            context,
            isInvoice
                ? 'Invoice PDF shared successfully'
                : 'Quotation PDF shared successfully',
          );
        }
      } catch (e) {
        if (context.mounted) {
          _showErrorSnackBar(
            context,
            isInvoice ? 'Failed to share invoice' : 'Failed to share quotation',
          );
        }
        rethrow;
      }
    }
  }

  static Future<String?> _generateInvoicePdf(
    BuildContext context,
    String odooUrl,
    int invoiceId,
    String invoiceName,
    List<String> reportNames, {
    CancellationToken? cancelToken,
  }) async {
    http.Response? successfulResponse;
    bool isLocalEnvironment = _isLocalEnvironment(odooUrl);
    Duration timeoutDuration = isLocalEnvironment
        ? _localTimeout
        : _requestTimeout;

    for (final reportName in reportNames) {
      if (cancelToken?.isCancelled ?? false) break;
      for (int attempt = 1; attempt <= _maxRetryAttempts; attempt++) {
        if (cancelToken?.isCancelled ?? false) break;
        try {
          final timestamp = DateTime.now().millisecondsSinceEpoch;
          final pdfUrl =
              '$odooUrl/report/pdf/$reportName/$invoiceId?t=$timestamp';

          final response = await _makeRequestWithRetry(
            context,
            () => OdooSessionManager.makeAuthenticatedRequest(pdfUrl),
            reportName: reportName,
            timeout: timeoutDuration,
          );

          if (response.statusCode == 200 && _isPdfContent(response.bodyBytes)) {
            successfulResponse = response;
            break;
          }
        } catch (e) {
          if (attempt == _maxRetryAttempts) continue;
          await Future.delayed(Duration(seconds: 2 * attempt));
        }
      }
      if (successfulResponse != null) break;
    }

    // The user cancelled. Nothing failed, and they already know
    // what happened, so leave the screen as it is.
    if (cancelToken?.isCancelled ?? false) return null;

    if (successfulResponse == null) return null;

    final tempDir = await getTemporaryDirectory();
    final fileName =
        'Invoice_${invoiceName}_${DateTime.now().millisecondsSinceEpoch}.pdf'
            .replaceAll(RegExp(r'[^a-zA-Z0-9_.-]'), '_');
    final filePath = '${tempDir.path}/$fileName';

    await _cleanUpOldInvoicePdfFiles(tempDir, invoiceName);

    final file = File(filePath);
    await file.writeAsBytes(successfulResponse.bodyBytes);

    return await file.exists() ? filePath : null;
  }

  static Future<void> _cleanUpOldInvoicePdfFiles(
    Directory tempDir,
    String invoiceName,
  ) async {
    try {
      final files = await tempDir.list().toList();
      final pattern = RegExp(
        'Invoice_${invoiceName}_\\d+\\.pdf'.replaceAll(
          RegExp(r'[^a-zA-Z0-9_.-]'),
          '_',
        ),
      );

      for (final file in files) {
        if (file is File && pattern.hasMatch(file.path)) {
          await file.delete();
        }
      }
    } catch (_) {
      // Old temporary files are only tidied up here; leaving one behind is harmless.
    }
  }

  static Future<String?> _generateQuotationPdf(
    BuildContext context,
    String odooUrl,
    int saleOrderId,
    String quotationName,
    List<String> reportNames, {
    CancellationToken? cancelToken,
  }) async {
    http.Response? successfulResponse;
    bool isLocalEnvironment = _isLocalEnvironment(odooUrl);
    Duration timeoutDuration = isLocalEnvironment
        ? _localTimeout
        : _requestTimeout;

    for (final reportName in reportNames) {
      if (cancelToken?.isCancelled ?? false) break;
      for (int attempt = 1; attempt <= _maxRetryAttempts; attempt++) {
        if (cancelToken?.isCancelled ?? false) break;
        try {
          final timestamp = DateTime.now().millisecondsSinceEpoch;
          final pdfUrl =
              '$odooUrl/report/pdf/$reportName/$saleOrderId?t=$timestamp';

          final response = await _makeRequestWithRetry(
            context,
            () => OdooSessionManager.makeAuthenticatedRequest(pdfUrl),
            reportName: reportName,
            timeout: timeoutDuration,
          );

          if (response.statusCode == 200 && _isPdfContent(response.bodyBytes)) {
            successfulResponse = response;
            break;
          }
        } catch (e) {
          if (attempt == _maxRetryAttempts) continue;
          await Future.delayed(Duration(seconds: 2 * attempt));
        }
      }
      if (successfulResponse != null) break;
    }

    // The user cancelled. Nothing failed, and they already know
    // what happened, so leave the screen as it is.
    if (cancelToken?.isCancelled ?? false) return null;

    if (successfulResponse == null) return null;

    final tempDir = await getTemporaryDirectory();
    final fileName =
        'Quotation_${quotationName}_${DateTime.now().millisecondsSinceEpoch}.pdf'
            .replaceAll(RegExp(r'[^a-zA-Z0-9_.-]'), '_');
    final filePath = '${tempDir.path}/$fileName';

    await _cleanUpOldQuotationPdfFiles(tempDir, quotationName);

    final file = File(filePath);
    await file.writeAsBytes(successfulResponse.bodyBytes);

    return await file.exists() ? filePath : null;
  }

  static Future<void> _cleanUpOldQuotationPdfFiles(
    Directory tempDir,
    String quotationName,
  ) async {
    try {
      final files = await tempDir.list().toList();
      final pattern = RegExp(
        'Quotation_${quotationName}_\\d+\\.pdf'.replaceAll(
          RegExp(r'[^a-zA-Z0-9_.-]'),
          '_',
        ),
      );

      for (final file in files) {
        if (file is File && pattern.hasMatch(file.path)) {
          await file.delete();
        }
      }
    } catch (_) {
      // Old temporary files are only tidied up here; leaving one behind is harmless.
    }
  }

  static Future<void> sendQuotationViaWhatsApp(
    BuildContext context,
    Quote quotation, {
    CancellationToken? cancelToken,
  }) async {
    final odooSession = await OdooSessionManager.getCurrentSession();
    final String odooUrl = odooSession?.serverUrl ?? '';
    final int? saleOrderId = quotation.id;
    final String quotationName = quotation.name;

    const reportNames = ['sale.report_saleorder_raw', 'sale.report_saleorder'];

    if (odooUrl.isEmpty || saleOrderId == null) {
      if (context.mounted) {
        _showErrorSnackBar(
          context,
          'Unable to send quotation: Missing required information',
        );
      }
      return;
    }

    try {
      final filePath = await _generateQuotationPdf(
        context,
        odooUrl,
        saleOrderId,
        quotationName,
        reportNames,
        cancelToken: cancelToken,
      );

      // See the note in [sendInvoiceViaWhatsApp].
      if (cancelToken?.isCancelled ?? false) return;

      if (filePath == null) {
        throw Exception('Failed to generate PDF');
      }

      final xFile = XFile(filePath);
      final message =
          'Here is your quotation $quotationName. Please review and let us know if you have any questions.';

      await _sharePdfWithFallback(context, xFile, message);
    } catch (e) {
      if (context.mounted) {
        _showErrorSnackBar(context, _getUserFriendlyError(e));
      }
    }
  }

  static Future<void> generateAndSavePdf(
    BuildContext context,
    Quote quotation, {
    VoidCallback? onBeforeOpen,
    CancellationToken? cancelToken,
  }) async {
    final odooSession = await OdooSessionManager.getCurrentSession();
    final String odooUrl = odooSession?.serverUrl ?? '';
    final int? saleOrderId = quotation.id;
    final String quotationName = quotation.name;

    const reportNames = ['sale.report_saleorder_raw', 'sale.report_saleorder'];

    if (odooUrl.isEmpty || saleOrderId == null) {
      if (context.mounted) {
        _showErrorSnackBar(
          context,
          'Unable to generate PDF: Missing required information',
        );
      }
      return;
    }

    try {
      http.Response? successfulResponse;
      Exception? lastError;
      bool isLocalEnvironment = _isLocalEnvironment(odooUrl);
      Duration timeoutDuration = isLocalEnvironment
          ? _localTimeout
          : _requestTimeout;

      for (final reportName in reportNames) {
        if (cancelToken?.isCancelled ?? false) break;
        for (int attempt = 1; attempt <= _maxRetryAttempts; attempt++) {
          if (cancelToken?.isCancelled ?? false) break;
          try {
            final timestamp = DateTime.now().millisecondsSinceEpoch;
            final pdfUrl =
                '$odooUrl/report/pdf/$reportName/$saleOrderId?t=$timestamp';

            final response = await _makeRequestWithRetry(
              context,
              () => OdooSessionManager.makeAuthenticatedRequest(pdfUrl),
              reportName: reportName,
              timeout: timeoutDuration,
            );

            if (response.statusCode == 200 &&
                _isPdfContent(response.bodyBytes)) {
              successfulResponse = response;
              break;
            } else if (response.statusCode != 200) {
              lastError = Exception(
                'Report $reportName failed with status ${response.statusCode}',
              );
            }
          } on TimeoutException {
            lastError = TimeoutException(
              'PDF generation is taking longer than expected',
              timeoutDuration,
            );
            if (attempt < _maxRetryAttempts) {
              await Future.delayed(Duration(seconds: 3 * attempt));
            }
          } catch (e) {
            lastError = e is Exception ? e : Exception(e.toString());
            if (attempt < _maxRetryAttempts) {
              await Future.delayed(Duration(seconds: 2 * attempt));
            }
          }
        }
        if (successfulResponse != null) break;
      }

      // The user cancelled. Nothing failed, and they already know
      // what happened, so leave the screen as it is.
      if (cancelToken?.isCancelled ?? false) return;

      if (successfulResponse == null) {
        throw lastError ??
            Exception(
              'PDF generation failed after multiple attempts. Please check your connection and try again.',
            );
      }

      final tempDir = await getTemporaryDirectory();
      final fileName =
          'Order_${quotationName}_${DateTime.now().millisecondsSinceEpoch}.pdf'
              .replaceAll(RegExp(r'[^a-zA-Z0-9_.-]'), '_');
      final filePath = '${tempDir.path}/$fileName';

      await _cleanUpOldPdfFiles(tempDir, quotationName);

      final file = File(filePath);
      await file.writeAsBytes(successfulResponse.bodyBytes);

      if (!await file.exists()) {
        throw Exception('PDF was generated but failed to save to device');
      }

      if (onBeforeOpen != null) {
        onBeforeOpen();
      }

      final result = await OpenFile.open(filePath);
      if (result.type != ResultType.done && context.mounted) {
        _showErrorSnackBar(
          context,
          'PDF generated successfully but unable to open: ${result.message}',
        );
      } else if (context.mounted) {
        _showSuccessSnackBar(context, 'PDF generated and opened successfully');
      }
    } on TimeoutException {
      if (context.mounted) {
        _showErrorSnackBar(
          context,
          'PDF generation is taking longer than expected. Please try again in a moment.',
        );
      }
    } on SocketException {
      if (context.mounted) {
        _showErrorSnackBar(
          context,
          'Network connection issue. Please check your internet connection and try again.',
        );
      }
    } catch (e) {
      if (context.mounted) {
        _showErrorSnackBar(context, _getUserFriendlyError(e));
      }
    }
  }

  static Future<void> generatePdfQuote(
    BuildContext context,
    Quote quotation, {
    VoidCallback? onBeforeOpen,
    CancellationToken? cancelToken,
  }) async {
    final odooSession = await OdooSessionManager.getCurrentSession();
    final String odooUrl = odooSession?.serverUrl ?? '';
    final int? saleOrderId = quotation.id;
    final String quotationName = quotation.name;

    if (odooUrl.isEmpty || saleOrderId == null) {
      if (context.mounted) {
        _showErrorSnackBar(
          context,
          'Unable to generate PDF: Missing required information',
        );
      }
      return;
    }

    try {
      bool isLocalEnvironment = _isLocalEnvironment(odooUrl);
      Duration timeoutDuration = isLocalEnvironment
          ? _localTimeout
          : _requestTimeout;

      final timestamp = DateTime.now().millisecondsSinceEpoch;
      const reportNames = ['sale.report_quotation', 'sale.report_saleorder'];

      http.Response? successfulResponse;
      Exception? lastError;

      for (final reportName in reportNames) {
        if (cancelToken?.isCancelled ?? false) break;
        for (int attempt = 1; attempt <= _maxRetryAttempts; attempt++) {
          if (cancelToken?.isCancelled ?? false) break;
          try {
            final pdfUrl =
                '$odooUrl/report/pdf/$reportName/$saleOrderId?t=$timestamp';

            final response = await _makeRequestWithRetry(
              context,
              () => OdooSessionManager.makeAuthenticatedRequest(pdfUrl),
              reportName: reportName,
              timeout: timeoutDuration,
            );

            if (response.statusCode == 200 &&
                _isPdfContent(response.bodyBytes)) {
              successfulResponse = response;
              break;
            } else if (response.statusCode != 200) {
              lastError = Exception(
                'Report $reportName failed with status ${response.statusCode}',
              );
            }
          } on TimeoutException {
            lastError = TimeoutException(
              'PDF generation is taking longer than expected',
              timeoutDuration,
            );
            if (attempt < _maxRetryAttempts) {
              await Future.delayed(Duration(seconds: 3 * attempt));
            }
          } catch (e) {
            lastError = e is Exception ? e : Exception(e.toString());
            if (attempt < _maxRetryAttempts) {
              await Future.delayed(Duration(seconds: 2 * attempt));
            }
          }
        }
        if (successfulResponse != null) break;
      }

      // The user cancelled. Nothing failed, and they already know
      // what happened, so leave the screen as it is.
      if (cancelToken?.isCancelled ?? false) return;

      if (successfulResponse == null) {
        throw lastError ??
            Exception(
              'PDF generation failed after multiple attempts. Please check your connection and try again.',
            );
      }

      final tempDir = await getTemporaryDirectory();
      final fileName = 'Quote_${quotationName}_$timestamp.pdf'.replaceAll(
        RegExp(r'[^a-zA-Z0-9_.-]'),
        '_',
      );
      final filePath = '${tempDir.path}/$fileName';

      await _cleanUpOldPdfFiles(tempDir, quotationName);

      final file = File(filePath);
      await file.writeAsBytes(successfulResponse.bodyBytes);

      if (!await file.exists()) {
        throw Exception('PDF was generated but failed to save to device');
      }

      if (onBeforeOpen != null) {
        onBeforeOpen();
      }

      final result = await OpenFile.open(filePath);
      if (result.type != ResultType.done && context.mounted) {
        _showErrorSnackBar(
          context,
          'PDF generated successfully but unable to open: ${result.message}',
        );
      } else if (context.mounted) {
        _showSuccessSnackBar(
          context,
          'PDF quote generated and opened successfully',
        );
      }
    } on TimeoutException {
      if (context.mounted) {
        _showErrorSnackBar(
          context,
          'PDF generation is taking longer than expected. Please try again in a moment.',
        );
      }
    } on SocketException {
      if (context.mounted) {
        _showErrorSnackBar(
          context,
          'Network connection issue. Please check your internet connection and try again.',
        );
      }
    } catch (e) {
      if (context.mounted) {
        _showErrorSnackBar(context, _getUserFriendlyError(e));
      }
    }
  }

  static Future<String?> generatePdfForSharing(
    BuildContext context,
    Quote quotation, {
    CancellationToken? cancelToken,
  }) async {
    final odooSession = await OdooSessionManager.getCurrentSession();
    final String odooUrl = odooSession?.serverUrl ?? '';
    final int? saleOrderId = quotation.id;
    final String quotationName = quotation.name;

    const reportNames = ['sale.report_saleorder_raw', 'sale.report_saleorder'];

    if (odooUrl.isEmpty || saleOrderId == null) {
      return null;
    }

    try {
      bool isLocalEnvironment = _isLocalEnvironment(odooUrl);
      Duration timeoutDuration = isLocalEnvironment
          ? _localTimeout
          : _requestTimeout;

      http.Response? successfulResponse;

      for (final reportName in reportNames) {
        if (cancelToken?.isCancelled ?? false) break;
        for (int attempt = 1; attempt <= _maxRetryAttempts; attempt++) {
          if (cancelToken?.isCancelled ?? false) break;
          try {
            final timestamp = DateTime.now().millisecondsSinceEpoch;
            final pdfUrl =
                '$odooUrl/report/pdf/$reportName/$saleOrderId?t=$timestamp';

            final response = await _makeRequestWithRetry(
              context,
              () => OdooSessionManager.makeAuthenticatedRequest(pdfUrl),
              reportName: reportName,
              timeout: timeoutDuration,
            );

            if (response.statusCode == 200 &&
                _isPdfContent(response.bodyBytes)) {
              successfulResponse = response;
              break;
            }
          } on TimeoutException {
            if (attempt < _maxRetryAttempts) {
              await Future.delayed(Duration(seconds: 3 * attempt));
            }
          } catch (e) {
            if (attempt < _maxRetryAttempts) {
              await Future.delayed(Duration(seconds: 2 * attempt));
            }
          }
        }
        if (successfulResponse != null) break;
      }

      // The user cancelled. Nothing failed, and they already know
      // what happened, so leave the screen as it is.
      if (cancelToken?.isCancelled ?? false) return null;

      if (successfulResponse == null) {
        return null;
      }

      final tempDir = await getTemporaryDirectory();
      final fileName = 'Order_${quotationName.replaceAll('/', '_')}.pdf';
      final filePath = '${tempDir.path}/$fileName';
      final file = File(filePath);
      await file.writeAsBytes(successfulResponse.bodyBytes);

      if (await file.exists()) {
        return filePath;
      } else {
        return null;
      }
    } catch (e) {
      return null;
    }
  }

  static bool _isLocalEnvironment(String odooUrl) {
    return odooUrl.contains('localhost') ||
        odooUrl.contains('127.0.0.1') ||
        odooUrl.contains('192.168.') ||
        odooUrl.contains('10.') ||
        odooUrl.contains('172.') ||
        odooUrl.contains(':808') ||
        odooUrl.contains(':8069') ||
        odooUrl.contains(':8080') ||
        odooUrl.contains(':3000') ||
        odooUrl.toLowerCase().contains('local');
  }

  static Future<http.Response> _makeRequestWithRetry(
    BuildContext context,
    Future<http.Response> Function() requestFn, {
    required String reportName,
    Duration? timeout,
  }) async {
    final Duration requestTimeout = timeout ?? _requestTimeout;

    final response = await requestFn().timeout(
      requestTimeout,
      onTimeout: () {
        throw TimeoutException(
          'PDF generation timed out after ${requestTimeout.inMinutes} minutes. This may be due to server processing time.',
          requestTimeout,
        );
      },
    );

    return response;
  }

  static String _getUserFriendlyError(dynamic error) {
    if (error is TimeoutException) {
      return 'PDF generation is taking longer than expected. This is common with Odoo 18 local instances due to increased processing requirements. Please wait and try again.';
    } else if (error.toString().contains('All report attempts failed') ||
        error.toString().contains('PDF generation failed')) {
      return 'Unable to generate the PDF. This may be due to Odoo 18 compatibility issues. Please ensure your server is running properly and try again.';
    } else if (error is SocketException) {
      return 'Network connection issue. Please check your internet connection and ensure the Odoo server is accessible.';
    } else if (error.toString().contains('failed to save')) {
      return 'PDF was generated but could not be saved to your device. Please check available storage space.';
    } else if (error.toString().contains('status 500') ||
        error.toString().contains('Internal Server Error')) {
      return 'Server error occurred during PDF generation. This may be related to Odoo 18 report processing. Please try again or contact your system administrator.';
    }
    return 'An unexpected error occurred while generating the PDF. If using Odoo 18, this may be due to compatibility issues. Please try again or contact support.';
  }

  static void _showErrorSnackBar(BuildContext context, String message) {
    CustomSnackbar.showError(context, message);
  }

  static void _showSuccessSnackBar(BuildContext context, String message) {
    CustomSnackbar.showSuccess(context, message);
  }

  static Future<void> _cleanUpOldPdfFiles(
    Directory tempDir,
    String quotationName,
  ) async {
    try {
      final files = await tempDir.list().toList();
      final pattern = RegExp(
        'Order_${quotationName}_\\d+\\.pdf'.replaceAll(
          RegExp(r'[^a-zA-Z0-9_.-]'),
          '_',
        ),
      );

      for (final file in files) {
        if (file is File && pattern.hasMatch(file.path)) {
          await file.delete();
        }
      }
    } catch (_) {
      // Old temporary files are only tidied up here; leaving one behind is harmless.
    }
  }

  static String _safeString(dynamic value) {
    final result = value?.toString() ?? '';
    return result;
  }

  static bool _isPdfContent(List<int> bytes) {
    if (bytes.length < 4) return false;

    if (bytes[0] == 0x25 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x44 &&
        bytes[3] == 0x46) {
      return true;
    }

    final contentStart = String.fromCharCodes(bytes.take(20));
    if (contentStart.contains('<html') || contentStart.contains('<!DOCTYPE')) {
      return false;
    }

    return false;
  }
}
