/// Allows [burst] calls at once and [perSecond] calls per second after that.
class RateLimit {
  /// [burst] calls at once, then [perSecond] a second.
  const RateLimit(this.burst, {required this.perSecond});

  /// Calls that may be made at once.
  final int burst;

  /// Calls that become possible again each second.
  final double perSecond;
}

/// Keeps track of one [RateLimit].
class TokenBucket {
  TokenBucket(this.limit) : _tokens = limit.burst.toDouble();

  final RateLimit limit;
  final _clock = Stopwatch()..start();
  double _tokens;

  /// Takes a token; false means that the limit is reached.
  bool take() {
    final seconds = _clock.elapsedMicroseconds / Duration.microsecondsPerSecond;
    _clock.reset();
    final refilled = _tokens + seconds * limit.perSecond;
    _tokens = refilled < limit.burst ? refilled : limit.burst.toDouble();
    if (_tokens < 1) return false;
    _tokens--;
    return true;
  }
}
