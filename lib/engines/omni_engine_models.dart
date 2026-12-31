import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../storage/model_io_worker.dart';
import 'engine_launch_configuration.dart';
import 'engine_runtime.dart';
import 'llama_engine.dart';

/// Verified OpenBMB/llama.cpp-omni defaults and native endpoint definitions.
abstract final class OmniDefaults {
  static const int contextSize = 131072;
  static const int moeSlotBank = 256;
  static const int moeDecodeWindow = 48;
  static const int mediaType = 2;
  static const bool duplexMode = true;
  static const bool useTts = false;
  static const bool fcMode = false;
  static const String visionBackend = 'metal';
  static const int ttsGpuLayers = 100;
  static const String token2wavDevice = 'gpu:0';

  static const String binaryName = 'llama-omni-server';
  static const String metricsHeader =
      'frame,kind,prefill_ms,generate_ms,wall_ms,n_past,tts_tokens,queue_ms';
  static const List<String> requiredSiblingDirectories = [
    'vision',
    'audio',
    'tts',
    'token2wav-gguf',
  ];
  static const List<String> nativeEndpoints = [
    'GET /health',
    'GET /live',
    'POST /v1/stream/omni_init',
    'WS /backend',
  ];


  static const realtimeEnvironment = {
    'LLAMA_MOE_KEEP_DECODE': '1',
    'LLAMA_MOE_LOOKAHEAD_PREFETCH': '1',
    'LLAMA_MOE_LOOKAHEAD_PREFETCH_DEPTH': '8',
    'LLAMA_MOE_IO_THREADS': '8',
    'LLAMA_MOE_F_NOCACHE': '0',
    'OMNI_O5_WINDOW_MODE': 'capacity',
    'OMNI_O5_EAGER_PCM': '1',
    'OMNI_O5_AUDIO_GRACE_MS': '120',
  };

  static Map<String, String> defaultFormValues() => const {
    '--ctx-size': '131072',
    '--omni-memory-guard': 'false',
    '--omni-weight-loading': 'auto',
    '--moe-slot-bank': '256',
    '--moe-decode-window': '48',
    '--cache-type-k': 'q4_0',
    '--cache-type-v': 'q4_0',
    '--flash-attn': 'on',
    '--gpu-layers': '99',
    '--batch-size': '2048',
    '--ubatch-size': '512',
    '--threads': '4',
    '--seed': '123',
    '--omni-media-type': '2',
    '--omni-duplex-mode': 'true',
    '--omni-use-tts': 'false',
    '--omni-fc-mode': 'false',
    '--omni-vision-backend': 'metal',
    '--omni-tts-gpu-layers': '100',
    '--omni-token2wav-device': 'gpu:0',
  };
}

/// Typed launch and omni_init configuration extracted from GMD launch config.
class OmniLaunchOptions {
  const OmniLaunchOptions({
    this.contextSize = OmniDefaults.contextSize,
    this.moeSlotBank = OmniDefaults.moeSlotBank,
    this.moeDecodeWindow = OmniDefaults.moeDecodeWindow,
    this.mediaType = OmniDefaults.mediaType,
    this.duplexMode = OmniDefaults.duplexMode,
    this.useTts = OmniDefaults.useTts,
    this.fcMode = OmniDefaults.fcMode,
    this.visionBackend = OmniDefaults.visionBackend,
    this.ttsGpuLayers = OmniDefaults.ttsGpuLayers,
    this.token2wavDevice = OmniDefaults.token2wavDevice,
    this.lsDecisionMode,
    this.speakThreshold,
    this.lsStrictUnit,
    this.lsLogProb,
    this.slidingWindowMode,
    this.maxSliceNums,
  });

  static const Set<String> lsDecisionModes = {'legacy', 'binary'};
  static const Set<String> slidingWindowModes = {
    'capacity',
    'off',
    'basic',
    'kv_surgery',
    'context',
  };
  static const Set<String> fcSlidingWindowModes = {'kv_surgery', 'capacity'};

  final int contextSize;
  final int moeSlotBank;
  final int moeDecodeWindow;
  final int mediaType;
  final bool duplexMode;
  final bool useTts;
  final bool fcMode;
  final String visionBackend;
  final int ttsGpuLayers;
  final String token2wavDevice;
  final String? lsDecisionMode;
  final double? speakThreshold;
  final bool? lsStrictUnit;
  final bool? lsLogProb;
  final String? slidingWindowMode;
  final int? maxSliceNums;

  /// Returns a copy whose CLI-controlled fields reflect the actual launched
  /// arguments (e.g. when advanced CLI text overrides -c/--moe-*).
  OmniLaunchOptions withEffectiveArguments(List<String> arguments) {
    int? parseLastInt(Set<String> names, {int min = 0}) {
      int? result;
      for (var i = 0; i < arguments.length; i++) {
        final token = arguments[i];
        for (final name in names) {
          String? raw;
          if (token == name && i + 1 < arguments.length) {
            raw = arguments[i + 1];
          } else if (token.startsWith('$name=')) {
            raw = token.substring(name.length + 1);
          }
          if (raw == null) continue;
          final parsed = int.tryParse(raw.trim());
          if (parsed != null && parsed >= min) result = parsed;
        }
      }
      return result;
    }

    final nextCtx = parseLastInt({'-c', '--ctx-size'}, min: 1) ?? contextSize;
    final nextBank = parseLastInt({'--moe-slot-bank'}) ?? moeSlotBank;
    final nextWindow = parseLastInt({'--moe-decode-window'}) ?? moeDecodeWindow;
    if (nextCtx == contextSize &&
        nextBank == moeSlotBank &&
        nextWindow == moeDecodeWindow) {
      return this;
    }
    return OmniLaunchOptions(
      contextSize: nextCtx,
      moeSlotBank: nextBank,
      moeDecodeWindow: nextWindow,
      mediaType: mediaType,
      duplexMode: duplexMode,
      useTts: useTts,
      fcMode: fcMode,
      visionBackend: visionBackend,
      ttsGpuLayers: ttsGpuLayers,
      token2wavDevice: token2wavDevice,
      lsDecisionMode: lsDecisionMode,
      speakThreshold: speakThreshold,
      lsStrictUnit: lsStrictUnit,
      lsLogProb: lsLogProb,
      slidingWindowMode: slidingWindowMode,
      maxSliceNums: maxSliceNums,
    );
  }

  /// Optional WS session.init payload.config overrides aligned with
  /// OpenBMB ws_handler.cpp:510-530 (omits unset fields; ls_fix follows binary).
  Map<String, Object?> get sessionConfig => {
    if (lsDecisionMode != null && lsDecisionMode!.isNotEmpty)
      'ls_decision_mode': lsDecisionMode,
    if (speakThreshold != null) 'speak_threshold': speakThreshold,
    if (lsStrictUnit != null) 'ls_strict_unit': lsStrictUnit,
    if (lsLogProb != null) 'ls_log_prob': lsLogProb,
    if (slidingWindowMode != null && slidingWindowMode!.isNotEmpty)
      'sliding_window_mode': slidingWindowMode,
    if (maxSliceNums != null) 'max_slice_nums': maxSliceNums,
  };

  static bool streamExperts(Map<String, String> values, bool? hasLesLayout) {
    return switch (values['--omni-weight-loading']) {
      'mmap' => false,
      'les' when hasLesLayout == false => throw const FormatException(
        '主模型未声明 les.moe.layout，无法启用 LES 按需加载。',
      ),
      'les' => true,
      'auto' || null || '' => hasLesLayout ?? true,
      _ => throw const FormatException('无法识别 Omni 权重加载方式'),
    };
  }

  factory OmniLaunchOptions.fromConfiguration(
    EngineLaunchConfiguration configuration, {
    bool? hasLesLayout,
  }) {
    final values = configuration.formValues;
    int parseInt(String key, int fallback, {int min = 0}) {
      final raw = values[key]?.trim();
      if (raw == null || raw.isEmpty) return fallback;
      final parsed = int.tryParse(raw);
      if (parsed == null || parsed < min) {
        throw FormatException('Omni 参数 $key 需要不小于 $min 的整数');
      }
      return parsed;
    }

    int? parseOptionalIntRange(String key, int min, int max) {
      final raw = values[key]?.trim();
      if (raw == null || raw.isEmpty) return null;
      final parsed = int.tryParse(raw);
      if (parsed == null || parsed < min || parsed > max) {
        throw FormatException('Omni 参数 $key 需要 $min..$max 之间的整数');
      }
      return parsed;
    }

    bool parseBool(String key, bool fallback) {
      final raw = values[key]?.trim().toLowerCase();
      if (raw == null || raw.isEmpty) return fallback;
      if (raw == 'true' || raw == '1') return true;
      if (raw == 'false' || raw == '0') return false;
      throw FormatException('Omni 参数 $key 需要 true 或 false');
    }

    bool? parseOptionalBool(String key) {
      final raw = values[key]?.trim().toLowerCase();
      if (raw == null || raw.isEmpty) return null;
      if (raw == 'true' || raw == '1') return true;
      if (raw == 'false' || raw == '0') return false;
      throw FormatException('Omni 参数 $key 需要 true 或 false');
    }

    double? parseOptionalThreshold(String key) {
      final raw = values[key]?.trim();
      if (raw == null || raw.isEmpty) return null;
      final parsed = double.tryParse(raw);
      if (parsed == null || !parsed.isFinite || parsed <= 0 || parsed >= 1) {
        throw FormatException('Omni 参数 $key 需要严格大于 0 且小于 1 的数值');
      }
      return parsed;
    }

    String parseText(String key, String fallback) {
      final raw = values[key]?.trim();
      if (raw == null || raw.isEmpty) return fallback;
      return raw;
    }

    String? parseOptionalChoice(String key, Set<String> allowed) {
      final raw = values[key]?.trim();
      if (raw == null || raw.isEmpty) return null;
      if (!allowed.contains(raw)) {
        throw FormatException('Omni 参数 $key 仅支持：${allowed.join(' / ')}');
      }
      return raw;
    }

    final fcMode = parseBool('--omni-fc-mode', OmniDefaults.fcMode);
    final slidingWindowMode = parseOptionalChoice(
      '--omni-sliding-window-mode',
      slidingWindowModes,
    );
    if (fcMode &&
        slidingWindowMode != null &&
        !fcSlidingWindowModes.contains(slidingWindowMode)) {
      throw const FormatException(
        'FC 模式下 sliding_window_mode 仅支持 kv_surgery 或 capacity',
      );
    }

    final les = streamExperts(values, hasLesLayout);
    return OmniLaunchOptions(
      contextSize: parseInt('--ctx-size', OmniDefaults.contextSize, min: 1),
      moeSlotBank: les
          ? parseInt('--moe-slot-bank', OmniDefaults.moeSlotBank, min: 1)
          : 0,
      moeDecodeWindow: les
          ? parseInt('--moe-decode-window', OmniDefaults.moeDecodeWindow)
          : 0,
      mediaType: parseInt('--omni-media-type', OmniDefaults.mediaType),
      duplexMode: parseBool('--omni-duplex-mode', OmniDefaults.duplexMode),
      useTts: parseBool('--omni-use-tts', OmniDefaults.useTts),
      fcMode: fcMode,
      visionBackend: parseText(
        '--omni-vision-backend',
        OmniDefaults.visionBackend,
      ),
      ttsGpuLayers: parseInt(
        '--omni-tts-gpu-layers',
        OmniDefaults.ttsGpuLayers,
      ),
      token2wavDevice: parseText(
        '--omni-token2wav-device',
        OmniDefaults.token2wavDevice,
      ),
      lsDecisionMode: parseOptionalChoice(
        '--omni-ls-decision-mode',
        lsDecisionModes,
      ),
      speakThreshold: parseOptionalThreshold('--omni-speak-threshold'),
      lsStrictUnit: parseOptionalBool('--omni-ls-strict-unit'),
      lsLogProb: parseOptionalBool('--omni-ls-log-prob'),
      slidingWindowMode: slidingWindowMode,
      maxSliceNums: parseOptionalIntRange('--omni-max-slice-nums', 1, 9),
    );
  }

  /// CLI arguments passed to llama-omni-server. Host is always loopback.
  List<String> serverArguments({
    required String modelPath,
    required int port,
    List<String> extraArguments = const [],
  }) {
    for (final token in extraArguments) {
      if (token == '--host' ||
          token.startsWith('--host=') ||
          token == '--port' ||
          token.startsWith('--port=') ||
          token == '-m' ||
          token == '--model' ||
          token.startsWith('--model=') ||
          token.startsWith('--omni-')) {
        throw FormatException('不允许在附加参数中传入受管或初始化参数：$token');
      }
    }
    return [
      '-m',
      modelPath,
      '--host',
      '127.0.0.1',
      '--port',
      '$port',
      '-c',
      '$contextSize',
      if (moeSlotBank > 0) ...[
        '--moe-slot-bank',
        '$moeSlotBank',
        '--moe-decode-window',
        '$moeDecodeWindow',
      ],
      ...extraArguments,
    ];
  }

  Map<String, Object?> toInitPayload({required String outputDirectory}) => {
    'media_type': mediaType,
    'duplex_mode': duplexMode,
    'use_tts': useTts,
    'fc_mode': fcMode,
    'vision_backend': visionBackend,
    'tts_gpu_layers': ttsGpuLayers,
    'token2wav_device': token2wavDevice,
    'output_dir': outputDirectory,
  };

  @override
  bool operator ==(Object other) =>
      other is OmniLaunchOptions &&
      contextSize == other.contextSize &&
      moeSlotBank == other.moeSlotBank &&
      moeDecodeWindow == other.moeDecodeWindow &&
      mediaType == other.mediaType &&
      duplexMode == other.duplexMode &&
      useTts == other.useTts &&
      fcMode == other.fcMode &&
      visionBackend == other.visionBackend &&
      ttsGpuLayers == other.ttsGpuLayers &&
      token2wavDevice == other.token2wavDevice &&
      lsDecisionMode == other.lsDecisionMode &&
      speakThreshold == other.speakThreshold &&
      lsStrictUnit == other.lsStrictUnit &&
      lsLogProb == other.lsLogProb &&
      slidingWindowMode == other.slidingWindowMode &&
      maxSliceNums == other.maxSliceNums;

  @override
  int get hashCode => Object.hash(
    contextSize,
    moeSlotBank,
    moeDecodeWindow,
    mediaType,
    duplexMode,
    useTts,
    fcMode,
    visionBackend,
    ttsGpuLayers,
    token2wavDevice,
    lsDecisionMode,
    speakThreshold,
    lsStrictUnit,
    lsLogProb,
    slidingWindowMode,
    maxSliceNums,
  );
}

/// Sibling asset check next to the main GGUF model file.
class OmniAssetLayout {
  OmniAssetLayout({
    required this.modelDirectory,
    required Map<String, bool> present,
  }) : present = Map.unmodifiable(present);

  final String modelDirectory;
  final Map<String, bool> present;

  List<String> get missingDirectories => [
    for (final name in OmniDefaults.requiredSiblingDirectories)
      if (present[name] != true) name,
  ];

  bool get complete => missingDirectories.isEmpty;

  static Future<OmniAssetLayout> inspect(String mainModelPath) async {
    final parent = File(mainModelPath).parent;
    final found = <String, bool>{};
    for (final name in OmniDefaults.requiredSiblingDirectories) {
      final dirPath = '${parent.path}/$name';
      final type = await FileSystemEntity.type(dirPath, followLinks: false);
      if (type != FileSystemEntityType.directory) {
        found[name] = false;
        continue;
      }
      found[name] = await _containsValidFile(Directory(dirPath));
    }
    return OmniAssetLayout(modelDirectory: parent.path, present: found);
  }

  static Future<bool> _containsValidFile(Directory dir) async {
    final String rootCanonical;
    try {
      rootCanonical = await dir.resolveSymbolicLinks();
    } on FileSystemException {
      return false;
    }
    try {
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (await FileSystemEntity.type(entity.path, followLinks: false) !=
            FileSystemEntityType.file) {
          continue;
        }
        final String fileCanonical;
        try {
          fileCanonical = await entity.resolveSymbolicLinks();
        } on FileSystemException {
          continue;
        }
        if (!fileCanonical.startsWith('$rootCanonical/')) continue;
        final baseName = fileCanonical.split('/').last;
        if (baseName.isEmpty ||
            baseName == '.DS_Store' ||
            baseName.startsWith('._') ||
            baseName.startsWith('.') ||
            !baseName.toLowerCase().endsWith('.gguf')) {
          continue;
        }
        final stat = await File(fileCanonical).stat();
        if (stat.size > 0) return true;
      }
    } on FileSystemException {
      return false;
    }
    return false;
  }

  /// Validates directories needed for the selected launch configuration.
  /// Upstream omni.cpp:14769: media_type=1 is audio, media_type=2 is omni.
  List<String> missingFor(OmniLaunchOptions options) {
    final required = <String>{
      if (options.mediaType == 1) 'audio',
      if (options.mediaType == 2) ...['vision', 'audio'],
      if (options.useTts) ...['tts', 'token2wav-gguf'],
    };
    return [
      for (final name in OmniDefaults.requiredSiblingDirectories)
        if (required.contains(name) && present[name] != true) name,
    ];
  }

  @override
  bool operator ==(Object other) {
    if (other is! OmniAssetLayout ||
        modelDirectory != other.modelDirectory ||
        present.length != other.present.length) {
      return false;
    }
    for (final entry in present.entries) {
      if (other.present[entry.key] != entry.value) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    modelDirectory,
    Object.hashAllUnordered(
      present.entries.map((e) => Object.hash(e.key, e.value)),
    ),
  );
}

/// Parsed GET /live status from llama-omni-server (supports HTTP 200 and 503).
class OmniLiveStatus {
  const OmniLiveStatus({
    required this.httpStatus,
    required this.engine,
    required this.status,
    this.sessions,
    this.stalled,
    this.oldestStallMs,
    this.stallCheckOff = false,
  });

  final int httpStatus;
  final String engine;
  final String status;
  final int? sessions;
  final int? stalled;
  final double? oldestStallMs;
  final bool stallCheckOff;

  bool get isStalled => httpStatus == 503 || status == 'stalled';
  bool get isOk => httpStatus == 200 && status == 'ok';

  factory OmniLiveStatus.parse(String body, {required int httpStatus}) {
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      throw const FormatException('Omni /live 返回无效 JSON');
    }
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('Omni /live 响应格式无效');
    }
    final engine = decoded['engine'];
    final status = decoded['status'];
    if (engine != 'comni' || status is! String || status.isEmpty) {
      throw const FormatException('Omni /live 响应缺少 engine=comni 或 status');
    }
    int? asNonNegInt(Object? value) =>
        value is num &&
            value.isFinite &&
            value >= 0 &&
            value == value.roundToDouble()
        ? value.toInt()
        : null;
    double? asNonNegDouble(Object? value) =>
        value is num && value.isFinite && value >= 0 ? value.toDouble() : null;
    return OmniLiveStatus(
      httpStatus: httpStatus,
      engine: engine as String,
      status: status,
      sessions: asNonNegInt(decoded['sessions']),
      stalled: asNonNegInt(decoded['stalled']),
      oldestStallMs: asNonNegDouble(decoded['oldest_stall_ms']),
      stallCheckOff: decoded['stall_check'] == 'off',
    );
  }

  @override
  bool operator ==(Object other) =>
      other is OmniLiveStatus &&
      httpStatus == other.httpStatus &&
      engine == other.engine &&
      status == other.status &&
      sessions == other.sessions &&
      stalled == other.stalled &&
      oldestStallMs == other.oldestStallMs &&
      stallCheckOff == other.stallCheckOff;

  @override
  int get hashCode => Object.hash(
    httpStatus,
    engine,
    status,
    sessions,
    stalled,
    oldestStallMs,
    stallCheckOff,
  );
}

enum OmniFrameKind {
  init,
  listen,
  listenForced,
  speak,
  fcUnit,
  unknown;

  String get label => switch (this) {
    OmniFrameKind.init => '初始化',
    OmniFrameKind.listen => '听',
    OmniFrameKind.listenForced => '强制听',
    OmniFrameKind.speak => '说',
    OmniFrameKind.fcUnit => 'FC 单元',
    OmniFrameKind.unknown => '未知',
  };

  static OmniFrameKind parse(String raw) => switch (raw.trim()) {
    'init' => OmniFrameKind.init,
    'listen' => OmniFrameKind.listen,
    'listen_forced' => OmniFrameKind.listenForced,
    'speak' => OmniFrameKind.speak,
    'fc_unit' => OmniFrameKind.fcUnit,
    _ => OmniFrameKind.unknown,
  };
}

typedef OmniProfile = ({int input, int output, double prefill, double decode, double? vision, double? audio, int? audioTokens, int? imageTokens, double? probability});

/// One complete row from metrics.csv:
/// frame,kind,prefill_ms,generate_ms,wall_ms,n_past,tts_tokens,queue_ms
class OmniFrameMetric {
  const OmniFrameMetric({
    required this.frame,
    required this.kind,
    required this.rawKind,
    this.prefillMs,
    this.generateMs,
    this.wallMs,
    this.nPast,
    this.ttsTokens,
    this.queueMs,
    this.profile,
  });

  final int frame;
  final OmniFrameKind kind;
  final String rawKind;
  final double? prefillMs;
  final double? generateMs;
  final double? wallMs;
  final int? nPast;
  final int? ttsTokens;
  final double? queueMs;
  final OmniProfile? profile;

  static OmniFrameMetric? tryParseCsvLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed == OmniDefaults.metricsHeader) return null;
    final parts = trimmed.split(',');
    if (parts.length != 8) return null;
    final frame = int.tryParse(parts[0].trim());
    if (frame == null || frame < 0) return null;
    final rawKind = parts[1].trim();
    if (rawKind.isEmpty) return null;

    double? parseDouble(String raw) {
      final value = double.tryParse(raw.trim());
      return value != null && value.isFinite && value >= 0 ? value : null;
    }

    int? parseInt(String raw) {
      final value = int.tryParse(raw.trim());
      return value != null && value >= 0 ? value : null;
    }

    return OmniFrameMetric(
      frame: frame,
      kind: OmniFrameKind.parse(rawKind),
      rawKind: rawKind,
      prefillMs: parseDouble(parts[2]),
      generateMs: parseDouble(parts[3]),
      wallMs: parseDouble(parts[4]),
      nPast: parseInt(parts[5]),
      ttsTokens: parseInt(parts[6]),
      queueMs: parseDouble(parts[7]),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is OmniFrameMetric &&
      frame == other.frame &&
      kind == other.kind &&
      rawKind == other.rawKind &&
      prefillMs == other.prefillMs &&
      generateMs == other.generateMs &&
      wallMs == other.wallMs &&
      nPast == other.nPast &&
      ttsTokens == other.ttsTokens &&
      queueMs == other.queueMs && profile == other.profile;

  @override
  int get hashCode => Object.hash(
    frame,
    kind,
    rawKind,
    prefillMs,
    generateMs,
    wallMs,
    nPast,
    ttsTokens,
    queueMs,
    profile,
  );
}

/// Actual runtime WS session state captured from engine stdout/stderr logs.
/// Distinct from launch configuration because WS session.init may override it.
class OmniSessionObservation {
  const OmniSessionObservation({
    this.sessionId,
    this.mode,
    this.fc,
    this.useTts,
    this.fcDuplex,
    this.pSpeak,
    this.lsDecision,
    this.visionTokens,
    this.visionSlices,
    this.lsMode,
    this.lsFix,
    this.lsThreshold,
    this.lsStrictUnit,
    this.lsLogProb,
    this.relayConnected = false,
  });

  final String? sessionId;
  final String? mode;
  final bool? fc;
  final bool? useTts;
  final bool? fcDuplex;
  final double? pSpeak;
  final String? lsDecision;
  final int? visionTokens;
  final int? visionSlices;
  final String? lsMode;
  final bool? lsFix;
  final double? lsThreshold;
  final bool? lsStrictUnit;
  final bool? lsLogProb;
  final bool relayConnected;

  bool get isEmpty =>
      sessionId == null &&
      mode == null &&
      fc == null &&
      useTts == null &&
      fcDuplex == null &&
      pSpeak == null &&
      lsDecision == null &&
      visionTokens == null &&
      visionSlices == null &&
      lsMode == null &&
      lsFix == null &&
      lsThreshold == null &&
      lsStrictUnit == null &&
      lsLogProb == null &&
      !relayConnected;

  OmniSessionObservation copyWith({
    String? sessionId,
    String? mode,
    bool? fc,
    bool? useTts,
    bool? fcDuplex,
    double? pSpeak,
    String? lsDecision,
    int? visionTokens,
    int? visionSlices,
    String? lsMode,
    bool? lsFix,
    double? lsThreshold,
    bool? lsStrictUnit,
    bool? lsLogProb,
    bool? relayConnected,
  }) => OmniSessionObservation(
    sessionId: sessionId ?? this.sessionId,
    mode: mode ?? this.mode,
    fc: fc ?? this.fc,
    useTts: useTts ?? this.useTts,
    fcDuplex: fcDuplex ?? this.fcDuplex,
    pSpeak: pSpeak ?? this.pSpeak,
    lsDecision: lsDecision ?? this.lsDecision,
    visionTokens: visionTokens ?? this.visionTokens,
    visionSlices: visionSlices ?? this.visionSlices,
    lsMode: lsMode ?? this.lsMode,
    lsFix: lsFix ?? this.lsFix,
    lsThreshold: lsThreshold ?? this.lsThreshold,
    lsStrictUnit: lsStrictUnit ?? this.lsStrictUnit,
    lsLogProb: lsLogProb ?? this.lsLogProb,
    relayConnected: relayConnected ?? this.relayConnected,
  );

  static final _sessionActivatedPattern = RegExp(
    r'WS /backend:\s+session\s+(\S+)\s+activated,\s+mode=(\S+),\s+fc=(\d+)',
  );
  static final _lsDecisionPattern = RegExp(
    r'WS /backend:\s+LS decision\s+mode=(\S+)\s+fix=(\d+)\s+threshold=([0-9.]+)\s+strict_unit=(\d+)\s+log_prob=(\d+)',
  );

  /// Updates an existing observation from a single complete log line.
  static OmniSessionObservation? applyLogLine(
    OmniSessionObservation? current,
    String line,
  ) {
    final activated = _sessionActivatedPattern.firstMatch(line);
    if (activated != null) {
      return (current ?? const OmniSessionObservation()).copyWith(
        sessionId: activated.group(1),
        mode: activated.group(2),
        fc: activated.group(3) != '0',
      );
    }
    final decision = _lsDecisionPattern.firstMatch(line);
    if (decision != null) {
      return (current ?? const OmniSessionObservation()).copyWith(
        lsMode: decision.group(1),
        lsFix: decision.group(2) != '0',
        lsThreshold: double.tryParse(decision.group(3)!),
        lsStrictUnit: decision.group(4) != '0',
        lsLogProb: decision.group(5) != '0',
      );
    }
    return null;
  }

  /// Updates observation from a sanitized OmniRelay event map.
  static OmniSessionObservation? applyRelayEvent(
    OmniSessionObservation? current,
    Map<String, Object?> event,
  ) {
    final type = event['type'];
    if (type == 'session.closed') {
      return const OmniSessionObservation(relayConnected: false);
    }
    final base = current ?? const OmniSessionObservation();
    var next = base;
    var changed = false;

    if (type == 'session.init') {
      final payload = event['payload'];
      if (payload is Map) {
        final mode = payload['mode'];
        final useTts = payload['use_tts'];
        final fcDuplex = payload['fc_duplex'];
        next = next.copyWith(
          mode: mode is String && mode.isNotEmpty ? mode : null,
          useTts: useTts is bool ? useTts : null,
          fcDuplex: fcDuplex is bool ? fcDuplex : null,
          relayConnected: true,
        );
        changed = true;
      }
    }

    final sessionId = event['session_id'];
    if (sessionId is String && sessionId.isNotEmpty) {
      next = next.copyWith(sessionId: sessionId, relayConnected: true);
      changed = true;
    }
    final mode = event['mode'];
    if (mode is String && mode.isNotEmpty) {
      next = next.copyWith(mode: mode, relayConnected: true);
      changed = true;
    }
    final metrics = event['metrics'];
    if (metrics is Map) {
      double? asDouble(Object? v) =>
          v is num && v.isFinite ? v.toDouble() : null;
      int? asInt(Object? v) =>
          v is num && v.isFinite && v >= 0 && v == v.roundToDouble()
          ? v.toInt()
          : null;
      final pSpeak = asDouble(metrics['p_speak']);
      final lsDecision = metrics['ls_decision'];
      final visionTokens = asInt(metrics['vision_tokens']);
      final visionSlices = asInt(metrics['vision_slices']);
      if (pSpeak != null ||
          lsDecision is String ||
          visionTokens != null ||
          visionSlices != null) {
        next = next.copyWith(
          pSpeak: pSpeak,
          lsDecision: lsDecision is String && lsDecision.isNotEmpty
              ? lsDecision
              : null,
          visionTokens: visionTokens,
          visionSlices: visionSlices,
          relayConnected: true,
        );
        changed = true;
      }
    }
    return changed ? next : null;
  }

  @override
  bool operator ==(Object other) =>
      other is OmniSessionObservation &&
      sessionId == other.sessionId &&
      mode == other.mode &&
      fc == other.fc &&
      useTts == other.useTts &&
      fcDuplex == other.fcDuplex &&
      pSpeak == other.pSpeak &&
      lsDecision == other.lsDecision &&
      visionTokens == other.visionTokens &&
      visionSlices == other.visionSlices &&
      lsMode == other.lsMode &&
      lsFix == other.lsFix &&
      lsThreshold == other.lsThreshold &&
      lsStrictUnit == other.lsStrictUnit &&
      lsLogProb == other.lsLogProb &&
      relayConnected == other.relayConnected;

  @override
  int get hashCode => Object.hash(
    sessionId,
    mode,
    fc,
    useTts,
    fcDuplex,
    pSpeak,
    lsDecision,
    visionTokens,
    visionSlices,
    lsMode,
    lsFix,
    lsThreshold,
    lsStrictUnit,
    lsLogProb,
    relayConnected,
  );
}

/// Read-only snapshot of Omni /live, per-frame metrics, config, relay, and logs.
class OmniTelemetry {
  OmniTelemetry({
    required this.launchOptions,
    this.live,
    this.liveError,
    List<OmniFrameMetric> frames = const [],
    this.metricsError,
    this.metricsSessionDir,
    this.sessionEnded = false,
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.session,
    this.assets,
    this.port,
    this.relayUri,
    List<String> nativeEndpoints = OmniDefaults.nativeEndpoints,
  }) : frames = List.unmodifiable(frames),
       nativeEndpoints = List.unmodifiable(nativeEndpoints);

  final OmniLaunchOptions launchOptions;
  final OmniLiveStatus? live;
  final String? liveError;
  final List<OmniFrameMetric> frames;
  final String? metricsError;
  final String? metricsSessionDir;
  final bool sessionEnded;
  final int inputTokens;
  final int outputTokens;
  final OmniSessionObservation? session;
  final OmniAssetLayout? assets;
  final int? port;
  final Uri? relayUri;
  final List<String> nativeEndpoints;


  OmniFrameMetric? get latestFrame => frames.isEmpty ? null : frames.last;

  bool sameAs(OmniTelemetry? other) {
    if (identical(this, other)) return true;
    if (other == null) return false;
    if (launchOptions != other.launchOptions ||
        live != other.live ||
        liveError != other.liveError ||
        metricsError != other.metricsError ||
        metricsSessionDir != other.metricsSessionDir ||
        sessionEnded != other.sessionEnded ||
        inputTokens != other.inputTokens || outputTokens != other.outputTokens ||
        session != other.session ||
        assets != other.assets ||
        port != other.port ||
        relayUri != other.relayUri ||
        frames.length != other.frames.length) {
      return false;
    }
    for (var i = 0; i < frames.length; i++) {
      if (frames[i] != other.frames[i]) return false;
    }
    return true;
  }
}

class OmniMetricsReadResult {
  OmniMetricsReadResult({
    List<OmniFrameMetric> frames = const [],
    this.sessionDirName,
    this.error,
  }) : frames = List.unmodifiable(frames);

  final List<OmniFrameMetric> frames;
  final String? sessionDirName;
  final String? error;
}

/// Bounded tail reader for `<tmpDir>/omni_ws_<pid>/<session>/metrics.csv`.
/// Guards against symlinks, traversal, partial trailing lines, and deletions.
class OmniMetricsReader {
  const OmniMetricsReader({
    this.maxTailBytes = 64 * 1024,
    this.maxFrames = 64,
  });

  final int maxTailBytes;
  final int maxFrames;

  Future<OmniMetricsReadResult> readLatest({
    required Directory privateTmpDir,
    required int pid,
  }) async {
    final String tmpCanonical;
    try {
      if (await FileSystemEntity.type(
            privateTmpDir.path,
            followLinks: false,
          ) !=
          FileSystemEntityType.directory) {
        return OmniMetricsReadResult();
      }
      tmpCanonical = await privateTmpDir.resolveSymbolicLinks();
    } on FileSystemException {
      return OmniMetricsReadResult();
    }

    final wsRoot = Directory('$tmpCanonical/omni_ws_$pid');
    final String wsCanonical;
    try {
      if (await FileSystemEntity.type(wsRoot.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        return OmniMetricsReadResult();
      }
      wsCanonical = await wsRoot.resolveSymbolicLinks();
      if (wsCanonical != '$tmpCanonical/omni_ws_$pid') {
        return OmniMetricsReadResult(error: '逐帧指标目录越界，已拒绝读取');
      }
    } on FileSystemException {
      return OmniMetricsReadResult();
    }

    ({File file, String sessionName, DateTime modified})? latest;
    try {
      await for (final entity in wsRoot.list(followLinks: false)) {
        if (await FileSystemEntity.type(entity.path, followLinks: false) !=
            FileSystemEntityType.directory) {
          continue;
        }
        final String sessionCanonical;
        try {
          sessionCanonical = await entity.resolveSymbolicLinks();
        } on FileSystemException {
          continue;
        }
        if (!sessionCanonical.startsWith('$wsCanonical/')) continue;
        final sessionName = sessionCanonical.substring(wsCanonical.length + 1);
        if (sessionName.isEmpty ||
            sessionName.contains('/') ||
            sessionName == '.' ||
            sessionName == '..') {
          continue;
        }
        final csvPath = '$sessionCanonical/metrics.csv';
        try {
          if (await FileSystemEntity.type(csvPath, followLinks: false) !=
              FileSystemEntityType.file) {
            continue;
          }
          final csvFile = File(csvPath);
          final csvCanonical = await csvFile.resolveSymbolicLinks();
          if (csvCanonical != csvPath) continue;
          final stat = await csvFile.stat();
          if (latest == null || stat.modified.isAfter(latest.modified)) {
            latest = (
              file: csvFile,
              sessionName: sessionName,
              modified: stat.modified,
            );
          }
        } on FileSystemException {
          continue;
        }
      }
    } on FileSystemException {
      return OmniMetricsReadResult();
    }

    if (latest == null) return OmniMetricsReadResult();
    return _readCsvTail(
      latest.file,
      expectedParentPrefix: '$wsCanonical/${latest.sessionName}/',
      sessionName: latest.sessionName,
    );
  }

  Future<OmniMetricsReadResult> _readCsvTail(
    File file, {
    required String expectedParentPrefix,
    required String sessionName,
  }) async {
    RandomAccessFile? handle;
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return OmniMetricsReadResult();
      }
      final canonical = await file.resolveSymbolicLinks();
      if (!canonical.startsWith(expectedParentPrefix) ||
          canonical != file.path) {
        return OmniMetricsReadResult(error: 'metrics.csv 路径越界，已拒绝读取');
      }
      handle = await file.open(mode: FileMode.read);
      final length = await handle.length();
      if (length == 0) {
        return OmniMetricsReadResult(sessionDirName: sessionName);
      }
      final headerBytes = await handle.read(length < 512 ? length : 512);
      final headerPreview = utf8.decode(headerBytes, allowMalformed: true);
      final firstNewline = headerPreview.indexOf('\n');
      final headerLine = (firstNewline >= 0
              ? headerPreview.substring(0, firstNewline)
              : headerPreview)
          .trim();
      if (headerLine != OmniDefaults.metricsHeader) {
        return OmniMetricsReadResult(
          sessionDirName: sessionName,
          error: 'metrics.csv 表头格式不匹配',
        );
      }

      final startOffset = length > maxTailBytes ? length - maxTailBytes : 0;
      await handle.setPosition(startOffset);
      final bytes = await handle.read(length - startOffset);
      if (bytes.isEmpty) {
        return OmniMetricsReadResult(sessionDirName: sessionName);
      }
      final decoded = utf8.decode(bytes, allowMalformed: true);
      final rawLines = decoded.split('\n');
      final begin = startOffset > 0 ? 1 : 0;
      // Drop the final segment (empty when trailing newline exists, partial otherwise).
      final end = rawLines.length - 1;
      if (end <= begin) {
        return OmniMetricsReadResult(sessionDirName: sessionName);
      }
      final frames = <OmniFrameMetric>[];
      for (var i = begin; i < end; i++) {
        final metric = OmniFrameMetric.tryParseCsvLine(rawLines[i]);
        if (metric != null) frames.add(metric);
      }
      final trimmedFrames = frames.length > maxFrames
          ? frames.sublist(frames.length - maxFrames)
          : frames;
      return OmniMetricsReadResult(
        frames: trimmedFrames,
        sessionDirName: sessionName,
      );
    } on PathNotFoundException {
      return OmniMetricsReadResult();
    } on FileSystemException {
      return OmniMetricsReadResult();
    } finally {
      await handle?.close();
    }
  }
}

/// Validates a linked or freshly built llama-omni-server binary (macOS arm64).
Future<LinkedLlamaInstallation> inspectLinkedOmni(
  File executable,
  EngineProcessIO io,
) async {
  final path = await executable.resolveSymbolicLinks();
  final file = File(path);
  if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file ||
      (await file.stat()).mode & 0x49 == 0) {
    throw const LlamaEngineException('请选择可执行的本机 llama-omni-server');
  }
  await for (final dependency in file.parent.list(followLinks: false)) {
    if (!dependency.path.endsWith('.dylib') &&
        !dependency.path.endsWith('.metallib')) {
      continue;
    }
    final canonical = await dependency.resolveSymbolicLinks();
    if (!canonical.startsWith('${file.parent.path}/') ||
        !await File(canonical).exists()) {
      throw const LlamaEngineException('Omni 引擎依赖路径越界或失效');
    }
  }
  final architecture = await io.run('/usr/bin/file', [
    '-b',
    path,
  ], timeout: const Duration(seconds: 10));
  if (architecture.exitCode != 0 ||
      !architecture.stdout.contains('Mach-O') ||
      !architecture.stdout.contains('arm64')) {
    throw const LlamaEngineException('Omni 引擎需要 macOS arm64 executable');
  }
  final version = await io.run(path, [
    '--version',
  ], timeout: const Duration(seconds: 60));
  if (version.exitCode != 0) {
    throw LlamaEngineException(
      'Omni 引擎 --version 探测失败（exitCode=${version.exitCode}）',
    );
  }
  final observed = '${version.stdout}\n${version.stderr}'.trim();
  final help = await io.run(path, [
    '--help',
  ], timeout: const Duration(seconds: 60));
  if (help.exitCode != 0) {
    throw LlamaEngineException(
      'Omni 引擎 --help 探测失败（exitCode=${help.exitCode}）',
    );
  }
  final flags = '${help.stdout}\n${help.stderr}';
  final fingerprints = <String, String>{
    path: await sha256FileInIsolate(path),
  };
  await for (final dependency in file.parent.list(followLinks: false)) {
    if (!dependency.path.endsWith('.dylib') &&
        !dependency.path.endsWith('.metallib')) {
      continue;
    }
    final canonical = await dependency.resolveSymbolicLinks();
    fingerprints[dependency.path] = await sha256FileInIsolate(canonical);
  }
  return LinkedLlamaInstallation(
    path: path,
    version: observed,
    fingerprints: fingerprints,
    helpOutput: flags,
    familyOverride: EngineFamily.llamaCppOmni,
  );
}
