import 'services/market_service.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:provider/provider.dart';

import 'data/content.dart';
import 'i18n/i18n.dart';
import 'logic/coach.dart' show CoachLines, voiceKey;
import 'logic/lesson_media.dart' show voicePath;
import 'logic/logic.dart' show bundlesVoice, resolveLanguage, supportedLanguages, upiKeepsSavedAccess, upiOfferDefault;
import 'router.dart';
import 'services/analytics_service.dart';
import 'services/meta_events.dart';
import 'services/audio_service.dart';
import 'services/notification_service.dart';
import 'services/purchase_service.dart';
import 'services/content_updates.dart';
import 'services/media_store.dart';
import 'state/app_state.dart';
import 'theme/text.dart';
import 'theme/tokens.dart';

Future<void> main() async {
  final startup = Stopwatch()..start();
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  await initializeDateFormatting();
  await Content.load();
  await MediaStore.init();
  await PurchaseService.init();
  await Market.init();
  final app = await AppState.load();
  // Retire old test unlocks: UPI access requires server verification even if the funnel is OFF.
  if (app.premium.plan == 'upiMonthly') {
    final status = await Market.paymentStatus();
    if (!upiKeepsSavedAccess(status?.access)) app.cancelPremium();
  }
  if (Market.india && app.onboarded && !app.premium.active) {
    // Fresh hard-paywall switch before the first screen; the saved answer covers a slow network.
    await Market.offer().timeout(const Duration(seconds: 2), onTimeout: () => upiOfferDefault);
  }
  if (Market.india) {
    Market.hasAccess().then((ok) {
      if (ok && !app.premium.active) app.setPremium('upiMonthly');
    });
  }
  final lang = resolveLanguage(app.language, deviceLanguageTags());
  if (lang != 'en') await Content.load(lang);
  await AnalyticsService.init(enabled: app.privacy.analytics);
  // Meta install/open must fire on the very first session, even if the person quits during
  // onboarding (iOS waits for the tracking answer — see _EnsoAppState.initState).
  await MetaEvents.configure(enabled: app.privacy.analytics);
  unawaited(PurchaseService.linkAttribution(enabled: app.privacy.analytics));
  AnalyticsService.register({
    'app_language': lang,
    'premium': app.premium.active,
    'premium_plan': app.premium.plan ?? 'none',
    'onboarded': app.onboarded,
    'sessions_done': app.history.length,
  });
  Haptics.enabled = app.audio.haptics;
  unawaited(
    PurchaseService.syncEntitlement(
      // UPI Plus is owned by our server, not the store: RevenueCat must never revoke it.
      isActive: () => app.premium.active && app.premium.plan != 'upiMonthly',
      grant: app.setPremium,
      revoke: app.cancelPremium,
    ),
  );
  runApp(
    ChangeNotifierProvider.value(
      value: app,
      child: EnsoApp(app: app),
    ),
  );
  WidgetsBinding.instance.addPostFrameCallback((_) {
    AnalyticsService.event('app_opened', {
      'startup_ms': startup.elapsedMilliseconds,
      'onboarded': app.onboarded,
    });
  });
  _bootstrapReminders(app);
  _prefetchAppVoice();
  // A newer lesson update (if any) downloads quietly and is used from the next launch.
  unawaited(ContentUpdates.check(Content.i.lang));
}

/// Languages without bundled voice fetch their onboarding + breath-cue clips straight away
/// (the language screen and Welcome are silent, so they are ready before the coach speaks).
void _prefetchAppVoice() {
  final c = Content.i;
  if (bundlesVoice(c.lang)) return;
  unawaited(MediaStore.prefetch({
    for (final l in CoachLines.appVoice(c.onboarding, c.onboardingChapters))
      if (c.voice.contains(voiceKey(l))) voicePath(voiceKey(l)),
  }));
}

Future<void> _bootstrapReminders(AppState app) async {
  await NotificationService.init();
  if (app.onboarded && app.reminders.enabled) {
    await NotificationService.schedule(
      app.reminders,
      name: app.profile.name,
      minutes: app.profile.dailyMinutes,
    );
  }
}

class EnsoApp extends StatefulWidget {
  const EnsoApp({super.key, required this.app});
  final AppState app;
  @override
  State<EnsoApp> createState() => _EnsoAppState();
}

class _EnsoAppState extends State<EnsoApp> with WidgetsBindingObserver {
  late final GoRouter _router = buildRouter(widget.app);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.app.addListener(_syncHaptics);
    widget.app.addListener(_syncLanguage);
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_askTracking()));
  }

  /// iOS: ask App Tracking Transparency once, then apply the answer to Meta + RevenueCat.
  Future<void> _askTracking() async {
    final on = widget.app.privacy.analytics;
    if (!on) return;
    await MetaEvents.askTrackingPermission(enabled: on);
    await PurchaseService.linkAttribution(enabled: on);
  }

  void _syncHaptics() => Haptics.enabled = widget.app.audio.haptics;

  bool _switchingLanguage = false;

  /// Loads the content of a newly chosen (or newly preferred device) language and rebuilds every
  /// screen in place, so the person stays where they are.
  Future<void> _syncLanguage() async {
    final want = resolveLanguage(widget.app.language, deviceLanguageTags());
    if (want == Content.i.lang || _switchingLanguage) return;
    _switchingLanguage = true;
    try {
      await Content.load(want);
    } finally {
      _switchingLanguage = false;
    }
    _prefetchAppVoice();
    if (!mounted) return;
    setState(() {});
    void mark(Element e) {
      e.markNeedsBuild();
      e.visitChildren(mark);
    }

    (context as Element).visitChildren(mark);
    final app = widget.app;
    if (app.onboarded && app.reminders.enabled) {
      unawaited(
        NotificationService.schedule(
          app.reminders,
          name: app.profile.name,
          minutes: app.profile.dailyMinutes,
        ),
      );
    }
    // a newer choice may have arrived while this one loaded
    unawaited(_syncLanguage());
  }

  @override
  void didChangeLocales(List<Locale>? locales) => unawaited(_syncLanguage());

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      widget.app.flush();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.app.removeListener(_syncHaptics);
    widget.app.removeListener(_syncLanguage);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp.router(
      title: tr('frame.appTitle'),
      debugShowCheckedModeBanner: false,
      routerConfig: _router,
      locale: Content.i.lang == 'pt'
          ? const Locale('pt', 'BR')
          : Locale(Content.i.lang),
      supportedLocales: [
        for (final l in supportedLanguages)
          l == 'pt' ? const Locale('pt', 'BR') : Locale(l),
      ],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: ThemeData(
        useMaterial3: true,
        fontFamily: T.family,
        scaffoldBackgroundColor: C.cream,
        colorScheme: ColorScheme.fromSeed(
          seedColor: C.jade,
          primary: C.jade,
          surface: C.cream,
        ),
        splashFactory: NoSplash.splashFactory,
        highlightColor: Colors.transparent,
        textSelectionTheme: const TextSelectionThemeData(
          cursorColor: C.jade,
          selectionColor: C.jadeSoft,
          selectionHandleColor: C.jade,
        ),
        sliderTheme: SliderThemeData(
          activeTrackColor: C.jade,
          inactiveTrackColor: C.sand,
          thumbColor: C.ivory,
          overlayColor: C.jade.withValues(alpha: 0.12),
          trackHeight: 6,
        ),
      ),
      // System font size is honoured up to 130% so large-text users get bigger type
      // without fixed-size cards and buttons breaking apart.
      builder: (context, child) {
        final mq = MediaQuery.of(context);
        return MediaQuery(
          data: mq.copyWith(
            textScaler: mq.textScaler.clamp(maxScaleFactor: 1.3),
          ),
          child: _Splash(child: child ?? const SizedBox.shrink()),
        );
      },
    );
  }
}

/// In-app splash (web `Splash`): logo spins in, then fades away.
class _Splash extends StatefulWidget {
  const _Splash({required this.child});
  final Widget child;
  @override
  State<_Splash> createState() => _SplashState();
}

class _SplashState extends State<_Splash> with TickerProviderStateMixin {
  late final AnimationController _in = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..forward();
  late final AnimationController _out = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 600),
  );
  bool _gone = false;

  @override
  void initState() {
    super.initState();
    Future.delayed(const Duration(milliseconds: 1100), () async {
      if (!mounted) return;
      await _out.forward();
      if (mounted) setState(() => _gone = true);
    });
  }

  @override
  void dispose() {
    _in.dispose();
    _out.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      textDirection: TextDirection.ltr,
      children: [
        widget.child,
        if (!_gone)
          AnimatedBuilder(
            animation: Listenable.merge([_in, _out]),
            builder: (_, _) {
              final a = kEase.transform(_in.value);
              final o = kEase.transform(_out.value);
              return IgnorePointer(
                ignoring: _out.value > 0.5,
                child: Opacity(
                  opacity: 1 - o,
                  child: Transform.scale(
                    scale: 1 + 0.04 * o,
                    child: Container(
                      color: C.cream,
                      alignment: Alignment.center,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Opacity(
                            opacity: a,
                            child: Transform.rotate(
                              angle: -0.7 * (1 - a),
                              child: Transform.scale(
                                scale: 0.7 + 0.3 * a,
                                child: Image.asset(
                                  'assets/images/logo-asanova-mark.png',
                                  width: 96,
                                  height: 96,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 20),
                          Opacity(
                            opacity: ((_in.value - 0.28) / 0.6).clamp(0.0, 1.0),
                            child: Text(
                              tr('frame.appTitle'),
                              style: T.displayMd.copyWith(
                                letterSpacing: -0.5,
                                decoration: TextDecoration.none,
                              ),
                            ),
                          ),
                          const SizedBox(height: 4),
                          Opacity(
                            opacity: ((_in.value - 0.5) / 0.5).clamp(0.0, 1.0),
                            child: Text(
                              tr('frame.tagline'),
                              style: T.serifAccent.copyWith(
                                fontSize: 18.4,
                                color: C.muted,
                                decoration: TextDecoration.none,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
      ],
    );
  }
}
