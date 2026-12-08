#!/usr/bin/env python3
import argparse, json, os, socket, subprocess, sys, time


class DapClient:
    """Minimal DAP client: stdio (lldb-dap, ...) or tcp (netcoredbg --server=PORT)."""

    def __init__(self, transport, adapter, netcoredbg=None, port=47110, cwd=None, timeout=20.0):
        self.timeout = timeout
        self.proc, self.sock, self.buf, self.seq = None, None, b"", 0
        self.output = []
        self.stopped = False
        self.exited = False
        self.initialized = False
        if transport == "tcp":
            self.proc = subprocess.Popen(
                [netcoredbg, "--interpreter=vscode", f"--server={port}"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, cwd=cwd)
            for _ in range(100):
                try:
                    self.sock = socket.create_connection(("127.0.0.1", port), timeout=1)
                    break
                except OSError:
                    time.sleep(0.1)
            if self.sock is None:
                raise RuntimeError("adapter did not start listening")
            self.sock.settimeout(0.5)
        else:
            self.proc = subprocess.Popen(
                [adapter], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL, cwd=cwd, bufsize=0)

    # --- io ---
    def _write(self, obj):
        data = json.dumps(obj).encode()
        head = b"Content-Length: %d\r\n\r\n" % len(data)
        if self.sock:
            self.sock.sendall(head + data)
        else:
            self.proc.stdin.write(head + data)
            self.proc.stdin.flush()

    def _read_raw(self):
        if self.sock:
            while b"\r\n\r\n" not in self.buf:
                chunk = self.sock.recv(65536)
                if not chunk:
                    return None
                self.buf += chunk
            head, self.buf = self.buf.split(b"\r\n\r\n", 1)
            length = int([l for l in head.decode().split("\r\n")
                          if l.lower().startswith("content-length")][0].split(":")[1])
            while len(self.buf) < length:
                self.buf += self.sock.recv(65536)
            body, self.buf = self.buf[:length], self.buf[length:]
            return json.loads(body)
        import select
        fd = self.proc.stdout
        head = b""
        while not head.endswith(b"\r\n\r\n"):
            if not select.select([fd], [], [], 0.5)[0]:
                raise socket.timeout()
            ch = fd.read(1)
            if not ch:
                return None
            head += ch
        length = int([l for l in head.decode().split("\r\n")
                      if l.lower().startswith("content-length")][0].split(":")[1])
        body = b""
        while len(body) < length:
            if not select.select([fd], [], [], 0.5)[0]:
                raise socket.timeout()
            chunk = fd.read(length - len(body))
            if not chunk:
                return None
            body += chunk
        return json.loads(body)

    def _handle(self, msg):
        if msg.get("type") == "event":
            ev = msg.get("event")
            if ev == "output":
                self.output.append(msg["body"].get("output", ""))
            elif ev == "stopped":
                self.stopped = True
            elif ev == "exited":
                self.exited = True
            elif ev == "initialized":
                self.initialized = True
        return msg

    def request(self, command, arguments, timeout=None):
        self.seq += 1
        self._write({"seq": self.seq, "type": "request",
                     "command": command, "arguments": arguments})
        deadline = time.time() + (timeout or self.timeout)
        while time.time() < deadline:
            try:
                msg = self._read_raw()
            except socket.timeout:
                continue
            except (OSError, ValueError):
                continue
            if msg is None:
                return None
            if msg.get("type") == "response" and msg.get("request_seq") == self.seq:
                return msg
            self._handle(msg)
        return None

    def wait_for(self, event, timeout=None):
        deadline = time.time() + (timeout or self.timeout)
        while time.time() < deadline:
            if event == "initialized" and self.initialized:
                return True
            if event == "stopped" and self.stopped:
                return True
            if event == "exited" and self.exited:
                return True
            try:
                msg = self._read_raw()
            except socket.timeout:
                continue
            except (OSError, ValueError):
                continue
            if msg is None:
                return False
            self._handle(msg)
        return False

    def close(self, terminate_debuggee=False):
        try:
            self.request("disconnect", {"terminateDebuggee": terminate_debuggee}, timeout=3)
        except Exception:
            pass
        if self.sock:
            try:
                self.sock.close()
            except OSError:
                pass
        if self.proc:
            self.proc.terminate()
            try:
                self.proc.wait(3)
            except subprocess.TimeoutExpired:
                self.proc.kill()


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--adapter", default=None,
                    help="adapter binary (lldb-dap, netcoredbg, ...)")
    ap.add_argument("--transport", choices=["auto", "stdio", "tcp"], default="auto",
                    help="auto: tcp for netcoredbg, stdio otherwise")
    ap.add_argument("--request", choices=["launch", "attach"], default="launch")
    ap.add_argument("--pid", type=int, default=None, help="PID for --request attach")
    ap.add_argument("--program", default=None,
                    help="executable/.dll relative to --cwd (launch only)")
    ap.add_argument("--source", required=False, help="file to put the breakpoint in")
    ap.add_argument("--line", type=int, required=False, help="breakpoint line")
    ap.add_argument("--cwd", default=".")
    ap.add_argument("--args", default="", help="program arguments as a string")
    ap.add_argument("--env", action="append", default=[], metavar="K=V")
    ap.add_argument("--port", type=int, default=47110, help="TCP port for netcoredbg")
    ap.add_argument("--timeout", type=float, default=20.0)
    a = ap.parse_args()

    cwd = os.path.abspath(a.cwd)
    adapter = a.adapter or "netcoredbg"
    transport = a.transport
    if transport == "auto":
        transport = "tcp" if os.path.basename(adapter).startswith("netcoredbg") else "stdio"

    launch_args = {}
    if a.request == "launch":
        if not a.program:
            print("FAIL: --program is required for launch", file=sys.stderr)
            return 2
        program = a.program if os.path.isabs(a.program) else os.path.join(cwd, a.program)
        if not os.path.isfile(program):
            print(f"FAIL: no such file: {program}", file=sys.stderr)
            return 2
        launch_args = {"program": a.program if os.path.isabs(a.program)
                       else os.path.relpath(program, cwd), "cwd": cwd}
        if a.args:
            launch_args["args"] = a.args.split()
        if a.env:
            if transport == "stdio":
                launch_args["env"] = a.env        # lldb-dap: ["K=V", ...]
            else:
                launch_args["env"] = dict(e.split("=", 1) for e in a.env)  # netcoredbg: {K: V}
    else:
        if not a.pid:
            print("FAIL: --pid is required for attach", file=sys.stderr)
            return 2
        launch_args = {"pid": a.pid, "cwd": cwd}

    try:
        client = DapClient(transport, adapter, adapter, port=a.port, cwd=cwd, timeout=a.timeout)
    except Exception as e:
        print(f"FAIL: cannot start adapter: {e}", file=sys.stderr)
        return 3

    result = {"transport": transport, "request": a.request}
    init = client.request("initialize", {
        "adapterID": "lldb" if transport == "stdio" else "coreclr",
        "linesStartAt1": True, "columnsStartAt1": True, "pathFormat": "path",
        "clientID": "helix"})
    result["initialize_ok"] = bool(init and init.get("success"))

    resp = client.request(a.request, launch_args)
    result["launch_ok"] = bool(resp and resp.get("success"))
    if resp and not resp.get("success"):
        result["launch_error"] = resp

    client.wait_for("initialized", timeout=min(a.timeout, 5)) or client.exited
    if a.source and a.line:
        bp = client.request("setBreakpoints", {
            "source": {"path": os.path.abspath(a.source)},
            "breakpoints": [{"line": a.line}]})
        result["breakpoints_verified"] = bool(
            bp and bp.get("success")
            and all(b.get("verified") for b in bp["body"]["breakpoints"]))
    client.request("configurationDone", {})

    client.wait_for("stopped", timeout=a.timeout)
    result["breakpoint_hit"] = client.stopped
    if client.stopped:
        threads = client.request("threads", {})
        tid = None
        if threads and threads.get("success"):
            t = threads["body"].get("threads") or []
            tid = t[0]["id"] if t else None
        if tid is not None:
            st = client.request("stackTrace", {"threadId": tid, "startFrame": 0, "levels": 3})
            if st and st.get("success") and st["body"]["stackFrames"]:
                top = st["body"]["stackFrames"][0]
                result["frame"] = {"name": top.get("name"), "line": top.get("line"),
                                   "file": (top.get("source") or {}).get("path")}
                sc = client.request("scopes", {"frameId": top["id"]})
                if sc and sc.get("success"):
                    for s_ in sc["body"]["scopes"]:
                        if s_.get("variablesReference"):
                            vr = client.request("variables",
                                                {"variablesReference": s_["variablesReference"]})
                            if vr and vr.get("success"):
                                result.setdefault("scopes", {})[s_["name"]] = {
                                    v["name"]: v["value"] for v in vr["body"]["variables"]}
            client.request("continue", {"threadId": tid})
        client.wait_for("exited", timeout=5)
    result["exited"] = client.exited
    result["output"] = "".join(client.output)[-2000:]
    client.close()

    print(json.dumps(result, indent=2, ensure_ascii=False))
    ok = result["launch_ok"] and (result.get("breakpoint_hit") or not (a.source and a.line))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
