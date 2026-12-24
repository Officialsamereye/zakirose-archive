# zr-power: turns the Zaki Rose Archive cloud servers on and off. Called by the Mac app (on demand and when
# projects land in a drop folder) and by the servers themselves (off when idle). Only start, stop and status,
# only for the servers named in VMS, only with the token.
import hmac, json, os
import functions_framework, google.auth, google.auth.transport.requests, requests

PROJECT, ZONE, TOKEN = os.environ["PROJECT"], os.environ.get("ZONE", "us-west1-b"), os.environ["TOKEN"]
VMS = [v for v in os.environ.get("VMS", "zr-lucid,zr-bridge").split(",") if v]
CORS = {"Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "Content-Type, X-ZR-Token",
        "Access-Control-Allow-Methods": "GET, POST, OPTIONS", "Cache-Control": "no-store"}

def api(method, path):
    creds, _ = google.auth.default(scopes=["https://www.googleapis.com/auth/cloud-platform"])
    creds.refresh(google.auth.transport.requests.Request())
    url = f"https://compute.googleapis.com/compute/v1/projects/{PROJECT}/zones/{ZONE}/instances/{path}"
    return requests.request(method, url, headers={"Authorization": "Bearer " + creds.token}, timeout=30)

def reply(body, code=200):
    return (json.dumps(body), code, {**CORS, "Content-Type": "application/json"})

def state(vm):
    r = api("GET", vm)
    return r.json().get("status", "UNKNOWN") if r.ok else f"ERROR {r.status_code}"

@functions_framework.http
def power(request):
    if request.method == "OPTIONS": return ("", 204, CORS)
    tok = request.headers.get("X-ZR-Token", "")
    if not tok or not hmac.compare_digest(tok, TOKEN): return reply({"error": "not allowed"}, 403)
    action, vm = request.args.get("action", "status"), request.args.get("vm", "")
    if action == "status": return reply({v: state(v) for v in VMS})
    if vm not in VMS: return reply({"error": "unknown server"}, 400)
    if action == "start":
        r = api("POST", f"{vm}/start")
    elif action == "stop":  # the local NVMe cache only holds temporary copies of LucidLink data; it rebuilds on start
        r = api("POST", f"{vm}/stop?discardLocalSsd=true")
    else: return reply({"error": "unknown action"}, 400)
    return reply({"vm": vm, "action": action, "ok": r.ok, "detail": None if r.ok else r.text[:300]}, 200 if r.ok else 502)
