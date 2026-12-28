import 'package:flutter/material.dart';

import '../../../app/theme.dart';
import '../../../l10n/gen/app_localizations.dart';
import '../../../ui/form_factor.dart';
import '../../settings/language_settings_section.dart';
import '../../settings/player_settings_section.dart';
import '../../settings/settings_kit.dart';
import '../../settings/settings_screen.dart';
import 'offline_back_online.dart';
import 'offline_settings_section.dart';

/// Le impostazioni che valgono anche senza server: riproduzione, dimensione
/// dei sottotitoli e scaricati. Niente qui chiede qualcosa al server.
class OfflineSettingsScreen extends StatelessWidget {
  const OfflineSettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final side = FormFactor.of(context).compact ? 16.0 : 32.0;
    Widget title(String text) =>
        SettingsSectionTitle(title: text, scope: SettingsScope.device);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const BackOnlineLine(),
        Expanded(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(side, 24, side, 32),
            child: Align(
              alignment: Alignment.topLeft,
              child: ConstrainedBox(
                constraints:
                    const BoxConstraints(maxWidth: settingsContentMaxWidth),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(l.menuSettings.toUpperCase(),
                          style: WfText.display(40)),
                    ),
                    title(l.settingsSectionPlayback),
                    const PlayerSettingsSection(),
                    title(l.playerSubtitles),
                    const LanguageSettingsSection(fromServer: false),
                    title(l.navDownloaded),
                    const OfflineSettingsSection(),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
