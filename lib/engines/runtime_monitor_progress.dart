import 'runtime_monitor.dart';

/// One lane's observed progress between two consecutive status reads.
class LaneProgress {
  const LaneProgress({
    required this.tokensPerSecond,
    required this.kvTokens,
    required this.priorKvTokens,
  });

  /// Tokens this request is processing now, measured over the sample gap.
  final double? tokensPerSecond;

  /// KV tokens this request holds now (plan B estimate).
  final int? kvTokens;

  /// KV tokens it held in the previous sample (the blue baseline).
  final int? priorKvTokens;
}

/// Per-request rate and KV sampling across consecutive monitor reads.
///
/// The engine reports only totals and per-request token counts, so both the
/// prefill rate and the KV share are derived here: the rate from two
/// consecutive counts of the same request, the KV from its prompt tokens.
/// State is per request id and drops when a request disappears.
class LaneProgressSampler {
  final Map<String, _Sample> _previous = {};

  /// Returns a view per request id, recording this read as the next baseline.
  Map<String, LaneProgress> sample(
    List<RequestProgress> progress, {
    DateTime? at,
  }) {
    final result = <String, LaneProgress>{};
    final seen = <String>{};
    final now = at ?? DateTime.now();
    for (final request in progress) {
      seen.add(request.id);
      final prior = _previous[request.id];
      result[request.id] = LaneProgress(
        tokensPerSecond: _rate(request, prior, now),
        kvTokens: _kvTokens(request),
        priorKvTokens: prior == null ? null : _kvTokens(prior.request),
      );
      _previous[request.id] = _Sample(request, now);
    }
    _previous.removeWhere((id, _) => !seen.contains(id));
    return result;
  }

  double? _rate(RequestProgress request, _Sample? prior, DateTime now) {
    final native = request.tokensPerSecond;
    if (native != null && native.isFinite && native >= 0) return native;
    if (prior == null || prior.request.phase != request.phase) return null;
    final int? counter;
    final int? before;
    switch (request.phase) {
      case RequestPhase.prefill:
        counter = request.processedTokens;
        before = prior.request.processedTokens;
      case RequestPhase.decode:
        counter = request.generatedTokens;
        before = prior.request.generatedTokens;
      default:
        counter = null;
        before = null;
    }
    if (counter == null || before == null || counter < before) return null;
    final seconds = now.difference(prior.at).inMicroseconds / 1e6;
    return seconds <= 0 ? null : (counter - before) / seconds;
  }

  /// Estimate the request share from encoded prompt and generated tokens.
  /// The engine keeps KV in one pool without per-request attribution, so
  /// this is the share the request accounts for, not a reservation.
  static int? _kvTokens(RequestProgress request) {
    if (request.phase == RequestPhase.queued) return null;
    final encoded =
        request.processedTokens ??
        (request.phase == RequestPhase.decode ? request.promptTokens : null);
    if (encoded == null) return null;
    return encoded + (request.generatedTokens ?? 0);
  }
}

class _Sample {
  const _Sample(this.request, this.at);
  final RequestProgress request;
  final DateTime at;
}
