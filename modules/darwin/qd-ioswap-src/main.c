#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "proc.h"

#define WORKER_TITLE "nix-daemon.worker-"
#define MAX_DEPTH 50
#define MAX_PROCS 65536

static int parse_pid(const char *s, pid_t *pid) {
  char *end;
  long v = strtol(s, &end, 10);
  if (*s == 0 || *end || v <= 0) return -1;
  *pid = (pid_t)v;
  return 0;
}

static int caller_uid(uid_t *uid) {
  const char *s = getenv("SUDO_UID");
  if (getuid() != 0) { *uid = getuid(); return 0; }
  if (!s) return -1;
  char *end;
  unsigned long v = strtoul(s, &end, 10);
  if (*s == 0 || *end) return -1;
  *uid = (uid_t)v;
  return 0;
}

static int worker_client(pid_t pid, pid_t *client) {
  char title[256];
  if (proc_argv0(pid, title, sizeof title)) return -1;
  size_t n = strlen(WORKER_TITLE);
  if (strncmp(title, WORKER_TITLE, n)) return -1;
  return parse_pid(title + n, client);
}

static const char *builder_refusal(pid_t pid, uid_t caller) {
  pid_t p, ppid, client;
  uid_t uid;
  if (proc_parent_uid(pid, &ppid, &uid)) return "does not run";
  if (uid == 0) return "runs as root";
  if (!worker_client(pid, &client)) return "is a nix-daemon worker";
  p = ppid;
  for (int d = 0; d < MAX_DEPTH && p > 1; d++) {
    if (!worker_client(p, &client)) {
      uid_t cuid;
      pid_t cppid;
      if (proc_parent_uid(client, &cppid, &cuid)) return "serves a client that no longer runs";
      return cuid == caller ? NULL : "serves another user's client";
    }
    if (proc_parent_uid(p, &ppid, &uid)) return "has an ancestor this helper cannot read";
    p = ppid;
  }
  return "is not under a nix-daemon worker";
}

static int do_read(int n, char **pids) {
  for (int i = 0; i < n; i++) {
    pid_t pid;
    unsigned long long rd, wr, pin;
    if (parse_pid(pids[i], &pid)) { fprintf(stderr, "qd-ioswap: not a pid: %s\n", pids[i]); return 2; }
    if (proc_counters(pid, &rd, &wr, &pin)) continue;
    printf("%ld %llu %llu %llu\n", (long)pid, rd, wr, pin);
  }
  return 0;
}

static int do_signal(int sig, int n, char **pids) {
  uid_t caller;
  pid_t pid;
  int bad = 0;
  if (caller_uid(&caller)) { fprintf(stderr, "qd-ioswap: run as root without SUDO_UID: no caller to scope builders to\n"); return 2; }
  for (int i = 0; i < n; i++) {
    if (parse_pid(pids[i], &pid)) { fprintf(stderr, "qd-ioswap: not a pid: %s\n", pids[i]); return 2; }
    const char *why = builder_refusal(pid, caller);
    if (why) { fprintf(stderr, "qd-ioswap: refusing %ld: it %s\n", (long)pid, why); bad = 1; }
  }
  if (bad) return 3;
  for (int i = 0; i < n; i++) {
    parse_pid(pids[i], &pid);
    if (kill(pid, sig) && errno != ESRCH) { fprintf(stderr, "qd-ioswap: kill %ld: %s\n", (long)pid, strerror(errno)); bad = 1; }
  }
  return bad ? 1 : 0;
}

static int do_builders(const char *arg) {
  uid_t caller, cuid;
  pid_t client, cppid, pid, worker_of;
  if (caller_uid(&caller)) { fprintf(stderr, "qd-ioswap: run as root without SUDO_UID: no caller to scope workers to\n"); return 2; }
  if (parse_pid(arg, &client)) { fprintf(stderr, "qd-ioswap: not a pid: %s\n", arg); return 2; }
  if (proc_parent_uid(client, &cppid, &cuid)) return 0;
  if (cuid != caller) { fprintf(stderr, "qd-ioswap: refusing %ld: it is another user's process\n", (long)client); return 3; }
  pid_t *pids = malloc(MAX_PROCS * sizeof *pids);
  if (!pids) return 1;
  int n = proc_list(pids, MAX_PROCS);
  for (int i = 0; i < n; i++) {
    pid = pids[i];
    if (!worker_client(pid, &worker_of) && worker_of == client) printf("%ld\n", (long)pid);
  }
  free(pids);
  return n < 0 ? 1 : 0;
}

int main(int argc, char **argv) {
  if (argc >= 3 && !strcmp(argv[1], "read")) return do_read(argc - 2, argv + 2);
  if (argc >= 3 && !strcmp(argv[1], "stop")) return do_signal(SIGSTOP, argc - 2, argv + 2);
  if (argc >= 3 && !strcmp(argv[1], "cont")) return do_signal(SIGCONT, argc - 2, argv + 2);
  if (argc == 3 && !strcmp(argv[1], "builders")) return do_builders(argv[2]);
  fprintf(stderr, "usage: qd-ioswap read|stop|cont PID... | builders CLIENT-PID\n"
                  "  read: \"pid read_bytes write_bytes pagein_bytes\" per running PID\n"
                  "  stop, cont: SIGSTOP or SIGCONT each PID, only if every one is a non-root process under a nix-daemon worker\n"
                  "  serving a client of the calling user (SUDO_UID); otherwise none is signalled (exit 3)\n"
                  "  builders: the pids of the nix-daemon workers serving CLIENT-PID, one per line, only for a client of the calling user (exit 3 otherwise)\n");
  return 2;
}
