import 'package:flutter/widgets.dart';

import 'generated/app_localizations.dart';

extension AppL10nContext on BuildContext {
  AppLocalizations get l10n => AppLocalizations.of(this)!;
}
