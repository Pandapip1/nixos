#include <libproc.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <unistd.h>

int main(int argc, char **argv) {
  long page = sysconf(_SC_PAGESIZE);
  if (argc < 2) { fprintf(stderr, "usage: qd-ioswap PID...\n"); return 2; }
  for (int i = 1; i < argc; i++) {
    char *end;
    long pid = strtol(argv[i], &end, 10);
    if (*end || pid <= 0) { fprintf(stderr, "qd-ioswap: not a pid: %s\n", argv[i]); return 2; }
    struct rusage_info_v4 ri;
    if (proc_pid_rusage((int)pid, RUSAGE_INFO_V4, (rusage_info_t *)&ri)) continue;
    printf("%ld %llu %llu %llu\n", pid, (unsigned long long)ri.ri_diskio_bytesread,
           (unsigned long long)ri.ri_diskio_byteswritten, (unsigned long long)ri.ri_pageins * (unsigned long long)page);
  }
  return 0;
}
