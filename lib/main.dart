import 'dart:async';

import 'package:flutter/material.dart';

import 'screens/browser_screen.dart';
import 'screens/media_player.dart';
import 'screens/saved_pages_screen.dart';
import 'screens/lock_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/log_screen.dart';
import 'services/active_work.dart';
import 'services/background_subtitles.dart';
import 'services/model_store.dart';
import 'services/subtitle_resume.dart';
import 'services/subtitle_store.dart';
import 'widgets/background_subtitles_bar.dart';
import 'services/app_log.dart';
import 'services/ai_model_catalog.dart';
import 'services/app_settings.dart';
import 'services/startup_metrics.dart';
import 'services/open_page.dart';
import 'services/page_translation.dart';
import 'services/carry_on.dart';
import 'services/pc_link.dart';
import 'services/crash_trail.dart';
import 'services/key_store.dart' show askKeyOnOpen;
import 'services/subtitle_session.dart';
import 'services/transfer/media_relay.dart';
import 'services/transfer/pc_wifi.dart';

Future<void> main() async {
  StartupMetrics.instance
    ..reset()
    ..start();
  WidgetsFlutterBinding.ensureInitialized();
  await AppLog.init();
  try {
    await PageTranslations.clearLegacy();
  } catch (e) {
    AppLog.e('dịch trang', 'Chưa dọn được bản dịch trang cũ: $e');
  }
  final crash = await CrashTrail.init();
  if (crash != null) {
    AppLog.e(
      'văng',
      'Lần trước app tắt giữa chừng khi đang: ${crash.steps.join(' / ')}',
    );
  }
  BackgroundSubtitles.instance.initialize(
    onCancel: () async {
      for (final work in List.of(ActiveWork.all.value)) {
        await ActiveWork.stop(work.session);
      }
    },
    onExpire: ActiveWork.pauseForBackgroundExpiration,
    onOpen: () => openSubtitleLibrary.value++,
  );
  setupTransfers();
  AiModelCatalog.instance.start();
  runApp(VideoSubApp(crash: crash));
  WidgetsBinding.instance.addPostFrameCallback(
    (_) => StartupMetrics.instance.markFirstFrame(),
  );
}

class VideoSubApp extends StatefulWidget {
  const VideoSubApp({super.key, this.crash});

  /// What the previous run was doing when it was killed, if anything.
  final CrashReport? crash;

  @override
  State<VideoSubApp> createState() => _VideoSubAppState();
}

class _VideoSubAppState extends State<VideoSubApp> with WidgetsBindingObserver {
  /// null while the keychain is being read.
  bool? _hasKey;
  bool _locked = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Old temporary audio goes first; then films left unfinished when the
    // app was last closed carry on (settings are needed to translate).
    final cleaning = SubtitleSession.cleanLeftovers();
    appSettings
        .load()
        .then((_) {
          BackgroundSubtitles.instance.setNativeAllowed(
            appSettings.nativeProgress,
          );
          return cleaning;
        })
        .then((_) => Future<void>.delayed(const Duration(seconds: 2)))
        .then((_) => carryOnUnfinished(autoStart: appSettings.autoCarryOn))
        .catchError((Object e) {
          AppLog.e('phụ đề', 'Chưa làm tiếp được phim dở: $e');
        });
    // Films sent to the computer come home by themselves.
    PcLink.instance.load().then((_) {
      PcLink.instance.watch();
      unawaited(PcLink.instance.refresh());
    });
    Future.wait([keyStore.hasKey(KeySlot.app), keyStore.asksOnOpen()]).then((
      r,
    ) {
      if (!mounted) return;
      askKeyOnOpen.value = r[1];
      setState(() {
        _hasKey = r[0];
        // With asking turned off a set key lets the app straight in.
        if (r[0] && !r[1]) _locked = false;
      });
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      ActiveWork.leaveBackground();
      BackgroundSubtitles.instance.refreshNative(fromResume: true);
      unawaited(MediaRelay.instance.checkAfterResume());
      if (appSettings.autoCarryOn) {
        final pausedIds = ActiveWork.takePausedForResumeIds();
        if (pausedIds.isNotEmpty) {
          unawaited(() async {
            for (final id in pausedIds) {
              if (ActiveWork.find(id) != null) continue;
              final saved = await SubtitleStore.load(id);
              if (saved == null) continue;
              await SubtitleResume.instance.resume(
                saved,
                ensureRecognition: ModelStore.isReady,
                fromRestore: true,
              );
            }
          }());
        }
      }
    }
    if (state == AppLifecycleState.paused) {
      ActiveWork.enterBackground();
      // Leaving the app locks it again, unless asking is turned off.
      if (_hasKey == true && askKeyOnOpen.value && !_locked) {
        setState(() => _locked = true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasKey = _hasKey;
    return MaterialApp(
      title: 'Video Sub',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF3D7DFF),
        brightness: Brightness.dark,
        useMaterial3: true,
      ),
      // The lock sits above the navigator so open screens survive a re-lock.
      builder: (context, child) => Stack(
        children: [
          ?child,
          if (hasKey == null)
            const ColoredBox(
              color: Colors.black,
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_locked)
            LockScreen(
              key: ValueKey(hasKey),
              setup: !hasKey,
              onUnlocked: () => setState(() {
                _hasKey = true;
                _locked = false;
              }),
            ),
        ],
      ),
      home: HomeScreen(crash: widget.crash),
    );
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, this.crash});

  final CrashReport? crash;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _tab = 0;
  final _builtTabs = <bool>[true, false, false];
  Timer? _warmSaved;

  /// A page asked for elsewhere opens in the browser tab.
  void _toBrowser() {
    if ((openPageRequest.value != null || openPagesRequest.value != null) &&
        mounted) {
      setState(() => _tab = 0);
    }
  }

  @override
  void dispose() {
    _warmSaved?.cancel();
    openPageRequest.removeListener(_toBrowser);
    openPagesRequest.removeListener(_toBrowser);
    openSubtitleLibrary.removeListener(_toSubtitles);
    super.dispose();
  }

  void _toSubtitles() {
    if (mounted) {
      setState(() {
        _savedVisit++;
        _builtTabs[1] = true;
        _tab = 1;
      });
    }
  }

  /// Bumped on every visit so the subtitle list reloads.
  int _savedVisit = 0;

  @override
  void initState() {
    super.initState();
    openPageRequest.addListener(_toBrowser);
    openPagesRequest.addListener(_toBrowser);
    openSubtitleLibrary.addListener(_toSubtitles);
    if (openSubtitleLibrary.value > 0) {
      _tab = 1;
      _builtTabs[1] = true;
    }
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => StartupMetrics.instance.markInteractive(),
    );
    _warmSaved = Timer(const Duration(milliseconds: 350), () {
      if (mounted && !_builtTabs[1]) {
        setState(() => _builtTabs[1] = true);
      }
    });
    mediaPageOpener = (page, {resume = false}) {
      if (mounted) openMediaPage(context, page, resume: resume);
    };
    final crash = widget.crash;
    if (crash != null || AppLog.previousNativeCrash != null) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _showCrash(crash ?? const CrashReport([])),
      );
    }
  }

  Future<void> _showCrash(CrashReport crash) async {
    // Lists, oldest first, the steps that never finished.
    final steps = crash.steps.isEmpty
        ? '• (không rõ)'
        : crash.steps.map((s) => '• $s').join('\n');
    final hint = crash.inTranslator
        ? '\n\nCó vẻ do bộ dịch. Tắt dịch để xem phụ đề tiếng gốc '
              'trong lúc chờ sửa?'
        : '';
    final turnOff = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Lần trước app bị văng'),
        content: Text(
          'Lúc đó app đang:\n$steps\n\n'
          'Nếu là bạn tự tắt app thì bỏ qua. Nếu không, bấm "Xem nhật ký" '
          'rồi "Sao chép để gửi" và gửi cho người làm app.$hint',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Đóng'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(context, false);
              Navigator.push(
                this.context,
                MaterialPageRoute(builder: (_) => const LogScreen()),
              );
            },
            child: const Text('Xem nhật ký'),
          ),
          if (crash.inTranslator && appSettings.translate)
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Tắt dịch'),
            ),
        ],
      ),
    );
    if (turnOff == true) appSettings.setTranslate(false);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _tab,
        children: [
          const BrowserScreen(),
          // Watching on the web works well now; saved pages are what is
          // reached for. The video library sits in Settings.
          if (_builtTabs[1] || _tab == 1)
            SavedPagesScreen(visit: _savedVisit, active: _tab == 1)
          else
            const SizedBox.shrink(),
          if (_builtTabs[2] || _tab == 2)
            const SettingsScreen()
          else
            const SizedBox.shrink(),
        ],
      ),
      // Watching sideways in the browser: no tab bar over the film.
      bottomNavigationBar:
          _tab == 0 &&
              MediaQuery.orientationOf(context) == Orientation.landscape
          ? null
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListenableBuilder(
                  listenable: appSettings,
                  builder: (context, _) => appSettings.bottomNotifications
                      ? BackgroundSubtitlesBar(onOpen: _toSubtitles)
                      : const SizedBox.shrink(),
                ),
                NavigationBar(
                  height: 60,
                  selectedIndex: _tab,
                  onDestinationSelected: (i) => setState(() {
                    if (i == 1 && _tab != 1) _savedVisit++;
                    _builtTabs[i] = true;
                    _tab = i;
                  }),
                  destinations: [
                    NavigationDestination(
                      icon: Icon(Icons.public),
                      label: 'Xem web',
                    ),
                    NavigationDestination(
                      // How many films are having subtitles made right now.
                      icon: ValueListenableBuilder(
                        valueListenable: ActiveWork.all,
                        builder: (context, works, _) {
                          return ValueListenableBuilder(
                            valueListenable: ActiveWork.stopped,
                            builder: (context, stopped, _) {
                              final ids = {
                                for (final w in works)
                                  if (!w.hidden) w.id,
                                for (final w in stopped) w.id,
                              };
                              return Badge(
                                isLabelVisible: ids.isNotEmpty,
                                label: Text('${ids.length}'),
                                child: const Icon(Icons.bookmarks_outlined),
                              );
                            },
                          );
                        },
                      ),
                      label: 'Trang lưu',
                    ),
                    NavigationDestination(
                      icon: Icon(Icons.settings_outlined),
                      label: 'Cài đặt',
                    ),
                  ],
                ),
              ],
            ),
    );
  }
}
