import 'package:flutter/material.dart';
import 'package:upgrader/upgrader.dart';

import 'package:mobo_sales/utils/app_theme.dart';

/// One Upgrader for the whole app, so the store check runs once per launch.
/// No store link is set: it finds the listing from the package ID / bundle ID.
///
/// "Maybe Later" hides the dialog for 3 days. To force an update, add
/// `[Minimum supported app version: x.y.z]` to the store description.
/// Only a version-name bump triggers it; a build-number-only bump (+N) does not.
final Upgrader appUpgrader = Upgrader(
  durationUntilAlertAgain: const Duration(days: 3),
);

/// Wraps the dashboard and shows "Update Required" when the Play Store or App
/// Store has a newer version than the one installed.
class AppUpdateAlert extends UpgradeAlert {
  AppUpdateAlert({super.key, Upgrader? upgrader, super.child})
    : super(
        upgrader: upgrader ?? appUpgrader,
        showIgnore: false,
        barrierDismissible: false,
      );

  @override
  UpgradeAlertState createState() => _AppUpdateAlertState();
}

class _AppUpdateAlertState extends UpgradeAlertState {
  static const _gif = 'assets/update.gif';

  // The back button can't close a forced update.
  @override
  bool onCanPop() => !widget.upgrader.blocked();

  @override
  Widget alertDialog(
    Key? key,
    String title,
    String message,
    String? releaseNotes,
    BuildContext context,
    bool cupertino,
    UpgraderMessages messages,
  ) {
    // True when the installed version is below the store's minimum version.
    final forced = widget.upgrader.blocked();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    return Dialog(
      key: key,
      backgroundColor: isDark ? scheme.surfaceContainerHigh : Colors.white,
      surfaceTintColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 40),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 40, 24, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(24),
              child: Image.asset(_gif, width: 136, height: 136),
            ),
            const SizedBox(height: 28),
            Text(
              'Update Required',
              textAlign: TextAlign.center,
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: 14),
            Text(
              'A new version of Mobo is available with improved '
              'performance, bug fixes and new features.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                height: 1.55,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 32),
            SizedBox(
              width: double.infinity,
              height: 52,
              child: ElevatedButton(
                // Opens the store listing. A forced update keeps the dialog up.
                onPressed: () => onUserUpdated(context, !forced),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppTheme.primaryColor,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                child: const Text(
                  'Update Now',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
              ),
            ),
            if (!forced) ...[
              const SizedBox(height: 8),
              TextButton(
                // Hides the dialog for 3 days.
                onPressed: () => onUserLater(context, true),
                style: TextButton.styleFrom(
                  foregroundColor: AppTheme.primaryColor,
                ),
                child: const Text(
                  'Maybe Later',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
