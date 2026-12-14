#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static const int forwarded[] = {SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGUSR1, SIGUSR2};
static volatile sig_atomic_t pending;

static void note(int sig) { pending = sig; }

static void handle(int sig, void (*fn)(int)) {
  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_handler = fn;
  sigaction(sig, &sa, NULL);
}

static void forward(void) {
  int sig = pending;
  pending = 0;
  handle(sig, SIG_IGN);
  kill(0, sig);
  handle(sig, note);
}

int main(int argc, char **argv) {
  if (argc < 2) {
    fprintf(stderr, "usage: %s CMD [ARG...]\n", argv[0]);
    return 2;
  }
  for (size_t i = 0; i < sizeof forwarded / sizeof forwarded[0]; i++) handle(forwarded[i], note);
  pid_t child = fork();
  if (child < 0) {
    perror("fork");
    return 1;
  }
  if (child == 0) {
    for (size_t i = 0; i < sizeof forwarded / sizeof forwarded[0]; i++) handle(forwarded[i], SIG_DFL);
    execvp(argv[1], argv + 1);
    perror(argv[1]);
    _exit(127);
  }
  for (;;) {
    int st;
    pid_t p = wait(&st);
    if (p < 0 && errno == EINTR) {
      if (pending) forward();
      continue;
    }
    if (p < 0) return 1;
    if (pending) forward();
    if (p == child) return WIFEXITED(st) ? WEXITSTATUS(st) : 128 + WTERMSIG(st);
  }
}
