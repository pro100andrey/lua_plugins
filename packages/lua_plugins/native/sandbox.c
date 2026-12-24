/* See confine.h. */
#define _GNU_SOURCE
#include "confine.h"

#include <stdio.h>
#include <stdlib.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#undef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00 /* Windows 10 */
#include <windows.h>

#include <aclapi.h>
#include <sddl.h>
#include <userenv.h>
#include <wchar.h>
#include <winternl.h>
#else
#include <unistd.h>
#endif

#if defined(_WIN32)
static VOID CALLBACK on_alarm(PTP_CALLBACK_INSTANCE instance, PVOID context,
                              PTP_TIMER timer) {
  (void)instance;
  (void)context;
  (void)timer;
  TerminateProcess(GetCurrentProcess(), 14);
}
#endif

void set_alarm(int seconds) {
#if defined(_WIN32)
  static PTP_TIMER timer;
  LARGE_INTEGER due;
  FILETIME time;
  if (!timer) timer = CreateThreadpoolTimer(on_alarm, NULL, NULL);
  if (!timer) return;
  due.QuadPart = (LONGLONG)seconds * -10000000; /* from now */
  time.dwLowDateTime = due.LowPart;
  time.dwHighDateTime = (DWORD)due.HighPart;
  SetThreadpoolTimer(timer, seconds > 0 ? &time : NULL, 0, 0);
#else
  alarm((unsigned)seconds);
#endif
}

static char sandbox_reason[1024];
const char *why_not_confined(void) { return sandbox_reason; }

#if defined(__linux__) && (defined(__x86_64__) || defined(__aarch64__))
#include <dirent.h>
#include <errno.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/syscall.h>

#ifndef __NR_close_range
#define __NR_close_range 436
#endif

#if defined(__x86_64__)
#define THIS_ARCH AUDIT_ARCH_X86_64
#else
#define THIS_ARCH AUDIT_ARCH_AARCH64
#endif

#define LOAD(field) \
  BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, field))
#define RETURN(value) BPF_STMT(BPF_RET | BPF_K, (value))
#define DENY RETURN(SECCOMP_RET_ERRNO | EPERM)
#define ALLOW(name)                                        \
  BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_##name, 0, 1), \
      RETURN(SECCOMP_RET_ALLOW)
/* Allows the call only if the bit is clear in an argument. Both
   architectures are little-endian: this is the low word. */
#define ALLOW_IF_CLEAR(name, arg, bit)                        \
  BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_##name, 0, 4),     \
      LOAD(args[arg]),                                        \
      BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, (bit), 1, 0),      \
      RETURN(SECCOMP_RET_ALLOW), DENY

/* A descriptor that the host process opened without FD_CLOEXEC would stay
   usable: the sandbox forbids to open a file, not to use one that is. */
static int close_inherited(void) {
  if (syscall(__NR_close_range, 3, ~0U, 0) == 0) return 1;
  /* Linux before 5.9. */
  DIR *directory = opendir("/proc/self/fd");
  if (!directory) return 0;
  struct dirent *entry;
  while ((entry = readdir(directory))) {
    int fd = atoi(entry->d_name);
    if (fd > 2 && fd != dirfd(directory)) close(fd);
  }
  closedir(directory);
  return 1;
}

/* seccomp: what is not here is refused. */
int confine(void) {
  struct sock_filter filter[] = {
      LOAD(arch),
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, THIS_ARCH, 1, 0),
      RETURN(SECCOMP_RET_KILL_PROCESS),
      LOAD(nr),

      ALLOW(read), ALLOW(write), ALLOW(ppoll),
#ifdef __NR_poll
      ALLOW(poll),
#endif
      ALLOW(brk), ALLOW(mremap), ALLOW(munmap), ALLOW(madvise),
      ALLOW_IF_CLEAR(mmap, 2, PROT_EXEC),
      ALLOW_IF_CLEAR(mprotect, 2, PROT_EXEC),

      ALLOW(clock_gettime), ALLOW(gettimeofday), ALLOW(setitimer),
#ifdef __NR_time
      ALLOW(time),
#endif
#ifdef __NR_alarm
      ALLOW(alarm),
#endif
      ALLOW(getrandom), ALLOW(restart_syscall), ALLOW(exit), ALLOW(exit_group),
      DENY,
  };
  struct sock_fprog program = {sizeof filter / sizeof *filter, filter};
  if (!close_inherited()) return 0;
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) return 0;
  return syscall(__NR_seccomp, SECCOMP_SET_MODE_FILTER, 0, &program) == 0;
}

#elif defined(__APPLE__)
#include <TargetConditionals.h>
#if TARGET_OS_OSX
#include <libproc.h>
#include <sandbox.h>
#include <sys/proc_info.h>

/* Deprecated since 10.8 without a replacement for command line programs. */
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

/* The sandbox forbids to open a file, not to use one that is. */
static int close_inherited(void) {
  static struct proc_fdinfo fds[4096];
  int size = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, fds, sizeof fds);
  if (size <= 0 || size >= (int)sizeof fds) return 0;
  for (int i = 0; i < size / (int)sizeof *fds; i++)
    if (fds[i].proc_fd > 2) close(fds[i].proc_fd);
  return 1;
}

/* A profile written out, with no flags: the named ones, such as "pure
   computation", are gone from the headers, and a program built with the SDK of
   macOS 27 is killed for asking for one. */
int confine(void) {
  char *error = NULL;
  if (!close_inherited()) return 0;
  if (sandbox_init("(version 1)(deny default)", 0, &error) == 0) return 1;
  sandbox_free_error(error);
  return 0;
}
#else
int confine(void) { return 0; }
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

/* Lets AppContainers read a file, as they already can in Program Files. */
static int allow_reading(wchar_t *path) {
  PSID packages = NULL; /* ALL APPLICATION PACKAGES */
  PACL old = NULL, updated = NULL;
  PSECURITY_DESCRIPTOR descriptor = NULL;
  EXPLICIT_ACCESS_W entry = {0};
  if (!ConvertStringSidToSidW(L"S-1-15-2-1", &packages)) return 0;
  entry.grfAccessPermissions = FILE_GENERIC_READ | FILE_GENERIC_EXECUTE;
  entry.grfAccessMode = GRANT_ACCESS;
  entry.grfInheritance = NO_INHERITANCE;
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

/* Lets the token read the file. Changes nothing if it can. */
static int make_readable(HANDLE token, wchar_t *file) {
  DWORD error = open_as(token, file);
  if (error && allow_reading(file)) error = open_as(token, file);
  if (error)
    snprintf(sandbox_reason, sizeof sandbox_reason,
             "it cannot read the worker, error %lu", error);
  return error == 0;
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
  static wchar_t executable[32768];
  DWORD length = GetModuleFileNameW(NULL, executable, 32768);
  if (length == 0 || length >= 32768) return;

  HANDLE job = new_job();
  PSID container = new_container();
  HANDLE token = container ? new_token(container) : NULL;
  if (!job || !token) return;
  if (!make_readable(token, executable)) return;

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

int confine(void) {
  int state = container_state();
  if (state == 0) run_in_container();
  return state == 1;
}

#else
int confine(void) { return 0; }
#endif
