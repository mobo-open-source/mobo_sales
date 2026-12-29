import 'package:flutter/material.dart';

import 'package:hugeicons/hugeicons.dart';
import 'package:intl/intl.dart';

import '../shared/widgets/mobo/mobo_field_label.dart';

/// A field that shows a date and opens the date picker when tapped.
class CustomDateSelector extends StatelessWidget {
  final VoidCallback onTap;
  final DateTime selectedDate;
  final String labelText;

  /// Draws a red ` *` after [labelText]. Only for a date the form refuses to
  /// submit without; a date that always has a default is not required.
  final bool isRequired;
  final bool isDark;
  final bool showBorder;
  final String? dateFormat;

  const CustomDateSelector({
    required this.onTap,
    required this.selectedDate,
    required this.labelText,
    this.isRequired = false,
    this.isDark = false,
    this.showBorder = false,
    this.dateFormat,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final format = dateFormat ?? 'MMM dd, yyyy';

    return InkWell(
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MoboFieldLabel(
            labelText,
            isRequired: isRequired,
            style: TextStyle(
              fontWeight: FontWeight.w400,
              color: isDark ? Colors.white70 : Color(0xff7F7F7F),
            ),
          ),
          SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: isDark ? const Color(0xFF2A2A2A) : Color(0xffF8FAFB),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                HugeIcon(
                  icon: HugeIcons.strokeRoundedCalendar01,
                  color: isDark ? Colors.grey[400]! : Colors.grey[600]!,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    DateFormat(format).format(selectedDate),
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: isDark ? Colors.white70 : Color(0xff000000),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
