import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pacer/src/aktivitas/activity_model.dart';
import 'package:pacer/src/demo/pacer_dummy_data.dart';
import 'package:pacer/src/local/local_store.dart';
import 'package:pacer/src/local/memory_local_store.dart';
import 'package:pacer/src/tracking/recorder.dart';
import 'package:pacer/src/ui/app_strings.dart';
import 'package:pacer/src/ui/app_theme.dart';
import 'package:pacer/src/ui/more_screens.dart';
import 'package:pacer/src/ui/wearables_screen.dart';
import 'package:pacer/src/ui/widgets.dart';
import 'package:pacer/src/wearables/ble_heart_rate_provider.dart';
import 'package:pacer/src/wearables/health_connect_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('Wearable & Smartwatch UI Widgets', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      langNotifier.value = Lang.en;
      PacerDummyData.resetDemoTeams();
    });

    testWidgets('ConnectedDevicesScreen renders Demo Watch sync & BLE HR watch cleanly across themes', (tester) async {
      final prevStore = LocalStore.instance;
      final store = MemoryLocalStore();
      await PacerDummyData.seedIntoStore(store);
      LocalStore.instance = store;
      addTearDown(() {
        LocalStore.instance = prevStore;
        BleHeartRateManager.instance.resetToPlatformDefault();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: PacerTheme.light(),
          home: const ConnectedDevicesScreen(
            healthConnectOverride: DemoHealthConnectProvider(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text(S.smartwatchTitle), findsOneWidget);
      expect(find.text(S.healthConnectTitle), findsOneWidget);
      expect(find.text(S.bleHrTitle), findsOneWidget);

      await tester.tap(find.text(S.simulateWatchSync));
      await tester.pumpAndSettle();

      expect(find.textContaining('Imported 2 workouts'), findsOneWidget);

      await tester.ensureVisible(find.text(S.simulateBleWatch));
      await tester.tap(find.text(S.simulateBleWatch));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.textContaining('142'), findsOneWidget);
      expect(find.text(S.disconnectLabel), findsOneWidget);

      await tester.tap(find.text(S.disconnectLabel));
      await tester.pump();
    });

    testWidgets('RunFinishScreen renders Heart Rate metric card and watch source badge when present', (tester) async {
      final prevStore = LocalStore.instance;
      final store = MemoryLocalStore();
      LocalStore.instance = store;
      addTearDown(() => LocalStore.instance = prevStore);

      const summary = RunSummary(
        aktivitasId: 'watch-act-1',
        jenis: 'lari',
        jarakM: 5120,
        durasiS: 1860,
        pointCount: 0,
        avgHrBpm: 156,
        maxHrBpm: 176,
        source: ActivitySource.healthConnect,
        sourceApp: 'Samsung Health',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: PacerTheme.dark(),
          home: const RunFinishScreen(
            title: 'Lari',
            isHistoryDetail: true,
            summary: summary,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Samsung Health'), findsOneWidget);
      expect(find.text(S.heartRateTitle), findsOneWidget);
      expect(find.text('156'), findsOneWidget);
      expect(find.text(S.heartRateMaxSub(176)), findsOneWidget);
    });

    testWidgets('RunSessionCard renders watch source badge and HR inside compact grid height without overflow', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: PacerTheme.light(),
          home: const Scaffold(
            body: SizedBox(
              width: 340,
              height: 156,
              child: RunSessionCard(
                title: 'Outdoor Run',
                date: '01/12/2026',
                time: '31.10',
                pace: '6\'05"',
                distance: '5,12 Km',
                sourceLabel: 'Garmin Connect',
                avgHrBpm: 154,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.watch_outlined), findsOneWidget);
      expect(find.text('154'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
