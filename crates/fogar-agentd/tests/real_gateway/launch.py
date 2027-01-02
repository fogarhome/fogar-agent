"""Runs the REAL fogar-gateway locally for fogar-agent's E2E tier, with the gateway's own fake
OpenClaw and no STT/TTS. Run from the gateway checkout (its `tests.fakes` must import):

    cd "$FOGAR_GATEWAY_DIR" && PYTHONPATH=. uv run --locked python <path>/launch.py

Line protocol. stdout: `ready <port>` once the gateway answers, then one line per command.
stdin commands:
  user     -> `user <username> <password>` (creates a member account over the admin API, once)
  admin    -> `admin <username> <password>` (the same with role `admin`, once)
  devices  -> `devices <n>` (devices not retired: personal ones are what a login creates)
  revoke   -> `revoked <n>` (retires every device: live sessions close with 4200)
  restart  -> `restarted` (SIGTERM, i.e. close 1012, then the same port again, once the last
              `plant` is due: it goes off while the gateway is down)
  other <password> -> `other yes|no` (a second device of that user signs in, with the password
              the person chose; whether the gateway has `/automations`)
  plant <in_s> <text> -> `planted` (the other device creates a reminder)
  seen <id> -> `seen` (the other device marks that notice)
  left     -> `left <automations> <notices>` (what the other device still sees)
  queue on|off -> `queue on|off` (the fake OpenClaw's `queue` mode: one run at a time per
              conversation, the others wait in its queue, so a message sent during a turn stays
              `pending`; a text starting with `hold` keeps its run open until aborted)
EOF on stdin stops everything.

Gateway facts (290efa0): `POST /home/users` and `/home/devices` accept the machine's
`X-Admin-Token` (`require_admin` / `require_scope`); `POST /auth/login` over plain HTTP is allowed
from a loopback peer (`login_transport_ok`); `DELETE /home/devices/{id}` retires the device and
closes its sessions with 4200 (`close_client_sessions`). `UserCreate.password` needs 8+ chars.
History ids are OpenClaw's (`history_messages`: `__openclaw.id`), and `GET …/messages?before=`
pages by them; the fake records history without ids, so here each recorded row gets one, as the
real OpenClaw gives it (otherwise no older page could be asked for).
"""

import asyncio
import os
import secrets
import signal
import socket
import subprocess
import sys
import tempfile
import time

import httpx

from tests.fakes.openclaw import FakeOpenClawServer

ADMIN = secrets.token_hex(16)

_fake_record = FakeOpenClawServer._record


def _record_with_id(self, sk, role, text):
    """The fake's `_record`, plus the `__openclaw.id` real OpenClaw gives every history row."""
    _fake_record(self, sk, role, text)
    self.add_session(sk)["messages"][-1]["__openclaw"] = {"id": f"oc-{secrets.token_hex(8)}"}


FakeOpenClawServer._record = _record_with_id


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


async def start(env: dict, port: int) -> subprocess.Popen:
    gw = subprocess.Popen(
        [sys.executable, "-m", "uvicorn", "fogar_gateway.main:app", "--host", "127.0.0.1",
         "--port", str(port), "--ws-max-size", "1048576", "--timeout-graceful-shutdown", "5"],
        env=env, stdin=subprocess.DEVNULL, stdout=sys.stderr, stderr=sys.stderr,
    )
    async with httpx.AsyncClient() as c:
        for _ in range(1200):  # cold start of the gateway is ~30 s
            if gw.poll() is not None:
                raise SystemExit(f"gateway exited with {gw.returncode}")
            try:
                if (await c.get(f"http://127.0.0.1:{port}/.well-known/fogar-gateway")).status_code == 200:
                    return gw
            except httpx.TransportError:
                pass
            await asyncio.sleep(0.1)
    gw.terminate()
    raise SystemExit("gateway did not come up within 120 s")


def stop(gw: subprocess.Popen) -> None:
    gw.send_signal(signal.SIGTERM)
    try:
        gw.wait(timeout=15)
    except subprocess.TimeoutExpired:
        gw.kill()
        gw.wait()


async def main() -> None:
    token = secrets.token_hex(16)
    with tempfile.TemporaryDirectory(prefix="fogar-gw-e2e-") as home:
        async with FakeOpenClawServer(token=token) as oc:
            env = dict(
                os.environ,
                FOGAR_GATEWAY_HOME=home,
                GATEWAY_NAME="e2e",
                OPENCLAW_HOST="127.0.0.1",
                OPENCLAW_PORT=str(oc.port),
                OPENCLAW_TOKEN=token,
                STT_PROVIDER="off",
                TTS_PROVIDER="off",
                ADMIN_TOKEN=ADMIN,
                SESSION_REVALIDATE_INTERVAL_S="0.5",
            )
            subprocess.run([sys.executable, "-m", "fogar_gateway.cli.__main__", "init"], env=env,
                           stdin=subprocess.DEVNULL, stdout=sys.stderr, check=True)
            port = free_port()
            gw = await start(env, port)
            base = f"http://127.0.0.1:{port}"
            hdr = {"X-Admin-Token": ADMIN}
            print(f"ready {port}", flush=True)
            loop = asyncio.get_running_loop()
            due = earliest = 0.0
            try:
                async with (
                    httpx.AsyncClient(base_url=base, headers=hdr) as c,
                    httpx.AsyncClient(base_url=base) as phone,  # the second device
                ):
                    while line := await loop.run_in_executor(None, sys.stdin.readline):
                        cmd = line.strip()
                        if cmd == "user":
                            pw = secrets.token_hex(16)
                            r = await c.post("/home/users", json={
                                "username": "sito", "display_name": "Sito",
                                "password": pw, "role": "member",
                                "allowed_agents": None})  # all; older gateways ignore it
                            r.raise_for_status()
                            print(f"user sito {pw}", flush=True)
                        elif cmd == "admin":
                            pw = secrets.token_hex(16)
                            r = await c.post("/home/users", json={
                                "username": "jefa", "display_name": "Jefa",
                                "password": pw, "role": "admin", "allowed_agents": None})
                            r.raise_for_status()
                            print(f"admin jefa {pw}", flush=True)
                        elif cmd == "devices":
                            devices = await c.get("/home/devices")
                            devices.raise_for_status()
                            print(f"devices {len(devices.json())}", flush=True)
                        elif cmd == "revoke":
                            devices = await c.get("/home/devices")
                            devices.raise_for_status()
                            ids = [x["id"] for x in devices.json()]
                            for i in ids:
                                (await c.delete(f"/home/devices/{i}")).raise_for_status()
                            print(f"revoked {len(ids)}", flush=True)
                        elif cmd == "restart":
                            # Off the loop: the fake OpenClaw keeps answering while uvicorn drains.
                            await loop.run_in_executor(None, stop, gw)
                            if due:
                                assert time.time() < earliest, "it went off before the gateway stopped"
                                await asyncio.sleep(due - time.time())
                                due = 0.0
                            gw = await start(env, port)
                            print("restarted", flush=True)
                        elif cmd.startswith("other "):
                            r = await c.post("/auth/login", json={
                                "username": "sito", "password": cmd[6:], "device_name": "Other"})
                            r.raise_for_status()
                            phone.headers["Authorization"] = f"Bearer {r.json()['token']}"
                            r = await phone.get("/automations")
                            # Without them: 404, or the panel's page. Anything else is a failure.
                            has = r.status_code != 404 and "json" in r.headers["content-type"]
                            if r.status_code != 404:
                                r.raise_for_status()
                            # A gateway that lost them is not an older one.
                            with open("docs/client-protocol.md", encoding="utf-8") as f:
                                assert has == ("### `GET /automations`" in f.read()), \
                                    "/automations: what it documents is not what it serves"
                            print(f"other {'yes' if has else 'no'}", flush=True)
                        elif cmd.startswith("plant "):
                            _, in_s, text = cmd.split(" ", 2)
                            earliest = time.time() + int(in_s)
                            r = await phone.post("/automations", json={
                                "kind": "reminder", "in_s": int(in_s), "text": text,
                                "request_id": secrets.token_hex(8)})
                            r.raise_for_status()
                            due = time.time() + int(in_s) + 1  # whole seconds, rounded up
                            print("planted", flush=True)
                        elif cmd.startswith("seen "):
                            r = await phone.post(f"/notices/{cmd[5:]}/seen")
                            r.raise_for_status()
                            print("seen", flush=True)
                        elif cmd == "left":
                            n = []
                            for what in ("automations", "notices"):
                                r = await phone.get(f"/{what}")
                                r.raise_for_status()
                                n.append(len(r.json()[what]))
                            print(f"left {n[0]} {n[1]}", flush=True)
                        elif cmd in ("queue on", "queue off"):
                            oc.queue = cmd == "queue on"
                            print(cmd, flush=True)
                        else:
                            print(f"error unknown command {cmd!r}", flush=True)
            finally:
                await loop.run_in_executor(None, stop, gw)


asyncio.run(main())
