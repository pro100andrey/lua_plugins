/// Patterns on whole event names: `*` is any run of characters, `?` one.
library;

/// Written out, not a `RegExp`: it is asked for every event, in the host and
/// in the plugin, and allocates nothing.
final class Glob {
  Glob(this.pattern)
    : _isName = !pattern.contains('*') && !pattern.contains('?');

  final String pattern;
  final bool _isName;

  static const _star = 0x2a;
  static const _one = 0x3f;

  bool matches(String name) {
    if (_isName) return name == pattern;
    var at = 0;
    var i = 0;
    // Where to go back to: after the last `*`, one character further.
    var star = -1;
    var from = 0;
    while (i < name.length) {
      final next = at < pattern.length ? pattern.codeUnitAt(at) : -1;
      if (next == _star) {
        star = at++;
        from = i;
      } else if (next == _one) {
        at++;
        // A character beyond the first 65536 is a pair of code units.
        final pair =
            name.codeUnitAt(i) & 0xfc00 == 0xd800 && i + 1 < name.length;
        i += pair ? 2 : 1;
      } else if (next == name.codeUnitAt(i)) {
        at++;
        i++;
      } else if (star >= 0) {
        at = star + 1;
        i = ++from;
      } else {
        return false;
      }
    }
    while (at < pattern.length && pattern.codeUnitAt(at) == _star) {
      at++;
    }
    return at == pattern.length;
  }
}
