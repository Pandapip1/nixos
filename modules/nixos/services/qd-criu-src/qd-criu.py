"""qd-criu: CRIU checkpoint/restore of fpgacc queue (qd) jobs, run as root through one sudo rule.

  qd-criu launch JOB -- CMD [ARG...]   run CMD as the calling user in a new PID and time namespace (init: qd-criu-init),
                                       wait for it, exit with its status
  qd-criu dump JOB                     checkpoint the job's tree into /var/lib/qd-criu/<uid>/JOB and end it
  qd-criu restore JOB                  restore it from there, wait for it, exit with its status
  qd-criu discard JOB                  delete the job's images

The job's state is /run/qd-criu/<uid>/JOB/status (one line, readable by the user): running, dumping, dumped,
dump-failed REASON, dump-refused REASON, restoring, restore-failed REASON, exited RC. pid holds "OUTER_PID STARTTIME"
of the job's init, whose process group is the whole job. Every task of a dumped tree must belong to the caller;
images are root-only, because CRIU restore as root trusts the credentials stored in them.
"""

import ctypes
import os
import pwd
import re
import shutil
import subprocess
import sys
import time

CRIU = "@criu@/bin/criu"
INIT = "@init@/bin/qd-criu-init"
USERS = set("@users@".split())
MIN_FREE_GB = int("@minFreeGb@")
IMAGES = "/var/lib/qd-criu"
RUN = "/run/qd-criu"
JOB_RE = re.compile(r"^[0-9]+[a-z]*-[A-Za-z0-9._+-]+$")
CLONE_NEWPID = 0x20000000
CLONE_NEWTIME = 0x80
PR_SET_CHILD_SUBREAPER = 36
SAFE_PATH = "/run/current-system/sw/bin"


def die(msg, code=2):
    print(f"qd-criu: {msg}", file=sys.stderr)
    sys.exit(code)


def caller():
    uid = os.environ.get("SUDO_UID", "")
    if os.getuid() != 0 or not uid.isdigit() or int(uid) == 0:
        die("run through sudo by a queue user")
    pw = pwd.getpwuid(int(uid))
    if pw.pw_name not in USERS:
        die(f"user {pw.pw_name} may not use qd-criu")
    return pw


def job_dirs(pw, job):
    if not JOB_RE.match(job):
        die(f"bad job name {job!r}")
    run = os.path.join(RUN, str(pw.pw_uid), job)
    img = os.path.join(IMAGES, str(pw.pw_uid), job)
    os.makedirs(os.path.dirname(run), mode=0o755, exist_ok=True)
    os.makedirs(run, mode=0o755, exist_ok=True)
    os.makedirs(os.path.dirname(img), mode=0o700, exist_ok=True)
    return run, img


def put(run, name, text):
    tmp = os.path.join(run, f".{name}.tmp")
    with open(tmp, "w") as f:
        f.write(text + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, os.path.join(run, name))


def get(run, name):
    try:
        with open(os.path.join(run, name)) as f:
            return f.read().strip()
    except FileNotFoundError:
        return ""


def starttime(pid):
    with open(f"/proc/{pid}/stat") as f:
        return f.read().rsplit(")", 1)[1].split()[19]


def record(run, pid):
    put(run, "pid", f"{pid} {starttime(pid)}")


def wait_child(pid):
    while True:
        try:
            _, st = os.waitpid(pid, 0)
        except InterruptedError:
            continue
        return os.WEXITSTATUS(st) if os.WIFEXITED(st) else 128 + os.WTERMSIG(st)


def finish(run, rc):
    while get(run, "status") == "dumping":
        time.sleep(0.2)
    if get(run, "status") != "dumped":
        put(run, "status", f"exited {rc}")
    return rc


def launch(pw, job, cmd):
    run, _ = job_dirs(pw, job)
    if get(run, "status") in ("running", "dumping", "restoring"):
        die(f"{job} is already {get(run, 'status')}")
    cwd = os.getcwd()
    os.unshare(CLONE_NEWPID | CLONE_NEWTIME)
    pid = os.fork()
    if pid == 0:
        os.setsid()
        os.setgroups(os.getgrouplist(pw.pw_name, pw.pw_gid))
        os.setgid(pw.pw_gid)
        os.setuid(pw.pw_uid)
        os.chdir(cwd)
        env = {"PATH": SAFE_PATH, "HOME": pw.pw_dir, "USER": pw.pw_name, "LOGNAME": pw.pw_name}
        os.execve(INIT, [INIT] + cmd, env)
    record(run, pid)
    put(run, "status", "running")
    return finish(run, wait_child(pid))


def tree(root):
    kids = {}
    for p in os.listdir("/proc"):
        if p.isdigit():
            try:
                with open(f"/proc/{p}/stat") as f:
                    ppid = f.read().rsplit(")", 1)[1].split()[1]
            except OSError:
                continue
            kids.setdefault(ppid, []).append(p)
    out, todo = [], [str(root)]
    while todo:
        p = todo.pop()
        out.append(p)
        todo.extend(kids.get(p, []))
    return out


def status_field(pid, key):
    with open(f"/proc/{pid}/status") as f:
        for line in f:
            if line.startswith(key + ":"):
                return line.split()[1:]
    return []


def target(pw, run):
    rec = get(run, "pid").split()
    if len(rec) != 2 or get(run, "status") != "running":
        return None, "not running under qd-criu"
    pid, st = rec
    try:
        if starttime(pid) != st:
            return None, "recorded init is gone"
        if status_field(pid, "NSpid")[-1:] != ["1"] or len(status_field(pid, "NSpid")) != 2:
            return None, "recorded process is not the init of a job namespace"
        for t in tree(pid):
            if any(int(x) != pw.pw_uid for x in status_field(t, "Uid")):
                return None, f"task {t} does not belong to {pw.pw_name}"
    except OSError as e:
        return None, f"cannot inspect the job: {e}"
    return pid, ""


def dump(pw, job):
    run, img = job_dirs(pw, job)
    pid, why = target(pw, run)
    if pid is None:
        die(why)
    rss_kb = sum(int((status_field(t, "VmRSS") or ["0"])[0]) for t in tree(pid))
    os.makedirs(os.path.dirname(img), mode=0o700, exist_ok=True)
    du = shutil.disk_usage(os.path.dirname(img))
    if du.free - rss_kb * 1024 < MIN_FREE_GB << 30:
        put(run, "status", "running")
        print(f"qd-criu: dump-refused disk: {du.free >> 30} GB free, tree holds {rss_kb >> 20} GB, minimum {MIN_FREE_GB} GB", file=sys.stderr)
        return 3
    new = img + ".new"
    shutil.rmtree(new, ignore_errors=True)
    os.makedirs(new, mode=0o700)
    put(run, "status", "dumping")
    r = subprocess.run([CRIU, "dump", "-t", pid, "-D", new, "-o", "dump.log", "-v4", "--file-locks",
                        "--link-remap", "--manage-cgroups=ignore"])
    if r.returncode != 0:
        put(run, "status", "running")
        print(f"qd-criu: dump-failed: criu rc {r.returncode}, log {new}/dump.log (the job keeps running)", file=sys.stderr)
        return 1
    shutil.rmtree(img, ignore_errors=True)
    os.replace(new, img)
    put(run, "status", "dumped")
    return 0


def restore(pw, job):
    run, img = job_dirs(pw, job)
    if not os.path.isdir(img):
        put(run, "status", "restore-failed no images")
        return 1
    if get(run, "status") in ("running", "dumping", "restoring"):
        die(f"{job} is {get(run, 'status')}")
    put(run, "status", "restoring")
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) != 0:
        put(run, "status", "restore-failed prctl")
        return 1
    pidfile = os.path.join(img, "restored.pid")
    r = subprocess.run([CRIU, "restore", "-D", img, "-o", "restore.log", "-v4", "-d", "--pidfile", pidfile,
                        "--file-locks", "--manage-cgroups=ignore"])
    if r.returncode != 0:
        put(run, "status", f"restore-failed criu rc {r.returncode}, log {img}/restore.log")
        return 1
    with open(pidfile) as f:
        pid = int(f.read().strip())
    record(run, pid)
    put(run, "status", "running")
    shutil.rmtree(img, ignore_errors=True)
    return finish(run, wait_child(pid))


def discard(pw, job):
    run, img = job_dirs(pw, job)
    if get(run, "status") in ("running", "dumping", "restoring"):
        die(f"{job} is {get(run, 'status')}")
    shutil.rmtree(img, ignore_errors=True)
    shutil.rmtree(img + ".new", ignore_errors=True)
    shutil.rmtree(run, ignore_errors=True)
    return 0


def main(argv):
    pw = caller()
    if len(argv) >= 4 and argv[1] == "launch" and argv[3] == "--" and len(argv) > 4:
        return launch(pw, argv[2], argv[4:])
    if len(argv) == 3 and argv[1] in ("dump", "restore", "discard"):
        return {"dump": dump, "restore": restore, "discard": discard}[argv[1]](pw, argv[2])
    die(__doc__.split("\n\n")[0])


if __name__ == "__main__":
    sys.exit(main(sys.argv))
