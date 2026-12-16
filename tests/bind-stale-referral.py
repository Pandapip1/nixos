#!/usr/bin/env python3

import argparse
import contextlib
import hashlib
import json
from pathlib import Path
import re
import socket
import struct
import subprocess
import threading
import time


LOOPBACK = "127.0.0.1"
SYNTHETIC_ADDRESS = "192.0.2.123"
REFERRAL_TTL = 4
LOOPBACK_SANDBOX = '''
(version 1)
(allow default)
(deny network-outbound)
(allow network-outbound (remote ip "localhost:*"))
'''


def dns_name(name):
    return b"".join(bytes([len(label)]) + label.encode("ascii")
                    for label in name.rstrip(".").split(".") if label) + b"\x00"


def record(owner, kind, ttl, data):
    return dns_name(owner) + struct.pack("!HHIH", kind, 1, ttl, len(data)) + data


class Authority:
    def __init__(self, evidence):
        self.evidence = evidence
        self.socket = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.socket.bind((LOOPBACK, 0))
        self.socket.settimeout(0.2)
        self.port = self.socket.getsockname()[1]
        self.failing = threading.Event()
        self.finished = threading.Event()
        self.thread = threading.Thread(target=self.serve)
        self.thread.start()

    def close(self):
        self.finished.set()
        self.thread.join(timeout=2)
        self.socket.close()
        if self.thread.is_alive():
            raise RuntimeError("owned fixture authority did not stop")

    def serve(self):
        with self.evidence.open("w") as log:
            while not self.finished.is_set():
                try:
                    packet, client = self.socket.recvfrom(4096)
                except socket.timeout:
                    continue
                if client[0] != LOOPBACK:
                    continue
                try:
                    response, event = self.respond(packet)
                    log.write(json.dumps(event) + "\n")
                    log.flush()
                    self.socket.sendto(response, client)
                except (IndexError, struct.error, UnicodeDecodeError):
                    continue

    def respond(self, packet):
        question_end = 12
        labels = []
        while size := packet[question_end]:
            question_end += 1
            labels.append(packet[question_end:question_end + size].decode("ascii"))
            question_end += size
        question_end += 1
        qtype, _ = struct.unpack_from("!HH", packet, question_end)
        name = ".".join(labels).lower() + "."
        rd = struct.unpack_from("!H", packet, 2)[0] & 0x0100
        flags = 0x8000 | rd
        answers, referral, glue = [], [], []
        failure = self.failing.is_set()
        if name == "." and qtype == 2:
            flags |= 0x0400
            answers = [record(".", 2, 120, dns_name("root."))]
            glue = [record("root.", 1, 120, socket.inet_aton(LOOPBACK))]
            outcome = "root"
        elif failure:
            flags |= 2
            outcome = "SERVFAIL"
        elif name == "test.":
            referral = [record("test.", 2, REFERRAL_TTL, dns_name("ns.test."))]
            glue = [record("ns.test.", 1, REFERRAL_TTL, socket.inet_aton(LOOPBACK))]
            outcome = "referral"
        elif name.endswith(".test.") and qtype == 1:
            flags |= 0x0400
            answers = [record(name, 1, REFERRAL_TTL, socket.inet_aton(SYNTHETIC_ADDRESS))]
            outcome = "answer"
        else:
            flags |= 2
            outcome = "unexpected"
        header = packet[:2] + struct.pack("!HHHHH", flags, 1, len(answers), len(referral), len(glue))
        response = header + packet[12:question_end + 4] + b"".join(answers + referral + glue)
        return response, {"seconds": time.monotonic(), "name": name, "type": qtype, "outcome": outcome}


def digest(path):
    with path.open("rb") as source:
        checksum = hashlib.sha256()
        for block in iter(lambda: source.read(1024 * 1024), b""):
            checksum.update(block)
        return checksum.hexdigest()


def spare_port():
    with contextlib.closing(socket.socket(socket.AF_INET, socket.SOCK_DGRAM)) as sock:
        sock.bind((LOOPBACK, 0))
        return sock.getsockname()[1]


def verify_listener(process, port):
    if process.poll() is not None:
        raise RuntimeError(f"fixture resolver exited with status {process.returncode}")
    result = subprocess.run(
        ["/usr/sbin/lsof", "-nP", "-a", "-p", str(process.pid), "-iUDP", "-Fpn"],
        capture_output=True, text=True, timeout=3, check=True,
    )
    fields = result.stdout.splitlines()
    if f"p{process.pid}" not in fields or f"n{LOOPBACK}:{port}" not in fields:
        raise RuntimeError("fixture resolver does not own the requested UDP listener")


def query(process, dig, port, cwd, label, name, rd=True):
    verify_listener(process, port)
    command = [str(dig), "-r", "@" + LOOPBACK, "-p", str(port), name, "A",
               "+time=4", "+tries=1", "+edns=0", "+norecurse" if not rd else "+recurse"]
    begin = time.monotonic()
    result = subprocess.run(command, capture_output=True, text=True, timeout=6, cwd=cwd)
    elapsed = time.monotonic() - begin
    (cwd / (label + ".dig")).write_text(result.stdout + result.stderr)
    print(f"{label}: {elapsed:.3f}s exit={result.returncode}", flush=True)
    result.check_returncode()
    match = re.search(r"^;; ->>HEADER<<- .*?status: ([A-Z]+),", result.stdout, re.MULTILINE)
    if match is None:
        raise ValueError(f"{label}: missing DNS status")
    sections = {"ANSWER": [], "AUTHORITY": []}
    section = None
    for line in result.stdout.splitlines():
        if line.startswith(";; ") and line.endswith(" SECTION:"):
            section = sections.get(line[3:-9])
        elif not line.strip():
            section = None
        elif section is not None and not line.startswith(";"):
            owner, ttl, rrclass, kind, data = line.split(None, 4)
            section.append((owner.lower(), int(ttl), rrclass, kind, data.lower()))
    return match[1], sections


def authority_events(path):
    return [json.loads(line) for line in path.read_text().splitlines()]


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=3)


def run(args, evidence):
    authority = Authority(evidence / "authority.jsonl")
    try:
        resolver_port = spare_port()
        (evidence / "root.hint").write_text(". 120 IN NS root.\nroot. 120 IN A 127.0.0.1\n")
        stale = "yes" if args.serve_stale else "no"
        (evidence / "named.conf").write_text(f'''
options {{
    directory "{evidence}";
    pid-file none;
    session-keyfile none;
    port {authority.port};
    listen-on port {resolver_port} {{ 127.0.0.1; }};
    listen-on-v6 {{ none; }};
    allow-query {{ 127.0.0.1; }};
    allow-recursion {{ 127.0.0.1; }};
    query-source address 127.0.0.1;
    recursion yes;
    dnssec-validation no;
    qname-minimization strict;
    empty-zones-enable no;
    prefetch 0;
    synth-from-dnssec no;
    servfail-ttl 0;
    stale-cache-enable yes;
    stale-answer-enable {stale};
    stale-answer-client-timeout 0;
    stale-answer-ttl 0;
    max-stale-ttl 1h;
    resolver-query-timeout 3000;
}};
controls {{}};
zone "." {{ type hint; file "root.hint"; }};
logging {{
    channel fixture {{
        stderr; severity debug 3;
        print-time yes; print-category yes; print-severity yes;
    }};
    category default {{ fixture; }};
}};
''')
        argv = ["/usr/bin/sandbox-exec", "-p", LOOPBACK_SANDBOX, str(args.named), "-f", "-n", "1",
                "-c", str(evidence / "named.conf")]
        print(json.dumps({"named": str(args.named), "sha256": digest(args.named),
                          "authority_port": authority.port, "resolver_port": resolver_port,
                          "serve_stale": args.serve_stale}), flush=True)
        with (evidence / "named.log").open("w") as log:
            process = subprocess.Popen(argv, cwd=evidence, stdout=log, stderr=log)
            try:
                deadline = time.monotonic() + 5
                while time.monotonic() < deadline:
                    if process.poll() is not None:
                        raise RuntimeError(f"named exited {process.returncode} before ready")
                    if "running" in (evidence / "named.log").read_text():
                        break
                    time.sleep(0.05)
                else:
                    raise RuntimeError("owned named did not become ready")
                def observe(label, name, rd=True):
                    return query(process, args.dig, resolver_port, evidence, label, name, rd)

                events_path = evidence / "authority.jsonl"
                rc, initial = observe("01-seed", "cached.test.")
                seed_answers = initial["ANSWER"]
                if rc != "NOERROR" or len(seed_answers) != 1:
                    raise RuntimeError("seed query did not return one answer")
                owner, ttl, rrclass, kind, data = seed_answers[0]
                if (owner, rrclass, kind, data) != ("cached.test.", "IN", "A", SYNTHETIC_ADDRESS) or not 0 < ttl <= REFERRAL_TTL:
                    raise RuntimeError("seed answer does not match the fresh fixture record")
                seed_events = authority_events(events_path)
                if not any(e["name"] == "test." and e["outcome"] == "referral" for e in seed_events):
                    raise RuntimeError("authority did not serve the fixture referral")
                if not any(e["name"] == owner and e["type"] == 1 and e["outcome"] == "answer" for e in seed_events):
                    raise RuntimeError("authority did not serve the seeded A record")

                time.sleep(REFERRAL_TTL + 0.25)
                rc, aged = observe("02-aged-cache-only", "uncached.test.", rd=False)
                rc_aged = rc
                if aged["ANSWER"] or authority_events(events_path) != seed_events:
                    raise RuntimeError("aged cache-only probe returned an answer or contacted the authority")
                child = [rr for rr in aged["AUTHORITY"] if rr[0] == "test." and rr[3] == "NS"]
                aged_referral = rc == "NOERROR" and child == [("test.", 0, "IN", "NS", "ns.test.")]
                if child and not aged_referral:
                    raise RuntimeError("aged child referral has unexpected status, TTL or target")

                log_path = evidence / "named.log"
                log_start = log_path.stat().st_size
                authority.failing.set()
                rc, failed = observe("03-failed-authority", "uncached.test.")
                with log_path.open("rb") as named_log:
                    named_log.seek(log_start)
                    failure_log = named_log.read().decode(errors="replace")
                if rc != "SERVFAIL" or failed["ANSWER"]:
                    raise RuntimeError("uncached query did not return an empty SERVFAIL")
                failed_events = authority_events(events_path)[len(seed_events):]
                if not any(e["name"] in {"test.", "uncached.test."} and e["outcome"] == "SERVFAIL" for e in failed_events):
                    raise RuntimeError("no matching upstream SERVFAIL in the authority transcript")

                rc, terminal = observe("04-terminal-stale", "cached.test.")
                if args.serve_stale:
                    if rc != "NOERROR" or terminal["ANSWER"] != [("cached.test.", 0, "IN", "A", SYNTHETIC_ADDRESS)]:
                        raise RuntimeError("enabled stale answer did not return the expired fixture A record")
                elif rc != "SERVFAIL" or terminal["ANSWER"]:
                    raise RuntimeError("disabled stale answer did not return an empty SERVFAIL")

                owning_lines = [line.lower() for line in failure_log.splitlines()
                                if re.search(r"(?<![a-z0-9.-])uncached\.test\.?(?![a-z0-9.-])", line, re.I)]
                loop = any("recursion loop detected" in line for line in owning_lines)
                delegation = any("stale answer used (delegation)" in line for line in owning_lines)
                if args.serve_stale:
                    verdict = "reproduced" if aged_referral and loop and delegation else "inconclusive"
                else:
                    verdict = "control-matched-loop-signature" if loop and delegation else "control"
                result = {"verdict": verdict, "serve_stale": args.serve_stale,
                          "aged_cache_status": rc_aged, "aged_child_referral": aged_referral,
                          "loop_logged_for_query": loop, "stale_delegation_logged_for_query": delegation,
                          "upstream_failures": sum(e["outcome"] == "SERVFAIL" for e in failed_events)}
                (evidence / "result.json").write_text(json.dumps(result, indent=2) + "\n")
                print(json.dumps(result), flush=True)
                if verdict not in {"reproduced", "control"}:
                    raise SystemExit(2)
            finally:
                stop(process)
    finally:
        authority.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--named", type=Path, required=True)
    parser.add_argument("--dig", type=Path, required=True)
    parser.add_argument("--evidence", type=Path, required=True)
    parser.add_argument("--serve-stale", action=argparse.BooleanOptionalAction, default=True)
    args = parser.parse_args()
    for executable in (args.named, args.dig):
        if not executable.is_absolute() or not executable.is_file():
            parser.error("named and dig must be absolute paths to existing binaries")
    evidence = args.evidence.resolve()
    if not evidence.is_relative_to(Path("/private/tmp")):
        parser.error("provide a new isolated evidence directory in /private/tmp")
    evidence.mkdir(mode=0o700)
    run(args, evidence)


if __name__ == "__main__":
    main()
