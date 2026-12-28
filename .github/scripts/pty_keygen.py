"""keygen / sign / verify with the password typed on a real terminal."""
import os, pty, re, select, subprocess, time
P = "tools/ReleaseSigner/ReleaseSigner.csproj"
subprocess.run(["dotnet", "build", P, "-v", "q"], check=True)
def run(args, answers):
    pid, fd = pty.fork()
    if pid == 0:
        os.execvp("dotnet", ["dotnet", "run", "--no-build", "--project", P, "--", *args])
    out, answers, seen, end = "", list(answers), 0, time.time() + 90
    while time.time() < end:
        if select.select([fd], [], [], 1)[0]:
            try: d = os.read(fd, 4096)
            except OSError: break
            if not d: break
            out += d.decode("utf8", "replace")
            n = len(re.findall(r"[Hh]eslo[^\n]*: ", out))
            if answers and n > seen:
                seen = n; time.sleep(.5); os.write(fd, answers.pop(0).encode() + b"\r")
    rc = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
    print(out); return rc, out
def check(ok, text):
    print(f"::{'notice' if ok else 'error'}::{'OK' if ok else 'FAILED'}: {text}", flush=True)
    if not ok: raise SystemExit(1)
k, pub, f, sig = "/tmp/k/a.p8", "/tmp/k/a.pub", "/tmp/f.json", "/tmp/f.sig"
pw = "Zkouska-heslo-123"
open(f, "w").write("{}")
rc, o = run(["keygen", k, pub], [pw, pw])
check(rc == 0 and os.path.exists(k) and os.path.exists(pub), f"keygen rc={rc}")
check(pw not in o, "password not echoed")
check("ENCRYPTED PRIVATE KEY" in open(k).read(), "private key encrypted")
rc, o = run(["keygen", "/tmp/k/b.p8"], [pw, "jine-heslo-12345"])
check(rc == 1 and not os.path.exists("/tmp/k/b.p8"), "different passwords refused")
rc, o = run(["sign", f, k, sig], [pw]); check(rc == 0, f"sign rc={rc}")
rc, o = run(["verify", f, sig, pub], []); check(rc == 0, "verify")
rc, o = run(["sign", f, k, "/tmp/g.sig"], ["spatne-heslo-123"]); check(rc == 1, "wrong password refused")
