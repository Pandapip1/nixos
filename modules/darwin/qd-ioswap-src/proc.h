#include <stddef.h>
#include <sys/types.h>

int proc_counters(pid_t pid, unsigned long long *rd, unsigned long long *wr, unsigned long long *pagein);
int proc_parent_uid(pid_t pid, pid_t *ppid, uid_t *uid);
int proc_argv0(pid_t pid, char *buf, size_t len);
int proc_list(pid_t *pids, int max);
