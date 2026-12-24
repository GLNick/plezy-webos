import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../utils/async_singleton.dart';
import '../utils/device_channel.dart';
import '../utils/platform_detector.dart';

/// User override for the visual-effects tier (stored by SettingsService).
enum VisualEffectsSetting { auto, full, reduced }

/// Detects whether the device is too weak for the full visual-effects budget
/// and exposes a single sync gate ([isReduced]) the effect chokepoints check.
///
/// The reduced tier auto-triggers only on low-end Android hardware: a 32-bit
/// process (cheap TV boxes/sticks run 32-bit userspace), the system low-RAM
/// flag, or ≤ ~2.2 GiB total memory. All other platforms are always full
/// unless the user forces "reduced" via the setting.
class DevicePerformance {
  DevicePerformance._();

  static final AsyncSingleton<DevicePerformance> _singleton = AsyncSingleton();
  @visibleForTesting
  static set debugDetectionGate(Future<void>? value) => _singleton.debugGate = value;

  /// ~2.2 GiB: above what 2 GB boxes report (≤ ~1.95 GiB after kernel
  /// reservations), below 3 GB Shield-class devices (~2.8 GiB).
  static const int _lowMemThresholdBytes = 2252 << 20;

  /// ~1.0 GiB Linux MemTotal on webOS: LG's Starfish kernel carves out a large
  /// hardware video/graphics BMEM region before boot, so 2–4 GB webOS TVs
  /// (including OLEDs) report ~1.35–2.5 GiB in /proc/meminfo. Keep those on
  /// the full visual quality tier (1080p backdrops + bicubic poster filtering)
  /// while [applyImageCacheBudget] still enforces the 64–96 MB 32-bit RAM tiers.
  static const int _webosAutoReducedMemThresholdBytes = 1024 << 20;

  static bool get _isWebos => Platform.isLinux && !PlatformDetector.isDesktopOS();

  /// `MemAvailable` below this marks a webOS TV as tight on RAM. The LG C1 reports
  /// ~2.55 GiB `MemTotal` but only ~506-525 MB `MemAvailable` once the compositor,
  /// media pipeline and system services are resident, so `MemTotal` alone cannot
  /// see the pressure.
  static const int _tightRamAvailThresholdBytes = 768 << 20;

  /// Image-cache and Skia budgets for the tight-RAM webOS tier.
  static const int _tightRamImageCacheBytes = 40 << 20;
  static const int _tightRamImageCacheCount = 200;
  static const int _tightRamSkiaCacheBytes = 28 << 20;

  @visibleForTesting
  static int? debugMemAvailableBytesOverride;

  /// Parses `MemAvailable` from `/proc/meminfo` text in bytes, or returns null.
  @visibleForTesting
  static int? parseMemAvailableBytes(String memInfoContent) {
    final match = RegExp(r'^MemAvailable:\s+(\d+)\s*kB', caseSensitive: false, multiLine: true).firstMatch(memInfoContent);
    if (match == null) return null;
    final kib = int.tryParse(match.group(1)!);
    return kib != null && kib > 0 ? kib * 1024 : null;
  }

  /// Whether [availableBytes] (`MemAvailable`) puts a webOS TV in the tight-RAM tier.
  @visibleForTesting
  static bool isTightRamAvailable(int? availableBytes) =>
      availableBytes != null && availableBytes < _tightRamAvailThresholdBytes;

  static Future<int?> _readLinuxAvailMemBytes() async {
    if (debugMemAvailableBytesOverride != null) return debugMemAvailableBytesOverride;
    // When a test overrides MemTotal synthetically (e.g. inside testWidgets'
    // fake-async zone), avoid performing real async /proc/meminfo I/O.
    if (debugMemTotalBytesOverride != null) return null;
    try {
      final content = await File('/proc/meminfo').readAsString();
      return parseMemAvailableBytes(content);
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  static int? debugMemTotalBytesOverride;

  /// Parses `MemTotal` from `/proc/meminfo` text in bytes, or returns null.
  @visibleForTesting
  static int? parseMemTotalBytes(String memInfoContent) {
    final match = RegExp(r'^MemTotal:\s+(\d+)\s*kB', caseSensitive: false, multiLine: true).firstMatch(memInfoContent);
    if (match == null) return null;
    final kib = int.tryParse(match.group(1)!);
    return kib != null && kib > 0 ? kib * 1024 : null;
  }

  static Future<int?> _readLinuxTotalMemBytes() async {
    if (debugMemTotalBytesOverride != null) return debugMemTotalBytesOverride;
    try {
      final content = await File('/proc/meminfo').readAsString();
      return parseMemTotalBytes(content);
    } catch (_) {
      return null;
    }
  }

  bool _autoReduced = false;
  VisualEffectsSetting _override = VisualEffectsSetting.auto;

  // Raw signals retained for the startup log line.
  bool? _is64Bit;
  bool? _isLowRam;
  int? _totalMemBytes;
  int? _availMemBytes;
  bool _tightRam = false;

  /// Get the singleton, detecting hardware signals on first call.
  /// [override] is the persisted SettingsService.visualEffects value.
  static Future<DevicePerformance> getInstance({VisualEffectsSetting override = VisualEffectsSetting.auto}) =>
      _singleton.getInstance(() => DevicePerformance._().._override = override, (instance) => instance._detect());

  Future<void> _detect() async {
    if (Platform.isAndroid) {
      try {
        final result = await deviceChannel.invokeMapMethod<dynamic, dynamic>('getPerformanceSignals');
        if (result == null) return;
        _is64Bit = result['is64Bit'] == true;
        _isLowRam = result['isLowRamDevice'] == true;
        _totalMemBytes = (result['totalMemBytes'] as num?)?.toInt();
        _autoReduced =
            _is64Bit == false ||
            _isLowRam == true ||
            (_totalMemBytes != null && _totalMemBytes! <= _lowMemThresholdBytes);
        if (_autoReduced) _capSkiaResourceCache();
      } on MissingPluginException {
        // Stale native build — stay on the full tier.
      } on PlatformException {
        // Signal query failed — stay on the full tier.
      }
      return;
    }
    if (_isWebos) {
      _is64Bit = false; // webOS targets 32-bit ARM (armv7l).
      _totalMemBytes = await _readLinuxTotalMemBytes();
      _availMemBytes = await _readLinuxAvailMemBytes();
      _tightRam = isTightRamAvailable(_availMemBytes);
      _autoReduced = _totalMemBytes != null && _totalMemBytes! <= _webosAutoReducedMemThresholdBytes;
      // Always cap Skia's GPU resource cache on 32-bit webOS TVs so 4K compositor
      // surfaces do not exhaust the 32-bit address space or trigger OOM kills.
      _capSkiaResourceCache(_tightRam ? _tightRamSkiaCacheBytes : 48 << 20);
    }
  }

  /// Caps Skia's GPU resource cache on low-end hardware, where it is otherwise
  /// sized from the surface area (hundreds of MB on a 4K-composited TV) and
  /// drives LMK kills on 2GB boxes (#1349). PlezyActivity can't set this cap as
  /// a shell arg because FlutterLoader appends its own threshold after it; a
  /// flutter/skia override sticks. Impeller ignores it.
  static void _capSkiaResourceCache([int maxBytes = 48 << 20]) {
    try {
      SystemChannels.skia.invokeMethod<void>('Skia.setResourceCacheMaxBytes', maxBytes).ignore();
    } catch (_) {
      // Ignore if ServicesBinding is not yet initialized (e.g., isolated unit tests).
    }
  }

  /// Total device RAM as reported by the platform, or null off-Android /
  /// before init. Used to scale memory-watchdog thresholds to the device.
  static int? get totalMemBytes => _singleton.instance?._totalMemBytes;

  /// `MemAvailable` sampled at startup on webOS, or null elsewhere / before init.
  static int? get availMemBytes => _singleton.instance?._availMemBytes;

  /// True on a webOS TV whose startup `MemAvailable` is under 768 MiB (LG C1
  /// class). Drives the tight image-cache / Skia budgets and the 720p, smaller-
  /// cache libass profile. Independent of the visual-effects override and of
  /// [isReduced]: artwork decode sizes are deliberately left untouched.
  static bool get isTightRam => _singleton.instance?._tightRam ?? false;

  /// Auto-detected low-end hardware (32-bit process / low-RAM / ≤2.2 GiB),
  /// independent of the visual-effects override. Use this for decisions tied to
  /// the hardware itself — e.g. the codec→display video pipeline on cheap TV
  /// boxes lagging a GL subtitle overlay — where a user's effects preference is
  /// irrelevant. Safe before init (returns false). See [isReduced] for the
  /// effects-tier gate that the override can force.
  static bool get isLowEndHardware => _singleton.instance?._autoReduced ?? false;

  /// Primary gate for effect chokepoints. Safe before init (full tier).
  static bool get isReduced {
    final instance = _singleton.instance;
    if (instance == null) return false;
    return switch (instance._override) {
      VisualEffectsSetting.auto => instance._autoReduced,
      VisualEffectsSetting.full => false,
      VisualEffectsSetting.reduced => true,
    };
  }

  /// [full] on the full tier, [Duration.zero] on the reduced tier.
  static Duration reducedDuration(Duration full) => isReduced ? Duration.zero : full;

  /// ~2.5 GiB: below what 3 GB Shield-class devices report (~2.8 GiB) so they
  /// keep the full display budget, above the 2.2 GiB reduced-tier threshold.
  static const int _fullDisplayBudgetMemBytes = 2560 << 20;

  static double _displayBudgetFactor = 1.0;

  @visibleForTesting
  static double? debugDisplayShortestSideOverride;

  /// Scales the artwork pixel budgets (transcode size clamp, decode caps,
  /// image-cache bytes) to the physical display. The 1080p-tuned budgets are
  /// exact on phones and 1080p-surface TVs, but a TV compositing the app at
  /// 4K re-upscales every capped image by 1.13–2× (#1697), so denser displays
  /// raise the budgets proportionally, up to 2× on a 4K surface.
  ///
  /// Returns the value latched by [applyImageCacheBudget] — image callsites
  /// must never probe the display per call, both because URL cache keys
  /// derived from the budget have to stay stable for the whole session and
  /// because the engine reports no metrics during early startup.
  static double displayBudgetFactor() => isReduced ? 1.0 : _displayBudgetFactor;

  /// Derives the display budget from the display's shortest physical axis
  /// (orientation-stable, unlike its width). Keeps the previous value while
  /// the engine has not reported metrics yet, so the pre-first-frame
  /// [applyImageCacheBudget] call cannot latch a false 1.0 for the session.
  ///
  /// Held at 1.5 on sub-2.5 GiB hardware: full-budget 4K art decodes at
  /// ~33 MB per image, which mid-RAM boxes can't spare while 4K video decode
  /// buffers are alive.
  static void _detectDisplayBudget() {
    final shortestSide = debugDisplayShortestSideOverride ?? _displayShortestSide();
    if (shortestSide == null || shortestSide <= 0) return;
    var factor = math.min(shortestSide / 1080, 2.0);
    final mem = totalMemBytes;
    if (mem != null && mem < _fullDisplayBudgetMemBytes) factor = math.min(factor, 1.5);
    _displayBudgetFactor = math.max(factor, 1.0);
  }

  static double? _displayShortestSide() {
    try {
      dynamic view;
      try {
        view = WidgetsBinding.instance.platformDispatcher.implicitView;
      } catch (_) {
        view = null;
      }
      view ??= PlatformDispatcher.instance.implicitView;
      if (view == null) return null;
      final double displayShortest = (view.display.size.shortestSide as num).toDouble();
      if (_isWebos) {
        // webOS Flutter renders into a fixed 1920x1080 Wayland surface even on
        // 4K panels; clamp to view.physicalSize so 4K display.size never
        // inflates 32-bit artwork/backdrop decode budgets above 1080p.
        final double physicalShortest = (view.physicalSize.shortestSide as num).toDouble();
        if (physicalShortest <= 0) return null;
        return displayShortest > 0
            ? math.min(displayShortest, physicalShortest)
            : physicalShortest;
      }
      return displayShortest;
    } catch (_) {
      return null;
    }
  }

  /// Test-only: run the latch that [applyImageCacheBudget] performs without
  /// requiring a painting binding.
  @visibleForTesting
  static void debugDetectDisplayBudget() => _detectDisplayBudget();

  /// Update the user override from the settings screen and re-apply the
  /// budgets that were computed at boot.
  static void setOverrideSync(VisualEffectsSetting value) {
    _singleton.instance?._override = value;
    applyImageCacheBudget();
  }

  /// Flutter image-cache budget per platform/tier — kept modest to leave
  /// headroom for Skia decode buffers.
  static void applyImageCacheBudget() {
    _detectDisplayBudget();
    final cache = PaintingBinding.instance.imageCache;
    if (_isWebos) {
      final mem = totalMemBytes;
      if (isTightRam) {
        cache.maximumSize = _tightRamImageCacheCount;
        cache.maximumSizeBytes = _tightRamImageCacheBytes;
        return;
      }
      if (isReduced || (mem != null && mem <= _lowMemThresholdBytes)) {
        cache.maximumSize = 400;
        cache.maximumSizeBytes = 64 << 20; // 64MB on ≤2.2 GiB webOS TVs
      } else if (mem != null && mem >= (3072 << 20)) {
        cache.maximumSize = 500;
        cache.maximumSizeBytes = 96 << 20; // 96MB on ≥3 GiB webOS TVs
      } else {
        cache.maximumSize = 450;
        cache.maximumSizeBytes = 80 << 20; // 80MB baseline on mid/unknown-RAM webOS TVs
      }
      return;
    }
    if (PlatformDetector.isDesktopOS()) {
      cache.maximumSize = 1000;
      cache.maximumSizeBytes = 150 << 20; // 150MB
    } else if (isReduced) {
      // Tiles decode at full TV DPR even on this tier (#2020), so the byte
      // budget matches the TV baseline. The display budget factor is pinned
      // to 1.0 here, keeping the ceiling fixed.
      cache.maximumSize = 400;
      cache.maximumSizeBytes = 64 << 20; // 64MB
    } else if (PlatformDetector.isTV()) {
      // TV boxes share limited RAM with 4K video decode buffers. The byte
      // budget follows the display budget: 4K-surface artwork carries up to
      // 2× the pixels per entry (64MB baseline → 128MB at 4K).
      cache.maximumSize = 500;
      cache.maximumSizeBytes = ((64 << 20) * displayBudgetFactor()).round();
    } else {
      cache.maximumSize = 800;
      cache.maximumSizeBytes = 100 << 20; // 100MB
    }
  }

  /// One-line display summary for the startup log and bug-report headers,
  /// e.g. `3840x2160 physical, 960x540 logical @ 4.00x (budget 2.0x)`.
  ///
  /// This is what tells a 1080p-composited TV apart from a true-4K surface
  /// when a user reports soft artwork on a 4K panel: on the former nothing
  /// app-side can add sharpness, on the latter the display budget must have
  /// engaged.
  static String describeDisplay() {
    final view = PlatformDispatcher.instance.implicitView;
    if (view == null) return 'unknown';
    final physical = view.physicalSize;
    final dpr = view.devicePixelRatio;
    final logicalWidth = dpr > 0 ? physical.width / dpr : 0;
    final logicalHeight = dpr > 0 ? physical.height / dpr : 0;
    final display = view.display.size;
    final buffer = StringBuffer(
      '${physical.width.round()}x${physical.height.round()} physical, '
      '${logicalWidth.round()}x${logicalHeight.round()} logical @ ${dpr.toStringAsFixed(2)}x',
    );
    if ((display.width - physical.width).abs() > 1 || (display.height - physical.height).abs() > 1) {
      buffer.write(', display ${display.width.round()}x${display.height.round()}');
    }
    buffer.write(' (budget ${displayBudgetFactor().toStringAsFixed(1)}x)');
    return buffer.toString();
  }

  /// One-line tier summary for the startup log and bug-report headers, e.g.
  /// `reduced (auto: 32-bit, lowRam, 1.9GiB)` or `full (forced; hw: 64-bit, 2.8GiB)`.
  ///
  /// Raw signals are always included (even when the tier is forced) so an
  /// uploaded log answers "did the reduced tier engage, and why / why not".
  static String describeSync() {
    final instance = _singleton.instance;
    if (instance == null) return 'unknown';
    final tier = isReduced ? 'reduced' : 'full';
    final signals = <String>[
      if (instance._is64Bit != null) (instance._is64Bit! ? '64-bit' : '32-bit'),
      if (instance._isLowRam != null) 'lowRam:${instance._isLowRam}',
      if (instance._totalMemBytes != null) '${(instance._totalMemBytes! / (1024 * 1024 * 1024)).toStringAsFixed(1)}GiB',
      if (instance._availMemBytes != null)
        'avail:${(instance._availMemBytes! / (1024 * 1024)).round()}MiB${instance._tightRam ? ' tight' : ''}',
    ];
    if (instance._override != VisualEffectsSetting.auto) {
      return signals.isEmpty ? '$tier (forced)' : '$tier (forced; hw: ${signals.join(', ')})';
    }
    return signals.isEmpty ? tier : '$tier (auto: ${signals.join(', ')})';
  }

  @visibleForTesting
  static void debugReset({bool? autoReduced, VisualEffectsSetting? override, int? totalMemBytes, int? availMemBytes}) {
    _displayBudgetFactor = 1.0;
    debugDisplayShortestSideOverride = null;
    debugMemTotalBytesOverride = null;
    debugMemAvailableBytesOverride = null;
    if (autoReduced == null && override == null && totalMemBytes == null && availMemBytes == null) {
      _singleton.debugReset();
      return;
    }
    final instance = _singleton.instance ?? DevicePerformance._();
    _singleton.debugReset(instance: instance);
    if (autoReduced != null) instance._autoReduced = autoReduced;
    if (override != null) instance._override = override;
    if (totalMemBytes != null) instance._totalMemBytes = totalMemBytes;
    if (availMemBytes != null) {
      instance._availMemBytes = availMemBytes;
      instance._tightRam = isTightRamAvailable(availMemBytes);
    }
  }
}
