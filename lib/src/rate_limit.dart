/// Allows [burst] calls at once and [perSecond] calls per second after that.
class RateLimit {
  const RateLimit(this.burst, {required this.perSecond});

  final int burst;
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
