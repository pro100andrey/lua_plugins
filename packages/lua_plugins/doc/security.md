# Security

A plugin runs in a worker: a process that holds one plugin, talks to the host
over stdin and stdout, and is not trusted by it.

| Threat | What stops it |
| --- | --- |
| an endless loop in Lua | the limit of instructions |
| a call stuck inside a C function of Lua | `limits.timeout`, then the process is killed |
| memory | the limit of Lua memory |
| a hole in Lua itself | the sandbox of the system: no files of the user, no network, no programs |
| descriptors the application left open | closed before the sandbox (Linux, macOS), not inherited (Windows) |
| secrets in the environment | the worker starts with an empty one |
| forged messages of a worker | the protocol is checked, who breaks it is killed |
| a worker that sends and does not read | what waits for it is bounded at 64 MiB |
| more rights than granted | permissions are checked by the application, not by the worker |

- A worker answers each message of the host with exactly one of its own, a
  result or a call. One more is a breach.
- After a crash the process is started again by the next event. Sleep, reload,
  and unload are no crashes; a start that fails is one.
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

On macOS:

- A start takes about 22 ms on Apple silicon, and the first one of a new build
  0.65 s, as the system looks at the program.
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
- If the sandbox cannot read the worker, the first start lets the group ALL
  APPLICATION PACKAGES read its directory. In Program Files it may read it
  anyway. Keep no secrets there. Where that does not help, the worker fails and
  gives the error.
- Files open to that group, such as those of the system, can still be read.

### Windows that hides the path of a program

Dart asks Windows for its own path as it starts. The answer comes from the mount
manager, which some installations keep from AppContainers. No worker starts
there, and the error says that Windows does not tell a sandboxed program its own
path. The rest of the application is not affected.

This was seen on the machines of GitHub, with Windows Server 2025. Users of
other programs report it for Windows 11 24H2 and 25H2
([microsoft/mxc#1464](https://github.com/microsoft/mxc/issues/1464)) and for
Windows 10
([wasmtime#15774](https://github.com/bytecodealliance/wasmtime/issues/15774)).
Build 26300 of Windows 11 does not have it. An application cannot get around it:
the question is asked before any code of the worker runs. It is reported to Dart
as [dart-lang/sdk#65331](https://github.com/dart-lang/sdk/issues/65331).

For a machine that runs tests, an administrator can open the mount manager until
Windows restarts:

```sh
dart run tool/open_mount_manager.dart
```

Do it before the first worker is started: on the machines of GitHub it did not
help after one had been refused, for a reason we do not know. It gives every
AppContainer the right to ask which drive a volume is, as build 26300 does. It
changes the whole system, so an application should not do it to its users.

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
