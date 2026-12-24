# Security

A plugin runs in a worker: a process that holds one plugin, talks to the host
over stdin and stdout, and is not trusted by it. The program of the worker is in
C: Lua, the messages, and the sandbox, with no Dart.

| Threat | What stops it |
| --- | --- |
| an endless loop in Lua | the limit of instructions, counted at each jump and each start of a function |
| a call stuck inside a C function of Lua | `limits.timeout`, then the process is killed |
| many slow calls, with calls of the host between them | the same limit, over all that the handler runs |
| memory | the limit of Lua memory |
| a hole in Lua itself | the sandbox of the system: no files of the user, no network, no programs |
| descriptors the application left open | closed before the sandbox (Linux, macOS), not inherited (Windows) |
| secrets in the environment | the worker is given none of it but `TZ`, for `os.date` |
| forged messages of a worker | the protocol is checked, who breaks it is killed |
| a worker that sends and does not read | what waits for it is bounded at 64 MiB |
| messages made to cost the host much | items are no more than bytes, and chosen keys do not make a large table slow |
| more rights than granted | permissions are checked by the application, not by the worker |

- A worker answers each message of the host with exactly one of its own, a
  result or a call. One more is a breach.
- After a crash the process is started again by the next event. Sleep, reload,
  and unload are no crashes; a start that fails is one.
- A worker that was taken over, by a hole in Lua, keeps to no limit of its own.
  It can keep a processor busy by calling the host for ever, and can make a call
  in the name of any event that its plugin has open: `asked` is then the one of
  that event.
- If the sandbox of the system cannot be turned on, plugins are refused unless
  `allowWithoutOsSandbox: true` is given.

## The sandboxes

| System | Sandbox | Verified |
| --- | --- | --- |
| Linux x64 | seccomp | by tests |
| Linux arm64 | seccomp | by tests |
| Windows 11 x64 | AppContainer and a job object | by tests |
| Windows 10 | the same | not run |
| macOS 26, Apple silicon | Seatbelt (`sandbox_init`) | by tests |
| macOS on Intel, or older | the same | not run |

**Do not rely on the sandbox of a system where `dart test` has not passed.** The
test `the sandbox blocks what a hijacked worker would try` really tries what is
forbidden: files, `/proc`, the network and sockets, programs, signals (by
`fcntl` too), `ptrace`, `io_uring`, `memfd`, `prctl`, namespaces, executable
memory, and inherited descriptors. What is tried on Windows is files, the
network, and programs; on macOS signals, a service of the system, and inherited
descriptors too.

On Linux the worker is left 19 system calls: to read and write what it has open,
for memory, for the time, and to end. It can open nothing, start no thread, and
make no memory executable.

On macOS:

- A start takes about 10 ms on Apple silicon; the first one of a new build takes
  longer, as the system looks at the program.
- The sandbox is one profile that denies everything. Apple calls `sandbox_init`
  deprecated and offers nothing in its place to programs that are not apps.
- A hijacked worker can still make memory executable, which the sandbox of Linux
  forbids. It gains no right by that, but holes are easier to use.

On Windows:

- The worker starts itself again in an AppContainer, so a plugin has two
  processes. The container has no profile, so nothing of it stays behind.
- A start takes longer: 0.2 to 0.8 s, measured in a virtual machine on a busy
  computer, where Linux takes some milliseconds.
- It needs the session of a user, with a desktop. A host that runs as a service
  or was started over ssh cannot start workers: they fail and say so.
- If the sandbox cannot read the program of the worker, the first start lets the
  group ALL APPLICATION PACKAGES read that one file. In Program Files it may read
  it anyway. Where that does not help, the worker fails and gives the error.
- Files open to that group, such as those of the system, can still be read.

## The module `http`

- `http:api.example.com` opens exactly that host, without its subdomains.
  Another port is named: `http:api.example.com:8443`.
- HTTPS alone. Addresses of this computer and of the local network are closed,
  even where the DNS of an approved host points at them.
- Redirects are not followed: the plugin gets the 3xx and asks for the new
  address itself, which is checked like any other.

## What is left to the application

- **The functions of the host are the border of trust.** Check the types and
  sizes of what your modules are given, and set `rateLimit`.
- Nothing vouches for the `id` of a plugin. One with the id of another gets the
  storage of that other, so installing has to check who wrote it, for example by
  a signature.
- A plugin sees the text of what a host function throws. Put no secrets there.
- The limit of Lua memory does not hold a hijacked worker, and it can burn CPU.
  A hard limit is set from outside, for example with cgroups.
