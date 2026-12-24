/* Support for the plugin worker process: blocking I/O, self-destruct timer
   and the OS sandbox. */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#undef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00 /* Windows 10 */
#include <windows.h>

#include <aclapi.h>
#include <fcntl.h>
#include <io.h>
#include <sddl.h>
#include <userenv.h>
#include <wchar.h>
#include <winternl.h>
#define LB_EXPORT __declspec(dllexport)
#else
#include <unistd.h>
#define LB_EXPORT __attribute__((visibility("default")))
#endif

/* Reads exactly n bytes from stdin; returns 0 at end of input. */
LB_EXPORT int lb_read(uint8_t *data, int64_t n) {
#if defined(_WIN32)
  _setmode(_fileno(stdin), _O_BINARY);
#endif
  return fread(data, 1, (size_t)n, stdin) == (size_t)n;
}

LB_EXPORT int lb_write(const uint8_t *data, int64_t n) {
#if defined(_WIN32)
  _setmode(_fileno(stdout), _O_BINARY);
#endif
  return fwrite(data, 1, (size_t)n, stdout) == (size_t)n && fflush(stdout) == 0;
}

#if defined(_WIN32)
static VOID CALLBACK on_alarm(PVOID arg, BOOLEAN fired) {
  (void)arg;
  (void)fired;
  TerminateProcess(GetCurrentProcess(), 14);
}
#endif

/* Kills the process after `seconds`, even if it is stuck in C code and the
   host is gone. 0 cancels. */
LB_EXPORT void lb_alarm(int seconds) {
#if defined(_WIN32)
  static HANDLE timer;
  if (timer) DeleteTimerQueueTimer(NULL, timer, NULL);
  timer = NULL;
  if (seconds > 0)
    CreateTimerQueueTimer(&timer, NULL, on_alarm, NULL, (DWORD)seconds * 1000,
                          0, WT_EXECUTEINTIMERTHREAD);
#else
  alarm((unsigned)seconds);
#endif
}

/*
 * lb_sandbox: leaves the process with its open descriptors, memory and
 * threads, but without the user's files, network and new processes. Cannot be
 * undone. Returns 1 on success, 0 if the sandbox is unavailable.
 */

/* Why it is unavailable, where that is known. */
static char sandbox_reason[1024];
LB_EXPORT const char *lb_sandbox_reason(void) { return sandbox_reason; }

#if defined(__linux__) && (defined(__x86_64__) || defined(__aarch64__))
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <sched.h>
#include <stddef.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/syscall.h>

#if defined(__x86_64__)
#define THIS_ARCH AUDIT_ARCH_X86_64
#else
#define THIS_ARCH AUDIT_ARCH_AARCH64
#endif

#define LOAD(field) \
  BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, field))
#define RETURN(value) BPF_STMT(BPF_RET | BPF_K, (value))
#define DENY(error) RETURN(SECCOMP_RET_ERRNO | (error))
#define ALLOW(name)                                        \
  BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_##name, 0, 1), \
      RETURN(SECCOMP_RET_ALLOW)
/* Allows the call only if the bit is clear in an argument. Both
   architectures are little-endian: this is the low word. */
#define ALLOW_IF_CLEAR(name, arg, bit)                        \
  BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_##name, 0, 4),     \
      LOAD(args[arg]),                                        \
      BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, (bit), 1, 0),      \
      RETURN(SECCOMP_RET_ALLOW), DENY(EPERM)

#ifndef CLONE_NEWCGROUP
#define CLONE_NEWCGROUP 0x02000000
#endif
#define NAMESPACE_FLAGS                                                 \
  (CLONE_NEWNS | CLONE_NEWCGROUP | CLONE_NEWUTS | CLONE_NEWIPC |        \
   CLONE_NEWUSER | CLONE_NEWPID | CLONE_NEWNET)

#define MAX_DESCRIPTORS 4096

/*
 * Closes what the host process left open: a descriptor opened without
 * FD_CLOEXEC would stay usable inside the sandbox. Kept are stdin, stdout,
 * stderr, what the Dart VM polls with, and pipes that have both ends here.
 */
static int close_inherited(void) {
  static struct {
    int fd;
    int pipe;
    unsigned long inode;
    int mode;
  } open_fds[MAX_DESCRIPTORS];
  int count = 0;
  DIR *directory = opendir("/proc/self/fd");
  if (!directory) return 0;
  struct dirent *entry;
  while ((entry = readdir(directory))) {
    int fd = atoi(entry->d_name);
    if (entry->d_name[0] == '.' || fd <= 2 || fd == dirfd(directory)) continue;
    char path[64], target[64];
    snprintf(path, sizeof path, "/proc/self/fd/%d", fd);
    ssize_t length = readlink(path, target, sizeof target - 1);
    if (length < 0) continue;
    target[length] = 0;
    if (!strcmp(target, "anon_inode:[eventpoll]") ||
        !strcmp(target, "anon_inode:[eventfd]") ||
        !strcmp(target, "anon_inode:[timerfd]"))
      continue;
    if (count == MAX_DESCRIPTORS) {
      closedir(directory);
      return 0;
    }
    open_fds[count].fd = fd;
    open_fds[count].pipe = sscanf(target, "pipe:[%lu]", &open_fds[count].inode);
    open_fds[count].mode = fcntl(fd, F_GETFL) & O_ACCMODE;
    count++;
  }
  closedir(directory);
  for (int i = 0; i < count; i++) {
    int keep = 0;
    for (int j = 0; j < count && !keep; j++)
      keep = open_fds[i].pipe == 1 && open_fds[j].pipe == 1 &&
             open_fds[i].inode == open_fds[j].inode &&
             open_fds[i].mode != open_fds[j].mode;
    if (!keep) close(open_fds[i].fd);
  }
  return 1;
}

/* seccomp, for all threads. Also blocks signals and executable memory. */
LB_EXPORT int lb_sandbox(void) {
  struct sock_filter filter[] = {
      LOAD(arch),
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, THIS_ARCH, 1, 0),
      RETURN(SECCOMP_RET_KILL_PROCESS),
      LOAD(nr),

      ALLOW(read), ALLOW(write), ALLOW(readv), ALLOW(writev), ALLOW(close),
      ALLOW(fstat), ALLOW(lseek), ALLOW(pipe2), ALLOW(ppoll),
      ALLOW(epoll_create1), ALLOW(epoll_ctl), ALLOW(epoll_pwait),
      ALLOW(eventfd2), ALLOW(timerfd_create), ALLOW(timerfd_settime),

      /* Only the flags of a descriptor. F_SETOWN with F_SETSIG would make the
         kernel send any signal to any process of the user. */
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_fcntl, 0, 9),
      LOAD(args[1]),
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, F_DUPFD, 5, 0),
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, F_DUPFD_CLOEXEC, 4, 0),
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, F_GETFD, 3, 0),
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, F_SETFD, 2, 0),
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, F_GETFL, 1, 0),
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, F_SETFL, 0, 1),
      RETURN(SECCOMP_RET_ALLOW),
      DENY(EPERM),

      ALLOW(munmap), ALLOW(mremap), ALLOW(madvise), ALLOW(brk),
      ALLOW_IF_CLEAR(mmap, 2, PROT_EXEC),
      ALLOW_IF_CLEAR(mprotect, 2, PROT_EXEC),

      /* Threads only, in no new namespace. clone3 keeps its flags in memory,
         where a filter cannot see them; ENOSYS makes libc fall back. */
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_clone, 0, 5),
      LOAD(args[0]),
      BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, NAMESPACE_FLAGS, 2, 0),
      BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, CLONE_THREAD, 0, 1),
      RETURN(SECCOMP_RET_ALLOW),
      DENY(EPERM),
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_clone3, 0, 1),
      DENY(ENOSYS),
      ALLOW(futex), ALLOW(set_robust_list), ALLOW(sched_yield),
      ALLOW(sched_getaffinity), ALLOW(membarrier), ALLOW(getpid),
      ALLOW(gettid), ALLOW(exit), ALLOW(exit_group),

      ALLOW(rt_sigaction), ALLOW(rt_sigprocmask), ALLOW(rt_sigreturn),
      ALLOW(sigaltstack), ALLOW(restart_syscall), ALLOW(setitimer),

      ALLOW(clock_gettime), ALLOW(clock_getres), ALLOW(gettimeofday),
      ALLOW(nanosleep), ALLOW(clock_nanosleep), ALLOW(getrandom),
      ALLOW(getrusage),
#ifdef __NR_rseq
      ALLOW(rseq),
#endif
#ifdef __NR_alarm
      ALLOW(alarm),
#endif
#ifdef __NR_epoll_wait
      ALLOW(epoll_wait),
#endif
#ifdef __NR_poll
      ALLOW(poll),
#endif
      DENY(EPERM),
  };
  struct sock_fprog program = {sizeof filter / sizeof *filter, filter};
  if (!close_inherited()) return 0;
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) return 0;
  return syscall(__NR_seccomp, SECCOMP_SET_MODE_FILTER,
                 SECCOMP_FILTER_FLAG_TSYNC, &program) == 0;
}

#elif defined(__APPLE__)
#include <TargetConditionals.h>
#if TARGET_OS_OSX
#include <libproc.h>
#include <sandbox.h>
#include <sys/proc_info.h>

/* Deprecated since 10.8 without a replacement for command line programs. */
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

/*
 * Closes what the host process left open: the sandbox forbids to open a file,
 * not to use one that is. Kept are stdin, stdout, stderr, the queues that the
 * Dart VM waits on, and pipes that have both ends here.
 */
static int close_inherited(void) {
  static struct proc_fdinfo fds[4096];
  static uint64_t handles[4096], peers[4096];
  pid_t self = getpid();
  int size = proc_pidinfo(self, PROC_PIDLISTFDS, 0, fds, sizeof fds);
  if (size <= 0 || size >= (int)sizeof fds) return 0;
  int count = size / (int)sizeof *fds;
  for (int i = 0; i < count; i++) {
    struct pipe_fdinfo info;
    if (fds[i].proc_fdtype != PROX_FDTYPE_PIPE) continue;
    if (proc_pidfdinfo(self, fds[i].proc_fd, PROC_PIDFDPIPEINFO, &info,
                       sizeof info) != sizeof info)
      continue;
    handles[i] = info.pipeinfo.pipe_handle;
    peers[i] = info.pipeinfo.pipe_peerhandle;
  }
  for (int i = 0; i < count; i++) {
    int keep =
        fds[i].proc_fd <= 2 || fds[i].proc_fdtype == PROX_FDTYPE_KQUEUE;
    for (int j = 0; j < count && !keep; j++)
      keep = peers[i] != 0 && peers[i] == handles[j];
    if (!keep) close(fds[i].proc_fd);
  }
  return 1;
}

/* A profile written out, with no flags: the named ones, such as "pure
   computation", are gone from the headers, and a program built with the SDK of
   macOS 27 is killed for asking for one. */
LB_EXPORT int lb_sandbox(void) {
  char *error = NULL;
  if (!close_inherited()) return 0;
  if (sandbox_init("(version 1)(deny default)", 0, &error) == 0) return 1;
  sandbox_free_error(error);
  return 0;
}
#else
LB_EXPORT int lb_sandbox(void) { return 0; }
#endif

#elif defined(_WIN32)
/*
 * A Windows process cannot enter an AppContainer, only be created in one. So
 * the worker starts itself again inside, passes on its standard handles and
 * waits. Killing the outer process closes the job, which kills the inner one.
 */

static int has_no_capabilities(HANDLE token) {
  DWORD size = 0;
  int result = 0;
  GetTokenInformation(token, TokenCapabilities, NULL, 0, &size);
  TOKEN_GROUPS *groups = malloc(size);
  if (groups &&
      GetTokenInformation(token, TokenCapabilities, groups, size, &size))
    result = groups->GroupCount == 0;
  free(groups);
  return result;
}

/* Returns 1 inside an empty AppContainer, 0 outside of any and -1 in someone
   else's, which may allow more. */
static int container_state(void) {
  HANDLE token;
  DWORD inside = 0, size = 0;
  int state = -1;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return -1;
  if (GetTokenInformation(token, TokenIsAppContainer, &inside, sizeof inside,
                          &size))
    state = !inside ? 0 : has_no_capabilities(token) ? 1 : -1;
  CloseHandle(token);
  return state;
}

/* Lets AppContainers read a file, or a directory with all that is in it, as
   they already can in Program Files. */
static int allow_reading(wchar_t *path, DWORD inheritance) {
  PSID packages = NULL; /* ALL APPLICATION PACKAGES */
  PACL old = NULL, updated = NULL;
  PSECURITY_DESCRIPTOR descriptor = NULL;
  EXPLICIT_ACCESS_W entry = {0};
  if (!ConvertStringSidToSidW(L"S-1-15-2-1", &packages)) return 0;
  entry.grfAccessPermissions = FILE_GENERIC_READ | FILE_GENERIC_EXECUTE;
  entry.grfAccessMode = GRANT_ACCESS;
  entry.grfInheritance = inheritance;
  entry.Trustee.TrusteeForm = TRUSTEE_IS_SID;
  entry.Trustee.TrusteeType = TRUSTEE_IS_WELL_KNOWN_GROUP;
  entry.Trustee.ptstrName = (LPWSTR)packages;
  int ok = GetNamedSecurityInfoW(path, SE_FILE_OBJECT,
                                 DACL_SECURITY_INFORMATION, NULL, NULL, &old,
                                 NULL, &descriptor) == ERROR_SUCCESS &&
           SetEntriesInAclW(1, &entry, old, &updated) == ERROR_SUCCESS &&
           SetNamedSecurityInfoW(path, SE_FILE_OBJECT,
                                 DACL_SECURITY_INFORMATION, NULL, NULL,
                                 updated, NULL) == ERROR_SUCCESS;
  LocalFree(updated);
  LocalFree(descriptor);
  LocalFree(packages);
  return ok;
}

/* Opens the file with the rights of the token and returns the error, or 0. The
   rights written on the file alone would not tell: those of the directories
   above and of the disk count too. */
static DWORD open_as(HANDLE token, const wchar_t *path) {
  DWORD error = 0;
  if (!ImpersonateLoggedOnUser(token)) return GetLastError();
  HANDLE file = CreateFileW(path, FILE_GENERIC_READ | FILE_GENERIC_EXECUTE,
                            FILE_SHARE_READ | FILE_SHARE_DELETE, NULL,
                            OPEN_EXISTING, 0, NULL);
  if (file == INVALID_HANDLE_VALUE)
    error = GetLastError();
  else
    CloseHandle(file);
  if (!RevertToSelf()) TerminateProcess(GetCurrentProcess(), 1);
  return error;
}

/* Lets the token read a file of the bundle. Changes nothing if it can. */
static int make_readable(HANDLE token, wchar_t *file, wchar_t *bundle) {
  DWORD error = open_as(token, file);
  if (error && allow_reading(bundle, SUB_CONTAINERS_AND_OBJECTS_INHERIT))
    error = open_as(token, file);
  /* One that inherits nothing, as after a move from elsewhere. */
  if (error && allow_reading(file, NO_INHERITANCE)) error = open_as(token, file);
  if (error)
    snprintf(sandbox_reason, sizeof sandbox_reason,
             "it cannot read the worker, error %lu", error);
  return error == 0;
}

/* Whether a program with the token can learn on which drive its file is. Dart
   asks that as it starts and, refused, takes itself for a program without
   code: dart-lang/sdk#65331. Some installations keep AppContainers from the
   mount manager, which has the answer. */
static int can_find_itself(HANDLE token, const wchar_t *file) {
  wchar_t unused[1];
  DWORD error = 0;
  if (!ImpersonateLoggedOnUser(token)) return 0;
  HANDLE handle = CreateFileW(file, 0, FILE_SHARE_READ, NULL, OPEN_EXISTING,
                              FILE_FLAG_BACKUP_SEMANTICS, NULL);
  if (handle == INVALID_HANDLE_VALUE ||
      !GetFinalPathNameByHandleW(handle, unused, 0, VOLUME_NAME_DOS))
    error = GetLastError();
  if (handle != INVALID_HANDLE_VALUE) CloseHandle(handle);
  if (!RevertToSelf()) TerminateProcess(GetCurrentProcess(), 1);
  if (error)
    snprintf(sandbox_reason, sizeof sandbox_reason,
             "this Windows does not tell a sandboxed program its own path, "
             "which Dart needs to start, error %lu",
             error);
  return error == 0;
}

/* Finds <bundle> in <bundle>/bin/worker.exe. Other layouts are refused, so
   that access is never granted to some unrelated large directory. */
static int bundle_directory(const wchar_t *executable, wchar_t *directory) {
  wcscpy(directory, executable);
  wchar_t *slash = wcsrchr(directory, L'\\');
  if (!slash) return 0;
  *slash = 0;
  slash = wcsrchr(directory, L'\\');
  if (!slash || _wcsicmp(slash + 1, L"bin") != 0) return 0;
  *slash = 0;
  return 1;
}

/* Every worker gets a container of its own, so that they cannot touch each
   other. No profile is created: there is nothing to clean up. */
static PSID new_container(void) {
  wchar_t name[64];
  LARGE_INTEGER ticks;
  PSID sid = NULL;
  QueryPerformanceCounter(&ticks);
  swprintf(name, 64, L"lua_plugins.%lu.%llx",
           (unsigned long)GetCurrentProcessId(),
           (unsigned long long)ticks.QuadPart);
  if (FAILED(DeriveAppContainerSidFromAppContainerName(name, &sid)))
    return NULL;
  return sid;
}

typedef LONG(NTAPI *create_token)(PHANDLE, HANDLE, ACCESS_MASK,
                                 POBJECT_ATTRIBUTES, PSID, ULONG,
                                 PSID_AND_ATTRIBUTES, ULONG, PHANDLE);

/* The token of this process, confined to the container. CreateProcess makes
   one too, from PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES, but only for a
   container with a profile: a folder and registry keys that would be left
   behind each time a worker is killed. */
static HANDLE new_token(PSID container) {
  HANDLE own, token = NULL;
  OBJECT_ATTRIBUTES attributes;
  create_token create = (create_token)(void *)GetProcAddress(
      GetModuleHandleW(L"ntdll.dll"), "NtCreateLowBoxToken");
  if (!create || !OpenProcessToken(GetCurrentProcess(), TOKEN_ALL_ACCESS, &own))
    return NULL;
  InitializeObjectAttributes(&attributes, NULL, 0, NULL, NULL);
  if (create(&token, own, TOKEN_ALL_ACCESS, &attributes, container, 0, NULL, 0,
             NULL) < 0)
    token = NULL;
  CloseHandle(own);
  return token;
}

static HANDLE new_job(void) {
  HANDLE job = CreateJobObjectW(NULL, NULL);
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
  limits.BasicLimitInformation.LimitFlags =
      JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_ACTIVE_PROCESS |
      JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION;
  limits.BasicLimitInformation.ActiveProcessLimit = 1;
  if (job && !SetInformationJobObject(job, JobObjectExtendedLimitInformation,
                                      &limits, sizeof limits)) {
    CloseHandle(job);
    job = NULL;
  }
  return job;
}

/* Returns only on failure. */
static void run_in_container(void) {
  static wchar_t executable[32768], library[32768], directory[32768];
  HMODULE module = NULL;
  DWORD length = GetModuleFileNameW(NULL, executable, 32768);
  if (length == 0 || length >= 32768) return;
  if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                              GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                          (LPCWSTR)(void *)run_in_container, &module))
    return;
  length = GetModuleFileNameW(module, library, 32768);
  if (length == 0 || length >= 32768) return;
  if (!bundle_directory(executable, directory)) return;

  HANDLE job = new_job();
  PSID container = new_container();
  HANDLE token = container ? new_token(container) : NULL;
  if (!job || !token) return;
  if (!make_readable(token, executable, directory) ||
      !make_readable(token, library, directory) ||
      !can_find_itself(token, executable))
    return;

  STARTUPINFOEXW startup = {0};
  startup.StartupInfo.cb = sizeof startup;
  startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
  HANDLE handles[3] = {GetStdHandle(STD_INPUT_HANDLE),
                       GetStdHandle(STD_OUTPUT_HANDLE),
                       GetStdHandle(STD_ERROR_HANDLE)};
  startup.StartupInfo.hStdInput = handles[0];
  startup.StartupInfo.hStdOutput = handles[1];
  startup.StartupInfo.hStdError = handles[2];
  for (int i = 0; i < 3; i++)
    if (!SetHandleInformation(handles[i], HANDLE_FLAG_INHERIT,
                              HANDLE_FLAG_INHERIT))
      return;

  DWORD child_policy = PROCESS_CREATION_CHILD_PROCESS_RESTRICTED;
  SIZE_T size = 0;
  InitializeProcThreadAttributeList(NULL, 2, 0, &size);
  startup.lpAttributeList = malloc(size);
  if (!startup.lpAttributeList ||
      !InitializeProcThreadAttributeList(startup.lpAttributeList, 2, 0,
                                         &size) ||
      !UpdateProcThreadAttribute(startup.lpAttributeList, 0,
                                 PROC_THREAD_ATTRIBUTE_HANDLE_LIST, handles,
                                 sizeof handles, NULL, NULL) ||
      !UpdateProcThreadAttribute(startup.lpAttributeList, 0,
                                 PROC_THREAD_ATTRIBUTE_CHILD_PROCESS_POLICY,
                                 &child_policy, sizeof child_policy, NULL,
                                 NULL))
    return;

  wchar_t *command = _wcsdup(GetCommandLineW());
  PROCESS_INFORMATION process;
  if (!command ||
      !CreateProcessAsUserW(token, executable, command, NULL, NULL, TRUE,
                            EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED |
                                DETACHED_PROCESS,
                            NULL, NULL, &startup.StartupInfo, &process))
    return;
  if (!AssignProcessToJobObject(job, process.hProcess)) {
    TerminateProcess(process.hProcess, 1);
    return;
  }
  DWORD code = 1;
  ResumeThread(process.hThread);
  WaitForSingleObject(process.hProcess, INFINITE);
  GetExitCodeProcess(process.hProcess, &code);
  /* The windows of a service or of ssh are closed to containers, and the
     libraries of the system do not load without them. */
  if (code == 0xC0000142 /* STATUS_DLL_INIT_FAILED */)
    fputs("the sandbox needs the session of a user, with a desktop\n", stderr);
  TerminateProcess(GetCurrentProcess(), code);
}

LB_EXPORT int lb_sandbox(void) {
  int state = container_state();
  if (state == 0) run_in_container();
  return state == 1;
}

#else
LB_EXPORT int lb_sandbox(void) { return 0; }
#endif
