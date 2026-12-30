#include <libproc.h>
#include <string.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include "proc.h"

int proc_counters(pid_t pid, unsigned long long *rd, unsigned long long *wr, unsigned long long *pagein) {
  struct rusage_info_v4 ri;
  if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&ri)) return -1;
  *rd = ri.ri_diskio_bytesread;
  *wr = ri.ri_diskio_byteswritten;
  *pagein = ri.ri_pageins * (unsigned long long)sysconf(_SC_PAGESIZE);
  return 0;
}

int proc_parent_uid(pid_t pid, pid_t *ppid, uid_t *uid) {
  struct proc_bsdinfo bi;
  if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bi, sizeof bi) != (int)sizeof bi) return -1;
  *ppid = (pid_t)bi.pbi_ppid;
  *uid = bi.pbi_uid;
  return 0;
}

int proc_argv0(pid_t pid, char *buf, size_t len) {
  int mib[3] = {CTL_KERN, KERN_PROCARGS2, pid};
  char args[8192];
  size_t size = sizeof args;
  if (sysctl(mib, 3, args, &size, NULL, 0) || size <= sizeof(int)) return -1;
  char *p = args + sizeof(int), *end = args + size;
  while (p < end && *p) p++;
  while (p < end && !*p) p++;
  if (p >= end) return -1;
  size_t n = strnlen(p, (size_t)(end - p));
  if (n >= len) n = len - 1;
  memcpy(buf, p, n);
  buf[n] = 0;
  return 0;
}

int proc_list(pid_t *pids, int max) {
  int bytes = proc_listallpids(pids, max * (int)sizeof(pid_t));
  return bytes < 0 ? -1 : bytes / (int)sizeof(pid_t);
}
