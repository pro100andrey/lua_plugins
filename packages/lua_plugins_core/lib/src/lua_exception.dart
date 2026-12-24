/// An error of Lua code, or a refusal of the engine.
class LuaException implements Exception {
  /// An error with what Lua says of it.
  LuaException(this.message, [this.traceback]);

  /// The error alone, such as `main.lua:3: attempt to index a nil value`.
  final String message;

  /// The error with the calls that led to it, where there are any.
  final String? traceback;

  @override
  String toString() => 'LuaException: ${traceback ?? message}';
}
