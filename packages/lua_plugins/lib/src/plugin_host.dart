import 'dart:async';
import 'dart:io';

import 'package:lua_plugins_core/lua_plugins_core.dart';
import 'package:watcher/watcher.dart';

import 'glob.dart';
import 'host_module.dart';
import 'local_plugin.dart';
import 'lua_runtime.dart';
import 'rate_limit.dart';

/// Whether a plugin has a running copy.
enum PluginState {
  /// Running: handlers, timers and Lua variables are there.
  awake,

  /// Not running by intent: not started yet or put to sleep. Only
  /// [PluginHost.emitTo] wakes it.
  asleep,

  /// Its process failed; the next event starts it again.
  crashed,

  /// Failed too often; loading it anew enables it.
  disabled,
}

const EmitResult _nothing = (value: null, errors: <LuaException>[]);

/// A loaded plugin.
class Plugin {
  Plugin._(this._host, this._source, this._granted);

  final PluginHost _host;
  PluginSource _source;
  Set<String> _granted;

  /// By module name; kept here so that a restart does not reset them.
  final _limits = <String, TokenBucket>{};
  final _printLimit = TokenBucket(const RateLimit(200, perSecond: 20));
  var _printMuted = false;

  _Run? _run;
  Future<_Run>? _starting;
  var _asleep = true;
  var _loaded = true;
  var _disabled = false;
  final _crashes = <DateTime>[];
  Future<void> _lastReload = Future.value();
  StreamSubscription<void>? _watch;
  Timer? _debounce;

  /// The manifest of the version that is loaded.
  PluginManifest get manifest => _source.manifest;

  /// Whether it has a running copy, and if not, why.
  PluginState get state => _disabled
      ? PluginState.disabled
      : _run != null || _starting != null
      ? PluginState.awake
      : _asleep
      ? PluginState.asleep
      : PluginState.crashed;

  /// Awake with no handler running or waiting and no timer standing: it may
  /// be put to sleep.
  bool get isIdle {
    final run = _run;
    return run != null &&
        _starting == null &&
        run.active == 0 &&
        run.timers.isEmpty;
  }

  /// The patterns the running copy gave to `host.on`.
  Iterable<String> get subscriptions =>
      _run?.patterns.map((glob) => glob.pattern) ?? const [];

  /// Whether the running copy has a handler for [event].
  bool handles(String event) => _run?.handles(event) ?? false;

  Future<EmitResult> _deliver(String event, Object? payload, Object? asked) {
    // No gap between the look and the delivery: a sleep cannot come between.
    final run = _run;
    if (run != null) return run.deliver(event, payload, asked);
    return _wake().then(
      (run) => run.deliver(event, payload, asked),
      onError: (Object e) =>
          (value: null, errors: [e is LuaException ? e : LuaException('$e')]),
    );
  }

  Future<_Run> _wake() {
    if (!_loaded) throw LuaException('plugin was unloaded');
    final run = _run;
    if (run != null) return Future.value(run);
    if (_disabled) {
      return Future.error(
        LuaException(
          'plugin is disabled after ${_host.limits.crashes} crashes',
        ),
      );
    }
    _asleep = false;
    return _starting ??= _host
        ._startRun(this, _source, _granted)
        .then(
          (run) {
            if (!_loaded) {
              run.end();
              throw LuaException('plugin was unloaded');
            }
            // A reload was there first: its copy is the newer one.
            if (_run case final newer?) {
              run.end();
              return newer;
            }
            return _run = run;
          },
          onError: (Object e, StackTrace s) {
            _countCrash(e is LuaException ? e.message : '$e');
            Error.throwWithStackTrace(e, s);
          },
        )
        .whenComplete(() => _starting = null);
  }

  void _countCrash(String reason) {
    if (!_loaded || _disabled) return;
    final now = DateTime.now();
    _crashes
      ..removeWhere((at) => now.difference(at) > _host.limits.crashWindow)
      ..add(now);
    if (_crashes.length >= _host.limits.crashes) {
      _disabled = true;
      _host.onFailed(this, reason);
    }
  }

  void _checkIdle() {
    if (isIdle) _host.onIdle(this);
  }

  Future<bool> _sleep() async {
    final run = _run;
    if (run == null || !isIdle || run.sleepingSince != null) return false;
    final since = run.sleepingSince = run.arrivals;
    try {
      if (run.handles('sleep')) {
        final result = await run
            .request('sleep', null, null)
            .timeout(_host.limits.sleepTimeout);
        for (final error in result.errors) {
          _host.onError(this, 'sleep', error);
        }
      }
    } on TimeoutException {
      _host.onError(this, 'sleep', LuaException('did not finish in time'));
    }
    // Something arrived meanwhile: it goes on.
    if (_run != run || run.arrivals != since) {
      run.sleepingSince = null;
      return false;
    }
    _run = null;
    _asleep = true;
    run.end();
    return true;
  }

  void _dispose() {
    _loaded = false;
    _watch?.cancel();
    _debounce?.cancel();
    _run?.end();
    _run = null;
  }
}

/// One running copy of a plugin, with all that ends with it.
class _Run implements PluginPort {
  _Run(this.plugin, this.context);

  final Plugin plugin;
  final PluginContext context;
  late final PluginInstance instance;
  final ready = Completer<void>();
  final patterns = <Glob>[];
  final timers = <int, Timer>{};
  final _firing = <int>{};

  /// Handlers running or waiting.
  var active = 0;

  /// Completed when the last of them ends, for [retire].
  Completer<void>? _drained;

  /// Events delivered, and what that count was when a sleep began.
  var arrivals = 0;
  int? sleepingSince;

  var _retired = false;
  var _ended = false;

  PluginHost get _host => plugin._host;

  bool handles(String event) => patterns.any((glob) => glob.matches(event));

  Future<EmitResult> deliver(String event, Object? payload, Object? asked) {
    if (!handles(event)) return Future.value(_nothing);
    if (active >= _host.limits.handlers) {
      return Future.value((
        value: null,
        errors: [LuaException('too many handlers at once')],
      ));
    }
    arrivals++;
    return request(event, payload, asked);
  }

  /// Keeps the plugin busy while the handlers of [event] run.
  Future<EmitResult> request(
    String event,
    Object? payload,
    Object? asked,
  ) async {
    active++;
    try {
      return await instance.emit(event, payload, asked: asked);
    } on LuaException catch (e) {
      return (value: null, errors: [e]);
    } finally {
      _done();
    }
  }

  void _done() {
    if (--active > 0) return;
    _drained?.complete();
    plugin._checkIdle();
  }

  Future<void> _fire(int id, {required bool repeats}) async {
    if (!repeats) timers.remove(id);
    // A tick that comes while the last one still runs is left out.
    if (!_firing.add(id)) return;
    if (active >= _host.limits.handlers) {
      _firing.remove(id);
      _host.onError(plugin, 'timer', LuaException('too many handlers at once'));
      return;
    }
    arrivals++;
    active++;
    List<LuaException> errors;
    try {
      // A timer set while the plugin loads may come before the load ends.
      await ready.future;
      errors = (await instance.fire(id)).errors;
    } on LuaException catch (e) {
      errors = [e];
    }
    _firing.remove(id);
    for (final error in errors) {
      _host.onError(plugin, 'timer', error);
    }
    _done();
  }

  void _checkAlive() {
    if (_retired) throw 'plugin was unloaded';
  }

  @override
  void print(String text) {
    if (plugin._printLimit.take()) {
      plugin._printMuted = false;
      _host.onPrint(context.manifest, text);
    } else if (!plugin._printMuted) {
      plugin._printMuted = true;
      _host.onPrint(context.manifest, '(too much output, some is dropped)');
    }
  }

  @override
  void subscribe(String pattern) {
    _checkAlive();
    if (pattern.isEmpty || pattern.length > 128) throw 'invalid event name';
    if (!_host.allowEvent(context, pattern)) {
      throw 'event "$pattern" is not granted';
    }
    if (patterns.length >= _host.limits.subscriptions) {
      throw 'too many event handlers';
    }
    patterns.add(Glob(pattern));
  }

  @override
  void startTimer(int id, num seconds, {required bool repeats}) {
    _checkAlive();
    // Also false for NaN.
    if (!(seconds >= 1 && seconds <= 30 * 24 * 3600)) {
      throw 'a timer takes from 1 second to 30 days';
    }
    if (sleepingSince == arrivals) {
      throw 'no timers while the plugin goes to sleep';
    }
    if (timers.length >= _host.limits.timers || timers.containsKey(id)) {
      throw 'too many timers';
    }
    final duration = Duration(microseconds: (seconds * 1000000).round());
    timers[id] = repeats
        ? Timer.periodic(duration, (_) => _fire(id, repeats: true))
        : Timer(duration, () => _fire(id, repeats: false));
  }

  @override
  void stopTimer(int id) => timers.remove(id)?.cancel();

  void _stopTimers() {
    _retired = true;
    for (final timer in timers.values) {
      timer.cancel();
    }
    timers.clear();
  }

  /// Ends the copy once what it is doing is done.
  void retire() {
    _stopTimers();
    if (active == 0) return end();
    (_drained = Completer()).future.then((_) => end()).ignore();
  }

  void end() {
    if (_ended) return;
    _ended = true;
    _stopTimers();
    try {
      instance.dispose();
    } finally {
      try {
        context.end();
      } catch (e) {
        _host.onError(plugin, 'end', e);
      }
    }
  }
}

/// Loads plugins and delivers events to them. A failure in one plugin does not
/// affect the others.
class PluginHost {
  /// A host with no plugins yet. Without [approve] no permission is granted.
  PluginHost({
    required this.modules,
    this.worker,
    this.approve = _denyAll,
    this.allowEvent = _allowAll,
    this.values = const {},
    this.onError = _logError,
    this.onPrint = _logPrint,
    this.onIdle = _ignoreIdle,
    this.onFailed = _logFailed,
    this.limits = const PluginLimits(),
  });

  /// What plugins find in `host`, beside its own functions.
  final List<HostModule> modules;

  /// Runs each plugin in its own sandboxed process. Required for plugins from
  /// strangers: without it a plugin can hang the application.
  final PluginWorker? worker;

  /// Decides whether a permission requested by a plugin is granted. Asked
  /// again on reload, as a new version may request more.
  final bool Function(PluginManifest plugin, String permission) approve;

  /// Decides whether a plugin may have a handler for events of [pattern].
  final bool Function(PluginContext plugin, String pattern) allowEvent;

  /// Plain data that every plugin finds in `host`, such as a version of what
  /// the application gives.
  final Map<String, Object?> values;

  /// Receives errors of handlers. The event is `timer` for a timer and
  /// `reload` for a failed automatic reload.
  final void Function(Plugin plugin, String event, Object error) onError;

  /// Receives the output of `print`.
  final void Function(PluginManifest plugin, String text) onPrint;

  /// Told each time a plugin has nothing left under way, so that it can be
  /// put to sleep ([sleep]) once that has lasted long enough.
  final void Function(Plugin plugin) onIdle;

  /// Told when a plugin is disabled for its crashes.
  final void Function(Plugin plugin, String reason) onFailed;

  /// What each plugin may use.
  final PluginLimits limits;

  final _plugins = <String, Plugin>{};
  final _loading = <String>{};

  /// The loaded plugins, asleep and disabled ones too.
  Iterable<Plugin> get plugins => _plugins.values;

  /// Loads a plugin from a directory with `plugin.json` and `main.lua`. With
  /// [watch] it is reloaded whenever a file in the directory changes.
  Future<Plugin> loadDirectory(
    String directory, {
    bool watch = false,
    bool start = true,
  }) async {
    final plugin = await load(await PluginSource.read(directory), start: start);
    if (watch) {
      final watcher = DirectoryWatcher(directory);
      plugin._watch = watcher.events.listen((_) {
        // Editors save in several steps.
        plugin._debounce?.cancel();
        plugin._debounce = Timer(const Duration(milliseconds: 100), () async {
          try {
            final source = await PluginSource.read(directory);
            await reload(plugin.manifest.id, source);
          } catch (e) {
            onError(plugin, 'reload', e);
          }
        });
      }, onError: (Object e) => onError(plugin, 'reload', e));
      await watcher.ready;
    }
    return plugin;
  }

  /// Loads a plugin and starts it. If that fails, it is not loaded and the
  /// error is thrown. Without [start] the plugin is asleep: no process is made
  /// until [emitTo] asks for it.
  Future<Plugin> load(PluginSource source, {bool start = true}) async {
    final manifest = source.manifest;
    if (_plugins.containsKey(manifest.id) || !_loading.add(manifest.id)) {
      throw StateError('Plugin ${manifest.id} is already loaded');
    }
    try {
      final plugin = Plugin._(this, source, _grant(manifest));
      if (start) await plugin._wake();
      _plugins[manifest.id] = plugin;
      if (start) plugin._checkIdle();
      return plugin;
    } finally {
      _loading.remove(manifest.id);
    }
  }

  /// Replaces a plugin with a new version and starts it. If that fails, the old
  /// one keeps running and the error is thrown. Lua variables are lost.
  Future<void> reload(String id, PluginSource source) {
    final plugin = _get(id);
    if (source.manifest.id != id) {
      throw ArgumentError(
        'Plugin id changed from $id to ${source.manifest.id}',
      );
    }
    final reload = plugin._lastReload.then((_) async {
      final granted = _grant(source.manifest);
      final next = await _startRun(plugin, source, granted);
      if (_plugins[id] != plugin) {
        next.end();
        throw StateError('Plugin $id was unloaded');
      }
      final old = plugin._run;
      plugin
        .._source = source
        .._granted = granted
        .._run = next
        .._asleep = false
        .._disabled = false
        .._crashes.clear();
      old?.retire();
      plugin._checkIdle();
    });
    plugin._lastReload = reload.catchError((_) {});
    return reload;
  }

  /// Ends a plugin at once and forgets it.
  void unload(String id) => _plugins.remove(id)?._dispose();

  /// Runs the handlers of [event] in all plugins that are not asleep,
  /// concurrently. Returns the last non-null handler result of each plugin, by
  /// plugin id.
  Future<Map<String, Object?>> emit(String event, [Object? payload]) async {
    // All are on their way before the first is awaited.
    final sent = <(Plugin, Future<EmitResult>)>[];
    // A copy: in-process, a handler runs as it is sent and may unload.
    for (final plugin in _plugins.values.toList(growable: false)) {
      if (!plugin._loaded || plugin.state == PluginState.asleep) continue;
      // Nothing is made for a plugin that does not listen.
      if (plugin._run case final run? when !run.handles(event)) continue;
      sent.add((plugin, plugin._deliver(event, payload, null)));
    }
    final results = <String, Object?>{};
    for (final (plugin, pending) in sent) {
      final result = await pending;
      for (final error in result.errors) {
        onError(plugin, event, error);
      }
      if (result.value != null) results[plugin.manifest.id] = result.value;
    }
    return results;
  }

  /// Runs the handlers of [event] in one plugin, waking it. [asked] is given
  /// to the functions of a [HostModule.asking] that those handlers call.
  Future<EmitResult> emitTo(
    String id,
    String event, {
    Object? payload,
    Object? asked,
  }) {
    final plugin = _get(id);
    return _report(plugin, event, plugin._deliver(event, payload, asked));
  }

  /// [emit], or [emitTo] with [to], with nobody waiting: errors still reach
  /// [onError].
  void post(String event, {Object? payload, String? to, Object? asked}) {
    if (to == null) {
      emit(event, payload).ignore();
    } else {
      emitTo(to, event, payload: payload, asked: asked).ignore();
    }
  }

  /// Ends the running copy of an idle plugin, after its `sleep` handlers.
  /// False if it is not idle, or if an event arrived meanwhile.
  Future<bool> sleep(String id) =>
      _plugins[id]?._sleep() ?? Future.value(false);

  /// Unloads all plugins, then closes the modules. If some of them fail, for
  /// example to save data, the first error is thrown at the end.
  void dispose() {
    _plugins.keys.toList().forEach(unload);
    Object? failure;
    for (final module in modules) {
      try {
        module.onDispose?.call();
      } catch (e) {
        failure ??= e;
      }
    }
    if (failure != null) throw failure;
  }

  Plugin _get(String id) =>
      _plugins[id] ?? (throw StateError('Plugin $id is not loaded'));

  Future<EmitResult> _report(
    Plugin plugin,
    String event,
    Future<EmitResult> pending,
  ) async {
    final result = await pending;
    for (final error in result.errors) {
      onError(plugin, event, error);
    }
    return result;
  }

  Set<String> _grant(PluginManifest manifest) => {
    for (final permission in manifest.permissions)
      if (approve(manifest, permission)) permission,
  };

  Future<_Run> _startRun(
    Plugin plugin,
    PluginSource source,
    Set<String> granted,
  ) async {
    final context = PluginContext(source.manifest, granted);
    final run = _Run(plugin, context);
    try {
      final bound = <String, Map<String, BoundFunction>>{};
      for (final module in modules) {
        (bound[module.name] ??= {}).addAll(_bind(module, context, plugin));
      }
      final instance = switch (worker) {
        null => await LocalPlugin.start(
          source,
          bound,
          limits,
          run,
          values: values,
        ),
        final worker => await WorkerPlugin.start(
          worker,
          source,
          run,
          modules: bound,
          values: values,
          limits: limits,
        ),
      };
      run.instance = instance;
      run.ready.complete();
      instance.crashed.then((crash) {
        // A crash while loading is counted by whoever started it.
        if (plugin._run != run) return;
        plugin._run = null;
        run.end();
        plugin._countCrash(crash.message);
      }).ignore();
      return run;
    } catch (_) {
      run._stopTimers();
      context.end();
      rethrow;
    }
  }

  static Map<String, BoundFunction> _bind(
    HostModule module,
    PluginContext context,
    Plugin plugin,
  ) {
    final functions = <String, BoundFunction>{
      if (module.functions?.call(context) case final plain?)
        for (final MapEntry(key: name, value: function) in plain.entries)
          name: BoundFunction(
            (_, args) => function(args),
            isAsync: isAsync(function),
          ),
      if (module.asking?.call(context) case final asking?)
        for (final MapEntry(key: name, value: function) in asking.entries)
          name: BoundFunction(
            function,
            isAsync:
                function is Future<Object?> Function(Object?, List<Object?>),
          ),
    };
    final permission = module.permission;
    if (permission != null && !context.has(permission)) {
      return {
        for (final name in functions.keys)
          name: BoundFunction(
            (_, _) => throw 'permission "$permission" is not granted',
            isAsync: false,
          ),
      };
    }
    final limit = module.rateLimit;
    if (limit == null) return functions;

    final bucket = plugin._limits[module.name] ??= TokenBucket(limit);
    final title = module.name.isEmpty ? 'host' : 'host.${module.name}';
    return {
      for (final MapEntry(key: name, value: function) in functions.entries)
        name: BoundFunction((asked, args) {
          if (!bucket.take()) {
            // An async function refuses as it answers: with a future.
            return function.isAsync
                ? Future<Object?>.error('too many calls to $title')
                : throw 'too many calls to $title';
          }
          return function.call(asked, args);
        }, isAsync: function.isAsync),
    };
  }

  static bool _denyAll(PluginManifest plugin, String permission) => false;

  static bool _allowAll(PluginContext plugin, String pattern) => true;

  static void _ignoreIdle(Plugin plugin) {}

  static void _logError(Plugin plugin, String event, Object error) =>
      stderr.writeln('[${plugin.manifest.id}] $event: $error');

  static void _logFailed(Plugin plugin, String reason) =>
      stderr.writeln('[${plugin.manifest.id}] disabled: $reason');

  static void _logPrint(PluginManifest plugin, String text) =>
      stdout.writeln('[${plugin.id}] $text');
}
