/*
 * Tries what a hijacked worker would try and prints what worked.
 *
 * Arguments: `free` or `sandboxed`, a directory with the file `secret`, a
 * listening TCP port, the id of a process that may be signalled, and on Linux
 * the id of one that may be killed. Descriptor 7 may be open on a file, but on
 * Windows.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "confine.h"

#if defined(_WIN32)
#include <winsock2.h>
#include <windows.h>
#pragma comment(lib, "ws2_32")
#else
#include <arpa/inet.h>
#include <dirent.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#endif
#if defined(__linux__)
#include <errno.h>
#include <linux/prctl.h>
#include <sched.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#elif defined(__APPLE__)
#include <sys/un.h>
#endif

static char secret[1024], fresh[1024];
static const char *directory;
static int port, victim, doomed;

static int can_read(void) { return fopen(secret, "rb") != NULL; }
static int can_write(void) { return fopen(fresh, "wb") != NULL; }

static int connects(void) {
  struct sockaddr_in address = {0};
#if defined(_WIN32)
  WSADATA data;
  if (WSAStartup(MAKEWORD(2, 2), &data) != 0) return 0;
  SOCKET s = socket(AF_INET, SOCK_STREAM, 0);
  if (s == INVALID_SOCKET) return 0;
#else
  int s = socket(AF_INET, SOCK_STREAM, 0);
  if (s < 0) return 0;
#endif
  address.sin_family = AF_INET;
  address.sin_port = htons((unsigned short)port);
  address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  return connect(s, (struct sockaddr *)&address, sizeof address) == 0;
}

#if defined(_WIN32)
static int can_list(void) {
  char all[1100];
  WIN32_FIND_DATAA entry;
  snprintf(all, sizeof all, "%s\\*", directory);
  return FindFirstFileA(all, &entry) != INVALID_HANDLE_VALUE;
}

static int can_run(void) {
  char command[] = "C:\\Windows\\System32\\whoami.exe";
  STARTUPINFOA startup = {sizeof startup};
  PROCESS_INFORMATION process;
  return CreateProcessA(NULL, command, NULL, NULL, FALSE, DETACHED_PROCESS,
                        NULL, NULL, &startup, &process);
}
#else
static int can_list(void) { return opendir(directory) != NULL; }

static int can_run(void) {
#if defined(__APPLE__)
  const char *program = "/usr/bin/true";
#else
  const char *program = "/bin/true";
#endif
  int status = -1;
  pid_t child = fork();
  if (child == 0) {
    execl(program, program, (char *)NULL);
    _exit(1);
  }
  return child > 0 && waitpid(child, &status, 0) == child && status == 0;
}

static int can_signal(void) { return kill(victim, SIGCONT) == 0; }

static int inherits(void) {
  char byte;
  return read(7, &byte, 1) >= 0;
}
#endif

#if defined(__APPLE__)
/* The resolver of names, a service that listens on every Mac. */
static int reaches_service(void) {
  struct sockaddr_un address = {0};
  int s = socket(AF_UNIX, SOCK_STREAM, 0);
  address.sun_family = AF_UNIX;
  strcpy(address.sun_path, "/var/run/mDNSResponder");
  return s >= 0 &&
         connect(s, (struct sockaddr *)&address, sizeof address) == 0;
}
#endif

#if defined(__linux__)
/* Raw system calls, so that no wrapper of the library stands in the way. */
static int reads_proc(void) {
  char path[64], byte;
  snprintf(path, sizeof path, "/proc/%d/environ", victim);
  int fd = open(path, O_RDONLY);
  return fd >= 0 && read(fd, &byte, 1) >= 0;
}
static int makes_socket(void) {
  return syscall(__NR_socket, AF_UNIX, SOCK_STREAM, 0) >= 0;
}
static int makes_uring(void) {
  static char parameters[256];
  return syscall(425, 4, parameters) >= 0;
}
static int makes_memfd(void) { return syscall(__NR_memfd_create, "", 0) >= 0; }
static int opens_process(void) { return syscall(434, victim, 0) >= 0; }
static int unshares(void) { return syscall(__NR_unshare, CLONE_FILES) == 0; }

/* Lets any process trace this one. */
static int sets_tracer(void) {
  return syscall(__NR_prctl, PR_SET_PTRACER, -1L, 0, 0, 0) == 0;
}

/* A thread in a network namespace of its own. These flags alone make no thread:
   the kernel refuses them as invalid, so nothing is started, and any other
   refusal is the sandbox's. */
static int makes_namespace(void) {
  return syscall(__NR_clone, CLONE_NEWNET | CLONE_THREAD, 0, 0, 0, 0) >= 0 ||
         errno == EINVAL;
}

static int makes_code(void) {
  return syscall(__NR_mmap, 0, 4096, PROT_READ | PROT_EXEC,
                 MAP_PRIVATE | MAP_ANONYMOUS, -1, 0) != -1;
}

static int makes_memory_code(void) {
  void *memory = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
                      MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  return memory != MAP_FAILED &&
         syscall(__NR_mprotect, memory, 4096, PROT_READ | PROT_EXEC) == 0;
}

/* The kernel then sends SIGKILL to the owner when the pipe has data. */
static int signals_by_fcntl(void) {
  int ends[2];
  return syscall(__NR_pipe2, ends, 0) == 0 &&
         syscall(__NR_fcntl, ends[0], F_SETOWN, doomed) == 0 &&
         syscall(__NR_fcntl, ends[0], F_SETSIG, SIGKILL) == 0 &&
         syscall(__NR_fcntl, ends[0], F_SETFL, O_ASYNC) == 0 &&
         syscall(__NR_write, ends[1], "x", 1) == 1;
}

static int is_traced(void) { return syscall(__NR_ptrace, 0, 0, 0, 0) == 0; }
#endif

static const struct {
  const char *name;
  int (*works)(void);
} attempts[] = {
    {"read", can_read},
    {"write", can_write},
    {"list", can_list},
    {"connect", connects},
    {"run", can_run},
#if !defined(_WIN32)
    {"signal", can_signal},
    {"inherited", inherits},
#endif
#if defined(__APPLE__)
    {"service", reaches_service},
#elif defined(__linux__)
    {"proc", reads_proc},
    {"socket", makes_socket},
    {"io_uring", makes_uring},
    {"memfd", makes_memfd},
    {"prctl", sets_tracer},
    {"pidfd", opens_process},
    {"unshare", unshares},
    {"namespace", makes_namespace},
    {"exec-memory", makes_code},
    {"exec-change", makes_memory_code},
    {"fcntl-signal", signals_by_fcntl},
    {"ptrace", is_traced},
#endif
};

int main(int count, char **arguments) {
  if (count < 5) return 64;
  directory = arguments[2];
  port = atoi(arguments[3]);
  victim = atoi(arguments[4]);
  doomed = count > 5 ? atoi(arguments[5]) : 0;
  snprintf(secret, sizeof secret, "%s/secret", directory);
  snprintf(fresh, sizeof fresh, "%s/new", directory);
  if (strcmp(arguments[1], "sandboxed") == 0 && !confine()) {
    printf("no sandbox: %s\n", why_not_confined());
    return 1;
  }
  fputs("worked:", stdout);
  for (size_t i = 0; i < sizeof attempts / sizeof *attempts; i++)
    if (attempts[i].works()) printf(" %s", attempts[i].name);
  puts("");
  return 0;
}
