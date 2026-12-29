/// Base of every error a payment can fail with.
abstract class PaymentException implements Exception {
  final String message;
  final String? code;
  final Map<String, dynamic>? details;

  const PaymentException(this.message, {this.code, this.details});

  @override
  String toString() => 'PaymentException: $message';
}

/// A payment call that could not reach the server or got no usable answer.
class NetworkException extends PaymentException {
  final NetworkErrorType type;

  const NetworkException(super.message, this.type, {super.code, super.details});

  @override
  String toString() =>
      'NetworkException(${type.toString().split('.').last}): $message';
}

/// What went wrong with the connection.
enum NetworkErrorType {
  connectionTimeout,
  serverUnavailable,
  noConnection,
  authenticationFailed,
  rateLimited,
  unknown,
}

/// A payment that was refused because of what was entered.
class ValidationException extends PaymentException {
  final String? field;
  final String userMessage;

  const ValidationException(
    super.message,
    this.userMessage, {
    this.field,
    super.code,
    super.details,
  });

  @override
  String toString() =>
      'ValidationException${field != null ? '($field)' : ''}: $userMessage';
}

/// A payment whose status in the app no longer matches Odoo's.
class SyncException extends PaymentException {
  final SyncErrorType type;

  const SyncException(super.message, this.type, {super.code, super.details});

  @override
  String toString() =>
      'SyncException(${type.toString().split('.').last}): $message';
}

/// How the payment data and Odoo came apart.
enum SyncErrorType {
  statusConflict,
  concurrentModification,
  dataInconsistency,
  versionMismatch,
  unknown,
}

/// A payment that was recorded but could not be reconciled.
class ReconciliationException extends PaymentException {
  final ReconciliationErrorType type;

  const ReconciliationException(
    super.message,
    this.type, {
    super.code,
    super.details,
  });

  @override
  String toString() =>
      'ReconciliationException(${type.toString().split('.').last}): $message';
}

/// Why the reconciliation failed.
enum ReconciliationErrorType {
  autoReconcileFailed,
  missingReconciliationData,
  accountConfigurationError,
  insufficientPermissions,
  unknown,
}

/// An error Odoo itself returned, with its status code.
class OdooApiException extends PaymentException {
  final int statusCode;
  final String? endpoint;

  const OdooApiException(
    super.message,
    this.statusCode, {
    this.endpoint,
    super.code,
    super.details,
  });

  @override
  String toString() =>
      'OdooApiException($statusCode${endpoint != null ? ' - $endpoint' : ''}): $message';
}

/// A payment that breaks one of Odoo's business rules.
class BusinessRuleException extends PaymentException {
  final String rule;

  const BusinessRuleException(
    super.message,
    this.rule, {
    super.code,
    super.details,
  });

  @override
  String toString() => 'BusinessRuleException($rule): $message';
}

/// A payment that failed while it was being processed.
class PaymentProcessingException extends PaymentException {
  final PaymentProcessingErrorType type;

  const PaymentProcessingException(
    super.message,
    this.type, {
    super.code,
    super.details,
  });

  @override
  String toString() =>
      'PaymentProcessingException(${type.toString().split('.').last}): $message';
}

/// Why the payment was not processed.
enum PaymentProcessingErrorType {
  insufficientFunds,
  paymentMethodUnavailable,
  amountExceedsLimit,
  currencyMismatch,
  paymentDeclined,
  unknown,
}

/// A payment setting that is missing or wrong in Odoo.
class PaymentConfigurationException extends PaymentException {
  final String configKey;

  const PaymentConfigurationException(
    super.message,
    this.configKey, {
    super.code,
    super.details,
  });

  @override
  String toString() => 'PaymentConfigurationException($configKey): $message';
}

/// A payment the user is not allowed to make.
class PaymentSecurityException extends PaymentException {
  final SecurityViolationType violationType;

  const PaymentSecurityException(
    super.message,
    this.violationType, {
    super.code,
    super.details,
  });

  @override
  String toString() =>
      'PaymentSecurityException(${violationType.toString().split('.').last}): $message';
}

/// Why the user was not allowed to make the payment.
enum SecurityViolationType {
  insufficientPermissions,
  sessionExpired,
  invalidToken,
  suspiciousActivity,
  unknown,
}
