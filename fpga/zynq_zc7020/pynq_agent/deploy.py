#!/usr/bin/env python3
"""
Copy the agent + bitstreams to a PYNQ-Z2 (PYNQ Linux, SD boot) and (re)start it.

    python deploy.py [--host 192.168.2.99] [--user xilinx] [--password xilinx]
                     [--program 7] [--no-bits] [--bits 3,5,7,9]
                     [--backup NAME] [--restore NAME]

--bits      which viterbi_ps7_k<name>.bit to copy from ../vivado_project_ps7
            (default 3,5,7,9: the web demo's). "--bits 7chip" adds only the
            chip-configuration bitstream that validate/run_validation.py loads
            and leaves the web demo's bitstreams on the board as they are.
--backup    before anything else, copy the board's agent directory to
            /home/xilinx/NAME (refused if that exists already).
--restore   copy /home/xilinx/NAME back over the agent directory instead of
            uploading, then restart the agent.

The agent runs as root (needed for /dev/mem + FPGA manager) via nohup; it is
not installed as a service, so it stops on reboot. Rerun this to restart it.
"""
import argparse
import os
import socket
import sys
import time

import paramiko

HERE = os.path.dirname(os.path.abspath(__file__))
PROJ = os.path.join(HERE, "..", "vivado_project_ps7")
REMOTE_DIR = "/home/xilinx/viterbi_agent"
VENV_ENV = "source /etc/profile.d/pynq_venv.sh 2>/dev/null; source /etc/profile.d/xrt_setup.sh 2>/dev/null"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="192.168.2.99")
    ap.add_argument("--user", default="xilinx")
    ap.add_argument("--password", default=os.environ.get("PYNQ_PASSWORD", "xilinx"))
    ap.add_argument("--program", type=int, default=7, help="K to load at startup (0 = none)")
    ap.add_argument("--no-bits", action="store_true", help="only copy agent.py")
    ap.add_argument("--bits", default="3,5,7,9", help="bitstream names to copy, e.g. 7chip or 3,5,7,9,7chip")
    ap.add_argument("--backup", metavar="NAME", help="first copy the agent directory to /home/xilinx/NAME")
    ap.add_argument("--restore", metavar="NAME", help="put /home/xilinx/NAME back instead of uploading")
    args = ap.parse_args()
    for name in (args.backup, args.restore):
        if name and not name.replace("_", "").replace("-", "").isalnum():
            sys.exit(f"bad directory name {name!r}")

    # Connect from this machine's address on the board's subnet, so the
    # connection uses the direct link even when a VPN claims the route.
    sock = None
    try:
        prefix = args.host.rsplit(".", 1)[0]
        local = [x for x in socket.gethostbyname_ex(socket.gethostname())[2] if x.rsplit(".", 1)[0] == prefix]
        if local:
            sock = socket.create_connection((args.host, 22), timeout=10, source_address=(local[0], 0))
    except OSError as e:
        print(f"  (direct connection from the board's subnet failed: {e}; using the default route)")
        sock = None
    c = paramiko.SSHClient()
    c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    c.connect(args.host, username=args.user, password=args.password, timeout=10,
              look_for_keys=False, allow_agent=False, sock=sock)

    def run(cmd, sudo=False, timeout=60):
        if sudo:
            cmd = f"sudo -S -p '' bash -c {sh_quote(cmd)}"
        i, o, e = c.exec_command(cmd, timeout=timeout)
        if sudo:
            i.write(args.password + "\n")
            i.flush()
        out = (o.read() + e.read()).decode(errors="replace").strip()
        return out

    if args.backup:
        dst = f"/home/{args.user}/{args.backup}"
        out = run(f"if [ -e {dst} ]; then echo EXISTS; elif [ ! -d {REMOTE_DIR} ]; then echo NOSRC; "
                  f"else cp -a {REMOTE_DIR} {dst} && echo COPIED && ls -l {dst} && cd {dst} && md5sum *.bit agent.py; fi",
                  timeout=180)
        if "COPIED" not in out:
            print(f"  backup to {dst} not made: {out}")
            c.close()
            sys.exit(1)
        print(f"  backup: {REMOTE_DIR} -> {dst}")
        print("    " + out.replace(chr(10), chr(10) + "    "))

    if args.restore:
        src = f"/home/{args.user}/{args.restore}"
        run("pkill -f 'viterbi_agent/agent.py' || true", sudo=True)
        out = run(f"[ -d {src} ] && cp -a {src}/. {REMOTE_DIR}/ && echo RESTORED", sudo=True, timeout=180)
        if "RESTORED" not in out:
            print(f"  restore from {src} failed: {out}")
            c.close()
            sys.exit(1)
        print(f"  restored {REMOTE_DIR} from {src}")
    else:
        run(f"mkdir -p {REMOTE_DIR}; rm -f {REMOTE_DIR}/*.hwh")
        sftp = c.open_sftp()
        files = [(os.path.join(HERE, "agent.py"), "agent.py"),
                 (os.path.join(HERE, "fbloop.c"), "fbloop.c")]
        if not args.no_bits:
            for k in [n.strip() for n in args.bits.split(",") if n.strip()]:
                bit = os.path.join(PROJ, f"viterbi_ps7_k{k}.bit")
                if os.path.exists(bit):
                    files.append((bit, f"viterbi_ps7_k{k}.bit"))
                    note = os.path.join(PROJ, f"viterbi_ps7_k{k}.txt")
                    if k == "7" and os.path.exists(note) and "g0=79" in open(note).read().split():
                        print("  NOTE: this viterbi_ps7_k7.bit has the generators 117/155 (CCSDS order, like the")
                        print("        chip). The web server must take G0/G1 from the bitstream (sync_code_from_hw")
                        print("        in web/server.py); one that still encodes K=7 with 171/133 will not decode it.")
                else:
                    print(f"  (no bitstream viterbi_ps7_k{k}.bit)")
        for src, name in files:
            # upload beside the target, then rename: the agent never sees half a file
            sftp.put(src, f"{REMOTE_DIR}/{name}.part")
            sftp.posix_rename(f"{REMOTE_DIR}/{name}.part", f"{REMOTE_DIR}/{name}")
            print(f"  copied {name} ({os.path.getsize(src) // 1024} KB)")
        sftp.close()

    # Build the C frame loop on the board (the agent falls back to Python without it).
    out = run(f"cd {REMOTE_DIR} && gcc -O2 -Wall -shared -fPIC -o libfbloop.so fbloop.c && echo built")
    print("  libfbloop.so:", "built" if out.endswith("built") else f"build failed: {out}")

    # Stop any previous agent, then start a new one in the background.
    run("pkill -f 'viterbi_agent/agent.py' || true", sudo=True)
    time.sleep(1)
    prog = f"--program {args.program}" if args.program else ""
    run(f"{VENV_ENV}; cd {REMOTE_DIR}; "
        f"nohup python3 {REMOTE_DIR}/agent.py --host {args.host} {prog} "
        f"> {REMOTE_DIR}/agent.log 2>&1 &", sudo=True)
    for _ in range(40):
        time.sleep(1)
        log = run(f"cat {REMOTE_DIR}/agent.log 2>/dev/null")
        if "viterbi agent on" in log or "Error" in log or "Traceback" in log:
            break
    print(log[-2000:])
    c.close()
    sys.exit(0 if "viterbi agent on" in log else 1)


def sh_quote(s):
    return "'" + s.replace("'", "'\"'\"'") + "'"


if __name__ == "__main__":
    main()
