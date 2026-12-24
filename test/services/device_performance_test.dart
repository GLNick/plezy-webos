import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/player/platform/webos_libass_engine.dart';
import 'package:plezy/services/device_performance.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    DevicePerformance.debugReset();
    addTearDown(DevicePerformance.debugReset);
  });

  test('concurrent callers wait for hardware detection', () async {
    final detection = Completer<void>();
    DevicePerformance.debugDetectionGate = detection.future;

    final first = DevicePerformance.getInstance(override: VisualEffectsSetting.reduced);
    var secondCompleted = false;
    final second = DevicePerformance.getInstance();
    unawaited(second.then((_) => secondCompleted = true));
    await Future<void>.delayed(Duration.zero);

    expect(secondCompleted, isFalse);
    detection.complete();

    final instances = await Future.wait([first, second]);
    expect(identical(instances.first, instances.last), isTrue);
    expect(DevicePerformance.isReduced, isTrue);
  });

  test('failed hardware detection can be retried', () async {
    DevicePerformance.debugDetectionGate = Future<void>.error(StateError('detection failed'));

    await expectLater(DevicePerformance.getInstance(), throwsStateError);

    DevicePerformance.debugDetectionGate = null;
    final recovered = await DevicePerformance.getInstance();
    expect(recovered, isNotNull);
  });

  group('displayBudgetFactor', () {
    void detectAt(double shortestSide) {
      DevicePerformance.debugDisplayShortestSideOverride = shortestSide;
      DevicePerformance.debugDetectDisplayBudget();
    }

    test('stays 1.0 until a latch runs', () {
      DevicePerformance.debugReset(autoReduced: false, override: VisualEffectsSetting.auto);
      expect(DevicePerformance.displayBudgetFactor(), 1.0);
    });

    test('scales with the display shortest side up to 2x', () {
      DevicePerformance.debugReset(autoReduced: false, override: VisualEffectsSetting.auto);

      detectAt(1080);
      expect(DevicePerformance.displayBudgetFactor(), 1.0);

      detectAt(1440);
      expect(DevicePerformance.displayBudgetFactor(), closeTo(1440 / 1080, 0.001));

      detectAt(2160);
      expect(DevicePerformance.displayBudgetFactor(), 2.0);

      // 8K stays at the 2x ceiling.
      detectAt(4320);
      expect(DevicePerformance.displayBudgetFactor(), 2.0);
    });

    test('sub-1080p displays never shrink the budget below 1.0', () {
      DevicePerformance.debugReset(autoReduced: false, override: VisualEffectsSetting.auto);
      detectAt(720);
      expect(DevicePerformance.displayBudgetFactor(), 1.0);
    });

    test('mid-RAM hardware holds a 4K budget at 1.5x', () {
      DevicePerformance.debugReset(autoReduced: false, override: VisualEffectsSetting.auto, totalMemBytes: 2400 << 20);
      detectAt(2160);
      expect(DevicePerformance.displayBudgetFactor(), 1.5);
    });

    test('high-RAM hardware keeps the full 4K budget', () {
      DevicePerformance.debugReset(autoReduced: false, override: VisualEffectsSetting.auto, totalMemBytes: 2870 << 20);
      detectAt(2160);
      expect(DevicePerformance.displayBudgetFactor(), 2.0);
    });

    test('reduced tier pins the budget to 1.0 even after a 4K latch', () {
      DevicePerformance.debugReset(autoReduced: true, override: VisualEffectsSetting.auto);
      detectAt(2160);
      expect(DevicePerformance.displayBudgetFactor(), 1.0);
    });
  });

  group('tight-RAM webOS tier (MemAvailable)', () {
    test('parses MemAvailable from realistic LG C1 /proc/meminfo', () {
      const memInfo = '''
MemTotal:        2678680 kB
MemFree:          112400 kB
MemAvailable:     537616 kB
Buffers:           24100 kB
''';
      expect(DevicePerformance.parseMemTotalBytes(memInfo), 2678680 * 1024);
      expect(DevicePerformance.parseMemAvailableBytes(memInfo), 537616 * 1024);
      expect(DevicePerformance.isTightRamAvailable(DevicePerformance.parseMemAvailableBytes(memInfo)), isTrue);
    });

    test('triggers tight-RAM below 768 MiB and clears at/above 768 MiB', () {
      expect(DevicePerformance.isTightRamAvailable(null), isFalse);
      expect(DevicePerformance.isTightRamAvailable(518 << 20), isTrue);
      expect(DevicePerformance.isTightRamAvailable((768 << 20) - 1), isTrue);
      expect(DevicePerformance.isTightRamAvailable(768 << 20), isFalse);
      expect(DevicePerformance.isTightRamAvailable(1200 << 20), isFalse);
    });

    test('debugReset(availMemBytes) enables isTightRam without forcing isReduced', () {
      DevicePerformance.debugReset(
        autoReduced: false,
        override: VisualEffectsSetting.auto,
        totalMemBytes: 2678680 * 1024,
        availMemBytes: 518 << 20,
      );
      expect(DevicePerformance.isTightRam, isTrue);
      expect(DevicePerformance.isReduced, isFalse);
      expect(DevicePerformance.describeSync(), contains('avail:518MiB tight'));
    });

    test('WebosLibassController caps frame size to 720p on tight RAM and 1080p otherwise', () {
      expect(WebosLibassController.capFrameSize(1920, 1080, tightRam: true), (1280, 720));
      expect(WebosLibassController.capFrameSize(1920, 1080, tightRam: false), (1920, 1080));
      expect(WebosLibassController.capFrameSize(3840, 2160, tightRam: true), (1280, 720));
      expect(WebosLibassController.capFrameSize(3840, 2160, tightRam: false), (1920, 1080));
    });
  });
}
