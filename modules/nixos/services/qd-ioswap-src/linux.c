#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int io_of(long pid, unsigned long long *rd, unsigned long long *wr) {
  char path[64], key[64];
  unsigned long long v;
  int got = 0;
  snprintf(path, sizeof path, "/proc/%ld/io", pid);
  FILE *f = fopen(path, "r");
  if (!f) return -1;
  while (fscanf(f, "%63[^:]: %llu\n", key, &v) == 2) {
    if (!strcmp(key, "read_bytes")) { *rd = v; got |= 1; }
    if (!strcmp(key, "write_bytes")) { *wr = v; got |= 2; }
  }
  fclose(f);
  return got == 3 ? 0 : -1;
}

static int majflt_of(long pid, unsigned long long *mf) {
  char path[64], buf[4096];
  snprintf(path, sizeof path, "/proc/%ld/stat", pid);
  FILE *f = fopen(path, "r");
  if (!f) return -1;
  size_t n = fread(buf, 1, sizeof buf - 1, f);
  fclose(f);
  buf[n] = 0;
  char *p = strrchr(buf, ')');
  if (!p) return -1;
  int field = 2;
  for (p++; *p && field < 12; p++) if (*p == ' ') field++;
  return sscanf(p, "%llu", mf) == 1 ? 0 : -1;
}

int main(int argc, char **argv) {
  unsigned long long page = (unsigned long long)sysconf(_SC_PAGESIZE);
  if (argc < 2) { fprintf(stderr, "usage: qd-ioswap PID...\n"); return 2; }
  for (int i = 1; i < argc; i++) {
    char *end;
    long pid = strtol(argv[i], &end, 10);
    if (*end || pid <= 0) { fprintf(stderr, "qd-ioswap: not a pid: %s\n", argv[i]); return 2; }
    unsigned long long rd, wr, mf;
    if (io_of(pid, &rd, &wr) || majflt_of(pid, &mf)) continue;
    printf("%ld %llu %llu %llu\n", pid, rd, wr, mf * page);
  }
  return 0;
}
