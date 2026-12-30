#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "proc.h"

static int read_file(pid_t pid, const char *name, char *buf, size_t len, size_t *got) {
  char path[64];
  snprintf(path, sizeof path, "/proc/%ld/%s", (long)pid, name);
  FILE *f = fopen(path, "r");
  if (!f) return -1;
  *got = fread(buf, 1, len - 1, f);
  fclose(f);
  buf[*got] = 0;
  return 0;
}

static int stat_field(pid_t pid, int field, unsigned long long *v) {
  char buf[4096];
  size_t n;
  if (read_file(pid, "stat", buf, sizeof buf, &n)) return -1;
  char *p = strrchr(buf, ')');
  if (!p) return -1;
  int at = 2;
  for (p++; *p && at < field; p++) if (*p == ' ') at++;
  return sscanf(p, "%llu", v) == 1 ? 0 : -1;
}

int proc_counters(pid_t pid, unsigned long long *rd, unsigned long long *wr, unsigned long long *pagein) {
  char buf[1024], key[64];
  size_t n;
  unsigned long long v, mf;
  int got = 0;
  if (read_file(pid, "io", buf, sizeof buf, &n)) return -1;
  for (char *line = strtok(buf, "\n"); line; line = strtok(NULL, "\n")) {
    if (sscanf(line, "%63[^:]: %llu", key, &v) != 2) continue;
    if (!strcmp(key, "read_bytes")) { *rd = v; got |= 1; }
    if (!strcmp(key, "write_bytes")) { *wr = v; got |= 2; }
  }
  if (got != 3 || stat_field(pid, 12, &mf)) return -1;
  *pagein = mf * (unsigned long long)sysconf(_SC_PAGESIZE);
  return 0;
}

int proc_parent_uid(pid_t pid, pid_t *ppid, uid_t *uid) {
  char buf[4096];
  size_t n;
  unsigned long long pp;
  unsigned long u;
  if (stat_field(pid, 4, &pp) || read_file(pid, "status", buf, sizeof buf, &n)) return -1;
  char *p = strstr(buf, "\nUid:");
  if (!p || sscanf(p + 5, "%lu", &u) != 1) return -1;
  *ppid = (pid_t)pp;
  *uid = (uid_t)u;
  return 0;
}

int proc_argv0(pid_t pid, char *buf, size_t len) {
  size_t n;
  return read_file(pid, "cmdline", buf, len, &n) || n == 0 ? -1 : 0;
}

int proc_list(pid_t *pids, int max) {
  DIR *d = opendir("/proc");
  if (!d) return -1;
  int n = 0;
  for (struct dirent *e; n < max && (e = readdir(d));) {
    char *end;
    long v = strtol(e->d_name, &end, 10);
    if (*e->d_name && !*end && v > 0) pids[n++] = (pid_t)v;
  }
  closedir(d);
  return n;
}
