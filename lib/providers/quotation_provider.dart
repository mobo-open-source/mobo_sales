import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../providers/currency_provider.dart';
import '../services/quotation_service.dart';
import '../models/attachment.dart';
import '../services/odoo_session_manager.dart';
import '../services/permission_service.dart';
import '../services/connectivity_service.dart';
import '../services/data_change_bus.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:odoo_rpc/odoo_rpc.dart';
import '../models/quote.dart';
import '../models/sale_order_compat.dart';
import '../services/field_validation_service.dart';
import '../services/odoo_compat.dart';
import '../services/odoo_error_classifier.dart';
import '../utils/guarded_action.dart';
import '../utils/group_labels.dart';
import '../utils/odoo_date.dart';

/// State of the quotation list and of the quotation being edited: lines,
/// taxes, filters and paging.
class QuotationProvider with ChangeNotifier {
  final QuotationService _quotationService;
  final ConnectivityService _connectivityService;
  final DataChangeBus _bus;
  DataChangeSubscription? _busSub;

  QuotationProvider({
    QuotationService? quotationService,
    ConnectivityService? connectivityService,
    DataChangeBus? bus,
  }) : _quotationService = quotationService ?? QuotationService(),
       _connectivityService = connectivityService ?? ConnectivityService(),
       _bus = bus ?? DataChangeBus.instance {
    _setupConnectivityListener();
    _listenToChanges();
    _searchController.addListener(() {
      final newText = _searchController.text.trim();
      if (newText == _searchQuery) return;

      if (_debounce?.isActive ?? false) _debounce!.cancel();
      _debounce = Timer(const Duration(milliseconds: 500), () {
        _searchQuery = newText;
        _currentPage = 0;
        _hasMoreData = true;
        _cachedQuotations.clear();
        _cachedTotalCount = 0;
        _lastFetchTime = null;
        loadQuotations(isLoadMore: false);
      });
    });
  }

  List<Quote> _allQuotations = [];
  List<Quote> _filteredQuotations = [];
  List<Map<String, dynamic>> _orderLines = [];
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';
  bool _isLoading = false;
  bool _isLoadingMore = false;
  bool _isLoadingOrderLines = false;
  bool _hasMoreData = true;
  bool _isOffline = false;
  bool _hasInitiallyLoaded = false;
  VoidCallback? _connectivityListener;
  Timer? _retryTimer;
  Timer? _debounce;
  String? _errorMessage;

  /// Why the order lines are missing, kept apart from [_errorMessage].
  ///
  /// [_errorMessage] belongs to the quotation *list* and nothing clears it
  /// when a detail page opens, so sharing one field would have a quotation
  /// that genuinely has no lines report a failure the list hit earlier.
  String? _orderLinesError;
  String? _accessErrorMessage;
  List<String> _availableFields = ['invoice_status', 'delivery_status'];
  bool _isFieldsFetched = false;

  /// The logged-in user, for the "My Quotations" filter.
  ///
  /// [_buildDomain] is synchronous — it is called from the middle of building
  /// a request — so the id is read once, ahead of the fetch, rather than
  /// awaited while the domain is assembled.
  int? _sessionUserId;

  Set<String> _activeFilters = {};

  final Map<int, Map<String, dynamic>> _taxCache = {};

  Set<String> get activeFilters => _activeFilters;

  /// Whether this database tracks deliveries on its orders, so the Delivered
  /// and To Deliver filters mean something. Optimistic until the fields are
  /// read.
  bool get supportsDeliveryFilters =>
      _availableFields.contains('delivery_status');

  int? _customerFilterId;

  String? _invoiceNameFilter;

  void setCustomerFilter(int? partnerId) {
    _customerFilterId = partnerId;

    _cachedQuotations.clear();
    _cachedTotalCount = 0;
    _lastFetchTime = null;
  }

  Future<void> _loadTaxesForOrderLines() async {
    try {
      final client = await OdooSessionManager.getClient();
      if (client == null) return;

      final Set<int> needed = {};
      for (final line in _orderLines) {
        final dynamic taxField = line['tax_id'];
        if (taxField is List) {
          for (final t in taxField) {
            if (t is int && !_taxCache.containsKey(t)) {
              needed.add(t);
            } else if (t is List &&
                t.isNotEmpty &&
                t[0] is int &&
                !_taxCache.containsKey(t[0])) {
              needed.add(t[0] as int);
            }
          }
        } else if (taxField is int && !_taxCache.containsKey(taxField)) {
          needed.add(taxField);
        }

        final dynamic taxIdsField = line['tax_ids'];
        if (taxIdsField is List) {
          for (final t in taxIdsField) {
            if (t is int && !_taxCache.containsKey(t)) {
              needed.add(t);
            } else if (t is List &&
                t.isNotEmpty &&
                t[0] is int &&
                !_taxCache.containsKey(t[0])) {
              needed.add(t[0] as int);
            }
          }
        }
      }

      if (needed.isEmpty) return;

      final taxes = await OdooSessionManager.safeCallKw({
        'model': 'account.tax',
        'method': 'search_read',
        'args': [
          [
            ['id', 'in', needed.toList()],
          ],
        ],
        'kwargs': {
          'fields': ['id', 'name', 'amount', 'amount_type'],
          'limit': 500,
        },
      });

      if (taxes is List) {
        for (final t in taxes) {
          final map = Map<String, dynamic>.from(t as Map);
          final id = map['id'] as int?;
          if (id != null) {
            _taxCache[id] = map;
          }
        }
      }
    } catch (e) {}
  }

  String buildTaxPercentLabel(dynamic taxIdField) {
    if (taxIdField == null) return '-';
    final List<String> parts = [];

    if (taxIdField is List) {
      for (final t in taxIdField) {
        if (t is int) {
          final tax = _taxCache[t];
          if (tax != null) {
            final String type = (tax['amount_type'] ?? '').toString();
            final num amt = (tax['amount'] as num?) ?? 0;
            if (type == 'percent') {
              parts.add('${amt.toStringAsFixed(0)}%');
            } else {
              parts.add((tax['name'] ?? 'Tax').toString());
            }
          }
        } else if (t is List && t.isNotEmpty && t[0] is int) {
          final taxId = t[0] as int;
          final tax = _taxCache[taxId];
          if (tax != null) {
            final String type = (tax['amount_type'] ?? '').toString();
            final num amt = (tax['amount'] as num?) ?? 0;
            if (type == 'percent') {
              parts.add('${amt.toStringAsFixed(0)}%');
            } else {
              parts.add((tax['name'] ?? 'Tax').toString());
            }
          }
        }
      }
    } else if (taxIdField is int) {
      final tax = _taxCache[taxIdField];
      if (tax != null) {
        final String type = (tax['amount_type'] ?? '').toString();
        final num amt = (tax['amount'] as num?) ?? 0;
        if (type == 'percent') {
          parts.add('${amt.toStringAsFixed(0)}%');
        } else {
          parts.add((tax['name'] ?? 'Tax').toString());
        }
      }
    }

    if (parts.isEmpty) return '-';
    return parts.join(' + ');
  }

  void setInvoiceNameFilter(String? invoiceName) {
    _invoiceNameFilter = invoiceName;

    _cachedQuotations.clear();
    _cachedTotalCount = 0;
    _lastFetchTime = null;
  }

  Future<int> loadMore() async {
    return _loadMoreData();
  }

  Future<Map<String, String>> fetchGroupByOptions() async {
    try {
      if (!_isFieldsFetched || _availableFields.isEmpty) {
        _availableFields = await _fetchAvailableFields();
        _isFieldsFetched = true;
      }

      final baseline = <String>[
        'user_id',
        'partner_id',
        'date_order:year',
        'date_order:quarter',
        'date_order:month',
        'date_order:week',
        'date_order:day',
      ];

      final map = <String, String>{
        'user_id': 'Salesperson',
        'partner_id': 'Customer',
        'date_order:year': 'Order Date: Year',
        'date_order:quarter': 'Order Date: Quarter',
        'date_order:month': 'Order Date: Month',
        'date_order:week': 'Order Date: Week',
        'date_order:day': 'Order Date: Day',
      };

      _groupByOptions = map;
      notifyListeners();
      return _groupByOptions;
    } catch (e) {
      return _groupByOptions;
    }
  }

  Map<String, List<Map<String, dynamic>>> groupQuotations(
    List<Map<String, dynamic>> quotations,
    String groupByField,
  ) {
    try {
      if (quotations.isEmpty) {
        return {};
      }

      final groups = <String, List<Map<String, dynamic>>>{};

      for (final quotation in quotations) {
        try {
          final groupKey = _getGroupKey(quotation, groupByField);
          if (groupKey.isNotEmpty) {
            groups.putIfAbsent(groupKey, () => []).add(quotation);
          } else {
            groups.putIfAbsent(kEmptyGroupLabel, () => []).add(quotation);
          }
        } catch (e) {
          groups.putIfAbsent(kEmptyGroupLabel, () => []).add(quotation);
        }
      }

      if (groups.isEmpty) {
        return {};
      }

      try {
        final sortedGroups = Map.fromEntries(
          groups.entries.toList()..sort((a, b) {
            final keyA = a.key;
            final keyB = b.key;

            if (keyA.toLowerCase().contains('unknown') &&
                !keyB.toLowerCase().contains('unknown')) {
              return 1;
            }
            if (!keyA.toLowerCase().contains('unknown') &&
                keyB.toLowerCase().contains('unknown')) {
              return -1;
            }

            return keyA.compareTo(keyB);
          }),
        );

        return sortedGroups;
      } catch (e) {
        return groups;
      }
    } catch (e) {
      return {};
    }
  }

  String _getGroupKey(Map<String, dynamic> quotation, String groupByField) {
    try {
      if (groupByField.startsWith('date_order:')) {
        final parts = groupByField.split(':');
        final field = parts[0];
        final granularity = parts.length > 1 ? parts[1] : 'month';
        final value = quotation[field];

        if (value != null &&
            value.toString().isNotEmpty &&
            value.toString().toLowerCase() != 'false') {
          try {
            final date = DateTime.parse(value.toString());
            return _formatDateByGranularity(date, granularity);
          } catch (e) {
            return 'Invalid Date';
          }
        }
        return kEmptyGroupLabel;
      }

      final value = quotation[groupByField];

      switch (groupByField) {
        case 'state':
          final state = value?.toString();
          if (state == null ||
              state.isEmpty ||
              state.toLowerCase() == 'false') {
            return kEmptyGroupLabel;
          }
          return _getStateLabel(state);
        case 'partner_id':
          if (value is List && value.length >= 2) {
            final name = value[1].toString().trim();
            if (name.isEmpty || name.toLowerCase() == 'false') {
              return kEmptyGroupLabel;
            }
            return name;
          }
          return kEmptyGroupLabel;
        case 'user_id':
          if (value is List && value.length >= 2) {
            final name = value[1].toString().trim();
            if (name.isEmpty || name.toLowerCase() == 'false') {
              return kEmptyGroupLabel;
            }
            return name;
          }
          return kEmptyGroupLabel;
        case 'currency_id':
          if (value is List && value.length >= 2) {
            final name = value[1].toString().trim();
            if (name.isEmpty || name.toLowerCase() == 'false') {
              return kEmptyGroupLabel;
            }
            return name;
          }
          return kEmptyGroupLabel;
        case 'date_order':
        case 'validity_date':
          if (value != null &&
              value.toString().isNotEmpty &&
              value.toString().toLowerCase() != 'false') {
            try {
              final date = DateTime.parse(value.toString());
              final monthNames = [
                'January',
                'February',
                'March',
                'April',
                'May',
                'June',
                'July',
                'August',
                'September',
                'October',
                'November',
                'December',
              ];
              return '${monthNames[date.month - 1]} ${date.year}';
            } catch (e) {
              return 'Invalid Date';
            }
          }
          return kEmptyGroupLabel;
        case 'amount_total':
          final amount = double.tryParse(value?.toString() ?? '0') ?? 0;

          String? currencyCode;
          if (quotation['currency_id'] is List &&
              quotation['currency_id'].length >= 2) {
            final currencyName = quotation['currency_id'][1].toString();

            currencyCode = currencyName.split(' ').first;
          }
          return _getAmountRange(amount, currencyCode: currencyCode);
        default:
          final stringValue = value?.toString().trim();
          if (stringValue == null ||
              stringValue.isEmpty ||
              stringValue.toLowerCase() == 'false') {
            return kEmptyGroupLabel;
          }
          return stringValue;
      }
    } catch (e) {
      return kEmptyGroupLabel;
    }
  }

  String _formatDateByGranularity(DateTime date, String granularity) {
    switch (granularity) {
      case 'year':
        return '${date.year}';
      case 'quarter':
        final quarter = ((date.month - 1) ~/ 3) + 1;
        return 'Q$quarter ${date.year}';
      case 'month':
        final monthNames = [
          'January',
          'February',
          'March',
          'April',
          'May',
          'June',
          'July',
          'August',
          'September',
          'October',
          'November',
          'December',
        ];
        return '${monthNames[date.month - 1]} ${date.year}';
      case 'week':
        final dayOfYear = date.difference(DateTime(date.year, 1, 1)).inDays;
        final weekNumber = ((dayOfYear - date.weekday + 10) / 7).floor();
        return 'Week $weekNumber, ${date.year}';
      case 'day':
        return DateFormat('MMM dd, yyyy').format(date);
      default:
        return DateFormat('MMM dd, yyyy').format(date);
    }
  }

  String _getStateLabel(String state) {
    switch (state) {
      case 'draft':
        return 'Draft';
      case 'sent':
        return 'Quotation Sent';
      case 'sale':
        return 'Sales Order';
      case 'done':
        return 'Locked';
      case 'cancel':
        return 'Cancelled';
      default:
        return state.toUpperCase();
    }
  }

  /// Reads how many quotations each group holds. [quiet] is for a refresh of
  /// a view that is already showing: a failure then leaves it as it was
  /// instead of putting an error on the screen.
  Future<void> _fetchGroupSummary({bool quiet = false}) async {
    if (!_isGrouped || _selectedGroupBy == null) return;

    try {
      final client = await OdooSessionManager.getClient();
      if (client == null) return;

      await _ensureServerFacts();

      List<dynamic> domain = _buildDomain();

      String groupByField = _selectedGroupBy!;
      String? granularity;

      if (groupByField.contains(':')) {
        final parts = groupByField.split(':');
        groupByField = parts[0];
        granularity = parts[1];
      }

      // `read_group` has a different signature from Odoo 19 and returns tuples
      // in 20; the compat call hands back the old row shape on every version.
      final groups = await OdooCompat.readGroup(
        model: 'sale.order',
        domain: domain,
        fields: <String>[],
        groupby: [
          granularity != null ? '$groupByField:$granularity' : groupByField,
        ],
        callKw: OdooSessionManager.safeCallKw,
      ).timeout(const Duration(seconds: 30));

      _groupSummary.clear();
      _groupedQuotations.clear();

      int totalGroupedCount = 0;
      for (final group in groups) {
        final groupKey = _getGroupKeyFromReadGroup(group, _selectedGroupBy!);
        final count = group['__count'] ?? 0;
        _groupSummary[groupKey] = count;
        totalGroupedCount += count as int;

        _groupedQuotations[groupKey] = [];
      }

      if (_totalQuotations > totalGroupedCount) {
        final missingCount = _totalQuotations - totalGroupedCount;
        String undefinedLabel;

        if (groupByField.contains('date')) {
          undefinedLabel = kEmptyGroupLabel;
        } else if (groupByField == 'user_id') {
          undefinedLabel = kEmptyGroupLabel;
        } else if (groupByField == 'partner_id') {
          undefinedLabel = kEmptyGroupLabel;
        } else {
          undefinedLabel = kEmptyGroupLabel;
        }

        _groupSummary[undefinedLabel] = missingCount;
        _groupedQuotations[undefinedLabel] = [];
      }

      notifyListeners();
    } catch (e) {
      if (quiet) return;
      _errorMessage = describeActionFailure(e, "Could not group quotations");
      notifyListeners();
    }
  }

  String _getGroupKeyFromReadGroup(
    Map<String, dynamic> group,
    String groupByField,
  ) {
    try {
      if (groupByField.contains(':')) {
        final parts = groupByField.split(':');
        final baseField = parts[0];
        final granularity = parts[1];

        var value = group[groupByField];

        value ??= group[baseField];

        if (value == null || value == false) {
          return kEmptyGroupLabel;
        }

        if (value is String) {
          try {
            switch (granularity) {
              case 'year':
                final year = int.tryParse(value);
                if (year != null) {
                  return year.toString();
                }
                break;
              case 'quarter':
                return value;
              case 'month':
                if (value.contains('-')) {
                  final date = DateTime.parse(value);
                  return _formatDateByGranularity(date, granularity);
                }
                return value;
              case 'week':
                if (value.contains('-')) {
                  final date = DateTime.parse(value);
                  return _formatDateByGranularity(date, granularity);
                }
                return value;
              case 'day':
                final date = DateTime.parse(value);
                return _formatDateByGranularity(date, granularity);
            }

            final date = DateTime.parse(value);
            return _formatDateByGranularity(date, granularity);
          } catch (e) {
            return value;
          }
        }

        return value.toString();
      }

      final value = group[groupByField];
      return _getGroupKey({groupByField: value}, groupByField);
    } catch (e) {
      return kEmptyGroupLabel;
    }
  }

  List<dynamic> _buildGroupDomain(String groupKey, String groupByField) {
    try {
      if (groupByField.startsWith('date_order:')) {
        final parts = groupByField.split(':');
        final field = parts[0];
        final granularity = parts.length > 1 ? parts[1] : 'month';

        if (groupKey == kEmptyGroupLabel || groupKey == 'Invalid Date') {
          return [
            [field, '=', false],
          ];
        }

        return _buildDateDomainByGranularity(field, groupKey, granularity);
      }

      switch (groupByField) {
        case 'state':
          final stateMap = {
            'Draft': 'draft',
            'Quotation Sent': 'sent',
            'Sales Order': 'sale',
            'Locked': 'done',
            'Cancelled': 'cancel',
          };
          final stateValue = stateMap[groupKey] ?? groupKey.toLowerCase();
          return [
            ['state', '=', stateValue],
          ];
        case 'partner_id':
          if (groupKey == kEmptyGroupLabel) {
            return [
              ['partner_id', '=', false],
            ];
          }

          return [
            ['partner_id.name', 'ilike', groupKey],
          ];
        case 'user_id':
          if (groupKey == kEmptyGroupLabel) {
            return [
              ['user_id', '=', false],
            ];
          }
          return [
            ['user_id.name', 'ilike', groupKey],
          ];
        case 'currency_id':
          if (groupKey == kEmptyGroupLabel) {
            return [
              ['currency_id', '=', false],
            ];
          }
          return [
            ['currency_id.name', 'ilike', groupKey],
          ];
        case 'date_order':
        case 'validity_date':
          if (groupKey == kEmptyGroupLabel || groupKey == 'Invalid Date') {
            return [
              [groupByField, '=', false],
            ];
          }

          try {
            final parts = groupKey.split(' ');
            if (parts.length == 2) {
              final monthNames = [
                'January',
                'February',
                'March',
                'April',
                'May',
                'June',
                'July',
                'August',
                'September',
                'October',
                'November',
                'December',
              ];
              final monthIndex = monthNames.indexOf(parts[0]) + 1;
              final year = int.parse(parts[1]);
              if (monthIndex > 0) {
                final startDate = DateTime(year, monthIndex, 1);
                final endDate = DateTime(year, monthIndex + 1, 0, 23, 59, 59);
                return [
                  [groupByField, '>=', OdooDate.formatDatetime(startDate)],
                  [groupByField, '<=', OdooDate.formatDatetime(endDate)],
                ];
              }
            }
          } catch (e) {}
          return [];
        default:
          if (groupKey == kEmptyGroupLabel) {
            return [
              [groupByField, '=', false],
            ];
          }
          return [
            [groupByField, '=', groupKey],
          ];
      }
    } catch (e) {
      return [];
    }
  }

  List<dynamic> _buildDateDomainByGranularity(
    String field,
    String groupKey,
    String granularity,
  ) {
    try {
      switch (granularity) {
        case 'year':
          final year = int.parse(groupKey);
          final startDate = DateTime(year, 1, 1);
          final endDate = DateTime(year, 12, 31, 23, 59, 59);
          return [
            [field, '>=', OdooDate.formatDatetime(startDate)],
            [field, '<=', OdooDate.formatDatetime(endDate)],
          ];
        case 'quarter':
          final parts = groupKey.split(' ');
          if (parts.length == 2) {
            final quarter = int.parse(parts[0].replaceFirst('Q', ''));
            final year = int.parse(parts[1]);
            final startMonth = (quarter - 1) * 3 + 1;
            final endMonth = startMonth + 2;
            final startDate = DateTime(year, startMonth, 1);
            final endDate = DateTime(year, endMonth + 1, 0, 23, 59, 59);
            return [
              [field, '>=', OdooDate.formatDatetime(startDate)],
              [field, '<=', OdooDate.formatDatetime(endDate)],
            ];
          }
          break;
        case 'month':
          final parts = groupKey.split(' ');
          if (parts.length == 2) {
            final monthNames = [
              'January',
              'February',
              'March',
              'April',
              'May',
              'June',
              'July',
              'August',
              'September',
              'October',
              'November',
              'December',
            ];
            final monthIndex = monthNames.indexOf(parts[0]) + 1;
            final year = int.parse(parts[1]);
            if (monthIndex > 0) {
              final startDate = DateTime(year, monthIndex, 1);
              final endDate = DateTime(year, monthIndex + 1, 0, 23, 59, 59);
              return [
                [field, '>=', OdooDate.formatDatetime(startDate)],
                [field, '<=', OdooDate.formatDatetime(endDate)],
              ];
            }
          }
          break;
        case 'week':
          final parts = groupKey.replaceAll(',', '').split(' ');
          if (parts.length == 3) {
            final weekNumber = int.parse(parts[1]);
            final year = int.parse(parts[2]);

            final firstDayOfYear = DateTime(year, 1, 1);
            final daysToAdd = (weekNumber - 1) * 7 - firstDayOfYear.weekday + 1;
            final startDate = firstDayOfYear.add(Duration(days: daysToAdd));
            final endDate = startDate.add(
              const Duration(days: 6, hours: 23, minutes: 59, seconds: 59),
            );
            return [
              [field, '>=', OdooDate.formatDatetime(startDate)],
              [field, '<=', OdooDate.formatDatetime(endDate)],
            ];
          }
          break;
        case 'day':
          try {
            final date = DateFormat('MMM dd, yyyy').parse(groupKey);
            final startDate = DateTime(date.year, date.month, date.day);
            final endDate = DateTime(
              date.year,
              date.month,
              date.day,
              23,
              59,
              59,
            );
            return [
              [field, '>=', OdooDate.formatDatetime(startDate)],
              [field, '<=', OdooDate.formatDatetime(endDate)],
            ];
          } catch (e) {}
          break;
      }
    } catch (e) {}
    return [];
  }

  Future<void> loadGroupQuotations(String groupKey) async {
    if (!_isGrouped || _selectedGroupBy == null) return;

    if (_loadedGroups.containsKey(groupKey)) return;

    try {
      final quotations = await _readGroup(groupKey);
      if (quotations != null) {
        _loadedGroups[groupKey] = quotations;

        notifyListeners();
      }
    } catch (e) {}
  }

  /// The quotations of one group of the grouped view, read from the server
  /// with the same fields as a list row; null when there is no session.
  Future<List<Quote>?> _readGroup(String groupKey) async {
    final client = await OdooSessionManager.getClient();
    if (client == null) return null;

    await _ensureServerFacts();

    final List<dynamic> domain = _buildDomain()
      ..addAll(_buildGroupDomain(groupKey, _selectedGroupBy!));

    final rows =
        await FieldValidationService.executeWithFieldValidation<
          List<Map<String, dynamic>>
        >(
          model: 'sale.order',
          initialFields: _listFields(),
          apiCall: (fields) async {
            final res = await OdooSessionManager.safeCallKw({
              'model': 'sale.order',
              'method': 'search_read',
              'args': [domain],
              'kwargs': {'fields': fields, 'order': 'date_order desc, id desc'},
            });
            return res is List
                ? res.whereType<Map>().map(Map<String, dynamic>.from).toList()
                : <Map<String, dynamic>>[];
          },
        );
    return rows.map(Quote.fromJson).toList();
  }

  /// Brings the grouped view up to date: the count of every group, and the
  /// quotations of the groups the user has opened. A group that no longer has
  /// any quotation closes; one that cannot be read keeps what it showed.
  Future<void> _refreshGroups() async {
    if (!_isGrouped || _selectedGroupBy == null) return;

    final opened = _loadedGroups.keys.toList();
    await _fetchGroupSummary(quiet: true);
    if (opened.isEmpty) return;

    final fresh = <String, List<Quote>>{};
    for (final key in opened) {
      if (!_groupSummary.containsKey(key)) continue;
      try {
        fresh[key] = await _readGroup(key) ?? _loadedGroups[key] ?? [];
      } catch (_) {
        fresh[key] = _loadedGroups[key] ?? [];
      }
    }
    _loadedGroups
      ..clear()
      ..addAll(fresh);
    notifyListeners();
  }

  String _getAmountRange(double amount, {String? currencyCode}) {
    final symbol = currencyCode != null ? _getCurrencySymbol(currencyCode) : '';

    if (amount < 1000) {
      return 'Under ${symbol}1K';
    } else if (amount < 5000) {
      return '${symbol}1K - ${symbol}5K';
    } else if (amount < 10000) {
      return '${symbol}5K - ${symbol}10K';
    } else if (amount < 50000) {
      return '${symbol}10K - ${symbol}50K';
    } else if (amount < 100000) {
      return '${symbol}50K - ${symbol}100K';
    } else {
      return 'Over ${symbol}100K';
    }
  }

  String _getCurrencySymbol(String currencyCode) {
    return CurrencyProvider().getCurrencySymbol(currencyCode);
  }

  DateTime? _startDate;
  DateTime? _endDate;

  DateTime? get startDate => _startDate;

  DateTime? get endDate => _endDate;

  void setDateRange(DateTime? start, DateTime? end) {
    _startDate = start;
    _endDate = end;

    _cachedQuotations.clear();
    _cachedTotalCount = 0;
    _lastFetchTime = null;
  }

  bool _isServerUnreachable = false;

  bool get isServerUnreachable => _isServerUnreachable;

  bool _isServerUnreachableError(dynamic error) =>
      OdooErrorClassifier.isServerUnreachable(error);

  int? get customerFilterId => _customerFilterId;

  String? get errorMessage => _errorMessage;

  String? get accessErrorMessage => _accessErrorMessage;

  List<Map<String, dynamic>> get orderLines => _orderLines;

  bool get isLoadingOrderLines => _isLoadingOrderLines;

  String? get orderLinesError => _orderLinesError;

  static const int _pageSize = 40;
  int _currentPage = 0;
  int _totalQuotations = 0;
  final ScrollController _scrollController = ScrollController();

  int get pageSize => _pageSize;

  int get currentPage => _currentPage;

  int get currentStartIndex => (_currentPage * _pageSize) + 1;

  int get currentEndIndex => _allQuotations.length;

  int get totalPages =>
      _totalQuotations > 0 ? ((_totalQuotations - 1) ~/ _pageSize) + 1 : 0;

  bool get canGoToPreviousPage => _currentPage > 0;

  bool get canGoToNextPage => _hasMoreData;

  String getPaginationText() {
    if (_totalQuotations == 0 && _allQuotations.isEmpty) return "0 items";
    if (_totalQuotations == 0) return "${_allQuotations.length} items";

    final pageStart = (_currentPage * _pageSize) + 1;

    final expectedPageEnd = (_currentPage + 1) * _pageSize;
    final pageEnd = expectedPageEnd > _totalQuotations
        ? _totalQuotations
        : expectedPageEnd;
    return "$pageStart-$pageEnd/$_totalQuotations";
  }

  Future<void> goToPage(int page) async {
    if (page < 0 || page == _currentPage) return;

    _currentPage = page;
    await _fetchSpecificPage();
  }

  Future<void> goToNextPage() async {
    if (!canGoToNextPage) return;
    _currentPage++;
    await _fetchSpecificPage();
  }

  Future<void> goToPreviousPage() async {
    if (!canGoToPreviousPage) return;
    _currentPage--;
    await _fetchSpecificPage();
  }

  List<dynamic> _buildDomain() {
    List<dynamic> domain = [
      [
        'state',
        'in',
        ['draft', 'sent', 'sale', 'done', 'cancel'],
      ],
    ];

    if (_activeFilters.isNotEmpty) {
      for (final filter in _activeFilters) {
        switch (filter) {
          case 'quotation':
            domain.add([
              'state',
              'in',
              ['draft', 'sent'],
            ]);
            break;
          case 'sale':
            // Odoo's "Sales Orders" filter: confirmed and, on the versions
            // that have it, locked ('done') orders.
            domain.add([
              'state',
              'in',
              ['sale', 'done'],
            ]);
            break;
          case 'user_quotations':
            // The id is read before the page is fetched. Without it no leaf
            // is added and the filter would show everyone's quotations.
            if (_sessionUserId != null) {
              domain.add(['user_id', '=', _sessionUserId]);
            }
            break;
          case 'invoiced':
            domain.add(['invoice_status', '=', 'invoiced']);
            break;
          case 'to_invoice':
            domain.add(['invoice_status', '=', 'to invoice']);
            break;
          case 'delivered':
          case 'to_deliver':
            // `delivery_status` lives in `sale_stock` up to Odoo 19 (it moved
            // into `sale` at 20), so a database without that module installed
            // has no such field and the whole search would fail on it.
            // Without it nothing can be delivered or to deliver, so the
            // filter matches nothing rather than silently matching all.
            domain.add(
              _availableFields.contains('delivery_status')
                  ? deliveryStatusLeaf(filter)!
                  : ['id', '=', 0],
            );
            break;
          case 'expired':
            final now = DateTime.now();
            final todayStr =
                '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
            domain.addAll([
              [
                'state',
                'in',
                ['draft', 'sent'],
              ],
              ['validity_date', '<', todayStr],
            ]);
            break;
        }
      }
    }

    if (_customerFilterId != null) {
      domain.add(['partner_id', '=', _customerFilterId]);
    }

    if (_invoiceNameFilter != null && _invoiceNameFilter!.isNotEmpty) {
      domain.add(['name', 'ilike', _invoiceNameFilter!.trim()]);
    }

    if (_startDate != null || _endDate != null) {
      if (_startDate != null && _endDate != null) {
        final startStr = OdooDate.formatDatetime(
      DateTime(_startDate!.year, _startDate!.month, _startDate!.day),
    );
        final endStr = OdooDate.formatDatetime(
      DateTime(_endDate!.year, _endDate!.month, _endDate!.day, 23, 59, 59),
    );
        domain.add(['create_date', '>=', startStr]);
        domain.add(['create_date', '<=', endStr]);
      } else if (_startDate != null) {
        final startStr = OdooDate.formatDatetime(
      DateTime(_startDate!.year, _startDate!.month, _startDate!.day),
    );
        domain.add(['create_date', '>=', startStr]);
      } else if (_endDate != null) {
        final endStr = OdooDate.formatDatetime(
      DateTime(_endDate!.year, _endDate!.month, _endDate!.day, 23, 59, 59),
    );
        domain.add(['create_date', '<=', endStr]);
      }
    }

    if (_searchQuery.isNotEmpty) {
      domain.add('|');
      domain.add(['name', 'ilike', _searchQuery]);
      domain.add(['partner_id.name', 'ilike', _searchQuery]);
    }

    return domain;
  }

  /// The fields a list row is made of — the same whether the page is fetched
  /// or one row is read again after a change, so a refreshed row is never
  /// poorer than the ones around it.
  List<String> _listFields() => [
    'id',
    'name',
    'partner_id',
    'date_order',
    'state',
    'amount_total',
    'currency_id',
    'user_id',
    'validity_date',
    'create_date',
    'write_date',
    'amount_untaxed',
    'amount_tax',
    'order_line',
    if (_availableFields.contains('invoice_status')) 'invoice_status',
    if (_availableFields.contains('delivery_status')) 'delivery_status',
  ];

  /// Reads the two things [_buildDomain] and [_listFields] need from the
  /// server but cannot await: who is logged in, and which of the optional
  /// fields this database actually has. Both are read once per session.
  Future<void> _ensureServerFacts() async {
    if (_sessionUserId == null) {
      final session = await OdooSessionManager.getCurrentSession();
      _sessionUserId = session?.userId;
    }
    if (!_isFieldsFetched) {
      final fields = await _fetchAvailableFields();
      // An empty list means the call failed, not that the model has no
      // fields; keeping the optimistic default is better than dropping
      // `invoice_status` from every row.
      if (fields.isNotEmpty) _availableFields = fields;
      _isFieldsFetched = true;
    }
  }

  Future<void> _fetchSpecificPage() async {
    // A later page waits for the one in flight, but a read of the first page
    // is a new question (another filter, search or date range) and replaces
    // it: dropping it left the list loading, or showing the old filters' rows.
    if (_isLoadingMore && _currentPage != 0) {
      return;
    }

    _isLoadingMore = true;
    final epoch = ++_loadEpoch;
    _errorMessage = null;
    notifyListeners();

    try {
      await _checkConnectivity();
      if (_isOffline) {
        _errorMessage = 'No internet connection. Please check your connection.';
        _isLoadingMore = false;
        notifyListeners();
        return;
      }

      final session = await OdooSessionManager.getClient();
      if (session == null) {
        _errorMessage = 'No active session. Please log in again.';
        _isLoadingMore = false;
        notifyListeners();
        return;
      }

      await _ensureServerFacts();

      final page = await _readQuotes(
        offset: _currentPage * _pageSize,
        limit: _pageSize,
      );

      // A newer load started while this one was reading; it owns the list
      // and the loading flags now.
      if (epoch != _loadEpoch) return;

      _totalQuotations = page.total;
      if (_currentPage == 0) {
        _allQuotations = page.rows;
      } else {
        _allQuotations.addAll(page.rows);
      }
      _filteredQuotations = List.from(_allQuotations);
      _hasMoreData = _allQuotations.length < _totalQuotations;

      if (_isGrouped && _selectedGroupBy != null) {
        if (_groupSummary.isEmpty) {
          _fetchGroupSummary();
        }
      }

      _hasInitiallyLoaded = true;
      _isLoading = false;
      _isLoadingMore = false;
      _errorMessage = null;
      notifyListeners();
      _runPendingQuietReload();
    } catch (e) {
      if (epoch != _loadEpoch) return;
      if (e.toString().contains('odoo.exceptions.AccessError') ||
          e.toString().contains('You are not allowed to access')) {
        _accessErrorMessage =
            'You do not have permission to view quotations. Please contact your administrator.';
        _allQuotations.clear();
        _filteredQuotations.clear();
      } else {
        _errorMessage = e.toString();
      }
      _isLoading = false;
      _isLoadingMore = false;
      notifyListeners();
      _runPendingQuietReload();
    }
  }

  /// Reads [limit] quotations from [offset] of what the list shows — its
  /// filters, search and dates — and how many match in all, straight from the
  /// server.
  Future<({int total, List<Quote> rows})> _readQuotes({
    required int offset,
    required int limit,
  }) async {
    final List<dynamic> domain = _buildDomain();

    final countFuture = OdooSessionManager.safeCallKw({
      'model': 'sale.order',
      'method': 'search_count',
      'args': [domain],
      'kwargs': {},
    });

    final listFuture =
        FieldValidationService.executeWithFieldValidation<
          List<Map<String, dynamic>>
        >(
          model: 'sale.order',
          initialFields: _listFields(),
          apiCall: (currentFields) async {
            final res = await OdooSessionManager.safeCallKw({
              'model': 'sale.order',
              'method': 'search_read',
              'args': [domain],
              'kwargs': {
                'fields': currentFields,
                'order': 'date_order desc, id desc',
                'limit': limit,
                'offset': offset,
              },
            });
            if (res is List) {
              return res.cast<Map<String, dynamic>>();
            }
            return [];
          },
        );

    final results = await Future.wait<dynamic>([countFuture, listFuture]);

    final rows = (results[1] as List)
        .map((data) {
          if (data is Map) {
            try {
              return Quote.fromJson(Map<String, dynamic>.from(data));
            } catch (e) {
              return null;
            }
          }
          return null;
        })
        .whereType<Quote>()
        .toList();
    return (total: results[0] as int, rows: rows);
  }

  static List<Quote> _cachedQuotations = [];
  static int _cachedTotalCount = 0;
  static DateTime? _lastFetchTime;

  List<Quote> get allQuotations => _allQuotations;

  List<Quote> get filteredQuotations => _filteredQuotations;

  bool get isLoading => _isLoading;

  bool get isLoadingMore => _isLoadingMore;

  bool get hasMoreData => _hasMoreData;

  bool get isOffline => _isOffline;

  bool get hasInitiallyLoaded => _hasInitiallyLoaded;

  int get totalQuotations => _totalQuotations;

  ScrollController get scrollController => _scrollController;

  TextEditingController get searchController => _searchController;

  /// Empties the search and resets paging, without triggering a fetch.
  ///
  /// Clearing the controller on its own arms the debounce installed in the
  /// constructor, which reloads 500ms later. Setting [_searchQuery] *before*
  /// clearing the field leaves the listener nothing to react to, so the
  /// caller's own reload is the only one; otherwise the page fetches twice
  /// and the immediate fetch still carries the query just cleared.
  void clearSearch() {
    _debounce?.cancel();
    _searchQuery = '';
    _searchController.clear();
    _currentPage = 0;
    _hasMoreData = true;
    _cachedQuotations.clear();
    _cachedTotalCount = 0;
    _lastFetchTime = null;
  }

  List<Attachment> _attachments = [];
  bool _isLoadingAttachments = false;

  List<Attachment> get attachments => _attachments;

  bool get isLoadingAttachments => _isLoadingAttachments;

  Map<String, String> _groupByOptions = {};

  Map<String, String> get groupByOptions => _groupByOptions;

  String? _selectedGroupBy;
  bool _isGrouped = false;
  final Map<String, List<Quote>> _groupedQuotations = {};

  String? get selectedGroupBy => _selectedGroupBy;

  final Map<String, int> _groupSummary = {};

  Map<String, int> get groupSummary => _groupSummary;

  final Map<String, List<Quote>> _loadedGroups = {};

  Map<String, List<Quote>> get loadedGroups => _loadedGroups;

  Map<String, List<Quote>> get groupedQuotations => _groupedQuotations;

  bool get isGrouped => _isGrouped;

  /// [fetch] false leaves reading the group counts to the caller, which is
  /// about to read the list and does so itself; both reading them started the
  /// same request twice.
  void setGroupBy(String? groupBy, {bool fetch = true}) {
    _selectedGroupBy = groupBy;
    _isGrouped = groupBy != null;

    _groupSummary.clear();
    _loadedGroups.clear();
    _groupedQuotations.clear();
    _lastFetchTime = null;

    if (_isGrouped && fetch) {
      _fetchGroupSummary();
    }
    notifyListeners();
  }

  @override
  void dispose() {
    if (_connectivityListener != null) {
      _connectivityService.removeListener(_connectivityListener!);
    }
    _retryTimer?.cancel();
    _debounce?.cancel();
    _busSub?.cancel();
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> loadAttachments(int orderId) async {
    try {
      _isLoadingAttachments = true;
      _attachments.clear();
      notifyListeners();

      final result = await OdooSessionManager.safeCallKw({
        'model': 'ir.attachment',
        'method': 'search_read',
        'args': [
          [
            ['res_model', '=', 'sale.order'],
            ['res_id', '=', orderId],
          ],
        ],
        'kwargs': {
          'fields': [
            'id',
            'name',
            'type',
            'url',
            'mimetype',
            'create_date',
            'description',
          ],
          'order': 'create_date desc',
        },
      });

      if (result is List) {
        for (int i = 0; i < result.length; i++) {}

        _attachments = result.map((json) => Attachment.fromJson(json)).toList();
      }

      _isLoadingAttachments = false;
      notifyListeners();
    } catch (e) {
      _isLoadingAttachments = false;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> uploadAttachment(
    int orderId,
    Uint8List fileBytes,
    String fileName,
    String mimetype, {
    String? description,
  }) async {
    try {
      _isLoadingAttachments = true;
      notifyListeners();

      final base64File = base64Encode(fileBytes as List<int>);

      // The file goes in `datas` up to Odoo 19 and in `raw` from 20, which
      // removed `datas`: sent there, it is ignored and an empty file is stored.
      final generation = await OdooSessionManager.serverGeneration();

      await OdooSessionManager.safeCallKw({
        'model': 'ir.attachment',
        'method': 'create',
        'args': [
          attachmentCreateValues(
            generation: generation,
            orderId: orderId,
            name: fileName,
            base64Data: base64File,
            mimetype: mimetype,
            description: description,
          ),
        ],
        'kwargs': {},
      });

      await loadAttachments(orderId);
    } catch (e) {
      _isLoadingAttachments = false;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> deleteAttachment(int attachmentId) async {
    try {
      _isLoadingAttachments = true;
      notifyListeners();

      await OdooSessionManager.safeCallKw({
        'model': 'ir.attachment',
        'method': 'unlink',
        'args': [
          [attachmentId],
        ],
        'kwargs': {},
      });

      _attachments.removeWhere((a) => a.id == attachmentId);
      _isLoadingAttachments = false;
      notifyListeners();
    } catch (e) {
      _isLoadingAttachments = false;
      notifyListeners();
      rethrow;
    }
  }

  Future<int> _loadMoreData() async {
    await goToNextPage();
    return 0;
  }

  Future<void> loadMoreQuotations() async {
    await goToNextPage();
  }

  Future<void> refreshQuotations() async {
    _cachedQuotations.clear();
    _cachedTotalCount = 0;
    _lastFetchTime = null;
    _currentPage = 0;
    await loadQuotations();
  }

  void _setupConnectivityListener() {
    _connectivityListener = () {
      _isOffline = !_connectivityService.isConnected;

      if (!_isOffline && _allQuotations.isEmpty && !_isLoading) {
        _retryTimer?.cancel();
        _isLoading = true;
        _errorMessage = null;
        _accessErrorMessage = null;
        notifyListeners();
        _loadQuotations();
      } else if (_isOffline) {
        _startRetryTimer();
      }
      notifyListeners();
    };

    _connectivityService.addListener(_connectivityListener!);
  }

  void _startRetryTimer() {
    _retryTimer?.cancel();
    _retryTimer = Timer.periodic(const Duration(seconds: 30), (timer) {
      if (_allQuotations.isEmpty && !_isLoading) {
        _loadQuotations();
      } else {
        timer.cancel();
      }
    });
  }

  Future<void> _checkConnectivity() async {
    final connectivityResult = await Connectivity().checkConnectivity();
    _isOffline = connectivityResult.contains(ConnectivityResult.none);
  }

  Future<void> loadQuotations({
    bool isLoadMore = false,
    Set<String>? filters,
    String? groupBy,
    bool clearGroupBy = false,
  }) async {
    if (filters != null) {
      // Copied, not held: the filter sheet keeps editing the set it passed in,
      // which would otherwise change what this provider thinks is applied
      // without anything reloading.
      _activeFilters = Set<String>.from(filters);

      if (_activeFilters.isEmpty) {
        _cachedQuotations.clear();
        _cachedTotalCount = 0;
        _lastFetchTime = null;
      }
    }

    if (groupBy != null) {
      // The read below fetches the group counts, once.
      setGroupBy(groupBy, fetch: false);
    } else if (clearGroupBy) {
      _selectedGroupBy = null;
      _isGrouped = false;
      _groupedQuotations.clear();
    }

    const cacheDuration = Duration(minutes: 5);
    final hasFreshCache =
        !isLoadMore &&
        _cachedQuotations.isNotEmpty &&
        _lastFetchTime != null &&
        DateTime.now().difference(_lastFetchTime!) < cacheDuration &&
        _activeFilters.isEmpty &&
        _searchQuery.isEmpty &&
        _customerFilterId == null &&
        _invoiceNameFilter == null &&
        _startDate == null &&
        _endDate == null &&
        _selectedGroupBy == null;

    if (hasFreshCache) {
      _allQuotations = List.from(_cachedQuotations);
      _filteredQuotations = List.from(_allQuotations);
      _totalQuotations = _cachedTotalCount;
      _hasMoreData = (_currentPage + 1) * _pageSize < _cachedTotalCount;
      _isLoading = false;
      _hasInitiallyLoaded = true;
      _errorMessage = null;
      if (_allQuotations.isNotEmpty && _accessErrorMessage != null) {
        _accessErrorMessage = null;
      }

      notifyListeners();
      return;
    }

    if (!isLoadMore) {
      _isLoading = true;
      _loadEpoch++;
      // A new search, filter or page one: the group counts and the groups
      // already opened described the old list. Emptied, the read below
      // fetches them once, for this one.
      if (_isGrouped) {
        _groupSummary.clear();
        _loadedGroups.clear();
        _groupedQuotations.clear();
      }
      _allQuotations.clear();
      _filteredQuotations.clear();
      _currentPage = 0;
      _hasMoreData = true;
      _errorMessage = null;

      notifyListeners();
    }

    await _fetchSpecificPage();

    if (_allQuotations.isNotEmpty && _accessErrorMessage != null) {
      _accessErrorMessage = null;
      notifyListeners();
    }
  }

  Future<List<String>> _fetchAvailableFields() async {
    try {
      final result = await OdooSessionManager.safeCallKw({
        'model': 'sale.order',
        'method': 'fields_get',
        'args': [],
        'kwargs': {
          'attributes': ['name'],
        },
      });

      final fields = result.keys.toList().cast<String>();
      return fields;
    } catch (e) {
      return [];
    }
  }

  Future<List<Quote>> _loadQuotations({bool isLoadMore = false}) async {
    try {
      await _checkConnectivity();
      if (_isOffline) {
        _isLoading = false;
        _errorMessage = 'No internet connection. Please check your connection.';
        _accessErrorMessage = null;
        notifyListeners();

        return [];
      }

      final session = await OdooSessionManager.getCurrentSession();
      if (session == null) {
        _isLoading = false;
        _errorMessage = 'No active session. Please log in again.';
        _accessErrorMessage = null;
        notifyListeners();
        return [];
      }

      if (!_isFieldsFetched) {
        _availableFields = await _fetchAvailableFields();
        _isFieldsFetched = true;
      }

      const cacheDuration = Duration(minutes: 5);
      final shouldUseCache =
          !isLoadMore &&
          _cachedQuotations.isNotEmpty &&
          _lastFetchTime != null &&
          DateTime.now().difference(_lastFetchTime!) < cacheDuration &&
          _activeFilters.isEmpty &&
          _searchQuery.isEmpty &&
          _customerFilterId == null &&
          _invoiceNameFilter == null &&
          _startDate == null &&
          _endDate == null &&
          _selectedGroupBy == null;

      if (shouldUseCache) {
        _allQuotations = List.from(_cachedQuotations);
        _filteredQuotations = List.from(_allQuotations);
        _isLoading = false;
        _errorMessage = null;
        if (_allQuotations.isNotEmpty && _accessErrorMessage != null) {
          _accessErrorMessage = null;
        }
        notifyListeners();
        return _allQuotations;
      }

      final quotations = await fetchQuotations(isLoadMore: isLoadMore);

      if (!isLoadMore) {
        _allQuotations = quotations;
        _cachedQuotations = List.from(quotations);
        _cachedTotalCount = _totalQuotations;
      } else {
        _allQuotations.addAll(quotations);
        _cachedQuotations = List.from(_allQuotations);
        _cachedTotalCount = _totalQuotations;
      }

      if (_isGrouped) {
        if (_groupSummary.isEmpty) {
          _fetchGroupSummary();
        }
      } else {
        _groupedQuotations.clear();
      }

      if (_allQuotations.isNotEmpty) {}

      _errorMessage = null;
      _accessErrorMessage = null;

      notifyListeners();
      return _allQuotations;
    } on OdooException catch (e) {
      if (e.message.contains('odoo.exceptions.AccessError') ||
          e.toString().contains('odoo.exceptions.AccessError')) {
        _accessErrorMessage =
            'You do not have permission to view quotations. Please contact your administrator.';
        _allQuotations.clear();
        _filteredQuotations.clear();
        _isLoading = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          notifyListeners();
        });

        return [];
      }
      _errorMessage = "Failed to fetch quotations. Please try again.";
      _isLoading = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        notifyListeners();
      });

      return [];
    } catch (e) {
      if (e.toString().contains('odoo.exceptions.AccessError')) {
        _accessErrorMessage =
            'You do not have permission to view quotations. Please contact your administrator.';
        _allQuotations.clear();
        _filteredQuotations.clear();
        _isLoading = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          notifyListeners();
        });

        return [];
      }
      _errorMessage = "Failed to fetch quotations. Please try again.";
      _isLoading = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        notifyListeners();
      });

      return [];
    }
  }

  Future<List<Quote>> fetchQuotations({bool isLoadMore = false}) async {
    try {
      final session = await OdooSessionManager.getCurrentSession();
      if (session == null) {
        _errorMessage = 'No active Odoo session.';
        _accessErrorMessage = null;
        return [];
      }

      await _ensureServerFacts();

      // One domain builder, shared with the paged and grouped reads: a
      // second copy drifts, and "My Quotations" then depends on which of the
      // two reads runs.
      final List<dynamic> domain = _buildDomain();

      List<String> fields = [
        'id',
        'name',
        'partner_id',
        'user_id',
        'date_order',
        'amount_total',
        'amount_untaxed',
        'amount_tax',
        'state',
        'currency_id',
        'currency_rate',
        'note',
        'validity_date',
        'create_date',
        'write_date',
        'order_line',
      ];

      if (_availableFields.contains('delivery_status')) {
        fields.add('delivery_status');
      }
      if (_availableFields.contains('invoice_status')) {
        fields.add('invoice_status');
      }

      final countFuture = OdooSessionManager.safeCallKw({
        'model': 'sale.order',
        'method': 'search_count',
        'args': [domain],
        'kwargs': {},
      });

      final listFuture = OdooSessionManager.safeCallKw({
        'model': 'sale.order',
        'method': 'search_read',
        'args': [domain],
        'kwargs': {
          'fields': fields,
          'limit': _pageSize,
          'offset': _currentPage * _pageSize,
          'order': 'date_order desc',
        },
      });

      final results = await Future.wait([countFuture, listFuture]);

      final totalCount = results[0] as int;
      final result = results[1];

      if (result is! List) {
        _errorMessage = 'Unexpected response format from server.';
        _accessErrorMessage = null;
        throw Exception('Unexpected response format from server');
      }

      final quotations = List<Map<String, dynamic>>.from(result);

      final uniqueQuotations = <Quote>[];
      final seenIds = isLoadMore
          ? _allQuotations.map((q) => q.id as int).toSet()
          : <int>{};
      int duplicateCount = 0;

      if (isLoadMore) {}

      for (var quotation in quotations) {
        final quotationId = quotation['id'] as int;
        if (!seenIds.contains(quotationId)) {
          seenIds.add(quotationId);
          uniqueQuotations.add(Quote.fromJson(quotation));
        } else {
          duplicateCount++;
        }
      }

      if (duplicateCount > 0) {}

      _totalQuotations = totalCount;
      final totalAfterAdding = _allQuotations.length + uniqueQuotations.length;
      _hasMoreData = totalAfterAdding < totalCount;

      if (uniqueQuotations.isNotEmpty) {}

      _errorMessage = null;
      _accessErrorMessage = null;
      return uniqueQuotations;
    } on OdooException catch (e) {
      if (e.message.contains('odoo.exceptions.AccessError') ||
          e.toString().contains('odoo.exceptions.AccessError')) {
        _accessErrorMessage =
            'You do not have permission to view quotations. Please contact your administrator.';
        _allQuotations.clear();
        _filteredQuotations.clear();
        _isLoading = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          notifyListeners();
        });

        return [];
      }
      _errorMessage = "Failed to fetch quotations. Please try again.";
      _accessErrorMessage = null;
      return [];
    } catch (e) {
      if (_isServerUnreachableError(e)) {
        _isServerUnreachable = true;
        _errorMessage =
            "Server/Database unreachable. Please check your server or try again.";
        _accessErrorMessage = null;
        _allQuotations.clear();
        _filteredQuotations.clear();
        _isLoading = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          notifyListeners();
        });

        return [];
      }

      if (e.toString().contains('odoo.exceptions.AccessError')) {
        _accessErrorMessage =
            'You do not have permission to view quotations. Please contact your administrator.';
        _allQuotations.clear();
        _filteredQuotations.clear();
        _isLoading = false;
        _isServerUnreachable = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          notifyListeners();
        });

        return [];
      }
      _errorMessage = "Failed to fetch quotations. Please try again.";
      _accessErrorMessage = null;
      _isServerUnreachable = false;
      return [];
    }
  }

  Future<void> loadOrderLines(int quotationId) async {
    try {
      _isLoadingOrderLines = true;
      _orderLinesError = null;
      _orderLines.clear();
      notifyListeners();

      final session = await OdooSessionManager.getCurrentSession();
      if (session == null) {
        _orderLinesError = 'Odoo Session Expired';
        _isLoadingOrderLines = false;
        notifyListeners();
        return;
      }

      final baseFields = [
        'product_id',
        'product_uom_qty',
        'qty_delivered',
        'qty_invoiced',
        'price_unit',
        'price_subtotal',
        'price_tax',
        'name',
      ];

      dynamic result;
      String taxField = '';

      // The taxes field is `tax_id` up to Odoo 18 and `tax_ids` from 19. A
      // known generation asks for its own spelling; an unknown one tries both.
      final generation = await OdooSessionManager.serverGeneration();
      for (final spelling in SaleLineFields.candidates(generation)) {
        try {
          result = await OdooSessionManager.safeCallKw({
            'model': 'sale.order.line',
            'method': 'search_read',
            'args': [
              [
                ['order_id', '=', quotationId],
              ],
            ],
            'kwargs': {
              'fields': [...baseFields, spelling.tax],
            },
          });
          taxField = spelling.tax;
          break;
        } catch (_) {
          // This server spells the field the other way; try the next one.
        }
      }

      if (taxField.isEmpty) {
        result = await OdooSessionManager.safeCallKw({
          'model': 'sale.order.line',
          'method': 'search_read',
          'args': [
            [
              ['order_id', '=', quotationId],
            ],
          ],
          'kwargs': {'fields': baseFields},
        });
      }

      if (result is List) {
        _orderLines = List<Map<String, dynamic>>.from(result);

        if (taxField == SaleLineFields.current.tax) {
          for (final line in _orderLines) {
            if (line['tax_ids'] != null) {
              line['tax_id'] = line['tax_ids'];
            }
          }
        }

        if (taxField.isNotEmpty) {
          await _loadTaxesForOrderLines();
        }
      } else {
        _orderLinesError = 'Unexpected response format for order lines';
      }

      _isLoadingOrderLines = false;
      notifyListeners();
    } catch (e) {
      // Kept as the error itself rather than re-worded here: the panel runs it
      // through the same mapping the full-screen state uses, so one dead
      // server reads the same in both places.
      _orderLinesError = e.toString();
      _isLoadingOrderLines = false;
      notifyListeners();
    }
  }

  void filterQuotations(String tab) {
    if (_allQuotations.isEmpty) {
      _filteredQuotations = [];
      notifyListeners();
      return;
    }

    _filteredQuotations = _allQuotations.where((quotation) {
      final state = _safeString(quotation.status).toLowerCase();
      final deliveryStatus = _availableFields.contains('delivery_status')
          ? _safeString(quotation.extraData?['delivery_status']).toLowerCase()
          : '';
      final invoiceStatus = _availableFields.contains('invoice_status')
          ? _safeString(quotation.extraData?['invoice_status']).toLowerCase()
          : '';

      if (tab == "Active") {
        if (!_availableFields.contains('delivery_status') &&
            !_availableFields.contains('invoice_status')) {
          return state == 'draft' || state == 'sent';
        }
        return state == 'draft' ||
            state == 'sent' ||
            deliveryStatus == 'to deliver' ||
            deliveryStatus == 'pending' ||
            deliveryStatus == 'partially' ||
            invoiceStatus == 'to invoice' ||
            invoiceStatus == 'upselling';
      } else if (tab == "Completed") {
        if (!_availableFields.contains('delivery_status') &&
            !_availableFields.contains('invoice_status')) {
          return state == 'sale' || state == 'done';
        }
        return deliveryStatus == 'full' && invoiceStatus == 'invoiced';
      } else {
        return state == 'cancel';
      }
    }).toList();

    notifyListeners();
  }

  String _safeString(dynamic value) {
    if (value is String) return value;
    if (value is bool) return value ? 'true' : 'none';
    return '';
  }

  String formatState(String state) {
    switch (state.toLowerCase()) {
      case 'sale':
        return 'Sale';
      case 'done':
        return 'Done';
      case 'cancel':
        return 'Cancelled';
      case 'draft':
        return 'Draft';
      case 'sent':
        return 'Sent';
      case 'none':
        return 'None';
      default:
        return state.capitalize();
    }
  }

  Color getStatusColor(String state) {
    switch (state.toLowerCase()) {
      case 'sale':
        return Colors.green;
      case 'done':
        return Colors.blue;
      case 'cancel':
        return Colors.red;
      case 'draft':
        return Colors.grey;
      case 'sent':
        return Colors.orange;
      case 'none':
        return Colors.grey;
      default:
        return Colors.orange;
    }
  }

  Color getDeliveryStatusColor(String status) {
    if (!_availableFields.contains('delivery_status')) {
      return Colors.grey;
    }
    switch (status.toLowerCase()) {
      case 'full':
        return Colors.green;
      case 'partially':
        return Colors.orange;
      case 'to deliver':
      case 'pending':
        return Colors.orange;
      case 'nothing':
      case 'none':
        return Colors.grey;
      default:
        return Colors.grey;
    }
  }

  Color getInvoiceStatusColor(String status) {
    if (!_availableFields.contains('invoice_status')) {
      return Colors.grey;
    }
    switch (status.toLowerCase()) {
      case 'invoiced':
        return Colors.green;
      case 'to invoice':
        return Colors.blue;
      case 'upselling':
        return Colors.orange;
      case 'no':
      case 'none':
        return Colors.grey;
      default:
        return Colors.grey;
    }
  }

  String formatStatus(String status) {
    if (!_availableFields.contains('delivery_status') &&
        !_availableFields.contains('invoice_status')) {
      return 'N/A';
    }
    switch (status.toLowerCase()) {
      case 'full':
        return 'Delivered';
      case 'partially':
        return 'Partially Delivered';
      case 'to deliver':
      case 'pending':
        return 'Pending';
      case 'nothing':
      case 'none':
        return 'Nothing to Deliver';
      case 'invoiced':
        return 'Invoiced';
      case 'to invoice':
        return 'To Invoice';
      case 'upselling':
        return 'Upselling';
      case 'no':
        return 'Nothing to Invoice';
      default:
        return status.capitalize();
    }
  }

  String formatAmount(double amount, {List<dynamic>? currencyId}) {
    String symbol = '';
    if (currencyId != null && currencyId.length > 1) {
      symbol = currencyId[1]?.toString() ?? '';
    }

    final format = NumberFormat.currency(
      locale: 'en_US',
      symbol: symbol,
      customPattern: '#,##0.00 \u00A4',
      decimalDigits: 2,
    );
    return format.format(amount);
  }

  static const Map<String, String> _currencyToLocale = {
    'USD': 'en_US',
    'EUR': 'de_DE',
    'GBP': 'en_GB',
    'INR': 'en_IN',
    'JPY': 'ja_JP',
    'CNY': 'zh_CN',
    'AUD': 'en_AU',
    'CAD': 'en_CA',
    'CHF': 'de_CH',
    'SGD': 'en_SG',
    'AED': 'ar_AE',
    'SAR': 'ar_SA',
    'QAR': 'ar_QA',
    'KWD': 'ar_KW',
    'BHD': 'ar_BH',
    'OMR': 'ar_OM',
  };

  Future<void> convertQuotationToOrder(int quotationId) async {
    try {
      final readRes = await OdooSessionManager.safeCallKw({
        'model': 'sale.order',
        'method': 'read',
        'args': [
          [quotationId],
        ],
        'kwargs': {
          'fields': ['state'],
        },
      });

      final currentState = (readRes is List && readRes.isNotEmpty)
          ? (readRes.first['state']?.toString() ?? '')
          : '';

      if (currentState == 'sale' || currentState == 'done') {
        await _updateQuotationStatus(quotationId, currentState);
        _bus.quotationChanged(quotationId, origin: this);

        return;
      }

      if (currentState == 'cancel') {
        throw Exception('Cannot confirm a cancelled quotation.');
      }

      if (currentState == 'draft' || currentState == 'sent') {
        await OdooSessionManager.safeCallKw({
          'model': 'sale.order',
          'method': 'action_confirm',
          'args': [
            [quotationId],
          ],
          'kwargs': {},
        });

        final verify = await OdooSessionManager.safeCallKw({
          'model': 'sale.order',
          'method': 'read',
          'args': [
            [quotationId],
          ],
          'kwargs': {
            'fields': ['state'],
          },
        });

        final newState = (verify is List && verify.isNotEmpty)
            ? (verify.first['state']?.toString() ?? '')
            : '';
        await _updateQuotationStatus(
          quotationId,
          newState.isEmpty ? 'sale' : newState,
        );
        _bus.quotationChanged(quotationId, origin: this);

        return;
      }

      throw Exception(
        'Order is in state "$currentState" and cannot be confirmed.',
      );
    } catch (e) {
      final msg = e.toString();
      if (msg.contains(
        'Some orders are not in a state requiring confirmation',
      )) {
        try {
          final verify = await OdooSessionManager.safeCallKw({
            'model': 'sale.order',
            'method': 'read',
            'args': [
              [quotationId],
            ],
            'kwargs': {
              'fields': ['state'],
            },
          });
          final state = (verify is List && verify.isNotEmpty)
              ? (verify.first['state']?.toString() ?? '')
              : '';
          if (state == 'sale' || state == 'done') {
            await _updateQuotationStatus(quotationId, state);
            _bus.quotationChanged(quotationId, origin: this);

            return;
          }
        } catch (_) {}
      }
      throw Exception('Failed to convert quotation to order: $e');
    }
  }

  Future<void> _updateQuotationStatus(int quotationId, String newState) async {
    // The action itself has succeeded by the time this runs. Failing to read
    // the row again must not turn that into "failed": the announcement that
    // follows makes every screen read it again.
    try {
      await refreshQuotation(quotationId);
    } catch (_) {}
    // The row is right; the list under its filter, its count and its groups
    // are read again in the background.
    unawaited(quietReload());
  }

  /// Reads quotation [id] again and puts the fresh row wherever the list holds
  /// it — the loaded page, the filtered view and the cache — then tells the
  /// screens. Called after an action here, and when a change made elsewhere is
  /// announced on the bus.
  Future<void> refreshQuotation(int id) async {
    final rows =
        await FieldValidationService.executeWithFieldValidation<
          List<Map<String, dynamic>>
        >(
          model: 'sale.order',
          initialFields: _listFields(),
          apiCall: (fields) async {
            final res = await OdooSessionManager.safeCallKw({
              'model': 'sale.order',
              'method': 'read',
              'args': [
                [id],
              ],
              'kwargs': {'fields': fields},
            });
            return res is List
                ? res.whereType<Map>().map(Map<String, dynamic>.from).toList()
                : <Map<String, dynamic>>[];
          },
        );

    if (rows.isEmpty) {
      _removeLocally(id);
      return;
    }

    final fresh = Quote.fromJson(rows.first);
    var found = false;
    for (final list in [
      _allQuotations,
      _filteredQuotations,
      _cachedQuotations,
      ..._loadedGroups.values,
    ]) {
      final index = list.indexWhere((q) => q.id == id);
      if (index != -1) {
        list[index] = fresh;
        found = true;
      }
    }
    // Not on the page the user has loaded: nothing to replace, and a quotation
    // that is only now being found is a creation, which reloads the list.
    if (found) notifyListeners();
  }

  void _removeLocally(int id) {
    final before = _allQuotations.length;
    _allQuotations.removeWhere((q) => q.id == id);
    _filteredQuotations.removeWhere((q) => q.id == id);
    _cachedQuotations.removeWhere((q) => q.id == id);
    for (final rows in _loadedGroups.values) {
      rows.removeWhere((q) => q.id == id);
    }
    if (_allQuotations.length != before) {
      _totalQuotations = (_totalQuotations - 1).clamp(0, 1 << 31);
      notifyListeners();
    }
  }

  // ---- Changes made elsewhere ------------------------------------------------

  bool _quietReloadRunning = false;
  bool _quietReloadPending = false;

  void _listenToChanges() {
    _busSub = _bus.listen(
      where: (c) =>
          c.origin != this &&
          (c.isQuotation ||
              c.isInvoice ||
              c.entity == DataEntity.payment ||
              c.entity == DataEntity.customer),
      onChange: (burst) => unawaited(_onDataChanged(burst)),
    );
  }

  /// Brings the list up to date with changes announced by other screens: a
  /// quotation edited, confirmed, cancelled or deleted there, an invoice or a
  /// payment that moved its invoice status, a customer renamed, a new
  /// quotation. Whatever the change, the list reads what it shows again from
  /// the server, so a row that no longer matches the active filter leaves, the
  /// count is right and the grouped view follows.
  Future<void> _onDataChanged(List<DataChange> burst) async {
    if (!_hasInitiallyLoaded) return;
    try {
      for (final c in burst) {
        if (c.isQuotation && c.kind == DataChangeKind.deleted && c.id != null) {
          _removeLocally(c.id!);
        }
      }
      await quietReload();
    } catch (_) {
      // A refresh that fails leaves the list as it was; the next one retries.
    }
  }

  /// Which load the list is on. A reload that began before a newer load
  /// started (another filter, a search, a page) read the old list and must not
  /// replace the new one.
  int _loadEpoch = 0;

  /// Runs the reload that was asked for while a load was in flight.
  void _runPendingQuietReload() {
    if (!_quietReloadPending || _quietReloadRunning) return;
    if (_isLoading || _isLoadingMore) return;
    _quietReloadPending = false;
    unawaited(quietReload());
  }

  /// Reads the list again from the server without clearing it first: the rows
  /// on screen stay until the new ones arrive, with no shimmer and no scroll
  /// jump. It reads every row that is loaded — the first page and the ones
  /// scrolled to — under the filters, search and grouping that are active, so
  /// the rows, their order, the total and the groups are what the database
  /// holds now.
  Future<void> quietReload() async {
    if (!_hasInitiallyLoaded) return;
    if (_isLoading || _isLoadingMore || _quietReloadRunning) {
      // A load is in flight and may have read before the change, or a reload
      // is: one more runs when it ends.
      _quietReloadPending = true;
      return;
    }
    _quietReloadRunning = true;
    try {
      _cachedQuotations.clear();
      _cachedTotalCount = 0;
      _lastFetchTime = null;

      final epoch = _loadEpoch;
      final window = await _readQuotes(
        offset: 0,
        limit: (_currentPage + 1) * _pageSize,
      );
      if (epoch != _loadEpoch) {
        _quietReloadPending = true;
        return;
      }

      _totalQuotations = window.total;
      _allQuotations = window.rows;
      _filteredQuotations = List.from(window.rows);
      _hasMoreData = window.rows.length < window.total;
      notifyListeners();

      await _refreshGroups();
    } catch (_) {
      // The list keeps what it has; the next change or a pull-down reads again.
    } finally {
      _quietReloadRunning = false;
      _runPendingQuietReload();
    }
  }

  Future<void> deleteQuotation(int orderId) async {
    try {
      await _quotationService.deleteQuotationInstance(orderId);

      _allQuotations.removeWhere((q) => q.id == orderId);
      _filteredQuotations.removeWhere((q) => q.id == orderId);
      _cachedQuotations.removeWhere((q) => q.id == orderId);
      _totalQuotations = (_totalQuotations - 1).clamp(0, 1 << 31);

      notifyListeners();
      _bus.quotationChanged(
        orderId,
        kind: DataChangeKind.deleted,
        origin: this,
      );
      // The page the row left is filled up again and the counts follow.
      unawaited(quietReload());
    } catch (e) {
      rethrow;
    }
  }

  Future<void> cancelQuotation(int quotationId) async {
    try {
      final readResult = await OdooSessionManager.safeCallKw({
        'model': 'sale.order',
        'method': 'read',
        'args': [
          [quotationId],
        ],
        'kwargs': {
          'fields': ['state', 'name'],
        },
      });

      if (readResult is! List || readResult.isEmpty) {
        throw Exception('Quotation not found');
      }

      final quotation = readResult.first;
      final currentState = quotation['state']?.toString() ?? '';
      final quotationName = quotation['name']?.toString() ?? '#$quotationId';

      if (currentState == 'cancel') {
        throw Exception('Quotation $quotationName is already cancelled');
      }

      if (currentState == 'sale' || currentState == 'done') {
        throw Exception(
          'Cannot cancel $quotationName. This is already a confirmed sale order and cannot be cancelled.',
        );
      }

      if (currentState != 'draft' && currentState != 'sent') {
        throw Exception(
          'Cannot cancel quotation $quotationName. Only draft and sent quotations can be cancelled (current state: $currentState).',
        );
      }

      final canWrite = await PermissionService.instance.canWrite('sale.order');
      if (!canWrite) {
        throw Exception(
          'You do not have permission to cancel quotations (sale.order write).',
        );
      }

      await OdooSessionManager.safeCallKw({
        'model': 'sale.order',
        'method': 'action_cancel',
        'args': [
          [quotationId],
        ],
        'kwargs': {},
      });

      await _updateQuotationStatus(quotationId, 'cancel');
      _bus.quotationChanged(quotationId, origin: this);
    } catch (e) {
      rethrow;
    }
  }

  Future<void> clearCache() async {
    _cachedQuotations.clear();
    _cachedTotalCount = 0;
    _lastFetchTime = null;
    _allQuotations.clear();
    _filteredQuotations.clear();
    _currentPage = 0;
    _hasMoreData = true;
    _errorMessage = null;
    _accessErrorMessage = null;
    _activeFilters = {};
    _customerFilterId = null;
    _startDate = null;
    _endDate = null;
    notifyListeners();
  }

  Future<void> updateQuotationStatus(int quotationId, String newState) async {
    await _updateQuotationStatus(quotationId, newState);
  }

  Future<void> updateQuotationNotes(int quotationId, String notes) async {
    try {
      await OdooSessionManager.safeCallKw({
        'model': 'sale.order',
        'method': 'write',
        'args': [
          [quotationId],
          {'note': notes},
        ],
        'kwargs': {},
      });

      final index = _allQuotations.indexWhere((q) => q.id == quotationId);
      if (index != -1) {
        _allQuotations[index] = _allQuotations[index].copyWith(notes: notes);
        notifyListeners();
      }
      _bus.quotationChanged(quotationId, origin: this);
    } catch (e) {
      throw Exception('Failed to update notes: $e');
    }
  }

  void clearServerUnreachableState() {
    _isServerUnreachable = false;
    notifyListeners();
  }

  Future<void> clearData() async {
    _allQuotations = [];
    _filteredQuotations = [];
    _orderLines = [];
    _cachedQuotations = [];
    _lastFetchTime = null;
    _isLoading = false;
    _errorMessage = null;
    _accessErrorMessage = null;
    _isServerUnreachable = false;
    _availableFields = [];
    _isFieldsFetched = false;
    _activeFilters.clear();
    _customerFilterId = null;
    _invoiceNameFilter = null;
    _startDate = null;
    _endDate = null;
    _currentPage = 0;
    _totalQuotations = 0;
    _cachedQuotations = [];
    _hasInitiallyLoaded = false;

    if (_connectivityListener != null) {
      _connectivityService.removeListener(_connectivityListener!);
      _connectivityListener = null;
    }
    _retryTimer?.cancel();
    _debounce?.cancel();

    notifyListeners();
  }
}

/// Adds [capitalize] to text.
extension StringExtension on String {
  String capitalize() {
    return isNotEmpty ? '${this[0].toUpperCase()}${substring(1)}' : this;
  }
}
