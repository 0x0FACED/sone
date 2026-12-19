/// Supported playback speeds.
const double minPlaybackRate = 0.5;
const double maxPlaybackRate = 2.0;
const double playbackRateStep = 0.25;
const List<double> playbackRateOptions = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0];

/// Clamps [rate] to the supported range and snaps it to the 0.25 step.
double normalizePlaybackRate(double rate) {
  if (!rate.isFinite) return 1.0;
  final snapped = (rate / playbackRateStep).round() * playbackRateStep;
  return snapped.clamp(minPlaybackRate, maxPlaybackRate).toDouble();
}

String formatPlaybackRate(double rate) {
  final normalized = normalizePlaybackRate(rate);
  final hundredths = (normalized * 100).round();
  final whole = hundredths ~/ 100;
  final fraction = hundredths % 100;
  if (fraction == 0) return '$whole×';
  if (fraction % 10 == 0) return '$whole.${fraction ~/ 10}×';
  return '$whole.${fraction.toString().padLeft(2, '0')}×';
}
