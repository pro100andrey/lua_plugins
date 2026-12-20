# lua_plugins

Прототип: Lua 5.4 как среда для плагинов в Dart-приложении, в том числе для
плагинов от посторонних авторов.

```sh
dart build cli --target bin/plugin_worker.dart -o build/worker
dart run example/main.dart            # один из плагинов намеренно сломан
dart run example/main.dart --watch    # перезагрузка при правке файлов
dart test
```

Нужен компилятор C: Lua собирается из `third_party/lua` через `hook/build.dart`.
Команды `dart` запускайте по очереди: они делят промежуточные файлы сборки.

## Плагин

Каталог с `plugin.json`, `main.lua` и любыми другими модулями:

```json
{
  "id": "greeter",
  "version": "1.0.0",
  "permissions": ["storage", "http:api.example.com"]
}
```

```lua
local format = require("lib.format") -- lib/format.lua в каталоге плагина

host.on("message", function(msg)
  -- Future в Dart, обычный вызов здесь.
  local response = host.http.get("https://api.example.com/weather")
  local weather = host.json.decode(response.body)
  host.storage.set("last", weather.temp)
  return { reply = format.temperature(weather.temp) }
end)
```

## Приложение

```dart
final host = PluginHost(
  worker: const PluginWorker('build/worker/bundle/bin/plugin_worker'),
  modules: [jsonModule(), httpModule(), storageModule('data/plugins')],
  approve: (plugin, permission) => askUser(plugin.id, permission),
);
await host.loadDirectory('plugins/greeter', watch: true);
final replies = await host.emit('message', {'text': 'Berlin'});
```

`approve` вызывается отдельно для каждого права из манифеста и отвечает сразу,
поэтому решения пользователя нужно получить заранее.

Без `worker` плагины работают в процессе приложения. Это быстрее, но годится
только для доверенного кода: такой плагин может повесить приложение.

`LuaRuntime` можно использовать отдельно, без `PluginHost`.

## API для плагинов

Отказ приходит в Lua обычной ошибкой, её можно поймать через `pcall`.

| Функция | Право |
| --- | --- |
| `host.on(event, handler)`, `host.id`, `host.version`, `print`, `require` | нет |
| `host.json.encode(value)`, `host.json.decode(text)` | нет |
| `host.storage.get(key)`, `.set(key, value)`, `.keys(prefix)`, `.usage()` | `storage` |
| `host.http.get(url, headers)`, `.request{method, url, headers, body}` | `http:<хост>` |

Ограничения по умолчанию, все настраиваются:

| | `http` | `storage` |
| --- | --- | --- |
| Частота | 20 сразу, затем 2 в секунду | 200 сразу, затем 50 в секунду |
| Объём | запрос 256 КиБ, ответ 1 МиБ после распаковки | 1 МиБ на плагин |
| Время | 5 секунд на запрос | |

- `http:api.example.com` даёт доступ ровно к этому хосту, без поддоменов. Другой
  порт указывается явно: `http:api.example.com:8443`.
- Разрешён только HTTPS. Адреса этого компьютера и локальной сети закрыты, даже
  если на них указывает DNS одобренного хоста.
- Редиректы не выполняются: плагин получает ответ 3xx и запрашивает новый адрес
  сам, с той же проверкой.
- `storage` пишет файл не чаще раза в полсекунды и при `host.dispose()`. Если
  приложение упадёт, последние полсекунды изменений потеряются.
- Лишний вывод `print` отбрасывается.

Свой модуль:

```dart
HostModule(
  'chat',
  permission: 'chat',
  rateLimit: const RateLimit(5, perSecond: 0.5),
  (plugin) => {
    'send': (args) async {
      final text = args.firstOrNull;
      if (text is! String || text.length > 1000) throw 'invalid message';
      await chat.send(text, from: plugin.id);
      return null;
    },
  },
)
```

Функции создаются заново для каждой загруженной версии плагина. Состояние,
которое должно пережить перезагрузку, держите снаружи, по `plugin.id`.

## Защита от посторонних плагинов

| Угроза | Что её останавливает |
| --- | --- |
| Бесконечный цикл в Lua | лимит инструкций |
| Зависание внутри C-функции Lua | `limits.timeout`, затем процесс завершается |
| Расход памяти | лимит памяти Lua |
| Уязвимость в самой Lua | песочница ОС: нет файлов пользователя, сети и запуска программ |
| Секреты в окружении | воркер запускается с пустым окружением |
| Поддельные сообщения воркера | проверка протокола, нарушитель завершается |
| Лишние права | разрешения проверяет приложение, а не воркер |

- После сбоя процесс запускается снова при следующем событии. После трёх сбоев
  плагин отключается до перезагрузки.
- Если песочница ОС не включилась, плагин не запустится, пока не указан
  `allowWithoutOsSandbox: true`.

| ОС | Песочница | Проверено |
| --- | --- | --- |
| Linux x64, arm64 | seccomp | тестами на x64 |
| Windows 10+ | AppContainer и job object | только сборка |
| macOS | Seatbelt (`sandbox_init`) | только сборка |

**На Windows и macOS не полагайтесь на песочницу, пока там не прошёл
`dart test`.** Тест `sandbox blocks files, network, processes and signals`
пробует запрещённое по-настоящему. Его запускает `.github/workflows/test.yml`.

Особенности Windows:

- Воркер запускает сам себя в AppContainer, поэтому на плагин два процесса.
- При первом запуске он открывает группе ALL APPLICATION PACKAGES чтение своего
  каталога. В Program Files это право есть и так. Не храните рядом секреты.
- Файлы, открытые этой группе, например системные, остаются доступны для чтения.

Что остаётся на стороне приложения:

- **Функции хоста и есть граница доверия.** В своих модулях проверяйте типы и
  размеры аргументов и задавайте `rateLimit`.
- `id` плагина ничем не подтверждён. Плагин с чужим `id` получит чужое
  хранилище, поэтому при установке нужна проверка автора, например подпись.
- Текст исключения из функции хоста виден плагину. Не кладите туда секреты.
- Если взломан сам воркер, лимит памяти Lua его не удержит. Жёсткий предел
  задаётся снаружи, например через cgroups.

## Перезагрузка

- `host.reload(id, source)` или `loadDirectory(..., watch: true)`.
- Если новая версия не загрузилась, продолжает работать старая.
- Уже начатые обработчики завершаются на старой версии.
- Переменные Lua теряются. Хранилище и счётчики частоты сохраняются.
- `approve` вызывается заново: новая версия может попросить больше прав.

## Устройство

| Файл | Роль |
| --- | --- |
| `native/lua_bridge.c` | ошибки, лимиты, приостановка вызовов |
| `native/worker.c` | песочницы ОС, ввод-вывод и таймер воркера |
| `lib/src/lua_runtime.dart` | значения, вызовы в обе стороны, async |
| `lib/src/plugin_instance.dart` | плагин в текущем процессе, `require`, `print` |
| `lib/src/worker_plugin.dart` | плагин в отдельном процессе, сторона хоста |
| `lib/src/worker_main.dart` | то же, сторона воркера |
| `lib/src/wire.dart` | формат сообщений |
| `lib/src/plugin_host.dart` | разрешения, события, перезагрузка |
| `lib/src/host_module.dart`, `rate_limit.dart` | основа для модулей API |
| `lib/src/api/` | модули `http`, `storage`, `json` |

- Мост на C нужен потому, что `lua_error` делает `longjmp`, а он не должен
  проходить через кадры Dart.
- Каждый вызов из Dart идёт в своей корутине. Когда функция хоста возвращает
  `Future`, корутина приостанавливается и продолжается после его завершения.

## Значения

- Таблица с ключами `1..n` становится `List`, остальные, включая пустую, `Map`.
- Строка не в UTF-8 становится `Uint8List`.
- Таблицы копируются. Циклические и глубже 64 уровней дают ошибку.
- Функцию Lua нельзя передать из воркера в функцию хоста, только в `host.on`.

## Ограничения

- `limits.timeout` включает время функций хоста и действует только с `worker`.
- Async-функции хоста нельзя вызывать из корутин самого плагина, из колбэков
  `gsub` и `sort` и через `callSync`.
- Воркер должен быть собран через `dart build cli`: JIT в песочнице не работает.
- Запускалось только на Linux x64.
