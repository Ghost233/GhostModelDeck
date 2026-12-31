import 'dart:convert';

import 'engine_parameter_recognition.dart';
import 'engine_runtime.dart';
import 'launch_argument_text.dart';
import '../storage/model_library.dart';

enum ParameterKind {
  integer,
  decimal,
  choice,
  flag,
  toggle,
  text,
  secret,
  file,
  directory,
  list,
  tuple,
  quantity,
  duration,
}

class EngineParameterDefinition {
  const EngineParameterDefinition(
    this.name,
    this.label,
    this.group,
    this.kind, {
    this.choices = const [],
    this.valueHints = const [],
    this.initial = '',
    this.help = '',
    this.negativeFlag,
    this.managed = false,
    this.advanced = false,
  });
  final String name;
  final String label;
  final String group;
  final ParameterKind kind;
  final List<String> choices;
  final List<String> valueHints;
  final String initial;
  final String help;
  final String? negativeFlag;
  final bool managed;
  final bool advanced;

  List<String> arguments(String value) {
    if (managed || value.isEmpty) return const [];
    if (kind == ParameterKind.flag) {
      if (value != 'true' && value != 'false') {
        throw FormatException('$label 需要是开启或关闭');
      }
      return value == 'true'
          ? [name]
          : negativeFlag == null
          ? const []
          : [negativeFlag!];
    }
    if (kind == ParameterKind.tuple) {
      final entries = tupleValues(value);
      if (entries.length != valueHints.length) {
        throw FormatException('$label 需要 ${valueHints.length} 个值');
      }
      return [name, ...entries];
    }
    if (kind == ParameterKind.list) {
      // Older GMD versions exposed this Splash option as a single text value.
      if (name == '--sampling-default' && !value.startsWith('[')) {
        return [name, value];
      }
      final entries = jsonDecode(value);
      if (entries is! List || entries.any((v) => v is! String)) {
        throw FormatException('$label 需要是字符串列表');
      }
      return [
        for (final entry in entries) ...[name, entry as String],
      ];
    }
    return [name, value];
  }

  List<String> tupleValues(String value) {
    if (value.startsWith('[')) {
      final entries = jsonDecode(value);
      if (entries is! List || entries.any((entry) => entry is! String)) {
        throw FormatException('$label 需要是字符串值');
      }
      return entries.cast<String>();
    }
    return parseLaunchArgumentText(value).map((token) => token.value).toList();
  }
}

/// Labels and types for managed desktop engines. Extra observed help is included
/// as parameter items, so a known option never requires typing its CLI spelling.
class EngineParameterDefinitions {
  static const retiredSplashQuantizedFfn = '--experimental-quantized-ffn';
  static const retiredSplashOptions = {
    retiredSplashQuantizedFfn,
    '--compact-draft-head',
    '--compact-draft-capacity',
    '--compact-draft-ranking',
    '--prompt-lookup',
    '--prompt-lookup-min-match',
    '--fast-topk',
    // Non-official custom options absent from official Splash 1.9.2.
    '--ane-ffn-share',
    '--ane-ffn-minimum-rows',
    '--ane-power-reference',
    '--ane-power-recovery',
    '--ane-recovery-idle-watts',
    '--ane-recovery-max-power-percent',
    '--encoder-option-queries',
    '--encoder-submit-batch-size',
  };

  static const groupLabels = {
    'resources': '上下文与内存',
    'context': 'Omni 上下文',
    'runtime': '权重加载',
    'omni': '全双工与 WS 会话',
    'compute': '计算与设备',
    'cache': '缓存与磁盘',
    'draft': '草稿模型',
    'lookup': '推测与采样优化',
    'limits': '服务请求限制',
    'thinking': '服务思考默认值',
    'network': '访问与 Web',
    'samplingDefaults': '服务启动采样默认值',
    'extra': '其他引擎参数',
    'managed': '软件管理字段',
  };

  static const splashModernOptions = {
    '--ple-file-cache',
    '--expert-file-cache',
    '--decode-gap',
    '--cached-states',
    '--cache-history-spacing',
    '--sampling-default',
    '--reasoning-effort',
    '--strict-thinking',
    '--chat-template-file',
    '--shutdown-timeout',
    '--max-concurrent-requests',
    '--gpu-share',
    '--recalibrate-ane',
    '--loop-adapter',
  };

  static const splash = <EngineParameterDefinition>[
    EngineParameterDefinition(
      '--max-context',
      '最大上下文',
      'resources',
      ParameterKind.quantity,
      initial: 'auto',
      help: 'auto 或正整数，可选 K（1024 token）或 M（1000000 token）。上限由引擎版本和模型决定。支持 YaRN 的模型超过原生窗口会启用静态缩放，影响所有长度的回答；仅在需要时增大。',
    ),
    EngineParameterDefinition(
      '--max-memory',
      '最大内存',
      'resources',
      ParameterKind.quantity,
      initial: 'auto',
      help: 'auto 或容量，如 28G、2.5G；单位按 1024 换算，只能降低原生自动预算。',
    ),
    EngineParameterDefinition(
      '--ple-memory',
      'PLE 表缓存预算',
      'resources',
      ParameterKind.quantity,
      initial: 'auto',
      help: '适用于带 PLE 表的模型。Splash 1.6.1 起，auto 使用 SSD 行缓存，上限约 237 MiB，内存紧张时降低。指定容量使用固定预算；off 将整张表加载进内存，可能占用数十 GB。',
    ),
    EngineParameterDefinition(
      '--ple-file-cache',
      'PLE 系统文件缓存',
      'resources',
      ParameterKind.toggle,
      choices: ['on', 'off'],
      initial: 'off',
      help: '适用于流式读取 PLE 表的 MLX 模型。开启后，macOS 可缓存表的量化缩放和偏置，减少行缓存未命中时的 SSD 读取。系统文件缓存独立于 --max-memory，并可在内存紧张时回收。默认关闭，GGUF 的 PLE 读取方式不受影响。',
    ),
    EngineParameterDefinition(
      '--expert-file-cache',
      '专家权重文件缓存',
      'resources',
      ParameterKind.choice,
      choices: ['off', 'on'],
      initial: 'off',
      help:
          '默认关闭。开启后，内存压力正常时 macOS 可缓存流式专家权重，减少重复读取 SSD。缓存可回收，不计入 --max-memory。',
    ),
    EngineParameterDefinition(
      '--expert-memory',
      'MoE 专家缓存预算',
      'resources',
      ParameterKind.quantity,
      initial: 'auto',
      help: 'auto 在内存允许时加载全部专家，否则使用可伸缩缓存，并在请求或其他应用需要内存时归还。指定容量固定预算；off 加载全部专家。',
    ),
    EngineParameterDefinition(
      '--sparse-kv-memory',
      '稀疏 KV 缓存预算',
      'resources',
      ParameterKind.quantity,
      initial: 'auto',
      help: '用于 Qwen3.8-Flash-Next 等块稀疏模型，从 SSD 读取 KV 块的内存缓存。auto 使用原生最低预算；指定容量不能低于该下限。',
    ),
    EngineParameterDefinition(
      '--moe-memory-pressure',
      'MoE 内存自动调节',
      'resources',
      ParameterKind.toggle,
      choices: ['on', 'off'],
      initial: 'off',
      help: '旧版自定义引擎的开关。1.6 统一内存规划已由 expert-memory auto 自动调节，不再需要此参数。',
    ),
    EngineParameterDefinition(
      '--host-memory-reserve',
      'MoE 系统内存预留',
      'resources',
      ParameterKind.quantity,
      initial: 'auto',
      help: '旧版自定义引擎的系统预留值；1.6 统一内存规划不再提供此参数。',
    ),
    EngineParameterDefinition(
      '--kv-format',
      'KV 缓存格式',
      'resources',
      ParameterKind.choice,
      choices: ['int8', 'bf16', 'nvfp4', 'q4_gs32_zpf16'],
      help: '官方默认 int8，bf16 约占两倍内存；nvfp4 仅适用于 Qwen4-35B-A3B，q4_gs32_zpf16 仅适用于 Muse Glimmer，后两者以当前引擎帮助支持为准。',
    ),
    EngineParameterDefinition(
      '--activations',
      '激活精度',
      'compute',
      ParameterKind.choice,
      choices: ['auto', 'bf16'],
      initial: 'auto',
      help: '官方可选 auto 或 bf16。auto 在 M5 及更新芯片的受支持 GPU 路径使用 INT8，其余保持 BF16；bf16 始终使用 BF16。不设置时由引擎按模型选择默认。',
    ),
    EngineParameterDefinition(
      '--weights',
      '权重加载方式',
      'resources',
      ParameterKind.choice,
      choices: ['original', 'auto'],
      initial: 'original',
      help: 'Splash 1.7.4 起支持。original 按权重文件的原始格式加载；auto 把 16 位投影装成 Q8_0，占用更少内存，可能略微影响精度。持久缓存按加载方式区分，切换后首次请求会重新建立缓存。',
    ),
    EngineParameterDefinition(
      '--state-format',
      '循环状态格式',
      'resources',
      ParameterKind.choice,
      choices: ['fp32', 'bf16'],
      initial: 'fp32',
      help: '设置 GDN 循环状态的存储格式。继承引擎默认时使用 FP32。',
    ),
    EngineParameterDefinition(
      '--idle-release',
      '空闲释放时长',
      'resources',
      ParameterKind.duration,
      initial: '10m',
      help: '默认 10m。空闲达到设定时长后，Splash 会释放模型权重。下一条请求会自动重新加载权重，首 token 可能更慢。支持正时长（如 90s、5m、1h）和 off（关闭自动释放）。',
    ),
    EngineParameterDefinition(
      '--cached-states',
      '缓存循环状态精度',
      'cache',
      ParameterKind.choice,
      choices: ['int8', 'exact'],
      initial: 'int8',
      help: 'Splash 1.7 起默认用 INT8 压缩缓存中的 GDN 循环状态。exact 保留 --state-format 的原始精度。仅适用于有循环状态的模型。',
    ),
    EngineParameterDefinition(
      '--max-cache-disk',
      '磁盘缓存容量',
      'cache',
      ParameterKind.quantity,
      initial: 'auto',
      help: 'auto、0（关闭）或容量。',
    ),
    EngineParameterDefinition(
      '--max-cache-disk-writes',
      '每日缓存写入预算',
      'cache',
      ParameterKind.quantity,
      initial: '0',
      help: '0 表示不限；其余为每日容量。',
    ),
    EngineParameterDefinition(
      '--persistent-cache',
      '持久缓存',
      'cache',
      ParameterKind.flag,
      initial: 'false',
    ),
    EngineParameterDefinition(
      '--cache-history-spacing',
      'SSD 历史缓存间隔',
      'cache',
      ParameterKind.quantity,
      initial: '8K',
      help: '默认 8K，最小 4K。间隔越小，编辑或重新生成较早的轮次时重算越少，SSD 写入越多。需要启用 SSD 缓存。',
    ),
    EngineParameterDefinition(
      '--cache-dir',
      '持久缓存目录',
      'managed',
      ParameterKind.directory,
      managed: true,
      help: '启用持久缓存后由 GMD 分配实例缓存目录。',
    ),
    EngineParameterDefinition(
      '--queue-size',
      '同时接纳请求数',
      'limits',
      ParameterKind.integer,
      initial: '32',
      help: '包含运行和等待的请求；超过此数量返回 503。不是原生推理并发槽数。',
    ),
    EngineParameterDefinition(
      '--max-request-size',
      '请求体上限',
      'limits',
      ParameterKind.quantity,
      initial: '128M',
    ),
    EngineParameterDefinition(
      '--max-image-pixels',
      '单图最大像素',
      'limits',
      ParameterKind.integer,
      initial: '4194304',
      help: '65536–4194304。',
    ),
    EngineParameterDefinition(
      '--request-timeout',
      '服务请求时限',
      'limits',
      ParameterKind.duration,
      help: '留空不设服务时限；指定正时长后，从排队开始计时，超时返回 504。支持秒或 s、m、h。',
    ),
    EngineParameterDefinition(
      '--shutdown-timeout',
      '停止服务等待时长',
      'limits',
      ParameterKind.duration,
      initial: '5s',
      advanced: true,
      help: '停止服务时等待运行中的请求结束，默认 5 秒、最多 15 秒。关闭时立即结束；新请求和排队请求返回 503。',
    ),
    EngineParameterDefinition(
      '--max-concurrent-requests',
      '推理并发槽位',
      'limits',
      ParameterKind.integer,
      initial: '4',
      help: '同时执行推理的请求数，可设 1–8，默认 4。增加槽位会占用更多内存，单个请求可能变慢。',
    ),
    EngineParameterDefinition(
      '--decode-gap',
      '解码间隔上限（毫秒）',
      'limits',
      ParameterKind.integer,
      initial: '500',
      help: '范围 1–30000，默认 500。其他请求正在解码时，限制单次预填充时长。调低可让输出更平滑，但会减慢预填充。',
    ),
    EngineParameterDefinition(
      '--decode-share',
      '解码调度份额',
      'limits',
      ParameterKind.decimal,
      initial: '0.5',
      help: '其他请求正在解码时，每单位预填充时间应分配的解码时间。可为任意非负数；0 表示各交替执行一条命令。',
    ),
    EngineParameterDefinition(
      '--gpu-share',
      'GPU 占空比',
      'compute',
      ParameterKind.integer,
      initial: '100',
      help: 'GPU 持续工作时间占比，整数 50–100，默认 100（不停顿）。低于 100 时每次 prefill/decode 命令按 time × (100 / PERCENT − 1) 累计停顿，满 50 ms 后等待以降低功耗与风扇转速（生成相应变慢）。运行期可通过 POST /v1/gpu-share 传 {"percent": 整数} 调整。',
    ),
    EngineParameterDefinition(
      '--disable-ane',
      '使用 Neural Engine',
      'compute',
      ParameterKind.flag,
      initial: 'false',
    ),
    EngineParameterDefinition(
      '--recalibrate-ane',
      '重新校准 Neural Engine',
      'compute',
      ParameterKind.flag,
      advanced: true,
      help: '启动时重新测量长提示词的 Neural Engine 分担比例。需要启用 Neural Engine。',
    ),
    EngineParameterDefinition(
      '--allow-idle-sleep',
      '允许请求期间自动睡眠',
      'compute',
      ParameterKind.flag,
      initial: 'false',
      advanced: true,
      help: '默认在请求执行期间阻止 Mac 自动睡眠；开启后允许系统睡眠，屏幕休眠不受此开关影响。',
    ),
    EngineParameterDefinition(
      '--verify-rows',
      '草稿验证行数',
      'lookup',
      ParameterKind.choice,
      choices: ['auto', 'all'],
      initial: 'auto',
      help: 'Splash 1.7 起，auto 根据启动时实测的成本选择每轮验证行数。all 验证所有候选；相同条件下需复现 greedy 或固定 seed 输出时使用。',
    ),
    EngineParameterDefinition(
      '--loop-adapter',
      'Qwen4 循环适配器',
      'compute',
      ParameterKind.directory,
      advanced: true,
      help: '用于 Qwen4-35B-A3B。选择包含 loop_adapter_mlx.json 和 loop_adapter_mlx.safetensors 的目录，或输入 OWNER/REPO:FOLDER 由 Splash 在启动时下载。',
    ),
    EngineParameterDefinition(
      '--allowed-host',
      '附加允许主机',
      'network',
      ParameterKind.list,
    ),
    EngineParameterDefinition(
      '--allowed-origin',
      '允许来源',
      'network',
      ParameterKind.list,
    ),
    EngineParameterDefinition(
      '--api-key',
      '引擎 API 密钥',
      'network',
      ParameterKind.secret,
    ),
    EngineParameterDefinition(
      '--no-webui',
      '内置 Web UI',
      'network',
      ParameterKind.flag,
      help: '默认关闭，可手动开启。模型 API 仍可用。',
    ),
    EngineParameterDefinition(
      '--chat-template',
      '聊天模板文件',
      'thinking',
      ParameterKind.file,
      advanced: true,
      help: '在内存中覆盖聊天模板；分词器仍来自锁定的模型目录，下次启动生效。',
    ),
    EngineParameterDefinition(
      '--chat-template-file',
      '聊天模板文件',
      'thinking',
      ParameterKind.file,
      help: '选择本地 Jinja 模板替换模型自带模板。引擎会在启动时验证模板。',
    ),
    EngineParameterDefinition(
      '--serve-record',
      '服务诊断记录文件',
      'extra',
      ParameterKind.file,
      advanced: true,
      help: '可选的本地服务启动与失败诊断记录路径，下次启动生效。',
    ),
    EngineParameterDefinition(
      '--default-reasoning-effort',
      '服务默认思考强度',
      'thinking',
      ParameterKind.choice,
      choices: ['none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max'],
      help: '下次启动生效；留空使用当前引擎默认来源，实例请求可单独覆盖。',
    ),
    EngineParameterDefinition(
      '--reasoning-effort',
      '强制思考强度',
      'thinking',
      ParameterKind.choice,
      choices: ['none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max'],
      help: '覆盖 Chat、Responses 和 Messages 请求的思考强度。none 关闭思考，与 --default-reasoning-effort 互斥。',
    ),
    EngineParameterDefinition(
      '--thinking-token-budget',
      '服务默认思考预算',
      'thinking',
      ParameterKind.integer,
      help: '非负整数，供没有指定预算的请求使用。Splash 1.8.0 也支持自行开启思考的模型，如 Inkling 2 和 Flint。留空继承引擎设置。',
    ),
    EngineParameterDefinition(
      '--thinking-end-text',
      '思考结束文字',
      'thinking',
      ParameterKind.text,
      help: '预算耗尽时插入。分词后须为 1–64 token，最后一个 token 须是所用模型的思考结束标记，例如 Qwen 的 </think>。',
    ),
    EngineParameterDefinition(
      '--strict-thinking',
      '严格思考',
      'thinking',
      ParameterKind.flag,
      help: '阻止停止 token 在思考尚未闭合时提前结束输出。建议配合输出上限或思考预算。开启时传入参数；继承或关闭时沿用 Splash 的环境配置，未配置则默认关闭。',
    ),
    EngineParameterDefinition(
      '--sampling-default',
      '服务启动采样默认值',
      'samplingDefaults',
      ParameterKind.list,
      help: '按名称=数值逐项添加，如 temperature=0.6。仅供未指定该项的请求使用。支持 temperature、top_p、top_k、presence_penalty、frequency_penalty、repetition_penalty、min_p。',
    ),
    EngineParameterDefinition(
      '--host',
      '私有监听地址',
      'managed',
      ParameterKind.text,
      managed: true,
    ),
    EngineParameterDefinition(
      '--port',
      '私有监听端口',
      'managed',
      ParameterKind.integer,
      managed: true,
    ),
    EngineParameterDefinition(
      '--served-model-name',
      '服务模型标识',
      'managed',
      ParameterKind.text,
      managed: true,
    ),
    EngineParameterDefinition(
      '--announce-served-name',
      '响应模型身份',
      'managed',
      ParameterKind.flag,
      managed: true,
    ),
    EngineParameterDefinition(
      '--model',
      '目标模型身份',
      'managed',
      ParameterKind.text,
      managed: true,
    ),
    EngineParameterDefinition(
      '--tokenizer',
      '分词器目录',
      'managed',
      ParameterKind.directory,
      managed: true,
    ),
    EngineParameterDefinition(
      '--binary',
      '原生程序',
      'managed',
      ParameterKind.file,
      managed: true,
    ),
  ];

  static const llama = <EngineParameterDefinition>[
    EngineParameterDefinition(
      '--no-webui',
      '内置 Web UI',
      'network',
      ParameterKind.flag,
      help: '默认关闭，可手动开启。模型 API 仍可用。',
    ),
    EngineParameterDefinition(
      '--reasoning',
      '服务模板思考模式',
      'thinking',
      ParameterKind.choice,
      choices: ['on', 'off', 'auto'],
      help: '下次启动生效；auto 按模板判断，请求模板开关可覆盖。',
    ),
    EngineParameterDefinition(
      '--reasoning-effort',
      '服务默认思考强度',
      'thinking',
      ParameterKind.choice,
      choices: [
        'default',
        'none',
        'minimal',
        'low',
        'medium',
        'high',
        'xhigh',
        'max',
      ],
      help: '下次启动生效；default 保留模板默认。实际支持取决于模板。',
    ),
    EngineParameterDefinition(
      '--reasoning-budget',
      '服务默认思考预算',
      'thinking',
      ParameterKind.integer,
      help: '下次启动生效；-1 不限，0 立即结束思考，正整数限制 token。请求预算 -1 继承本服务预算。',
    ),
    EngineParameterDefinition(
      '--reasoning-preserve',
      '服务保留历史思考',
      'thinking',
      ParameterKind.flag,
      negativeFlag: '--no-reasoning-preserve',
      help: '下次启动生效；需要模板支持 preserve_reasoning 能力。',
    ),
    EngineParameterDefinition(
      '--ctx-size',
      '上下文大小',
      'resources',
      ParameterKind.integer,
      initial: '4096',
    ),
    EngineParameterDefinition(
      '--batch-size',
      '批量大小',
      'resources',
      ParameterKind.integer,
      initial: '4096',
    ),
    EngineParameterDefinition(
      '--ubatch-size',
      '微批量大小',
      'resources',
      ParameterKind.integer,
      initial: '4096',
    ),
    EngineParameterDefinition(
      '--parallel',
      '推理并发槽位',
      'resources',
      ParameterKind.integer,
      initial: '1',
    ),
    EngineParameterDefinition(
      '--n-gpu-layers',
      'GPU 层数',
      'resources',
      ParameterKind.text,
      choices: ['auto', 'all', '0'],
      initial: '99',
      help: '自动、全部或指定整数层数。',
    ),
    EngineParameterDefinition(
      '--device',
      '计算设备',
      'compute',
      ParameterKind.choice,
      choices: ['MTL0', 'none'],
      initial: 'MTL0',
      help: 'Metal MTL0 或 CPU；其他实际设备可从当前帮助中识别。',
    ),
    EngineParameterDefinition(
      '--threads',
      'CPU 生成线程',
      'compute',
      ParameterKind.integer,
    ),
    EngineParameterDefinition(
      '--threads-batch',
      'CPU 批处理线程',
      'compute',
      ParameterKind.integer,
    ),
    EngineParameterDefinition(
      '--flash-attn',
      'Flash Attention',
      'compute',
      ParameterKind.choice,
      choices: ['auto', 'on', 'off'],
    ),
    EngineParameterDefinition(
      '--cache-type-k',
      'K 缓存类型',
      'cache',
      ParameterKind.choice,
      choices: [
        'f32',
        'f16',
        'bf16',
        'q8_0',
        'q4_0',
        'q4_1',
        'iq4_nl',
        'q5_0',
        'q5_1',
      ],
    ),
    EngineParameterDefinition(
      '--cache-type-v',
      'V 缓存类型',
      'cache',
      ParameterKind.choice,
      choices: [
        'f32',
        'f16',
        'bf16',
        'q8_0',
        'q4_0',
        'q4_1',
        'iq4_nl',
        'q5_0',
        'q5_1',
      ],
    ),
    EngineParameterDefinition(
      '--mmap',
      '内存映射',
      'resources',
      ParameterKind.flag,
      negativeFlag: '--no-mmap',
    ),
    EngineParameterDefinition(
      '--mlock',
      '锁定权重内存',
      'resources',
      ParameterKind.flag,
    ),
    EngineParameterDefinition(
      '--context-shift',
      '原生上下文移位',
      'resources',
      ParameterKind.flag,
      negativeFlag: '--no-context-shift',
      help: '原生 token 移位；不等同于按完整消息裁剪。',
    ),
    EngineParameterDefinition(
      '--temp',
      '服务启动默认温度',
      'samplingDefaults',
      ParameterKind.decimal,
    ),
    EngineParameterDefinition(
      '--top-k',
      '服务启动默认 Top K',
      'samplingDefaults',
      ParameterKind.integer,
    ),
    EngineParameterDefinition(
      '--top-p',
      '服务启动默认 Top P',
      'samplingDefaults',
      ParameterKind.decimal,
    ),
    EngineParameterDefinition(
      '--min-p',
      '服务启动默认 Min P',
      'samplingDefaults',
      ParameterKind.decimal,
    ),
    EngineParameterDefinition(
      '--repeat-penalty',
      '服务启动默认重复惩罚',
      'samplingDefaults',
      ParameterKind.decimal,
    ),
    EngineParameterDefinition(
      '--presence-penalty',
      '服务启动默认存在惩罚',
      'samplingDefaults',
      ParameterKind.decimal,
    ),
    EngineParameterDefinition(
      '--frequency-penalty',
      '服务启动默认频率惩罚',
      'samplingDefaults',
      ParameterKind.decimal,
    ),
    EngineParameterDefinition(
      '--seed',
      '服务启动默认种子',
      'samplingDefaults',
      ParameterKind.integer,
    ),
    EngineParameterDefinition(
      '--predict',
      '服务启动默认生成上限',
      'samplingDefaults',
      ParameterKind.integer,
    ),
    EngineParameterDefinition(
      '--spec-draft-n-max',
      '最大草稿 token',
      'draft',
      ParameterKind.integer,
      initial: '3',
    ),
    EngineParameterDefinition(
      '--spec-draft-n-min',
      '最小草稿 token',
      'draft',
      ParameterKind.integer,
      initial: '0',
    ),
    EngineParameterDefinition(
      '--spec-draft-p-min',
      '草稿概率阈值',
      'draft',
      ParameterKind.decimal,
      initial: '0',
    ),
    EngineParameterDefinition(
      '--spec-draft-ngl',
      '草稿 GPU 层数',
      'draft',
      ParameterKind.text,
      choices: ['auto', 'all', '0'],
      initial: 'auto',
    ),
    EngineParameterDefinition(
      '--spec-draft-device',
      '草稿计算设备',
      'draft',
      ParameterKind.choice,
      choices: ['MTL0', 'none'],
      advanced: true,
      help: '未设置时跟随目标模型。',
    ),
    EngineParameterDefinition(
      '--spec-draft-threads',
      '草稿生成线程',
      'draft',
      ParameterKind.integer,
      advanced: true,
    ),
    EngineParameterDefinition(
      '--spec-draft-threads-batch',
      '草稿批处理线程',
      'draft',
      ParameterKind.integer,
      advanced: true,
    ),
    EngineParameterDefinition(
      '--spec-draft-type-k',
      '草稿 K 缓存类型',
      'draft',
      ParameterKind.choice,
      choices: [
        'f32',
        'f16',
        'bf16',
        'q8_0',
        'q4_0',
        'q4_1',
        'iq4_nl',
        'q5_0',
        'q5_1',
      ],
      advanced: true,
    ),
    EngineParameterDefinition(
      '--spec-draft-type-v',
      '草稿 V 缓存类型',
      'draft',
      ParameterKind.choice,
      choices: [
        'f32',
        'f16',
        'bf16',
        'q8_0',
        'q4_0',
        'q4_1',
        'iq4_nl',
        'q5_0',
        'q5_1',
      ],
      advanced: true,
    ),
    EngineParameterDefinition(
      '--spec-draft-sampling',
      '草稿采样方式',
      'draft',
      ParameterKind.choice,
      choices: ['greedy', 'probabilistic'],
      advanced: true,
      help: '由当前版本帮助核对支持情况。',
    ),
    EngineParameterDefinition(
      '--spec-draft-backend-sampling',
      '草稿后端采样',
      'draft',
      ParameterKind.flag,
      negativeFlag: '--no-spec-draft-backend-sampling',
      advanced: true,
    ),
    EngineParameterDefinition(
      '--model',
      '目标模型文件',
      'managed',
      ParameterKind.file,
      managed: true,
    ),
    EngineParameterDefinition(
      '--spec-draft-model',
      '草稿模型文件',
      'managed',
      ParameterKind.file,
      managed: true,
    ),
    EngineParameterDefinition(
      '--spec-type',
      'ngram 推测模式',
      'lookup',
      ParameterKind.choice,
      choices: [
        'none',
        'ngram-simple',
        'ngram-map-k',
        'ngram-map-k4v',
        'ngram-mod',
        'ngram-cache',
      ],
      initial: 'none',
      help: '草稿开启时本次不激活 ngram，保存的选择保留。',
    ),
    EngineParameterDefinition(
      '--spec-default',
      'ngram 快捷模式',
      'managed',
      ParameterKind.flag,
      managed: true,
      help: '通过 ngram 模式选择配置。',
    ),
    EngineParameterDefinition(
      '--alias',
      '模型标识',
      'managed',
      ParameterKind.text,
      managed: true,
    ),
    EngineParameterDefinition(
      '--host',
      '私有监听地址',
      'managed',
      ParameterKind.text,
      managed: true,
    ),
    EngineParameterDefinition(
      '--port',
      '私有监听端口',
      'managed',
      ParameterKind.integer,
      managed: true,
    ),
  ];

  static const omlx = <EngineParameterDefinition>[
    EngineParameterDefinition(
      '--max-concurrent-requests',
      '最大并发请求数',
      'resources',
      ParameterKind.integer,
    ),
    EngineParameterDefinition(
      '--memory-guard',
      '内存保护级别',
      'resources',
      ParameterKind.choice,
      choices: ['off', 'safe', 'balanced', 'aggressive'],
    ),
    EngineParameterDefinition(
      '--hot-cache-max-size',
      '内存缓存上限',
      'cache',
      ParameterKind.quantity,
    ),
  ];

  static const ghostAneEmbed = [
    EngineParameterDefinition(
      '--model',
      '模型路径',
      'resources',
      ParameterKind.file,
      managed: true,
    ),
    EngineParameterDefinition(
      '--alias',
      '服务模型标识',
      'resources',
      ParameterKind.text,
      managed: true,
    ),
    EngineParameterDefinition(
      '--host',
      '监听地址',
      'resources',
      ParameterKind.text,
      managed: true,
    ),
    EngineParameterDefinition(
      '--port',
      '监听端口',
      'resources',
      ParameterKind.integer,
      managed: true,
    ),
    EngineParameterDefinition(
      '--embedding',
      '嵌入服务',
      'resources',
      ParameterKind.flag,
      managed: true,
    ),
    EngineParameterDefinition(
      '--metrics',
      '运行指标',
      'resources',
      ParameterKind.flag,
      managed: true,
    ),
    EngineParameterDefinition(
      '--ctx-size',
      '上下文长度',
      'resources',
      ParameterKind.integer,
      help: '留空或 0 使用模型上限',
    ),
    EngineParameterDefinition(
      '--parallel',
      '推理并发',
      'resources',
      ParameterKind.integer,
      help: '1–64，留空使用引擎默认值',
    ),
    EngineParameterDefinition(
      '--timeout',
      'HTTP 超时（秒）',
      'resources',
      ParameterKind.integer,
    ),
    EngineParameterDefinition(
      '--allow-truncate',
      '允许截断超长文本',
      'resources',
      ParameterKind.flag,
    ),
    EngineParameterDefinition(
      '--pooling',
      '池化方式',
      'resources',
      ParameterKind.choice,
      choices: ['mean', 'cls', 'last'],
      help: '按所选模型支持的池化方式设置',
    ),
    EngineParameterDefinition(
      '--ane-quant',
      'ANE 量化档位',
      'compute',
      ParameterKind.choice,
      choices: ['original', 'fp16', 'auto', 'w8a16', 'w8a8', 'w4a16'],
    ),
    EngineParameterDefinition(
      '--ane-quant-records',
      '自动量化记录',
      'compute',
      ParameterKind.file,
    ),
    EngineParameterDefinition(
      '--cache-dir',
      '编译与权重缓存',
      'compute',
      ParameterKind.directory,
    ),
    EngineParameterDefinition(
      '--mmproj',
      '视觉或媒体配套资源',
      'compute',
      ParameterKind.text,
      help: '引擎接受的文件或目录',
    ),
    EngineParameterDefinition(
      '--audio-mmproj',
      'WeMM GGUF 音频配套资源',
      'compute',
      ParameterKind.file,
    ),
    EngineParameterDefinition(
      '--preload-modalities',
      '预加载媒体塔',
      'compute',
      ParameterKind.flag,
    ),
    EngineParameterDefinition(
      '--modality-idle-timeout',
      '媒体塔空闲卸载（秒）',
      'compute',
      ParameterKind.integer,
    ),
    EngineParameterDefinition(
      '--api-key',
      '服务鉴权密钥',
      'network',
      ParameterKind.secret,
    ),
    EngineParameterDefinition(
      '--api-key-file',
      '服务鉴权密钥文件',
      'network',
      ParameterKind.file,
    ),
  ];

  /// OpenBMB/llama.cpp-omni launch flags and optional WS session.init overrides.
  /// The --omni-* entries are NOT llama-omni-server CLI options: they are
  /// consumed by GMD or sent through omni_init or WS session.init.
  static const omni = <EngineParameterDefinition>[
    EngineParameterDefinition(
      '--ctx-size',
      '上下文长度',
      'context',
      ParameterKind.integer,
      initial: '131072',
      help: '默认 128K，缩短上下文可以减少 KV 缓存。',
    ),
    EngineParameterDefinition(
      '--omni-weight-loading',
      '权重加载方式',
      'runtime',
      ParameterKind.choice,
      choices: ['auto', 'les', 'mmap'],
      initial: 'auto',
      help: '自动按 GGUF 的 les.moe.layout 识别。LES 从 SSD 按需读取专家权重。全双工和语音输出可独立设置。',
    ),
    EngineParameterDefinition(
      '--omni-memory-guard',
      '5 GB 内存目标保护',
      'runtime',
      ParameterKind.flag,
      initial: 'false',
      help: '默认关闭以启用 LES 预取和缓存。开启时建议将驻留窗口设为 8，禁用额外预取，达到 4 GB 时提前停止，无法保证瞬时占用低于 5 GB。',
    ),
    EngineParameterDefinition(
      '--moe-slot-bank',
      'LES 专家槽位',
      'runtime',
      ParameterKind.integer,
      initial: '256',
      help: '跨层共享 256 个槽位。减小可降低内存占用，但会增加预填充读取量。',
    ),
    EngineParameterDefinition(
      '--moe-decode-window',
      'LES 解码驻留窗口',
      'runtime',
      ParameterKind.integer,
      initial: '48',
      help: '每层默认保留 48 个专家。设为 0 时只用共享槽位，调高会增加内存占用。',
    ),
    EngineParameterDefinition(
      '--cache-type-k',
      'K 缓存类型',
      'context',
      ParameterKind.choice,
      choices: ['q4_0', 'q8_0', 'f16'],
      initial: 'q4_0',
    ),
    EngineParameterDefinition(
      '--cache-type-v',
      'V 缓存类型',
      'context',
      ParameterKind.choice,
      choices: ['q4_0', 'q8_0', 'f16'],
      initial: 'q4_0',
      help: '量化 V 缓存需要启用 Flash Attention。',
    ),
    EngineParameterDefinition(
      '--flash-attn',
      'Flash Attention',
      'context',
      ParameterKind.choice,
      choices: ['on', 'auto', 'off'],
      initial: 'on',
    ),
    EngineParameterDefinition(
      '--gpu-layers',
      'GPU 层数',
      'runtime',
      ParameterKind.integer,
      initial: '99',
      advanced: true,
    ),
    EngineParameterDefinition(
      '--batch-size',
      '批量大小',
      'runtime',
      ParameterKind.integer,
      initial: '2048',
      advanced: true,
    ),
    EngineParameterDefinition(
      '--ubatch-size',
      '微批量大小',
      'runtime',
      ParameterKind.integer,
      initial: '512',
      advanced: true,
    ),
    EngineParameterDefinition(
      '--threads',
      'CPU 线程',
      'runtime',
      ParameterKind.integer,
      initial: '4',
      advanced: true,
    ),
    EngineParameterDefinition(
      '--seed',
      '随机种子',
      'runtime',
      ParameterKind.integer,
      initial: '123',
      advanced: true,
    ),
    EngineParameterDefinition(
      '--omni-media-type',
      '媒体类型 media_type',
      'omni',
      ParameterKind.choice,
      choices: ['0', '1', '2'],
      initial: '2',
      help: '用于 omni_init 的 media_type；2=全模态（默认），0/1 为其他媒体模式。',
    ),
    EngineParameterDefinition(
      '--omni-duplex-mode',
      '全双工模式 duplex_mode',
      'omni',
      ParameterKind.flag,
      initial: 'true',
      help: '用于 omni_init 的启动默认值；WS session.init 可覆盖。',
    ),
    EngineParameterDefinition(
      '--omni-use-tts',
      '启用 TTS 输出 use_tts',
      'omni',
      ParameterKind.flag,
      initial: 'false',
      help: '用于 omni_init；仅控制 TTS 输出，不改变文本推理；WS session.init 可覆盖。',
    ),
    EngineParameterDefinition(
      '--omni-fc-mode',
      'FC 模式 fc_mode',
      'omni',
      ParameterKind.flag,
      initial: 'false',
      help: '用于 omni_init 的默认值；WS session.init 可覆盖。',
    ),
    EngineParameterDefinition(
      '--omni-vision-backend',
      '视觉后端 vision_backend',
      'omni',
      ParameterKind.text,
      initial: 'metal',
      help: '用于 omni_init；默认 metal。',
    ),
    EngineParameterDefinition(
      '--omni-tts-gpu-layers',
      'TTS GPU 层数 tts_gpu_layers',
      'omni',
      ParameterKind.integer,
      initial: '100',
      help: '用于 omni_init；默认 100。',
    ),
    EngineParameterDefinition(
      '--omni-token2wav-device',
      'Token2Wav 设备 token2wav_device',
      'omni',
      ParameterKind.text,
      initial: 'gpu:0',
      help: '用于 omni_init；默认 gpu:0。',
    ),
    EngineParameterDefinition(
      '--omni-ls-decision-mode',
      '听说决策模式 ls_decision_mode',
      'omni',
      ParameterKind.choice,
      choices: ['legacy', 'binary'],
      advanced: true,
      help: '可选 WS session.init 配置；留空沿用引擎默认。不进入 CLI。',
    ),
    EngineParameterDefinition(
      '--omni-speak-threshold',
      '听说判定阈值 speak_threshold',
      'omni',
      ParameterKind.decimal,
      advanced: true,
      help: '可选 WS session.init 配置；严格 (0,1) 小数，留空沿用引擎默认。不进入 CLI。',
    ),
    EngineParameterDefinition(
      '--omni-ls-strict-unit',
      '严格单元 ls_strict_unit',
      'omni',
      ParameterKind.choice,
      choices: ['true', 'false'],
      advanced: true,
      help: '可选 WS session.init 配置；留空沿用引擎默认。不进入 CLI。',
    ),
    EngineParameterDefinition(
      '--omni-ls-log-prob',
      '输出 log_prob',
      'omni',
      ParameterKind.choice,
      choices: ['true', 'false'],
      advanced: true,
      help: '可选 WS session.init 配置；留空沿用引擎默认。不进入 CLI。',
    ),
    EngineParameterDefinition(
      '--omni-sliding-window-mode',
      '窗口策略 sliding_window_mode',
      'omni',
      ParameterKind.choice,
      choices: ['capacity', 'off', 'basic', 'kv_surgery', 'context'],
      advanced: true,
      help: '可选 WS session.init 配置；FC 开启时仅允许 kv_surgery 或 capacity。留空沿用引擎默认。不进入 CLI。',
    ),
    EngineParameterDefinition(
      '--omni-max-slice-nums',
      '最大切片数 max_slice_nums',
      'omni',
      ParameterKind.integer,
      advanced: true,
      help: '可选 WS session.init 配置；1..9 整数，留空沿用引擎默认。不进入 CLI。',
    ),
    EngineParameterDefinition(
      '--model',
      '目标模型文件',
      'managed',
      ParameterKind.file,
      managed: true,
    ),
    EngineParameterDefinition(
      '--host',
      '私有监听地址',
      'managed',
      ParameterKind.text,
      managed: true,
    ),
    EngineParameterDefinition(
      '--port',
      '私有监听端口',
      'managed',
      ParameterKind.integer,
      managed: true,
    ),
  ];

  static List<EngineParameterDefinition> known(EngineFamily family) =>
      switch (family) {
        EngineFamily.llamaCpp => llama,
        EngineFamily.splash => splash,
        EngineFamily.omlx => omlx,
        EngineFamily.ghostAneEmbed => ghostAneEmbed,
        EngineFamily.llamaCppOmni => omni,
      };

  static List<EngineParameterDefinition> forEngine(
    EngineFamily family, {
    EngineParameterRecognition? recognition,
    LibraryArtifact? splashModel,
  }) {
    final result = {
      for (final field in known(family))
        if (!(field.name == '--chat-template' &&
                recognition?.usesSplashChatTemplateFile == true) &&
            recognition?.isRetiredSplashMemoryOption(field.name) != true &&
            !(field.name == '--ple-memory' &&
                splashModel?.hasSplashPleTable == false))
          field.name: field,
    };
    final kv = result['--kv-format'];
    if (family == EngineFamily.splash && kv != null) {
      result[kv.name] = EngineParameterDefinition(
        kv.name,
        kv.label,
        kv.group,
        kv.kind,
        choices: [
          for (final choice in kv.choices)
            if (choice == 'int8' ||
                choice == 'bf16' ||
                recognition?.supportsSplashKvFormatChoice(choice) == true)
              choice,
        ],
        help: kv.help,
      );
    }
    if (recognition != null) {
      for (final entry in recognition.parameters.entries) {
        final name = recognition.canonicalName(entry.key);
        if (!name.startsWith('--') ||
            result.containsKey(name) ||
            _actions.contains(name) ||
            family == EngineFamily.splash &&
                retiredSplashOptions.contains(name) ||
            name == '--ple-memory' && splashModel?.hasSplashPleTable == false ||
            _modelSources.contains(name) ||
            entry.value.description.contains('argument has been removed') ||
            name == '--spec-draft-p-split') {
          continue;
        }
        final observed = entry.value;
        final hint = observed.valueHint;
        if (hint.isEmpty &&
            name.startsWith('--no-') &&
            observed.names.contains('--${name.substring(5)}')) {
          continue;
        }
        final choices = observed.explicitChoices;
        if (choices.isEmpty && ['MODE', 'TYPE'].contains(hint)) {
          choices.addAll(
            RegExp(r'(?:^|\s)- ([a-z0-9_+.-]+):')
                .allMatches(observed.description)
                .map((match) => match[1]!)
                .toSet(),
          );
        }
        final negative = observed.names
            .where((s) => s.startsWith('--no-'))
            .firstOrNull;
        final valueHints =
            RegExp(r'^[A-Z][A-Z0-9_]*(?: [A-Z][A-Z0-9_]*)+$').hasMatch(hint)
            ? hint.split(' ')
            : <String>[];
        final kind = valueHints.isNotEmpty
            ? ParameterKind.tuple
            : name == '--api-key'
            ? ParameterKind.secret
            : choices.isNotEmpty
            ? ParameterKind.choice
            : hint.isEmpty
            ? ParameterKind.flag
            : RegExp(r'^(INT|COUNT|TOKENS)$').hasMatch(hint)
            ? ParameterKind.integer
            : RegExp(r'^(N|P|FLOAT|SCALE)$').hasMatch(hint)
            ? ParameterKind.decimal
            : hint.contains('FNAME') || hint == 'FILE'
            ? ParameterKind.file
            : ParameterKind.text;
        result[name] = EngineParameterDefinition(
          name,
          observed.description.split(RegExp(r'[\n(]')).first.trim().isEmpty
              ? name
              : observed.description.split(RegExp(r'[\n(]')).first.trim(),
          name.startsWith('--spec-draft-') ? 'draft' : 'extra',
          kind,
          choices: choices,
          valueHints: valueHints,
          negativeFlag: negative == name ? null : negative,
          help: hint == 'N'
              ? '${observed.description} 数值类型由当前引擎校验；帮助未注明整数限制。'
              : observed.description,
        );
      }
    }
    return result.values.toList();
  }

  static EngineParameterDefinition definition(
    String name,
    EngineFamily family, {
    EngineParameterRecognition? recognition,
  }) =>
      forEngine(
        family,
        recognition: recognition,
      ).where((d) => d.name == name).firstOrNull ??
      EngineParameterDefinition(name, name, 'extra', ParameterKind.text);

  static const _actions = {
    '--help',
    '--version',
    '--list-devices',
    '--pack-only',
    '--self-check',
    '--ane-segment',
    '--chunk-state-check',
    '--chunk-reference-dir',
    '--chunk-size',
    '--chunk-sizes',
    '--self-check-output',
    '--reference-dir',
    '--completion-bash',
    '--completion-zsh',
    '--print-completion-bash',
  };
  static const _modelSources = {
    '--hf-repo',
    '--hf-file',
    '--hf-token',
    '--model-url',
    '--docker-repo',
    '--spec-draft-hf',
    '--fim-qwen-1.5b-default',
    '--fim-qwen-3b-default',
    '--fim-qwen-7b-default',
    '--fim-qwen-7b-spec',
    '--fim-qwen-14b-spec',
    '--fim-qwen-30b-default',
  };
}
