import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'core/app/app_version.dart';
import 'core/audio/audio_service.dart';
import 'core/logging/app_logger.dart';
import 'core/logging/error_handlers.dart';
import 'core/network/soniox_realtime_translation_service.dart';
import 'core/storage/settings_repository.dart';
import 'core/ui/app_theme.dart';
import 'features/splash/splash_overlay.dart';
import 'features/translation/home_screen.dart';
import 'features/translation/translation_provider.dart';
import 'l10n/app_localizations.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  installErrorHandlers();

  await AppVersion.load();
  AppLogger.appVersion = AppVersion.label;
  AppLogger.info('Auditorium ${AppVersion.label} gestartet', tag: 'App');

  final settingsRepository = SettingsRepository();
  await settingsRepository.init();

  final translationService = SonioxRealtimeTranslationService();
  final audioService = AudioService();

  runApp(
    MyApp(
      settingsRepository: settingsRepository,
      translationService: translationService,
      audioService: audioService,
    ),
  );
}

class MyApp extends StatelessWidget {
  final SettingsRepository settingsRepository;
  final SonioxRealtimeTranslationService translationService;
  final AudioService audioService;

  const MyApp({
    super.key,
    required this.settingsRepository,
    required this.translationService,
    required this.audioService,
  });

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider(
      create: (_) => TranslationProvider(
        settingsRepository: settingsRepository,
        translationService: translationService,
        audioService: audioService,
      ),
      child: MaterialApp(
        title: 'Auditorium',
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        // English first: it is the fallback for device languages the app does not support.
        supportedLocales: [
          const Locale('en'),
          ...AppLocalizations.supportedLocales.where((l) => l.languageCode != 'en'),
        ],
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light(),
        darkTheme: AppTheme.dark(),
        themeMode: ThemeMode.system,
        // The home screen loads under the launch screen (brand gradient + name).
        home: SplashOverlay(child: HomeScreen(settingsRepository: settingsRepository)),
      ),
    );
  }
}
