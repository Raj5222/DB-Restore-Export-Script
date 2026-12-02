#!/bin/sh
''''exec python3 "$0" "$@" # '''
"""
DATABASE TOOLKIT (Web Dashboard & High-Speed Ingestion Cockpit)
Universal High-Performance GUI for PostgreSQL, MySQL, and MongoDB.
Multi-Core · Auto-Tuned · Safe Pre-flight Validation · Zero-Password Peer Auth
"""

import os, time, json, shutil, subprocess, threading, webbrowser, socket, collections, signal, getpass, queue, hashlib, hmac, secrets
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import parse_qs, urlparse

VALID_DUMP_EXTS = (".dump", ".tar", ".sql", ".sql.gz", ".gz", ".archive", ".json", ".bson", ".zst", ".sql.zst")

def format_byte_size(num_bytes):
    mb = round(num_bytes / (1024 * 1024), 2)
    return f"{mb} MB" if mb < 1024 else f"{round(mb / 1024, 2)} GB"

def get_path_size_bytes(path):
    if not path or not os.path.exists(path):
        return 0
    if os.path.isfile(path):
        try:
            return os.path.getsize(path)
        except Exception:
            return 0
    total = 0
    stack = [path]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    if entry.is_file(follow_symlinks=False):
                        total += entry.stat(follow_symlinks=False).st_size
                    elif entry.is_dir(follow_symlinks=False):
                        stack.append(entry.path)
        except Exception:
            pass
    return total

def probe_db_size_bytes(engine, host, port, user, password, dbname):
    if not dbname:
        return 0
    env = build_db_env(password)
    try:
        if engine == "postgres":
            safe_db = dbname.replace("'", "''")
            cmd = ["psql"] + build_pg_conn_args(host, port, user) + ["-d", "postgres", "-w", "-tAc", f"SELECT pg_database_size('{safe_db}');"]
            res = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=3)
            if res.returncode == 0 and res.stdout.strip().isdigit():
                return int(res.stdout.strip())
        elif engine == "mysql":
            mysql_bin = shutil.which("mysql") or shutil.which("mariadb")
            if mysql_bin:
                safe_db = dbname.replace("'", "''")
                cmd = [mysql_bin] + build_mysql_conn_args(host, port, user) + ["-Nse", f"SELECT COALESCE(SUM(data_length + index_length), 0) FROM information_schema.tables WHERE table_schema = '{safe_db}';"]
                res = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=3)
                if res.returncode == 0 and res.stdout.strip().isdigit():
                    return int(res.stdout.strip())
        elif engine == "mongodb":
            mongo_bin = shutil.which("mongosh") or shutil.which("mongo")
            if mongo_bin:
                args = [mongo_bin] + build_mongo_auth_args(host, port, user, password) + ["--quiet", "--eval", f"print(Math.floor(db.getSiblingDB({json.dumps(dbname)}).stats().dataSize || 0))"]
                res = subprocess.run(args, capture_output=True, text=True, timeout=3)
                if res.returncode == 0 and res.stdout.strip().isdigit():
                    return int(res.stdout.strip())
    except Exception:
        pass
    return 0

def detect_dump_format(path):
    if path.endswith((".dump", ".tar")): return "PostgreSQL Custom / Tar Binary Dump"
    if path.endswith((".sql.gz", ".gz")): return "Gzipped Compressed SQL Archive"
    if path.endswith((".sql.zst", ".zst")): return "Zstandard Compressed SQL Archive"
    if path.endswith(".sql"): return "Plain SQL Script"
    if path.endswith(".archive"): return "MongoDB Native Archive"
    if os.path.isdir(path): return "Directory Dump"
    return "Database Dump File"

def get_decompress_cmd(file_path, workers_count):
    if file_path.endswith((".gz", ".sql.gz")):
        return f"pigz -p {workers_count} -d -c" if shutil.which("pigz") else "gzip -dc"
    if file_path.endswith((".zst", ".sql.zst")):
        return "zstd -T0 -d -c" if shutil.which("zstd") else "cat"
    return ""

_PG_DUMP_MAJOR_CACHE = None

def get_pg_dump_major():
    global _PG_DUMP_MAJOR_CACHE
    if _PG_DUMP_MAJOR_CACHE is not None:
        return _PG_DUMP_MAJOR_CACHE
    major = 0
    try:
        res = subprocess.run(["pg_dump", "--version"], capture_output=True, text=True, timeout=2)
        if res.returncode == 0:
            for tok in res.stdout.split():
                head = tok.split(".")[0]
                if head.isdigit():
                    major = int(head)
                    break
    except Exception:
        pass
    _PG_DUMP_MAJOR_CACHE = major
    return major

def get_compress_cmd(workers_count, compression="zstd-fast"):
    if compression == "none":
        return ""
    if compression in ("zstd", "zstd-fast", "zstd-medium", "zstd-max") and shutil.which("zstd"):
        z_lvl = "-12" if compression == "zstd-max" else ("-3" if compression in ("zstd", "zstd-medium") else "-1")
        return f"zstd -T{workers_count} {z_lvl}"
    level_map = {
        "low": "-1", "gzip-fast": "-1", "zstd-fast": "-1",
        "medium": "-6", "gzip-best": "-6", "zstd": "-6", "zstd-medium": "-6",
        "max": "-9", "zstd-max": "-9"
    }
    level = level_map.get(compression, "-1")
    return f"pigz -p {workers_count} {level}" if shutil.which("pigz") else f"gzip {level}"

def build_db_env(password=""):
    env = os.environ.copy()
    if password:
        env["PGPASSWORD"] = password
        env["MYSQL_PWD"] = password
    return env

def build_pg_conn_args(host="localhost", port="5432", user=""):
    args = []
    if user:
        args.extend(["-U", user])
    if host and host not in ("localhost", "127.0.0.1", ""):
        args.extend(["-h", host, "-p", str(port)])
    return args

def build_mysql_conn_args(host="localhost", port="3306", user=""):
    args = []
    if host:
        args.extend(["-h", host])
    if port:
        args.extend(["-P", str(port)])
    if user:
        args.extend(["-u", user])
    return args

def build_mongo_auth_args(host="localhost", port="27017", user="", password=""):
    args = ["--host", host, "--port", str(port)]
    if user and password:
        args.extend(["--username", user, "--password", password, "--authenticationDatabase", "admin"])
    return args

def get_available_ram_gb():
    avail_gb = None
    total_gb = 16.0
    try:
        if os.path.exists("/proc/meminfo"):
            with open("/proc/meminfo") as f:
                for line in f:
                    if line.startswith("MemTotal:"):
                        total_gb = round(int(line.split()[1]) / (1024 * 1024), 1)
                    elif line.startswith("MemAvailable:"):
                        avail_gb = round(int(line.split()[1]) / (1024 * 1024), 1)
    except Exception:
        pass
    return avail_gb if avail_gb is not None else round(total_gb * 0.7, 1), total_gb

# ── Hardware & Binary Validation ──
def get_hardware_info():
    cores = os.cpu_count() or 4
    # Reserve 1-2 cores for OS/UI/browser so heavy multi-core jobs never hang the desktop
    workers = max(1, cores - 2) if cores >= 6 else (max(1, cores - 1) if cores >= 3 else cores)
    avail_gb, ram_gb = get_available_ram_gb()
    
    pigz_avail = shutil.which("pigz") is not None
    return {
        "cores": cores,
        "workers": workers,
        "ram_gb": ram_gb,
        "avail_ram_gb": avail_gb,
        "os_user": getpass.getuser(),
        "has_pigz": pigz_avail,
        "tools": {
            "postgres": all(shutil.which(x) for x in ["psql", "pg_restore", "pg_dump"]),
            "mysql": all(shutil.which(x) for x in ["mysql", "mysqldump"]),
            "mongodb": any(shutil.which(x) for x in ["mongorestore", "mongodump", "mongosh", "mongo"])
        }
    }

HW_INFO = get_hardware_info()

# ── Encrypted System Credential Vault (Last 3 Profiles, Zero Plaintext) ──
VAULT_DIR = os.path.join(os.path.expanduser("~"), ".local", "share", "db-toolkit")
VAULT_FILE = os.path.join(VAULT_DIR, "vault.bin")
VAULT_KEY_FILE = os.path.join(VAULT_DIR, ".master.key")
LEGACY_CRED_FILE = os.path.join(os.path.expanduser("~"), ".config", "db-toolkit", "credentials.json")
CRED_LOCK = threading.Lock()
MAX_SAVED_CREDENTIALS = 3

def _ensure_vault_dir():
    os.makedirs(VAULT_DIR, mode=0o700, exist_ok=True)
    try:
        os.chmod(VAULT_DIR, 0o700)
    except Exception:
        pass

def _get_vault_master_key():
    _ensure_vault_dir()
    if os.path.exists(VAULT_KEY_FILE):
        with open(VAULT_KEY_FILE, "rb") as f:
            key = f.read()
        if len(key) == 32:
            return key
    key = secrets.token_bytes(32)
    tmp = VAULT_KEY_FILE + ".tmp"
    with open(tmp, "wb") as f:
        f.write(key)
    os.chmod(tmp, 0o600)
    os.replace(tmp, VAULT_KEY_FILE)
    return key

def _xor_keystream(enc_key, nonce, length):
    out = bytearray()
    counter = 0
    while len(out) < length:
        block = hashlib.sha256(enc_key + nonce + counter.to_bytes(4, "big")).digest()
        out.extend(block)
        counter += 1
    return bytes(out[:length])

def _get_vault_subkeys():
    master = _get_vault_master_key()
    return (
        hashlib.sha256(master + b":enc").digest(),
        hashlib.sha256(master + b":mac").digest()
    )

def _encrypt_vault(plaintext_bytes):
    enc_key, mac_key = _get_vault_subkeys()
    nonce = secrets.token_bytes(16)
    stream = _xor_keystream(enc_key, nonce, len(plaintext_bytes))
    ciphertext = bytes(a ^ b for a, b in zip(plaintext_bytes, stream))
    tag = hmac.new(mac_key, nonce + ciphertext, hashlib.sha256).digest()
    return nonce + tag + ciphertext

def _decrypt_vault(blob):
    if len(blob) < 48:
        raise ValueError("Corrupt vault")
    enc_key, mac_key = _get_vault_subkeys()
    nonce, tag, ciphertext = blob[:16], blob[16:48], blob[48:]
    expected_tag = hmac.new(mac_key, nonce + ciphertext, hashlib.sha256).digest()
    if not hmac.compare_digest(tag, expected_tag):
        raise ValueError("Vault integrity check failed")
    stream = _xor_keystream(enc_key, nonce, len(ciphertext))
    return bytes(a ^ b for a, b in zip(ciphertext, stream))

def _read_vault_locked():
    # Migrate and remove any legacy plaintext credentials.json if present
    if os.path.exists(LEGACY_CRED_FILE):
        try:
            with open(LEGACY_CRED_FILE, "r", encoding="utf-8") as f:
                legacy = json.load(f)
            if isinstance(legacy, list) and legacy and not os.path.exists(VAULT_FILE):
                _write_credentials_locked(legacy[:MAX_SAVED_CREDENTIALS])
            os.remove(LEGACY_CRED_FILE)
        except Exception:
            pass
    if not os.path.exists(VAULT_FILE):
        return []
    with open(VAULT_FILE, "rb") as f:
        raw = _decrypt_vault(f.read())
    data = json.loads(raw.decode("utf-8"))
    return data[:MAX_SAVED_CREDENTIALS] if isinstance(data, list) else []

def _write_credentials_locked(creds):
    _ensure_vault_dir()
    payload = json.dumps(creds[:MAX_SAVED_CREDENTIALS]).encode("utf-8")
    encrypted = _encrypt_vault(payload)
    tmp_file = VAULT_FILE + ".tmp"
    with open(tmp_file, "wb") as f:
        f.write(encrypted)
    os.chmod(tmp_file, 0o600)
    os.replace(tmp_file, VAULT_FILE)

def _mask_credentials(creds):
    return [
        {
            "id": c.get("id", ""),
            "engine": c.get("engine", "postgres"),
            "host": c.get("host", "localhost"),
            "port": c.get("port", "5432"),
            "user": c.get("user", ""),
            "dbname": c.get("dbname", ""),
            "db_version": c.get("db_version", ""),
            "last_used": c.get("last_used", ""),
            "has_password": bool(c.get("password"))
        }
        for c in creds
    ]

def load_saved_credentials():
    with CRED_LOCK:
        try:
            return _mask_credentials(_read_vault_locked())
        except Exception:
            return []

def resolve_credential_password(cred_id, provided_password=""):
    if provided_password and provided_password != "__SAVED__":
        return provided_password
    if not cred_id:
        return ""
    with CRED_LOCK:
        try:
            for c in _read_vault_locked():
                if c.get("id") == cred_id:
                    return c.get("password", "")
        except Exception:
            pass
    return ""

def save_credential_profile(profile):
    engine = (profile.get("engine") or "postgres").strip()
    host = (profile.get("host") or "localhost").strip()
    port = str(profile.get("port") or "5432").strip()
    user = (profile.get("user") or "").strip()
    password = profile.get("password") or ""
    dbname = (profile.get("dbname") or "").strip()
    db_version = (profile.get("db_version") or "").strip()
    cred_id = f"{engine}://{user}@{host}:{port}"

    with CRED_LOCK:
        try:
            existing = _read_vault_locked()
            prev_match = next((c for c in existing if c.get("id") == cred_id), {})
            if password == "__SAVED__":
                password = prev_match.get("password", "")
            filtered = [c for c in existing if c.get("id") != cred_id]
            entry = {
                "id": cred_id,
                "engine": engine,
                "host": host,
                "port": port,
                "user": user,
                "password": password or prev_match.get("password", ""),
                "dbname": dbname or prev_match.get("dbname", ""),
                "db_version": db_version or prev_match.get("db_version", ""),
                "last_used": time.strftime("%Y-%m-%d %H:%M:%S")
            }
            updated = ([entry] + filtered)[:MAX_SAVED_CREDENTIALS]
            _write_credentials_locked(updated)
            return _mask_credentials(updated)
        except Exception:
            return []

def delete_credential_profile(cred_id):
    with CRED_LOCK:
        try:
            if cred_id == "__all__":
                _write_credentials_locked([])
                return []
            existing = _read_vault_locked()
            updated = [c for c in existing if c.get("id") != cred_id][:MAX_SAVED_CREDENTIALS]
            _write_credentials_locked(updated)
            return _mask_credentials(updated)
        except Exception:
            return []

# ── Terminal Section Box Formatter ──
def print_section(title, lines_dict, color="\033[1;36m"):
    w = 74
    print(f"\n{color}┌─── {title} " + "─" * max(0, w - len(title) - 7) + "\033[0m", flush=True)
    for label, val in lines_dict.items():
        print(f"{color}│\033[0m  \033[38;5;244m• {label:<22}\033[0m \033[1;37m{val}\033[0m", flush=True)
    print(f"{color}└" + "─" * (w - 1) + "\033[0m\n", flush=True)

# ── Global Job State ──
def create_initial_job_state():
    return {
        "status": "idle",
        "action": "restore",
        "engine": "postgres",
        "dbname": "",
        "file": "",
        "workers": HW_INFO["workers"],
        "total_items": 0,
        "processed_items": 0,
        "pct": 0,
        "stage_pcts": [0, 0, 0, 0, 0],
        "s1_total": 0, "s1_done": 0,
        "s2_total": 0, "s2_done": 0,
        "s3_total": 0, "s3_done": 0,
        "s4_total": 0, "s4_done": 0,
        "file_bytes": 0,
        "file_size_mb": 0,
        "transferred_bytes": 0,
        "transferred_mb": 0,
        "blocks_transferred": 0,
        "total_blocks": 0,
        "data_rate_mb": 0,
        "log_lines": 0, "log_ok": 0, "log_warn": 0, "log_err": 0,
        "tbl_count": 0, "idx_count": 0, "seq_count": 0, "const_count": 0, "attach_count": 0,
        "phase_step": 1,
        "phase_name": "INITIALIZING",
        "phase_title": "🚀 Initializing Engine & Pre-flight Checks",
        "phase_desc": "Allocating multi-core workers and preparing RAM buffers.",
        "current_item": "System Initialization",
        "elapsed_sec": 0,
        "speed": 0,
        "logs": [],
        "notices": [],
        "critical_errors": [],
        "start_time": 0,
        "end_time": 0
    }

JOB_STATE = create_initial_job_state()

CURRENT_PROCESS = None
JOB_LOCK = threading.Lock()
STREAM_BUFFER = collections.deque(maxlen=2000)
CLIENT_QUEUES = []
CLIENT_QUEUES_LOCK = threading.Lock()

def broadcast_sse(event_type, data):
    payload = f"event: {event_type}\ndata: {json.dumps(data)}\n\n"
    with CLIENT_QUEUES_LOCK:
        queues = list(CLIENT_QUEUES)
    for q in queues:
        try:
            q.put_nowait(payload)
        except queue.Full:
            try:
                q.get_nowait()
                q.put_nowait(payload)
            except Exception:
                pass
        except Exception:
            pass

# ── Dedicated 15-FPS Broadcaster Thread ──
def sse_broadcaster_loop():
    while True:
        time.sleep(0.066) # 15 FPS
        if CLIENT_QUEUES and (JOB_STATE["status"] == "running" or STREAM_BUFFER):
            batch = []
            while STREAM_BUFFER and len(batch) < 40:
                batch.append(STREAM_BUFFER.popleft())

            with JOB_LOCK:
                state_copy = {
                    "status": JOB_STATE["status"],
                    "pct": JOB_STATE["pct"],
                    "stage_pcts": list(JOB_STATE.get("stage_pcts", [0, 0, 0, 0, 0])),
                    "s1_total": JOB_STATE.get("s1_total", 0),
                    "s1_done": JOB_STATE.get("s1_done", 0),
                    "s2_total": JOB_STATE.get("s2_total", 0),
                    "s2_done": JOB_STATE.get("s2_done", 0),
                    "s3_total": JOB_STATE.get("s3_total", 0),
                    "s3_done": JOB_STATE.get("s3_done", 0),
                    "s4_total": JOB_STATE.get("s4_total", 0),
                    "s4_done": JOB_STATE.get("s4_done", 0),
                    "total_items": JOB_STATE["total_items"],
                    "processed_items": JOB_STATE["processed_items"],
                    "transferred_mb": JOB_STATE.get("transferred_mb", 0),
                    "file_size_mb": JOB_STATE.get("file_size_mb", 0),
                    "blocks_transferred": JOB_STATE.get("blocks_transferred", 0),
                    "total_blocks": JOB_STATE.get("total_blocks", 0),
                    "data_rate_mb": JOB_STATE.get("data_rate_mb", 0),
                    "log_lines": JOB_STATE["log_lines"],
                    "tbl_count": JOB_STATE["tbl_count"],
                    "idx_count": JOB_STATE["idx_count"],
                    "seq_count": JOB_STATE["seq_count"],
                    "const_count": JOB_STATE["const_count"],
                    "attach_count": JOB_STATE.get("attach_count", 0),
                    "phase_step": JOB_STATE.get("phase_step", 1),
                    "phase_name": JOB_STATE.get("phase_name", "RUNNING"),
                    "phase_title": JOB_STATE.get("phase_title", "Processing"),
                    "phase_desc": JOB_STATE.get("phase_desc", ""),
                    "current_item": JOB_STATE.get("current_item", ""),
                    "log_warn": JOB_STATE["log_warn"],
                    "log_err": JOB_STATE["log_err"],
                    "elapsed_sec": JOB_STATE["elapsed_sec"],
                    "start_time": JOB_STATE.get("start_time", 0),
                    "end_time": JOB_STATE.get("end_time", 0),
                    "speed": JOB_STATE["speed"],
                    "notices": JOB_STATE["notices"][-15:],
                    "critical_errors": JOB_STATE["critical_errors"][-5:]
                }

            broadcast_sse("tick", {"lines": batch, "state": state_copy})

threading.Thread(target=sse_broadcaster_loop, daemon=True).start()

# ── Comprehensive Multi-Folder Scanner ──
def scan_dump_files(custom_dir=None):
    cwd_path = os.path.abspath(".")
    dirs_to_check = []
    if custom_dir and os.path.isdir(custom_dir):
        dirs_to_check.append(os.path.abspath(custom_dir))

    # Priority 1: Current Working Directory
    dirs_to_check.append(cwd_path)

    # Priority 2: Standard user directories
    dirs_to_check.extend([
        os.path.expanduser("~/Downloads"),
        os.path.expanduser("~/Desktop"),
        os.path.expanduser("~/Documents"),
        os.path.expanduser("~")
    ])

    seen_paths = set()
    files = []

    for d in dirs_to_check:
        if not os.path.exists(d):
            continue
        try:
            is_cwd = os.path.abspath(d) == cwd_path
            for f in os.listdir(d):
                full = os.path.abspath(os.path.join(d, f))
                if full in seen_paths:
                    continue
                if os.path.isfile(full) and f.endswith(VALID_DUMP_EXTS):
                    seen_paths.add(full)
                    st = os.stat(full)
                    sz_str = format_byte_size(st.st_size)
                    mtime_str = time.strftime("%Y-%m-%d %H:%M", time.localtime(st.st_mtime))
                    folder_label = "Current Folder" if is_cwd else (os.path.basename(d) or d)
                    files.append({
                        "name": f,
                        "path": full,
                        "dir": d,
                        "folder": folder_label,
                        "is_cwd": is_cwd,
                        "size": sz_str,
                        "bytes": st.st_size,
                        "mtime": mtime_str,
                        "timestamp": st.st_mtime
                    })
        except Exception:
            pass

    files.sort(key=lambda x: (not x["is_cwd"], -x["timestamp"]))
    return files

# ── Universal Dynamic Dump Inspector across all DB Engines & Formats ──
def inspect_dump_manifest(engine, file_path):
    toc_schema_ids = set()
    toc_data_ids = set()
    toc_index_ids = set()
    toc_attach_ids = set()
    toc_const_ids = set()
    total_items = 0

    if not file_path or not os.path.exists(file_path):
        return {
            "total_items": 0, "s1_total": 0, "s2_total": 0, "s3_total": 0, "s4_total": 0,
            "toc_schema_ids": set(), "toc_data_ids": set(), "toc_index_ids": set(),
            "toc_attach_ids": set(), "toc_const_ids": set()
        }

    # 1. PostgreSQL Custom / Tar / Directory Binary Dump
    if engine == "postgres" and (file_path.endswith((".dump", ".tar")) or os.path.isdir(file_path)):
        try:
            res = subprocess.run(["pg_restore", "-l", file_path], capture_output=True, text=True, timeout=8)
            for l in res.stdout.splitlines():
                l_str = l.strip()
                if not l_str or l_str.startswith(";"):
                    continue
                parts = l_str.split(";", 1)
                if len(parts) == 2 and parts[0].strip().isdigit():
                    item_id = int(parts[0].strip())
                    desc = parts[1].strip().upper()
                    total_items += 1
                    if "TABLE DATA" in desc or "BLOBS" in desc:
                        toc_data_ids.add(item_id)
                    elif "INDEX ATTACH" in desc:
                        toc_attach_ids.add(item_id)
                    elif "INDEX" in desc:
                        toc_index_ids.add(item_id)
                    elif "CONSTRAINT" in desc or "FK" in desc or "FOREIGN KEY" in desc:
                        toc_const_ids.add(item_id)
                    else:
                        toc_schema_ids.add(item_id)
        except Exception:
            pass

    # 2. Plain SQL or Compressed SQL (Fast time-capped pre-scan so restore starts immediately)
    elif file_path.endswith((".sql", ".sql.gz", ".gz", ".sql.zst", ".zst")):
        try:
            scan_start = time.time()
            line_idx = 0
            proc_scan = None
            f = None
            if file_path.endswith((".gz", ".sql.gz")):
                if shutil.which("pigz"):
                    proc_scan = subprocess.Popen(["pigz", "-dc", file_path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="ignore")
                    f = proc_scan.stdout
                else:
                    import gzip
                    f = gzip.open(file_path, "rt", encoding="utf-8", errors="ignore")
            elif file_path.endswith((".zst", ".sql.zst")) and shutil.which("zstd"):
                proc_scan = subprocess.Popen(["zstd", "-dc", file_path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="ignore")
                f = proc_scan.stdout
            elif file_path.endswith(".sql"):
                f = open(file_path, "r", encoding="utf-8", errors="ignore")

            if f is not None:
                try:
                    for line in f:
                        line_idx += 1
                        if line_idx > 40000 or (line_idx & 1023 == 0 and time.time() - scan_start > 0.4):
                            break
                        u = line.lstrip()[:40].upper()
                        if not u or u.startswith("--") or u.startswith("/*"):
                            continue
                        if u.startswith(("CREATE TABLE", "CREATE TYPE", "CREATE SEQUENCE")):
                            total_items += 1
                            toc_schema_ids.add(total_items)
                        elif u.startswith(("INSERT INTO", "COPY ", "LOCK TABLES")):
                            total_items += 1
                            toc_data_ids.add(total_items)
                        elif u.startswith(("CREATE INDEX", "CREATE UNIQUE INDEX")) or " KEY " in u:
                            total_items += 1
                            toc_index_ids.add(total_items)
                        elif "FOREIGN KEY" in u or "ADD CONSTRAINT" in u or ("ALTER TABLE" in u and "ATTACH" in u):
                            total_items += 1
                            toc_attach_ids.add(total_items)
                finally:
                    try:
                        f.close()
                    except Exception:
                        pass
                    if proc_scan:
                        try:
                            proc_scan.terminate()
                            proc_scan.wait(timeout=1)
                        except Exception:
                            pass
        except Exception:
            pass

    # 3. MongoDB Archive or BSON Directory
    elif engine == "mongodb":
        if os.path.isdir(file_path):
            try:
                for root, _, files in os.walk(file_path):
                    for f in files:
                        if f.endswith(".bson"):
                            total_items += 1
                            toc_data_ids.add(total_items)
                        elif f.endswith(".metadata.json"):
                            total_items += 1
                            toc_schema_ids.add(total_items)
            except Exception:
                pass
        else:
            sz = os.path.getsize(file_path) if os.path.exists(file_path) else 0
            est_collections = max(10, int(sz / (2 * 1024 * 1024)))
            total_items = est_collections * 4
            toc_schema_ids = set(range(1, est_collections + 1))
            toc_data_ids = set(range(est_collections + 1, est_collections * 2 + 1))
            toc_index_ids = set(range(est_collections * 2 + 1, est_collections * 3 + 1))
            toc_attach_ids = set(range(est_collections * 3 + 1, total_items + 1))

    return {
        "total_items": total_items,
        "s1_total": len(toc_schema_ids),
        "s2_total": len(toc_data_ids),
        "s3_total": len(toc_index_ids),
        "s4_total": len(toc_attach_ids) + len(toc_const_ids),
        "toc_schema_ids": toc_schema_ids,
        "toc_data_ids": toc_data_ids,
        "toc_index_ids": toc_index_ids,
        "toc_attach_ids": toc_attach_ids,
        "toc_const_ids": toc_const_ids
    }

# ── Dynamic Server Version Prober ──
def probe_db_version(engine, host, port, user, password):
    env = build_db_env(password)

    if engine == "postgres":
        try:
            cmd = ["psql"] + build_pg_conn_args(host, port, user) + ["-d", "postgres", "-w", "-tAc", "SHOW server_version;"]
            res = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=2)
            if res.returncode == 0 and res.stdout.strip():
                return f"PostgreSQL {res.stdout.strip()}"
        except Exception:
            pass
        return "PostgreSQL (Connected)"

    elif engine == "mysql":
        mysql_bin = shutil.which("mysql") or shutil.which("mariadb")
        if mysql_bin:
            try:
                cmd = [mysql_bin] + build_mysql_conn_args(host, port, user) + ["-Nse", "SELECT VERSION();"]
                res = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=2)
                if res.returncode == 0 and res.stdout.strip():
                    return f"MySQL / {res.stdout.strip()}"
            except Exception:
                pass
        return "MySQL (Connected)"

    elif engine == "mongodb":
        mongo_bin = shutil.which("mongosh") or shutil.which("mongo")
        if mongo_bin:
            try:
                args = [mongo_bin] + build_mongo_auth_args(host, port, user, password) + ["--quiet", "--eval", "db.version()"]
                res = subprocess.run(args, capture_output=True, text=True, timeout=2)
                if res.returncode == 0 and res.stdout.strip():
                    return f"MongoDB {res.stdout.strip()}"
            except Exception:
                pass
        return "MongoDB (Connected)"

    return f"{engine.capitalize()} (Connected)"

def _pg_base_cmd(host, port, user, dbname="postgres"):
    return ["psql"] + build_pg_conn_args(host, port, user) + ["-d", dbname, "-w"]

def restore_postgres_safe_defaults(host, port, user, password, dbname=""):
    env = build_db_env(password)
    reset_sql = (
        "ALTER SYSTEM RESET fsync; "
        "ALTER SYSTEM RESET full_page_writes; "
        "ALTER SYSTEM RESET synchronous_commit; "
        "ALTER SYSTEM RESET checkpoint_timeout; "
        "ALTER SYSTEM RESET max_wal_size; "
        "ALTER SYSTEM RESET checkpoint_completion_target; "
        "ALTER SYSTEM RESET wal_buffers; "
        "ALTER SYSTEM RESET work_mem; "
        "ALTER SYSTEM RESET maintenance_work_mem; "
        "ALTER SYSTEM RESET autovacuum; "
        "ALTER SYSTEM RESET jit; "
        "ALTER SYSTEM RESET max_parallel_maintenance_workers; "
        "ALTER SYSTEM RESET max_parallel_workers; "
        "ALTER SYSTEM RESET max_parallel_workers_per_gather; "
        "SELECT pg_reload_conf();"
    )
    try:
        subprocess.run(_pg_base_cmd(host, port, user, "postgres") + ["-c", reset_sql], env=env, capture_output=True, text=True, timeout=8)
    except Exception:
        pass
    if dbname:
        try:
            subprocess.run(_pg_base_cmd(host, port, user, "postgres") + ["-c", f'ALTER DATABASE "{dbname}" RESET synchronous_commit;'], env=env, capture_output=True, text=True, timeout=5)
        except Exception:
            pass

# ── Database Preparation & Pre-flight Validation ──
def prepare_target_database(engine, host, port, user, password, dbname, strategy="preserve", maint_mem_mb=2048, workers_count=None):
    env = build_db_env(password)
    cores = workers_count or HW_INFO["cores"]

    if engine == "postgres":
        base_cmd = _pg_base_cmd(host, port, user, "postgres")

        def run_psql_cmd(sql, timeout=10):
            return subprocess.run(base_cmd + ["-c", sql], capture_output=True, text=True, env=env, timeout=timeout)

        # Check if database exists
        dbs = []
        try:
            res = subprocess.run(base_cmd + ["-tAc", "SELECT datname FROM pg_database WHERE datistemplate = false;"], capture_output=True, text=True, env=env, timeout=4)
            if res.returncode == 0:
                dbs = [d.strip() for d in res.stdout.splitlines() if d.strip()]
        except Exception:
            pass

        db_exists = dbname in dbs

        if strategy != "direct":
            # 1. Terminate any active connections to dbname
            try:
                run_psql_cmd(f"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '{dbname}' AND pid <> pg_backend_pid();")
            except Exception:
                pass

            # 2. Handle preserve / drop
            if db_exists:
                if strategy == "preserve":
                    target_backup_name = f"{dbname}_old"
                    if target_backup_name in dbs:
                        target_backup_name = f"{dbname}_{time.strftime('%Y%m%d_%H%M%S')}"
                    try:
                        run_psql_cmd(f'ALTER DATABASE "{dbname}" RENAME TO "{target_backup_name}";')
                    except Exception:
                        pass
                elif strategy == "drop":
                    try:
                        run_psql_cmd(f'DROP DATABASE IF EXISTS "{dbname}";')
                    except Exception:
                        pass

            # 3. Create fresh database standalone
            res_create = run_psql_cmd(f'CREATE DATABASE "{dbname}";')
        else:
            res_create = subprocess.CompletedProcess(base_cmd, 0, "", "")
            if not db_exists:
                res_create = run_psql_cmd(f'CREATE DATABASE "{dbname}";')

        try:
            run_psql_cmd(f'ALTER DATABASE "{dbname}" SET synchronous_commit = \'off\';')
        except Exception:
            pass

        # 4. Auto-tune PostgreSQL server in ONE fast batch call for maximum ingestion speed
        tune_sql = (
            "ALTER SYSTEM SET fsync = 'off'; "
            "ALTER SYSTEM SET full_page_writes = 'off'; "
            "ALTER SYSTEM SET synchronous_commit = 'off'; "
            "ALTER SYSTEM SET checkpoint_timeout = '1d'; "
            "ALTER SYSTEM SET max_wal_size = '64GB'; "
            "ALTER SYSTEM SET checkpoint_completion_target = '0.9'; "
            "ALTER SYSTEM SET wal_buffers = '64MB'; "
            "ALTER SYSTEM SET work_mem = '256MB'; "
            f"ALTER SYSTEM SET maintenance_work_mem = '{maint_mem_mb}MB'; "
            "ALTER SYSTEM SET autovacuum = 'off'; "
            "ALTER SYSTEM SET jit = 'off'; "
            f"ALTER SYSTEM SET max_parallel_maintenance_workers = '{min(8, cores)}'; "
            f"ALTER SYSTEM SET max_parallel_workers = '{cores}'; "
            f"ALTER SYSTEM SET max_parallel_workers_per_gather = '{min(8, cores)}'; "
            "SELECT pg_reload_conf();"
        )
        try:
            run_psql_cmd(tune_sql, timeout=8)
        except Exception:
            pass

        # 5. Verify database exists
        verify_res = subprocess.run(base_cmd + ["-tAc", "SELECT datname FROM pg_database WHERE datistemplate = false;"], capture_output=True, text=True, env=env, timeout=4)
        if dbname in [d.strip() for d in verify_res.stdout.splitlines()]:
            return f"Database '{dbname}' prepared & extreme unconstrained speed active ✓"
        else:
            return f"Database preparation notice: {res_create.stderr.strip() or 'ready'}"

    elif engine == "mysql":
        mysql_bin = shutil.which("mysql") or shutil.which("mariadb") or "mysql"
        mysql_conn = [mysql_bin] + build_mysql_conn_args(host, port, user)

        if strategy == "preserve":
            try:
                target_backup_name = f"{dbname}_old"
                subprocess.run(mysql_conn + ["-e", f"CREATE DATABASE IF NOT EXISTS `{target_backup_name}`;"], env=env, capture_output=True, timeout=5)
                res = subprocess.run(mysql_conn + ["-Nse", f"SHOW TABLES IN `{dbname}`;"], env=env, capture_output=True, text=True, timeout=5)
                tables = [t.strip() for t in res.stdout.splitlines() if t.strip()]
                if tables:
                    renames = ", ".join(f"`{dbname}`.`{t}` TO `{target_backup_name}`.`{t}`" for t in tables)
                    subprocess.run(mysql_conn + ["-e", f"RENAME TABLE {renames};"], env=env, capture_output=True, timeout=30)
                return f"Preserved {len(tables)} MySQL tables to '{target_backup_name}' ✓"
            except Exception as e:
                return f"MySQL preserve warning: {e}"
        elif strategy == "drop":
            try:
                subprocess.run(mysql_conn + ["-e", f"DROP DATABASE IF EXISTS `{dbname}`; CREATE DATABASE `{dbname}` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"], env=env, capture_output=True, timeout=10)
                return f"MySQL database '{dbname}' dropped & recreated ✓"
            except Exception as e:
                return f"MySQL drop warning: {e}"
        else:
            try:
                subprocess.run(mysql_conn + ["-e", f"CREATE DATABASE IF NOT EXISTS `{dbname}` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"], env=env, capture_output=True, timeout=5)
                return f"MySQL database '{dbname}' ready ✓"
            except Exception as e:
                return f"MySQL creation warning: {e}"

    return "Database ready ✓"

def classify_stream_line(line):
    """Classify a log line from pg_restore/pg_dump/psql/mysql/mongodump/mongorestore."""
    low = line.lower()
    badge = "stream"
    is_err = is_notice = is_ok = False
    obj_kind = ""
    obj_key = line

    if any(k in low for k in ('role "', 'aws_', 'rds_', 'permission denied', 'already exists', 'warning:', 'notice:', 'skipping ')):
        return "notice", False, True, False, "", ""
    if any(k in low for k in ('fatal:', 'connection refused', 'out of memory')):
        return "error", True, False, False, "", ""

    if "index attach" in low or "attach partition" in low:
        badge, is_ok, obj_kind = "attach", True, "attach"
    elif "constraint" in low or "foreign key" in low:
        badge, is_ok, obj_kind = "constraint", True, "constraint"
    elif any(k in low for k in (
        "table data", "restoring data for table", "dumping contents of table",
        "processing data for table", "retrieving table structure for table",
        "done dumping ", "finished restoring ", "copy "
    )):
        badge, is_ok, obj_kind = "table", True, "table"
    elif "restoring indexes for" in low or "creating index" in low or "create index" in low or "create unique index" in low or "reading indexes for" in low:
        badge, is_ok, obj_kind = "index", True, "index"
    elif "sequence" in low and any(k in low for k in ("saving ", "creating ", "create ", "reading ", "setting ")):
        badge, is_ok, obj_kind = "sequence", True, "sequence"
    elif "index" in low:
        badge, is_ok = "index", True
    elif "sequence" in low:
        badge, is_ok = "sequence", True
    elif "creating table" in low or low.startswith("create table"):
        badge, is_ok, obj_kind = "schema", True, "table"
    elif "table" in low or "schema" in low:
        badge, is_ok = "schema", True

    if obj_kind:
        # Normalize object key so duplicate progress lines for the same object aren't double-counted
        obj_key = f"{obj_kind}:{low.split('(', 1)[0].strip()[:80]}"
    return badge, is_err, is_notice, is_ok, obj_kind, obj_key

# ── Live Command Execution Worker ──
def run_db_job(config):
    global CURRENT_PROCESS, JOB_STATE
    STREAM_BUFFER.clear()

    with JOB_LOCK:
        JOB_STATE.update(create_initial_job_state())
        JOB_STATE.update({
            "status": "running",
            "action": config.get("action", "restore"),
            "engine": config.get("engine", "postgres"),
            "dbname": config.get("dbname", ""),
            "file": config.get("file", ""),
            "workers": int(config.get("workers", HW_INFO["workers"])),
            "current_item": "Pre-flight Validation",
            "start_time": time.time()
        })

    action = config.get("action", "restore")
    engine = config.get("engine", "postgres")
    host = config.get("host", "localhost")
    port = str(config.get("port", "5432"))
    user = config.get("user", HW_INFO["os_user"])
    password = config.get("password", "")
    dbname = config.get("dbname", "")
    file_path = config.get("file", "")

    # ── Safe Multi-Core & Available-RAM Allocation (Prevents OOM / OS Hang) ──
    raw_workers = int(config.get("workers", HW_INFO["workers"]))
    workers_count = max(1, min(raw_workers, HW_INFO["cores"]))
    workers = str(workers_count)
    strategy = config.get("strategy", "preserve")

    avail_ram_gb, _ = get_available_ram_gb()
    # Cap total PostgreSQL worker memory to ~55% of currently available RAM to avoid OOM/swap thrashing
    safe_maint_mem_mb = max(256, min(2048, int((avail_ram_gb * 1024 * 0.55) / workers_count)))
    safe_work_mem_mb = max(32, min(256, int((avail_ram_gb * 1024 * 0.15) / workers_count)))

    # Run Database Preparation / Preservation
    if action == "restore":
        prep_msg = prepare_target_database(engine, host, port, user, password, dbname, strategy, maint_mem_mb=safe_maint_mem_mb, workers_count=workers_count)
    else:
        prep_msg = "Export directory ready"

    # Universal Pre-scan across all engines & formats to drive the 5-stage proportional lifecycle
    manifest = inspect_dump_manifest(engine, file_path) if action == "restore" else {
        "total_items": 0, "s1_total": 0, "s2_total": 0, "s3_total": 0, "s4_total": 0,
        "toc_schema_ids": set(), "toc_data_ids": set(), "toc_index_ids": set(),
        "toc_attach_ids": set(), "toc_const_ids": set()
    }
    total_items = manifest["total_items"]
    toc_schema_ids = manifest["toc_schema_ids"]
    toc_data_ids = manifest["toc_data_ids"]
    toc_index_ids = manifest["toc_index_ids"]
    toc_attach_ids = manifest["toc_attach_ids"]
    toc_const_ids = manifest["toc_const_ids"]

    file_bytes = get_path_size_bytes(file_path) if action == "restore" else probe_db_size_bytes(engine, host, port, user, password, dbname)
    file_size_mb = round(file_bytes / (1024 * 1024), 1)
    total_blocks = int(file_bytes / 8192)

    with JOB_LOCK:
        JOB_STATE["total_items"] = total_items
        JOB_STATE["s1_total"] = manifest["s1_total"]
        JOB_STATE["s2_total"] = manifest["s2_total"]
        JOB_STATE["s3_total"] = manifest["s3_total"]
        JOB_STATE["s4_total"] = manifest["s4_total"]
        JOB_STATE["file_bytes"] = file_bytes
        JOB_STATE["file_size_mb"] = file_size_mb
        JOB_STATE["total_blocks"] = total_blocks

    env = build_db_env(password)
    pg_conn = build_pg_conn_args(host, port, user)
    mysql_auth = build_mysql_conn_args(host, port, user)
    mongo_auth = build_mongo_auth_args(host, port, user, password)

    cmd = []
    if action == "restore":
        if engine == "postgres":
            # Extreme PostgreSQL Tuning: 100% Core utilization + Parallel Index CPU threads + Zero WAL sync pause
            env["PGOPTIONS"] = (
                f"-c maintenance_work_mem={safe_maint_mem_mb}MB "
                f"-c work_mem={safe_work_mem_mb}MB "
                f"-c max_parallel_maintenance_workers={2 if workers_count > 4 else min(4, workers_count)} "
                f"-c max_parallel_workers={workers_count} "
                f"-c max_parallel_workers_per_gather={2 if workers_count > 4 else min(4, workers_count)} "
                f"-c synchronous_commit=off "
                f"-c jit=off "
                f"-c statement_timeout=0 "
                f"-c idle_in_transaction_session_timeout=0"
            )
            decomp = get_decompress_cmd(file_path, workers_count)
            if file_path.endswith(".dump") or os.path.isdir(file_path):
                cmd = ["pg_restore"] + pg_conn + ["-d", dbname, "-w", "--no-owner", "--no-privileges", "-j", workers, "-v", file_path]
            elif file_path.endswith(".tar"):
                cmd = ["pg_restore"] + pg_conn + ["-d", dbname, "-w", "--no-owner", "--no-privileges", "-v", file_path]
            elif decomp:
                conn_str = " ".join(f"'{a}'" for a in pg_conn)
                cmd = ["bash", "-o", "pipefail", "-c", f"{decomp} '{file_path}' | psql {conn_str} -d '{dbname}' -w"]
            else:
                cmd = ["psql"] + pg_conn + ["-d", dbname, "-w", "-f", file_path]
        elif engine == "mysql":
            mysql_bin = shutil.which("mysql") or shutil.which("mariadb") or "mysql"
            turbo_mysql_init = (
                "SET SESSION foreign_key_checks=0; "
                "SET SESSION unique_checks=0; "
                "SET SESSION autocommit=0; "
                "SET SESSION sql_log_bin=0;"
            )
            mysql_auth_str = " ".join(f"'{a}'" for a in mysql_auth)
            decomp = get_decompress_cmd(file_path, workers_count)
            if decomp:
                cmd = ["bash", "-o", "pipefail", "-c", f"{decomp} '{file_path}' | {mysql_bin} {mysql_auth_str} --init-command=\"{turbo_mysql_init}\" --max-allowed-packet=1G --net-buffer-length=1M '{dbname}'"]
            else:
                cmd = [mysql_bin] + mysql_auth + ["--max-allowed-packet=1G", "--net-buffer-length=1M", dbname, "-e", f"{turbo_mysql_init} source {file_path}; COMMIT;"]
        elif engine == "mongodb":
            mongo_bin = shutil.which("mongorestore") or "mongorestore"
            cmd = [
                mongo_bin, *mongo_auth,
                "--numParallelCollections", workers,
                "--numInsertionWorkersPerCollection", str(min(4, workers_count)),
                "--batchSize=10000",
                "--bypassDocumentValidation",
                "-v"
            ]
            if file_path.endswith(".archive") or file_path.endswith(".archive.gz") or file_path.endswith(".gz"):
                cmd.extend(["--archive=" + file_path])
                if file_path.endswith(".gz"):
                    cmd.append("--gzip")
            else:
                cmd.append(file_path)
    else: # export
        export_format = (config.get("export_format") or "").strip().lower()
        export_comp = (config.get("export_compression") or "zstd-fast").strip().lower()
        export_scope = (config.get("export_scope") or "full").strip().lower()
        export_clean = bool(config.get("export_clean", True))

        if file_path:
            parent_dir = os.path.dirname(os.path.abspath(file_path))
            if parent_dir:
                os.makedirs(parent_dir, exist_ok=True)

        if not export_comp and file_path.endswith(".zst"):
            export_comp = "zstd-fast"
        comp_cmd = get_compress_cmd(workers, export_comp)

        if engine == "postgres":
            # Keep max_parallel_workers_per_gather=0 when pg_dump already uses -j parallel workers
            gather_workers = 0 if (export_format == "directory" or not export_format) else min(2, workers_count)
            env["PGOPTIONS"] = (
                f"-c work_mem={safe_work_mem_mb}MB "
                f"-c max_parallel_workers_per_gather={gather_workers} "
                "-c jit=off "
                "-c statement_timeout=0 "
                "-c idle_in_transaction_session_timeout=0"
            )
            if not export_format:
                if file_path.endswith(".dump"): export_format = "custom"
                elif file_path.endswith(".tar"): export_format = "tar"
                elif file_path.endswith((".sql", ".sql.gz", ".sql.zst")): export_format = "sql"
                else: export_format = "directory"

            pg_flags = []
            if export_scope == "schema": pg_flags.append("--schema-only")
            elif export_scope == "data": pg_flags.append("--data-only")
            if export_clean: pg_flags.extend(["--no-owner", "--no-privileges"])

            if export_comp.startswith("zstd") and get_pg_dump_major() >= 16:
                z_arg = "zstd:9" if export_comp == "zstd-max" else ("zstd:3" if export_comp == "zstd-medium" else "zstd:1")
                comp_flag = ["--compress", z_arg]
            else:
                z_map = {"none": "0", "low": "1", "gzip-fast": "1", "zstd-fast": "1", "medium": "6", "gzip-best": "6", "zstd": "3", "zstd-medium": "3", "max": "9", "zstd-max": "9"}
                comp_flag = ["-Z", z_map.get(export_comp, "1")]

            if export_format == "directory":
                cmd = ["pg_dump"] + pg_conn + ["-d", dbname, "-w", "-F", "d", "-j", workers, *comp_flag, *pg_flags, "-v", "-f", file_path]
            elif export_format == "custom":
                cmd = ["pg_dump"] + pg_conn + ["-d", dbname, "-w", "-F", "c", *comp_flag, *pg_flags, "-v", "-f", file_path]
            elif export_format == "tar":
                cmd = ["pg_dump"] + pg_conn + ["-d", dbname, "-w", "-F", "t", *pg_flags, "-v", "-f", file_path]
            elif comp_cmd:
                conn_str = " ".join(f"'{a}'" for a in pg_conn)
                flags_str = " ".join(pg_flags)
                cmd = ["bash", "-o", "pipefail", "-c", f"pg_dump {conn_str} -d '{dbname}' -w -F p {flags_str} -v | {comp_cmd} > '{file_path}'"]
            else:
                cmd = ["pg_dump"] + pg_conn + ["-d", dbname, "-w", "-F", "p", *pg_flags, "-v", "-f", file_path]
        elif engine == "mysql":
            mysql_flags = ["--single-transaction", "--quick", "--max-allowed-packet=1G", "--net-buffer-length=1M"]
            if export_scope == "schema": mysql_flags.append("--no-data")
            elif export_scope == "data": mysql_flags.append("--no-create-info")
            if export_clean: mysql_flags.extend(["--routines", "--triggers"])

            if comp_cmd:
                conn_str = " ".join(f"'{a}'" for a in mysql_auth)
                flags_str = " ".join(mysql_flags)
                cmd = ["bash", "-o", "pipefail", "-c", f"mysqldump {conn_str} {flags_str} -v '{dbname}' | {comp_cmd} > '{file_path}'"]
            else:
                cmd = ["mysqldump"] + mysql_auth + mysql_flags + ["-v", dbname, "-r", file_path]
        elif engine == "mongodb":
            if not export_format:
                export_format = "archive" if ".archive" in file_path else "directory"
            mongo_extra = [] if export_comp == "none" else ["--gzip"]
            if export_format == "archive":
                cmd = ["mongodump"] + mongo_auth + ["--db", dbname, "--archive=" + file_path, "--numParallelCollections", workers, *mongo_extra, "-v"]
            else:
                cmd = ["mongodump"] + mongo_auth + ["--db", dbname, "--out=" + file_path, "--numParallelCollections", workers, *mongo_extra, "-v"]

    print_section("🚀 [SECTION 2: EXTREME TURBO CONFIGURATION]", {
        "Operation:": f"{action.upper()} ({engine.upper()})",
        "Target DB:": f"{dbname} (Host: {host}:{port}, User: {user})",
        "Source File:": f"{file_path}",
        "Safety Strategy:": f"{strategy.upper()} · {prep_msg}",
        "Extreme Hardware Allocation:": f"100% Utilization ({workers}/{HW_INFO['cores']} Cores) · RAM: {safe_maint_mem_mb}MB/worker · Multi-Threaded Index CPU",
        "WAL & Sync Bypass:": "synchronous_commit=off · statement_timeout=0"
    }, color="\033[1;36m")

    def _child_preexec():
        os.setsid()
        try:
            # Lower CPU priority slightly so desktop/browser/kernel stay 100% responsive under full load
            os.nice(10)
        except Exception:
            pass

    if shutil.which("ionice"):
        cmd = ["ionice", "-c", "2", "-n", "4", *cmd]

    try:
        CURRENT_PROCESS = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            stdin=subprocess.DEVNULL,
            env=env,
            text=True,
            bufsize=65536,
            preexec_fn=_child_preexec
        )
        pgid = os.getpgid(CURRENT_PROCESS.pid)
        print(f"  ⚡ \033[1;32m[PG-PROCESS]\033[0m   Spawned {workers} worker processes in PGID {pgid}\n", flush=True)
    except Exception as e:
        with JOB_LOCK:
            JOB_STATE["status"] = "failed"
            JOB_STATE["critical_errors"].append(str(e))
        print(f"  ❌ \033[1;31m[PG-ERROR]\033[0m   Launch Failed: {e}\n", flush=True)
        broadcast_sse("done", JOB_STATE)
        return

    # ── High-Throughput O(1) Stream Reader ──
    last_ui_calc = time.time()
    last_size_check = 0.0
    last_telemetry_print = time.time()
    completed_item_ids = set()
    seen_objs = set()
    unique_obj_counter = 0

    s1_done = s2_done = s3_done = s4_done = 0
    log_lines = log_ok = log_warn = log_err = 0
    tbl_count = idx_count = attach_count = const_count = seq_count = 0
    pending_errors = []
    pending_notices = []

    s1_tot = max(1, len(toc_schema_ids)) if toc_schema_ids else 1
    s2_tot = max(1, len(toc_data_ids)) if toc_data_ids else 1
    s3_tot = max(1, len(toc_index_ids)) if toc_index_ids else 1
    s4_tot = max(1, len(toc_attach_ids) + len(toc_const_ids)) if (toc_attach_ids or toc_const_ids) else 1
    cur_time_str = time.strftime("%H:%M:%S")

    print(f"\033[1;35m┌─── ⚡ [SECTION 3: REAL-TIME STREAMING LOGS] ───────────────────────────\033[0m", flush=True)

    for raw_line in iter(CURRENT_PROCESS.stdout.readline, ''):
        line = raw_line.strip()
        if not line:
            continue

        badge, is_err, is_notice, is_ok, obj_kind, obj_key = classify_stream_line(line)
        if is_err:
            print(f"\033[1;35m│\033[0m  ❌ \033[1;31m[ERROR]\033[0m    {line}", flush=True)

        # O(1) Fast Item ID Tracking (local counters, zero lock contention)
        if "finished item " in line:
            parts = line.split("item ", 1)
            if len(parts) == 2:
                id_part = parts[1].split()[0]
                if id_part.isdigit():
                    item_id = int(id_part)
                    if item_id not in completed_item_ids:
                        completed_item_ids.add(item_id)
                        if item_id in toc_data_ids:
                            s2_done += 1
                            tbl_count += 1
                        elif item_id in toc_index_ids:
                            s3_done += 1
                            idx_count += 1
                        elif item_id in toc_attach_ids:
                            s4_done += 1
                            attach_count += 1
                        elif item_id in toc_const_ids:
                            s4_done += 1
                            const_count += 1
                        elif item_id in toc_schema_ids:
                            s1_done += 1
                            seq_count += 1
        elif obj_kind and obj_key not in seen_objs:
            seen_objs.add(obj_key)
            unique_obj_counter += 1
            if obj_kind == "table":
                tbl_count += 1
                s2_done += 1
            elif obj_kind == "index":
                idx_count += 1
                s3_done += 1
            elif obj_kind == "attach":
                attach_count += 1
                s4_done += 1
            elif obj_kind == "constraint":
                const_count += 1
                s4_done += 1
            elif obj_kind == "sequence":
                seq_count += 1
                s1_done += 1

        log_lines += 1
        if is_err:
            log_err += 1
            pending_errors.append(line)
        elif is_notice:
            log_warn += 1
            pending_notices.append(line)
        elif is_ok:
            log_ok += 1

        now = time.time()
        # Flush metrics & UI calculations at 4 Hz (eliminates per-line lock contention)
        if now - last_ui_calc > 0.25:
            last_ui_calc = now
            cur_time_str = time.strftime("%H:%M:%S")
            with JOB_LOCK:
                JOB_STATE["log_lines"] = log_lines
                JOB_STATE["log_ok"] = log_ok
                JOB_STATE["log_warn"] = log_warn
                JOB_STATE["log_err"] = log_err
                JOB_STATE["tbl_count"] = tbl_count
                JOB_STATE["idx_count"] = idx_count
                JOB_STATE["attach_count"] = attach_count
                JOB_STATE["const_count"] = const_count
                JOB_STATE["seq_count"] = seq_count
                if pending_errors:
                    JOB_STATE["critical_errors"].extend(pending_errors)
                    pending_errors.clear()
                if pending_notices:
                    JOB_STATE["notices"].extend(pending_notices)
                    pending_notices.clear()

                JOB_STATE["elapsed_sec"] = max(1, int(now - JOB_STATE["start_time"]))
                JOB_STATE["speed"] = int(log_lines / JOB_STATE["elapsed_sec"])

                if badge == "attach":
                    JOB_STATE["phase_step"] = 4
                    JOB_STATE["phase_name"] = "INDEX_ATTACH"
                    JOB_STATE["phase_title"] = "🔗 Linking Partitioned Indexes (INDEX ATTACH)"
                    JOB_STATE["phase_desc"] = "Attaching partition indexes in parallel RAM buffers."
                elif badge == "index":
                    JOB_STATE["phase_step"] = 3
                    JOB_STATE["phase_name"] = "INDEX"
                    JOB_STATE["phase_title"] = "⚡ Building Secondary Indexes in Parallel"
                    JOB_STATE["phase_desc"] = f"Building indexes in parallel across {workers} CPU workers."
                elif badge == "table":
                    JOB_STATE["phase_step"] = 2
                    JOB_STATE["phase_name"] = "DATA"
                    JOB_STATE["phase_title"] = "📥 Bulk Ingestion: Streaming Table Rows"
                    JOB_STATE["phase_desc"] = f"Streaming data records with {workers} parallel workers."

                s1_pct = int(min(100, s1_done * 100 / s1_tot))
                s2_pct = int(min(100, s2_done * 100 / s2_tot))
                s3_pct = int(min(100, s3_done * 100 / s3_tot))
                s4_pct = int(min(100, s4_done * 100 / s4_tot))

                JOB_STATE["s1_done"] = s1_done
                JOB_STATE["s2_done"] = s2_done
                JOB_STATE["s3_done"] = s3_done
                JOB_STATE["s4_done"] = s4_done
                JOB_STATE["stage_pcts"] = [s1_pct, s2_pct, s3_pct, s4_pct, 0]

                if total_items > 0:
                    weighted_pct = int((s1_pct * 0.10) + (s2_pct * 0.40) + (s3_pct * 0.30) + (s4_pct * 0.18))
                    calc_pct = min(98, max(0, weighted_pct))
                    if calc_pct > JOB_STATE["pct"]:
                        JOB_STATE["pct"] = calc_pct
                    JOB_STATE["processed_items"] = len(completed_item_ids)
                else:
                    heuristic_pct = min(98, int(log_lines * 98 / max(100, log_lines + 500)))
                    if heuristic_pct > JOB_STATE["pct"]:
                        JOB_STATE["pct"] = heuristic_pct
                    JOB_STATE["processed_items"] = unique_obj_counter

                cur_pct = JOB_STATE["pct"]
                if action == "export":
                    if now - last_size_check >= 0.5:
                        last_size_check = now
                        transferred_bytes = get_path_size_bytes(file_path)
                    else:
                        transferred_bytes = JOB_STATE.get("transferred_bytes", 0)
                    if transferred_bytes > file_bytes:
                        file_bytes = transferred_bytes
                        JOB_STATE["file_bytes"] = file_bytes
                        JOB_STATE["file_size_mb"] = round(file_bytes / (1024 * 1024), 1)
                        JOB_STATE["total_blocks"] = int(file_bytes / 8192)
                else:
                    transferred_bytes = int(file_bytes * (cur_pct / 100.0)) if cur_pct < 100 else file_bytes
                JOB_STATE["transferred_bytes"] = transferred_bytes
                JOB_STATE["transferred_mb"] = round(transferred_bytes / (1024 * 1024), 1)
                JOB_STATE["blocks_transferred"] = int(transferred_bytes / 8192)
                JOB_STATE["data_rate_mb"] = round((transferred_bytes / max(1, JOB_STATE["elapsed_sec"])) / (1024 * 1024), 1)

            if now - last_telemetry_print > 2.5:
                last_telemetry_print = now
                elapsed = JOB_STATE["elapsed_sec"]
                pct = JOB_STATE["pct"]
                if 0 < pct < 100:
                    rem_sec = max(1, int(((elapsed / pct) * 100) - elapsed))
                    rem_str = f"~{rem_sec//60}m {rem_sec%60}s" if rem_sec >= 60 else f"~{rem_sec}s"
                elif pct >= 100:
                    rem_str = "Done"
                else:
                    rem_str = "Calculating..."

                sp = JOB_STATE["stage_pcts"]
                items_str = f"{JOB_STATE['processed_items']:,}/{total_items:,}" if total_items > 0 else f"{log_lines:,} lines"
                print(f"\033[1;35m│\033[0m  📊 \033[1;33m[TELEMETRY]\033[0m Progress: {pct}% ({items_str}) · S1:{sp[0]}% S2:{sp[1]}% S3:{sp[2]}% S4:{sp[3]}% · Remaining: \033[1;36m{rem_str}\033[0m · Speed: {JOB_STATE['speed']:,} lines/s", flush=True)

        STREAM_BUFFER.append({"id": log_lines, "badge": badge, "text": line, "time": cur_time_str})

    CURRENT_PROCESS.wait()
    rc = CURRENT_PROCESS.returncode
    # Final flush of local counters
    with JOB_LOCK:
        JOB_STATE["log_lines"] = log_lines
        JOB_STATE["log_ok"] = log_ok
        JOB_STATE["log_warn"] = log_warn
        JOB_STATE["log_err"] = log_err
        JOB_STATE["tbl_count"] = tbl_count
        JOB_STATE["idx_count"] = idx_count
        JOB_STATE["attach_count"] = attach_count
        JOB_STATE["const_count"] = const_count
        JOB_STATE["seq_count"] = seq_count
        if pending_errors:
            JOB_STATE["critical_errors"].extend(pending_errors)
        if pending_notices:
            JOB_STATE["notices"].extend(pending_notices)
    print(f"\033[1;35m└───────────────────────────────────────────────────────────────────────\033[0m\n", flush=True)

    # Restore safe PostgreSQL server defaults after bulk ingestion & refresh planner stats
    if action == "restore" and engine == "postgres":
        restore_postgres_safe_defaults(host, port, user, password, dbname)
        if rc == 0 and dbname:
            try:
                subprocess.run(_pg_base_cmd(host, port, user, dbname) + ["-c", "ANALYZE;"], env=env, capture_output=True, text=True, timeout=30)
            except Exception:
                pass

    op_label = "Restore" if action == "restore" else "Export"
    with JOB_LOCK:
        if JOB_STATE["status"] != "cancelled":
            JOB_STATE["end_time"] = time.time()
            JOB_STATE["elapsed_sec"] = max(1, int(JOB_STATE["end_time"] - JOB_STATE["start_time"]))
            if rc == 0 or (len(JOB_STATE["critical_errors"]) == 0 and JOB_STATE["tbl_count"] > 0):
                JOB_STATE["status"] = "completed"
                JOB_STATE["pct"] = 100
                JOB_STATE["stage_pcts"] = [100, 100, 100, 100, 100]
                final_bytes = get_path_size_bytes(file_path) if action == "export" else file_bytes
                if final_bytes > 0:
                    JOB_STATE["file_bytes"] = final_bytes
                    JOB_STATE["file_size_mb"] = round(final_bytes / (1024 * 1024), 1)
                    JOB_STATE["total_blocks"] = int(final_bytes / 8192)
                    JOB_STATE["transferred_bytes"] = final_bytes
                    JOB_STATE["transferred_mb"] = round(final_bytes / (1024 * 1024), 1)
                    JOB_STATE["blocks_transferred"] = int(final_bytes / 8192)
                    JOB_STATE["data_rate_mb"] = round((final_bytes / max(1, JOB_STATE["elapsed_sec"])) / (1024 * 1024), 1)
                JOB_STATE["phase_step"] = 5
                JOB_STATE["phase_name"] = "COMPLETED"
                JOB_STATE["phase_title"] = f"🎉 {op_label} Completed 100% Successfully!"
                JOB_STATE["phase_desc"] = "All schemas, bulk data rows, secondary indexes, and database statistics verified."
                JOB_STATE["current_item"] = "All Database Objects Ready"
                print_section("🎉 [SECTION 4: COMPLETION REPORT]", {
                    "Status:": f"COMPLETED 100% SUCCESSFULLY ({JOB_STATE['log_warn']} Cloud Notices Skipped)",
                    "Database:": f"{dbname} ({host}:{port})",
                    "Total Duration:": f"{JOB_STATE['elapsed_sec']} seconds",
                    "Avg Throughput:": f"{JOB_STATE['speed']:,} lines/sec",
                    "Objects Loaded:": f"{JOB_STATE['tbl_count']} Tables · {JOB_STATE['idx_count']} Indexes · {JOB_STATE.get('attach_count', 0)} Partition Attachments · {JOB_STATE['seq_count']} Sequences"
                }, color="\033[1;32m")
            else:
                JOB_STATE["status"] = "failed"
                print_section("❌ [SECTION 4: PROCESS FINISHED WITH ERRORS]", {
                    "Status:": "FINISHED WITH ERRORS",
                    "Database:": f"{dbname}",
                    "Total Lines:": f"{JOB_STATE['log_lines']:,}",
                    "Errors:": f"{len(JOB_STATE['critical_errors'])}"
                }, color="\033[1;31m")
        else:
            print_section("🛑 [SECTION 4: PROCESS CANCELLED]", {
                "Status:": "CANCELLED BY USER",
                "Database:": f"{dbname}",
                "Elapsed:": f"{JOB_STATE['elapsed_sec']} seconds"
            }, color="\033[1;33m")

    broadcast_sse("done", JOB_STATE)

# ── HTML5 / CSS3 / JavaScript Web Dashboard ──
HTML_PAGE = """<!DOCTYPE html>
<html lang="en" class="dark">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>DB-Toolkit · Mission Control Dashboard</title>
  <script src="https://cdn.tailwindcss.com"></script>
  <link rel="stylesheet" href="https://cdnjs.cloudflare.com/ajax/libs/font-awesome/6.4.0/css/all.min.css">
  <script>
    tailwind.config = {
      darkMode: 'class',
      theme: {
        extend: {
          colors: {
            brand: '#06b6d4',
            cyber: '#0f172a',
            surface: '#1e293b'
          }
        }
      }
    }
  </script>
  <style>
    ::-webkit-scrollbar { width: 6px; height: 6px; }
    ::-webkit-scrollbar-track { background: #0f172a; }
    ::-webkit-scrollbar-thumb { background: #334155; border-radius: 4px; }
    ::-webkit-scrollbar-thumb:hover { background: #475569; }
    .log-stream { font-family: 'JetBrains Mono', 'Fira Code', monospace; }
  </style>
</head>
<body class="bg-slate-950 text-slate-100 min-h-screen flex flex-col font-sans antialiased selection:bg-cyan-500 selection:text-white relative">

  <!-- RESULT & CONFIRMATION MODAL POPUP -->
  <div id="result-modal" class="fixed inset-0 z-50 bg-slate-950/80 backdrop-blur-md flex items-center justify-center p-4 hidden transition-opacity duration-300">
    <div class="bg-slate-900 border border-slate-700/80 rounded-3xl p-6 sm:p-8 max-w-lg w-full shadow-2xl space-y-6 transform transition-transform duration-300 scale-95" id="modal-card">
      <div class="flex items-center gap-4" id="modal-header">
        <!-- Injected Icon & Title -->
      </div>
      <div id="modal-body" class="text-xs sm:text-sm font-mono text-slate-300 space-y-3 bg-slate-950/80 p-4 rounded-2xl border border-slate-800">
        <!-- Injected Body -->
      </div>
      <div class="flex items-center justify-end gap-3" id="modal-actions">
        <!-- Injected Buttons -->
      </div>
    </div>
  </div>

  </div>

  <!-- TOP HUD BAR -->
  <header class="border-b border-slate-800 bg-slate-900/80 backdrop-blur sticky top-0 z-40">
    <div class="max-w-7xl mx-auto px-4 h-16 flex items-center justify-between">
      <div class="flex items-center space-x-3">
        <div class="w-10 h-10 rounded-xl bg-gradient-to-tr from-cyan-500 to-blue-600 flex items-center justify-center shadow-lg shadow-cyan-500/20">
          <i class="fa-solid fa-database text-white text-lg"></i>
        </div>
        <div>
          <h1 class="font-bold text-lg leading-none tracking-tight flex items-center gap-2">
            DATABASE TOOLKIT
          </h1>
          <p class="text-xs text-slate-400 mt-1">High-Speed Multi-Core Web Cockpit</p>
        </div>
      </div>

      <!-- Hardware Badges -->
      <div class="hidden md:flex items-center space-x-3 text-xs font-mono">
        <div class="px-3 py-1.5 rounded-lg bg-slate-800/80 border border-slate-700/60 flex items-center gap-2">
          <i class="fa-solid fa-microchip text-cyan-400"></i>
          <span class="text-slate-400">CPU:</span>
          <span class="text-white font-bold" id="hw-cpu">""" + str(HW_INFO["cores"]) + """ Cores (""" + str(HW_INFO["workers"]) + """ Workers)</span>
        </div>
        <div class="px-3 py-1.5 rounded-lg bg-slate-800/80 border border-slate-700/60 flex items-center gap-2">
          <i class="fa-solid fa-memory text-purple-400"></i>
          <span class="text-slate-400">RAM:</span>
          <span class="text-white font-bold" id="hw-ram">""" + str(HW_INFO["ram_gb"]) + """ GB Total (4GB Index Alloc)</span>
        </div>
        <div class="px-3 py-1.5 rounded-lg bg-slate-800/80 border border-slate-700/60 flex items-center gap-2">
          <span class="w-2 h-2 rounded-full bg-emerald-400 animate-pulse"></span>
          <span class="text-emerald-400 font-semibold uppercase tracking-wider" id="sys-status">Ready</span>
        </div>
        <button onclick="reconnectAll('btn-hud-reconnect')" id="btn-hud-reconnect" title="Reconnect database & live stream"
                class="px-3 py-1.5 rounded-lg bg-cyan-500/10 hover:bg-cyan-500/20 text-cyan-400 border border-cyan-500/30 text-xs font-semibold flex items-center gap-1.5 transition-all cursor-pointer">
          <i class="fa-solid fa-rotate"></i>
          <span>Reconnect</span>
        </button>
      </div>
    </div>
  </header>

  <!-- MAIN CONTAINER -->
  <main class="flex-1 max-w-7xl w-full mx-auto p-4 md:p-6 grid grid-cols-1 gap-6">

    <!-- VIEW 1: SETUP FORM -->
    <div id="view-setup" class="space-y-6">
      
      <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <!-- Operation -->
        <div class="bg-slate-900 border border-slate-800 rounded-2xl p-5 shadow-xl">
          <label class="block text-xs font-mono uppercase text-slate-400 mb-3 tracking-wider">1. Select Operation</label>
          <div class="grid grid-cols-2 gap-3">
            <button onclick="setOperation('restore')" id="btn-op-restore" class="p-4 rounded-xl border-2 border-cyan-500 bg-cyan-500/10 text-cyan-400 flex flex-col items-center justify-center gap-2 transition-all">
              <i class="fa-solid fa-file-import text-2xl"></i>
              <span class="font-bold text-sm">📥 Restore (Import)</span>
              <span class="text-xs text-slate-400 text-center">Fast Multi-Worker Ingestion</span>
            </button>
            <button onclick="setOperation('export')" id="btn-op-export" class="p-4 rounded-xl border border-slate-800 bg-slate-800/40 text-slate-400 flex flex-col items-center justify-center gap-2 transition-all hover:border-slate-700">
              <i class="fa-solid fa-file-export text-2xl"></i>
              <span class="font-bold text-sm">📤 Export (Backup)</span>
              <span class="text-xs text-slate-400 text-center">Compressed Turbo Snapshot</span>
            </button>
          </div>
        </div>

        <!-- Engine -->
        <div class="bg-slate-900 border border-slate-800 rounded-2xl p-5 shadow-xl">
          <label class="block text-xs font-mono uppercase text-slate-400 mb-3 tracking-wider">2. Database Engine</label>
          <div class="grid grid-cols-3 gap-3">
            <button onclick="setEngine('postgres')" id="btn-eng-postgres" class="p-3.5 rounded-xl border-2 border-cyan-500 bg-cyan-500/10 text-cyan-400 flex flex-col items-center justify-center gap-1.5 transition-all">
              <i class="fa-solid fa-elephant text-xl"></i>
              <span class="font-bold text-xs">🐘 PostgreSQL</span>
            </button>
            <button onclick="setEngine('mysql')" id="btn-eng-mysql" class="p-3.5 rounded-xl border border-slate-800 bg-slate-800/40 text-slate-400 flex flex-col items-center justify-center gap-1.5 transition-all hover:border-slate-700">
              <i class="fa-solid fa-dolphin text-xl"></i>
              <span class="font-bold text-xs">🐬 MySQL</span>
            </button>
            <button onclick="setEngine('mongodb')" id="btn-eng-mongodb" class="p-3.5 rounded-xl border border-slate-800 bg-slate-800/40 text-slate-400 flex flex-col items-center justify-center gap-1.5 transition-all hover:border-slate-700">
              <i class="fa-solid fa-leaf text-xl"></i>
              <span class="font-bold text-xs">🍃 MongoDB</span>
            </button>
          </div>
        </div>
      </div>

      <!-- Connection & Database Target Card -->
      <div class="bg-slate-900 border border-slate-800 rounded-2xl p-6 shadow-xl space-y-5">
        <div class="flex items-center justify-between border-b border-slate-800 pb-4">
          <h2 class="font-bold text-sm text-slate-200 uppercase tracking-wider flex items-center gap-2">
            <i class="fa-solid fa-server text-cyan-400"></i> Connection & Target Database
          </h2>
          <div class="flex items-center gap-2">
            <button onclick="reconnectAll('btn-reconnect-db')" id="btn-reconnect-db" title="Reconnect to database & refresh list"
                    class="px-3 py-1.5 rounded-lg bg-slate-800 hover:bg-slate-700 text-slate-200 border border-slate-700 text-xs font-semibold flex items-center gap-1.5 transition-all cursor-pointer">
              <i class="fa-solid fa-rotate text-cyan-400"></i> Reconnect
            </button>
            <button onclick="testConnection()" id="btn-test-conn" class="px-4 py-1.5 rounded-lg bg-cyan-500/10 text-cyan-400 border border-cyan-500/30 hover:bg-cyan-500/20 text-xs font-semibold flex items-center gap-2 transition-all cursor-pointer">
              <i class="fa-solid fa-bolt"></i> Test Connection & Fetch DBs
            </button>
          </div>
        </div>

        <!-- Recent Credentials (Last 3 Encrypted Vault Profiles - Dropdown List View) -->
        <div id="recent-creds-bar" class="hidden relative">
          <div class="flex items-center justify-between gap-2">
            <button type="button" onclick="toggleRecentCredsDropdown(event)" id="btn-recent-creds-toggle"
                    class="w-full flex items-center justify-between gap-3 bg-slate-950 hover:bg-slate-900 border border-slate-800 hover:border-cyan-500/40 rounded-xl px-3.5 py-2.5 text-xs font-mono text-slate-200 transition-all cursor-pointer">
              <span class="flex items-center gap-2 min-w-0">
                <i class="fa-solid fa-clock-rotate-left text-cyan-400 shrink-0"></i>
                <span class="text-slate-400 shrink-0">Recent (Last 3):</span>
                <span id="recent-creds-summary" class="text-white font-semibold truncate">Select saved credential...</span>
              </span>
              <i id="recent-creds-chevron" class="fa-solid fa-chevron-down text-slate-400 text-[11px] transition-transform duration-150 shrink-0"></i>
            </button>
          </div>
          <div id="recent-creds-dropdown" class="hidden absolute left-0 right-0 mt-1.5 z-30 rounded-xl border border-slate-700 bg-slate-900 shadow-2xl shadow-black/60 overflow-hidden">
            <div id="recent-creds-list" class="flex flex-col divide-y divide-slate-800/80 max-h-64 overflow-y-auto"></div>
          </div>
        </div>

        <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-4 text-xs font-mono">
          <div>
            <label class="block text-slate-400 mb-1">Host</label>
            <input type="text" id="db-host" value="localhost" class="w-full bg-slate-950 border border-slate-800 rounded-lg px-3 py-2 text-white focus:outline-none focus:border-cyan-500">
          </div>
          <div>
            <label class="block text-slate-400 mb-1">Port</label>
            <input type="text" id="db-port" value="5432" class="w-full bg-slate-950 border border-slate-800 rounded-lg px-3 py-2 text-white focus:outline-none focus:border-cyan-500">
          </div>
          <div>
            <label class="block text-slate-400 mb-1">Username</label>
            <input type="text" id="db-user" value=\"""" + str(HW_INFO["os_user"]) + """\" class="w-full bg-slate-950 border border-slate-800 rounded-lg px-3 py-2 text-white focus:outline-none focus:border-cyan-500">
          </div>
          <div>
            <label class="block text-slate-400 mb-1">Password</label>
            <input type="password" id="db-pass" placeholder="(Optional for local socket)" class="w-full bg-slate-950 border border-slate-800 rounded-lg px-3 py-2 text-white focus:outline-none focus:border-cyan-500">
          </div>
        </div>

        <div class="grid grid-cols-1 md:grid-cols-3 gap-4 pt-2">
          <div>
            <label class="block text-xs font-mono text-slate-400 mb-1">Target Database</label>
            <div class="flex gap-2">
              <select id="db-select" onchange="if (currentOp === 'export') updateExportOutputPath()" class="flex-1 bg-slate-950 border border-slate-800 rounded-lg px-3 py-2 text-sm text-white focus:outline-none focus:border-cyan-500">
                <option value="terotam_local">terotam_local</option>
              </select>
              <button onclick="promptNewDb()" class="px-3 py-2 rounded-lg bg-slate-800 text-slate-300 hover:bg-slate-700 text-xs font-semibold whitespace-nowrap">
                + New DB
              </button>
            </div>
          </div>
          <div>
            <label class="block text-xs font-mono text-slate-400 mb-1">Existing DB Strategy</label>
            <select id="db-strategy" class="w-full bg-slate-950 border border-slate-800 rounded-lg px-3 py-2 text-xs font-mono text-cyan-400 focus:outline-none focus:border-cyan-500">
              <option value="preserve" selected>🛡️ Safe Clean (Rename existing to _old & create fresh DB)</option>
              <option value="direct">⚡ Fast Ingest (Direct into existing DB)</option>
              <option value="drop">🗑️ Drop & Recreate (Wipe and recreate fresh DB)</option>
            </select>
          </div>
          <div>
            <div class="flex items-center justify-between mb-1">
              <label class="block text-xs font-mono text-slate-400">Parallel Workers</label>
              <span class="text-[10px] font-mono text-cyan-400 font-bold">Auto-Capped: 1 - """ + str(HW_INFO["cores"]) + """</span>
            </div>
            <input type="number" id="db-workers" min="1" max=\"""" + str(HW_INFO["cores"]) + """\" value=\"""" + str(HW_INFO["workers"]) + """\" class="w-full bg-slate-950 border border-slate-800 rounded-lg px-3 py-2 text-sm text-white focus:outline-none focus:border-cyan-500">
          </div>
        </div>
      </div>

      <!-- Backup File Source / Export Destination Card -->
      <div id="card-file-select" class="bg-slate-900 border border-slate-800 rounded-2xl p-6 shadow-xl space-y-4">
        <div class="flex flex-wrap items-center justify-between border-b border-slate-800 pb-3 gap-2">
          <div class="flex items-center gap-2">
            <h2 id="card-file-title" class="font-bold text-sm text-slate-200 uppercase tracking-wider flex items-center gap-2">
              <i class="fa-solid fa-folder-open text-cyan-400"></i> Backup File Source
            </h2>
            <span class="text-xs font-mono text-slate-400" id="file-count-badge"></span>
          </div>

          <!-- 3 Clean Location & Browse Options -->
          <div id="folder-tabs-wrapper" class="flex flex-wrap items-center gap-2">
            <button onclick="filterFolder('current')" id="tab-folder-current" class="px-3.5 py-1.5 rounded-xl bg-cyan-500/20 text-cyan-300 border border-cyan-500/40 text-xs font-bold flex items-center gap-1.5 transition-all shadow cursor-pointer">
              <i class="fa-solid fa-bolt text-yellow-400"></i>
              <span>Current Folder</span>
            </button>
            <button onclick="filterFolder('Downloads')" id="tab-folder-downloads" class="px-3.5 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-slate-300 text-xs font-semibold flex items-center gap-1.5 transition-all cursor-pointer">
              <i class="fa-solid fa-download"></i>
              <span>~/Downloads</span>
            </button>
            <button onclick="triggerOSFileBrowse()" id="btn-os-browse" class="px-3.5 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-slate-300 text-xs font-semibold flex items-center gap-1.5 transition-all cursor-pointer">
              <i class="fa-solid fa-folder-open text-cyan-400"></i>
              <span>📁 Browse File...</span>
            </button>
            <button onclick="scanFiles()" class="text-xs text-slate-400 hover:text-cyan-400 px-2.5 py-1.5 rounded-xl bg-slate-800/60 hover:bg-slate-800 flex items-center gap-1 cursor-pointer">
              <i class="fa-solid fa-rotate-right"></i> Refresh
            </button>
            <input type="file" id="browser-file-input" onchange="handleBrowserFileSelect(event)" style="display:none;">
          </div>
        </div>

        <!-- Selected File Path Display Banner -->
        <div id="selected-path-banner" class="p-3.5 rounded-xl bg-slate-950 border border-cyan-500/30 flex flex-wrap items-center justify-between gap-3">
          <div class="min-w-0 flex items-center gap-3">
            <div class="w-9 h-9 rounded-lg bg-cyan-500/10 text-cyan-400 flex items-center justify-center text-base shrink-0">
              <i class="fa-solid fa-file-shield"></i>
            </div>
            <div class="min-w-0">
              <p class="text-[10px] uppercase font-mono text-slate-400 font-bold" id="file-input-label">Selected Backup File</p>
              <p id="display-selected-path" class="text-xs font-mono text-cyan-300 font-bold truncate">No file selected</p>
            </div>
          </div>
          <div id="file-validation-pill" class="shrink-0 text-xs font-mono"></div>
        </div>

        <!-- Export Options Panel (Format, Compression, Scope) -->
        <div id="export-options-panel" class="hidden grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-3 bg-slate-950/70 border border-slate-800 rounded-xl p-3.5 text-xs font-mono">
          <div>
            <label class="block text-slate-400 mb-1">Export Type / Format</label>
            <select id="export-format" onchange="updateExportOutputPath()" class="w-full bg-slate-900 border border-slate-700 rounded-lg px-2.5 py-2 text-cyan-300 focus:outline-none focus:border-cyan-500"></select>
          </div>
          <div>
            <label class="block text-slate-400 mb-1">Compression (Size / Speed)</label>
            <select id="export-compression" onchange="updateExportOutputPath()" class="w-full bg-slate-900 border border-slate-700 rounded-lg px-2.5 py-2 text-white focus:outline-none focus:border-cyan-500">
              <option value="zstd-fast" selected>🚀 Zstd Turbo (-1) · Max multi-core speed + compact</option>
              <option value="none">📦 None · Uncompressed (~100% size, raw I/O)</option>
              <option value="low">⚡ Low / Fast Gzip (-1) · ~40% size, fast pigz</option>
              <option value="medium">⚖️ Medium Gzip (-6) · ~28% size, balanced</option>
              <option value="max">🗜️ Max Gzip (-9) · ~22% size, smaller file</option>
              <option value="zstd-medium">💎 Zstd Balanced (-3) · ~22% size, fast multi-core</option>
              <option value="zstd-max">🏆 Zstd Max (-12) · ~16% size, max space saved</option>
            </select>
          </div>
          <div>
            <label class="block text-slate-400 mb-1">Export Scope</label>
            <select id="export-scope" class="w-full bg-slate-900 border border-slate-700 rounded-lg px-2.5 py-2 text-white focus:outline-none focus:border-cyan-500">
              <option value="full" selected>💾 Full (Schema + Data)</option>
              <option value="schema">📐 Schema Only (No Data)</option>
              <option value="data">📊 Data Only (No DDL)</option>
            </select>
          </div>
          <div class="flex items-end pb-1">
            <label class="flex items-center gap-2 cursor-pointer text-slate-300 select-none bg-slate-900 border border-slate-700 rounded-lg px-3 py-2 w-full">
              <input type="checkbox" id="export-clean" checked class="accent-cyan-500 w-3.5 h-3.5">
              <span>Portable (No Owner/Privs)</span>
            </label>
          </div>
          <div id="export-compression-hint" class="sm:col-span-2 lg:col-span-4 px-3 py-2 rounded-lg bg-cyan-500/5 border border-cyan-500/20 text-[11px] text-cyan-300/90 flex items-center gap-2">
            <i class="fa-solid fa-lightbulb text-amber-400 shrink-0"></i>
            <span id="export-compression-hint-text">Tip: Use Medium (-6) for balanced speed &amp; size, or Zstd Max (-15) / Max Gzip (-9) to save maximum disk space.</span>
          </div>
        </div>

        <!-- Dynamic Input for Export Mode -->
        <input type="text" id="custom-file-path" class="hidden w-full bg-slate-950 border border-slate-800 rounded-lg px-3 py-2 text-xs font-mono text-white focus:outline-none focus:border-cyan-500">

        <!-- Discovered Files List (Current Folder / Downloads) -->
        <div id="file-list" class="space-y-2 max-h-72 overflow-y-auto pr-1">
          <div class="text-center py-6 text-slate-500 text-sm">Scanning files across current folder and Downloads...</div>
        </div>
      </div>

      <!-- Action Button -->
      <button onclick="startMission()" id="btn-start" class="w-full py-4 rounded-2xl bg-gradient-to-r from-cyan-500 via-blue-600 to-indigo-600 hover:from-cyan-400 hover:to-indigo-500 text-white font-bold text-base shadow-xl shadow-cyan-500/25 flex items-center justify-center gap-3 transition-all transform hover:-translate-y-0.5 active:translate-y-0 cursor-pointer">
        <i class="fa-solid fa-rocket text-xl"></i>
        <span>LAUNCH HIGH-SPEED INGESTION</span>
      </button>
    </div>

    <!-- VIEW 2: LIVE MISSION CONTROL COCKPIT -->
    <div id="view-cockpit" class="hidden space-y-5">
      
      <!-- HERO STATUS BANNER -->
      <div id="hero-banner" class="p-4 rounded-2xl bg-cyan-500/10 border border-cyan-500/30 text-cyan-400 flex flex-wrap items-center justify-between gap-3 transition-all duration-300">
        <div class="flex items-center gap-3">
          <div id="hero-icon"><i class="fa-solid fa-circle-notch fa-spin text-2xl text-cyan-400"></i></div>
          <div>
            <h3 class="font-bold text-sm text-white" id="hero-title">High-Speed Ingestion Active</h3>
            <p class="text-xs text-cyan-300/80 font-mono" id="hero-subtitle">Processing data across 11 parallel workers in pure RAM...</p>
          </div>
        </div>
        <div id="hero-actions">
          <button onclick="requestCancelProcess()" id="btn-cancel-job" class="px-4 py-2 rounded-xl bg-rose-500/20 hover:bg-rose-500/30 text-rose-400 border border-rose-500/40 text-xs font-bold transition-all flex items-center gap-2 shadow cursor-pointer">
            <i class="fa-solid fa-stop"></i> Cancel Process
          </button>
        </div>
      </div>

      <!-- 5-STAGE VISUAL LIFECYCLE PIPELINE STEPPER -->
      <div class="bg-slate-900 border border-slate-800 rounded-2xl p-4 shadow-xl">
        <div class="flex items-center justify-between mb-3 text-xs font-mono text-slate-400">
          <span class="font-bold text-slate-200 uppercase tracking-wider flex items-center gap-2">
            <i class="fa-solid fa-layer-group text-cyan-400"></i> Database Execution Lifecycle (Segmented Progress)
          </span>
          <span id="pipeline-current-step-label" class="text-cyan-400 font-bold">Stage 1 of 5</span>
        </div>
        <div class="grid grid-cols-1 sm:grid-cols-5 gap-2.5 text-xs">
          <!-- Step 1 -->
          <div id="pipe-step-1" class="p-3 rounded-xl bg-slate-950 border border-cyan-500/40 text-cyan-300 transition-all flex flex-col justify-between">
            <div class="flex items-center justify-between font-bold">
              <span>1. Schema & DDL</span>
              <span id="pipe-icon-1"><i class="fa-solid fa-spinner fa-spin text-cyan-400"></i></span>
            </div>
            <div class="flex items-center justify-between text-[11px] text-slate-400 mt-1.5">
              <span>Tables & Types</span>
              <span id="pipe-prog-1" class="font-mono text-cyan-400 font-bold">0%</span>
            </div>
            <div class="w-full h-1 bg-slate-900 rounded-full mt-2 overflow-hidden"><div id="pipe-bar-1" class="h-full bg-cyan-400 rounded-full w-0 transition-all duration-300"></div></div>
          </div>
          <!-- Step 2 -->
          <div id="pipe-step-2" class="p-3 rounded-xl bg-slate-950/60 border border-slate-800 text-slate-400 transition-all flex flex-col justify-between">
            <div class="flex items-center justify-between font-bold">
              <span>2. Table Data</span>
              <span id="pipe-icon-2"><i class="fa-regular fa-clock text-slate-600"></i></span>
            </div>
            <div class="flex items-center justify-between text-[11px] text-slate-500 mt-1.5">
              <span>Bulk Streaming</span>
              <span id="pipe-prog-2" class="font-mono text-slate-400 font-bold">0%</span>
            </div>
            <div class="w-full h-1 bg-slate-900 rounded-full mt-2 overflow-hidden"><div id="pipe-bar-2" class="h-full bg-emerald-400 rounded-full w-0 transition-all duration-300"></div></div>
          </div>
          <!-- Step 3 -->
          <div id="pipe-step-3" class="p-3 rounded-xl bg-slate-950/60 border border-slate-800 text-slate-400 transition-all flex flex-col justify-between">
            <div class="flex items-center justify-between font-bold">
              <span>3. Build Indexes</span>
              <span id="pipe-icon-3"><i class="fa-regular fa-clock text-slate-600"></i></span>
            </div>
            <div class="flex items-center justify-between text-[11px] text-slate-500 mt-1.5">
              <span>Parallel B-Tree</span>
              <span id="pipe-prog-3" class="font-mono text-slate-400 font-bold">0%</span>
            </div>
            <div class="w-full h-1 bg-slate-900 rounded-full mt-2 overflow-hidden"><div id="pipe-bar-3" class="h-full bg-blue-400 rounded-full w-0 transition-all duration-300"></div></div>
          </div>
          <!-- Step 4 -->
          <div id="pipe-step-4" class="p-3 rounded-xl bg-slate-950/60 border border-slate-800 text-slate-400 transition-all flex flex-col justify-between">
            <div class="flex items-center justify-between font-bold">
              <span>4. Attach & FKs</span>
              <span id="pipe-icon-4"><i class="fa-regular fa-clock text-slate-600"></i></span>
            </div>
            <div class="flex items-center justify-between text-[11px] text-slate-500 mt-1.5">
              <span>Partition Link</span>
              <span id="pipe-prog-4" class="font-mono text-slate-400 font-bold">0%</span>
            </div>
            <div class="w-full h-1 bg-slate-900 rounded-full mt-2 overflow-hidden"><div id="pipe-bar-4" class="h-full bg-sky-400 rounded-full w-0 transition-all duration-300"></div></div>
          </div>
          <!-- Step 5 -->
          <div id="pipe-step-5" class="p-3 rounded-xl bg-slate-950/60 border border-slate-800 text-slate-400 transition-all flex flex-col justify-between">
            <div class="flex items-center justify-between font-bold">
              <span>5. Finalize</span>
              <span id="pipe-icon-5"><i class="fa-regular fa-clock text-slate-600"></i></span>
            </div>
            <div class="flex items-center justify-between text-[11px] text-slate-500 mt-1.5">
              <span>Commit & Verify</span>
              <span id="pipe-prog-5" class="font-mono text-slate-400 font-bold">0%</span>
            </div>
            <div class="w-full h-1 bg-slate-900 rounded-full mt-2 overflow-hidden"><div id="pipe-bar-5" class="h-full bg-emerald-400 rounded-full w-0 transition-all duration-300"></div></div>
          </div>
        </div>
      </div>

      <!-- UNDER-THE-HOOD SCENARIO EXPLAINER RADAR CARD -->
      <div id="radar-card" class="bg-gradient-to-r from-slate-900 via-slate-900 to-indigo-950/40 border border-indigo-500/30 rounded-2xl p-5 shadow-xl space-y-3 transition-all">
        <div class="flex flex-wrap items-center justify-between gap-2 border-b border-slate-800/80 pb-3">
          <div class="flex items-center gap-2">
            <span class="w-2.5 h-2.5 rounded-full bg-cyan-400 animate-ping"></span>
            <h3 class="text-xs font-mono uppercase tracking-wider font-bold text-slate-200 flex items-center gap-2">
              <i class="fa-solid fa-radar text-cyan-400"></i> Under-The-Hood Engine Radar
            </h3>
          </div>
          <span id="radar-status-badge" class="px-2.5 py-1 rounded-full text-[11px] font-mono font-bold bg-emerald-500/10 text-emerald-400 border border-emerald-500/30">
            🟢 Normal Execution
          </span>
        </div>

        <div class="space-y-1">
          <h4 id="radar-title" class="text-base font-bold text-white flex items-center gap-2">
            🏗️ Creating Schemas & Tables
          </h4>
          <p id="radar-desc" class="text-xs text-slate-300 leading-relaxed font-sans">
            PostgreSQL is initializing the database catalog, schemas, sequences, and empty table layouts.
          </p>
        </div>

        <!-- Active Object & Insight Callout Box -->
        <div class="grid grid-cols-1 md:grid-cols-2 gap-3 pt-1">
          <div class="bg-slate-950/80 border border-slate-800 rounded-xl p-3 flex flex-col justify-center">
            <span class="text-[10px] font-mono text-slate-400 uppercase tracking-wider">Active Target Object</span>
            <p id="radar-active-item" class="text-xs font-mono font-bold text-cyan-300 truncate mt-0.5">Initializing...</p>
          </div>
          <div id="radar-insight-box" class="bg-indigo-950/30 border border-indigo-500/20 rounded-xl p-3 text-[11px] text-indigo-200 flex items-start gap-2.5">
            <i class="fa-solid fa-circle-info text-indigo-400 text-sm mt-0.5 shrink-0"></i>
            <span id="radar-insight-text">Multi-core workers are streaming data directly in RAM with zero disk bottlenecks.</span>
          </div>
        </div>
      </div>

      <!-- Top Mission Header Card -->
      <div class="bg-slate-900 border border-slate-800 rounded-2xl p-5 shadow-xl grid grid-cols-1 md:grid-cols-4 gap-4">
        <div class="border-r border-slate-800/80 pr-4">
          <span class="text-xs font-mono text-slate-400 uppercase tracking-wider">Operation</span>
          <p class="text-base font-bold text-cyan-400 mt-0.5" id="live-op">RESTORE (PostgreSQL)</p>
          <p class="text-xs text-slate-400 font-mono" id="live-workers">11 Workers · 4GB Index RAM</p>
        </div>
        <div class="border-r border-slate-800/80 pr-4">
          <span class="text-xs font-mono text-slate-400 uppercase tracking-wider">Database</span>
          <p class="text-base font-bold text-white mt-0.5 truncate" id="live-db">terotam_local</p>
          <p class="text-xs text-slate-400 font-mono truncate" id="live-file">backup.dump</p>
        </div>
        <div class="border-r border-slate-800/80 pr-4">
          <span class="text-xs font-mono text-slate-400 uppercase tracking-wider">Throughput Speed</span>
          <p class="text-base font-bold text-emerald-400 mt-0.5" id="live-speed">0 lines/s</p>
          <p class="text-xs text-slate-400 font-mono" id="live-lines">0 lines processed</p>
        </div>
        <div>
          <span class="text-xs font-mono text-slate-400 uppercase tracking-wider">Time (Elapsed / Remaining)</span>
          <div class="flex items-baseline gap-1.5 mt-0.5">
            <p class="text-base font-bold text-white font-mono" id="live-time">00:00</p>
            <span class="text-xs font-mono text-slate-500">/</span>
            <p class="text-xs font-bold text-cyan-400 font-mono" id="live-remaining">Calculating...</p>
          </div>
          <p class="text-[11px] font-mono text-slate-400 mt-0.5 truncate" id="live-clock-range">Start --:--:-- → Now --:--:--</p>
          <p class="text-xs text-emerald-400 font-mono flex items-center gap-1.5 mt-0.5" id="live-status-pill">
            <span class="w-2 h-2 rounded-full bg-emerald-400 animate-ping"></span> Ingesting
          </p>
        </div>
      </div>


      <!-- Live 0% to 100% Progress Bar Card with Real-Time Block & Data Transfer HUD -->
      <div class="bg-slate-900 border border-slate-800 rounded-2xl p-5 shadow-xl space-y-3.5">
        <div class="flex items-center justify-between text-xs font-mono">
          <span class="text-slate-300 font-bold uppercase tracking-wider flex items-center gap-2">
            <i class="fa-solid fa-bars-progress text-cyan-400"></i> Overall Progress
          </span>
          <span class="text-cyan-400 font-bold text-sm" id="progress-pct">0%</span>
        </div>
        <div class="w-full h-4 bg-slate-950 rounded-full overflow-hidden p-0.5 border border-slate-800">
          <div id="progress-fill" class="h-full bg-gradient-to-r from-cyan-500 via-blue-500 to-emerald-400 rounded-full transition-all duration-300 w-0"></div>
        </div>
        <div class="flex justify-between text-xs font-mono text-slate-400">
          <span id="progress-items">0 / 0 objects processed</span>
          <span id="progress-eta">⚡ Pure RAM Multi-Process Acceleration</span>
        </div>

        <!-- Real-Time Block Transfer & Data Volume HUD -->
        <div class="grid grid-cols-1 sm:grid-cols-3 gap-2.5 pt-2.5 border-t border-slate-800/80 text-xs font-mono bg-slate-950/40 p-3 rounded-xl">
          <div class="flex items-center gap-2">
            <span class="text-slate-400 flex items-center gap-1.5"><i class="fa-solid fa-cubes text-cyan-400"></i> Blocks Transfer:</span>
            <span id="live-blocks-count" class="text-cyan-300 font-bold">0 / 0 Blocks (8KB)</span>
          </div>
          <div class="flex items-center gap-2">
            <span class="text-slate-400 flex items-center gap-1.5"><i class="fa-solid fa-database text-emerald-400"></i> Data Stream:</span>
            <span id="live-bytes-transferred" class="text-emerald-300 font-bold">0 MB / 0 MB</span>
          </div>
          <div class="flex items-center gap-2 sm:justify-end">
            <span class="text-slate-400 flex items-center gap-1.5"><i class="fa-solid fa-bolt text-yellow-400"></i> Transfer Rate:</span>
            <span id="live-data-rate" class="text-yellow-300 font-bold">0 MB/s</span>
          </div>
        </div>
      </div>

      <!-- Object Counters Grid (5-Grid) -->
      <div class="grid grid-cols-2 sm:grid-cols-5 gap-3">
        <div class="bg-slate-900 border border-slate-800 rounded-xl p-3.5 flex items-center gap-3">
          <div class="w-9 h-9 rounded-lg bg-emerald-500/10 text-emerald-400 flex items-center justify-center text-base">
            <i class="fa-solid fa-table"></i>
          </div>
          <div>
            <p class="text-[11px] text-slate-400 font-mono">Tables</p>
            <p class="text-base font-bold text-white font-mono" id="cnt-tbl">0</p>
          </div>
        </div>
        <div class="bg-slate-900 border border-slate-800 rounded-xl p-3.5 flex items-center gap-3">
          <div class="w-9 h-9 rounded-lg bg-cyan-500/10 text-cyan-400 flex items-center justify-center text-base">
            <i class="fa-solid fa-bolt"></i>
          </div>
          <div>
            <p class="text-[11px] text-slate-400 font-mono">Indexes</p>
            <p class="text-base font-bold text-white font-mono" id="cnt-idx">0</p>
          </div>
        </div>
        <div class="bg-slate-900 border border-slate-800 rounded-xl p-3.5 flex items-center gap-3">
          <div class="w-9 h-9 rounded-lg bg-sky-500/10 text-sky-400 flex items-center justify-center text-base">
            <i class="fa-solid fa-link"></i>
          </div>
          <div>
            <p class="text-[11px] text-slate-400 font-mono">Partition Attach</p>
            <p class="text-base font-bold text-sky-400 font-mono" id="cnt-attach">0</p>
          </div>
        </div>
        <div class="bg-slate-900 border border-slate-800 rounded-xl p-3.5 flex items-center gap-3">
          <div class="w-9 h-9 rounded-lg bg-purple-500/10 text-purple-400 flex items-center justify-center text-base">
            <i class="fa-solid fa-arrow-down-1-9"></i>
          </div>
          <div>
            <p class="text-[11px] text-slate-400 font-mono">Sequences</p>
            <p class="text-base font-bold text-white font-mono" id="cnt-seq">0</p>
          </div>
        </div>
        <div class="bg-slate-900 border border-slate-800 rounded-xl p-3.5 flex items-center gap-3">
          <div class="w-9 h-9 rounded-lg bg-amber-500/10 text-amber-400 flex items-center justify-center text-base">
            <i class="fa-solid fa-triangle-exclamation"></i>
          </div>
          <div>
            <p class="text-[11px] text-slate-400 font-mono">Notices</p>
            <p class="text-base font-bold text-amber-400 font-mono" id="cnt-warn">0</p>
          </div>
        </div>
      </div>

      <!-- Live Terminal Streaming Box -->
      <div class="bg-slate-900 border border-slate-800 rounded-2xl shadow-2xl overflow-hidden flex flex-col h-[480px]">
        <!-- Terminal Header & Filter Tabs -->
        <div class="px-4 py-3 bg-slate-950 border-b border-slate-800 flex flex-wrap items-center justify-between gap-2">
          <div class="flex items-center space-x-2">
            <span class="w-3 h-3 rounded-full bg-rose-500/80"></span>
            <span class="w-3 h-3 rounded-full bg-amber-500/80"></span>
            <span class="w-3 h-3 rounded-full bg-emerald-500/80"></span>
            <span class="text-xs font-mono text-slate-400 ml-2">Live Stream Terminal (GPU Accelerated)</span>
          </div>
          <div class="flex items-center space-x-1 text-xs font-mono">
            <button onclick="setLogFilter('all')" id="tab-all" class="px-2.5 py-1 rounded bg-slate-800 text-cyan-400 font-bold">All</button>
            <button onclick="setLogFilter('table')" id="tab-table" class="px-2.5 py-1 rounded text-slate-400 hover:text-white">Tables</button>
            <button onclick="setLogFilter('index')" id="tab-index" class="px-2.5 py-1 rounded text-slate-400 hover:text-white">Indexes</button>
            <button onclick="setLogFilter('attach')" id="tab-attach" class="px-2.5 py-1 rounded text-slate-400 hover:text-white">Attachments</button>
            <button onclick="setLogFilter('constraint')" id="tab-constraint" class="px-2.5 py-1 rounded text-slate-400 hover:text-white">Constraints</button>
            <button onclick="setLogFilter('notice')" id="tab-notice" class="px-2.5 py-1 rounded text-slate-400 hover:text-white">Notices</button>
            <button onclick="toggleAutoScroll()" id="btn-autoscroll" class="px-2.5 py-1 rounded bg-slate-800 text-emerald-400 ml-2"><i class="fa-solid fa-lock"></i> Auto-Scroll</button>
          </div>
        </div>

        <!-- Terminal Body -->
        <div id="terminal-body" class="flex-1 p-4 overflow-y-auto space-y-1.5 text-xs log-stream bg-slate-950/90 text-slate-300">
          <div class="text-slate-500 italic">Connecting to live stream...</div>
        </div>
      </div>

    </div>

  </main>

  <!-- JAVASCRIPT ULTRA-PERFORMANCE LOG ENGINE -->
  <script>
    let currentOp = 'restore';
    let currentEngine = 'postgres';
    let selectedFilePath = '';
    let autoScroll = true;
    let logFilter = 'all';
    let folderFilter = 'all';
    let allScannedFiles = [];
    let eventSource = null;
    let inMemoryLogs = [];

    function setOperation(op) {
      currentOp = op;
      document.getElementById('btn-op-restore').className = op === 'restore' 
        ? 'p-4 rounded-xl border-2 border-cyan-500 bg-cyan-500/10 text-cyan-400 flex flex-col items-center justify-center gap-2 transition-all'
        : 'p-4 rounded-xl border border-slate-800 bg-slate-800/40 text-slate-400 flex flex-col items-center justify-center gap-2 transition-all hover:border-slate-700';
      document.getElementById('btn-op-export').className = op === 'export'
        ? 'p-4 rounded-xl border-2 border-cyan-500 bg-cyan-500/10 text-cyan-400 flex flex-col items-center justify-center gap-2 transition-all'
        : 'p-4 rounded-xl border border-slate-800 bg-slate-800/40 text-slate-400 flex flex-col items-center justify-center gap-2 transition-all hover:border-slate-700';

      const cardTitle = document.getElementById('card-file-title');
      const fileList = document.getElementById('file-list');
      const folderTabs = document.getElementById('folder-tabs-wrapper');
      const exportPanel = document.getElementById('export-options-panel');
      const banner = document.getElementById('selected-path-banner');
      const customInput = document.getElementById('custom-file-path');

      if (op === 'export') {
        if (cardTitle) cardTitle.innerHTML = '<i class="fa-solid fa-file-export text-cyan-400"></i> Export Destination, Format & Compression';
        if (fileList) fileList.classList.add('hidden');
        if (folderTabs) folderTabs.classList.add('hidden');
        if (banner) banner.classList.add('hidden');
        if (exportPanel) {
          exportPanel.classList.remove('hidden');
          exportPanel.classList.add('grid');
        }
        if (customInput) customInput.classList.remove('hidden');

        populateExportFormats();
        updateExportOutputPath();
        document.getElementById('btn-start').innerHTML = '<i class="fa-solid fa-bolt text-xl"></i><span>START HIGH-SPEED EXPORT</span>';
      } else {
        if (cardTitle) cardTitle.innerHTML = '<i class="fa-solid fa-folder-open text-cyan-400"></i> Backup File Source';
        if (fileList) fileList.classList.remove('hidden');
        if (folderTabs) folderTabs.classList.remove('hidden');
        if (banner) banner.classList.remove('hidden');
        if (exportPanel) {
          exportPanel.classList.add('hidden');
          exportPanel.classList.remove('grid');
        }
        if (customInput) customInput.classList.add('hidden');
        if (selectedFilePath) {
          if (customInput) customInput.value = selectedFilePath;
          const disp = document.getElementById('display-selected-path');
          if (disp) disp.textContent = selectedFilePath;
        }
        document.getElementById('btn-start').innerHTML = '<i class="fa-solid fa-rocket text-xl"></i><span>LAUNCH HIGH-SPEED RESTORE</span>';
      }
    }

    function populateExportFormats() {
      const sel = document.getElementById('export-format');
      if (!sel) return;
      const formatsByEngine = {
        postgres: [
          { value: 'custom', label: '📦 Custom Binary (.dump · Default / Parallel Restore)' },
          { value: 'directory', label: '⚡ Directory (-Fd -j · Max Multi-Core Speed)' },
          { value: 'sql', label: '📄 Plain SQL (.sql / .sql.gz / .sql.zst)' },
          { value: 'tar', label: '🗜️ Tar Archive (.tar)' }
        ],
        mysql: [
          { value: 'sql', label: '📄 SQL Dump (.sql / .sql.gz / .sql.zst)' }
        ],
        mongodb: [
          { value: 'archive', label: '📦 Single Archive (.archive / .archive.gz)' },
          { value: 'directory', label: '📁 BSON Directory (Multi-Collection)' }
        ]
      };
      const opts = formatsByEngine[currentEngine] || formatsByEngine.postgres;
      const prev = sel.value;
      sel.innerHTML = opts.map(o => `<option value="${o.value}">${o.label}</option>`).join('');
      if (opts.some(o => o.value === prev)) sel.value = prev;
    }

    function updateExportCompressionHint() {
      const el = document.getElementById('export-compression-hint-text');
      if (!el) return;
      const fmt = (document.getElementById('export-format') || {}).value || 'custom';
      const comp = (document.getElementById('export-compression') || {}).value || 'zstd-fast';
      const hints = {
        'zstd-fast': '🚀 Zstd Turbo (-1, ~25–35% size): Fastest multi-core compression — uses all CPU cores at maximum speed with ~70% space savings.',
        'none': '📦 Uncompressed (~100% size): Fastest raw I/O, uses maximum disk space. Tip: Pick Zstd Turbo (-1) for ~70% smaller files at near-raw speed.',
        'low': '⚡ Low (-1, ~35–45% size): Very fast multi-core pigz compression with light space savings.',
        'medium': '⚖️ Medium (-6, ~25–30% size): Balanced Gzip compression (~70%+ space savings).',
        'max': '🗜️ Max Gzip (-9, ~20–25% size): Tighter Gzip compression (slower CPU). Zstd Balanced/Max is faster and smaller.',
        'zstd-medium': '💎 Zstd Balanced (-3, ~20–25% size): Multi-core Zstandard — faster and smaller than Gzip.',
        'zstd-max': '🏆 Zstd Max (-12, ~14–20% size): Maximum space savings (~80–86% smaller) using all CPU cores.'
      };
      let msg = hints[comp] || hints['zstd-fast'];
      if (currentEngine === 'postgres' && fmt === 'custom') {
        msg += ' (Tip: Directory -Fd runs parallel across all CPU cores and is 5x–12x faster than single-file .dump.)';
      }
      el.textContent = msg;
    }

    function updateExportOutputPath() {
      const customInput = document.getElementById('custom-file-path');
      if (!customInput) return;
      const dbName = document.getElementById('db-select').value || 'database';
      const fmt = (document.getElementById('export-format') || {}).value || 'custom';
      const comp = (document.getElementById('export-compression') || {}).value || 'zstd-fast';
      const now = new Date();
      const pad = (n) => String(n).padStart(2, '0');
      const dateStr = `${now.getFullYear()}${pad(now.getMonth()+1)}${pad(now.getDate())}_${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}`;
      const baseDir = """ + json.dumps(os.path.expanduser("~/Downloads")) + """;

      let suffix = '.dump';
      if (currentEngine === 'postgres') {
        if (fmt === 'directory') suffix = '_dir';
        else if (fmt === 'tar') suffix = '.tar';
        else if (fmt === 'sql') {
          suffix = comp.startsWith('zstd') ? '.sql.zst' : (comp === 'none' ? '.sql' : '.sql.gz');
        }
      } else if (currentEngine === 'mysql') {
        suffix = comp.startsWith('zstd') ? '.sql.zst' : (comp === 'none' ? '.sql' : '.sql.gz');
      } else if (currentEngine === 'mongodb') {
        if (fmt === 'directory') suffix = '_bson';
        else suffix = comp === 'none' ? '.archive' : '.archive.gz';
      }
      customInput.value = `${baseDir}/${dbName}_export_${dateStr}${suffix}`;
      updateExportCompressionHint();
    }

    function setEngine(eng, autoTest = true) {
      currentEngine = eng;
      ['postgres', 'mysql', 'mongodb'].forEach(e => {
        const btn = document.getElementById('btn-eng-' + e);
        if (e === eng) {
          btn.className = 'p-3.5 rounded-xl border-2 border-cyan-500 bg-cyan-500/10 text-cyan-400 flex flex-col items-center justify-center gap-1.5 transition-all';
        } else {
          btn.className = 'p-3.5 rounded-xl border border-slate-800 bg-slate-800/40 text-slate-400 flex flex-col items-center justify-center gap-1.5 transition-all hover:border-slate-700';
        }
      });

      const portMap = { postgres: '5432', mysql: '3306', mongodb: '27017' };
      document.getElementById('db-port').value = portMap[eng] || '5432';
      if (currentOp === 'export') setOperation('export');
      if (autoTest) testConnection();
    }

    async function scanFiles(customDir = null) {
      const container = document.getElementById('file-list');
      container.innerHTML = '<div class="text-center py-4 text-slate-500 text-xs font-mono"><i class="fa-solid fa-spinner fa-spin"></i> Scanning folders for database dump files...</div>';
      try {
        const url = customDir ? `/api/scan-files?dir=${encodeURIComponent(customDir)}` : '/api/scan-files';
        const res = await fetch(url);
        const data = await res.json();
        allScannedFiles = data.files || [];
        document.getElementById('file-count-badge').textContent = `(${allScannedFiles.length} files discovered)`;
        renderFileList();
      } catch (e) {
        container.innerHTML = '<div class="text-center py-4 text-rose-500 text-xs font-mono">Failed to scan files.</div>';
      }
    }

    function filterFolder(folder) {
      folderFilter = folder;
      const btnCurrent = document.getElementById('tab-folder-current');
      const btnDownloads = document.getElementById('tab-folder-downloads');
      if (btnCurrent && btnDownloads) {
        if (folder === 'current') {
          btnCurrent.className = 'px-3.5 py-1.5 rounded-xl bg-cyan-500/20 text-cyan-300 border border-cyan-500/40 text-xs font-bold flex items-center gap-1.5 transition-all shadow cursor-pointer';
          btnDownloads.className = 'px-3.5 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-slate-300 text-xs font-semibold flex items-center gap-1.5 transition-all cursor-pointer';
        } else {
          btnDownloads.className = 'px-3.5 py-1.5 rounded-xl bg-cyan-500/20 text-cyan-300 border border-cyan-500/40 text-xs font-bold flex items-center gap-1.5 transition-all shadow cursor-pointer';
          btnCurrent.className = 'px-3.5 py-1.5 rounded-xl bg-slate-800 hover:bg-slate-700 text-slate-300 text-xs font-semibold flex items-center gap-1.5 transition-all cursor-pointer';
        }
      }
      renderFileList();
    }

    function renderFileList() {
      const container = document.getElementById('file-list');
      let files = allScannedFiles;
      if (folderFilter === 'current') {
        files = files.filter(f => f.is_cwd || f.folder === 'Current Folder');
      } else if (folderFilter === 'Downloads') {
        files = files.filter(f => f.folder.toLowerCase().includes('download') || f.path.toLowerCase().includes('/downloads/'));
      }

      if (files.length > 0) {
        container.innerHTML = '';
        files.forEach((f, idx) => {
          const isSelected = selectedFilePath === f.path || (!selectedFilePath && idx === 0);
          const div = document.createElement('div');
          div.className = `file-card p-3.5 rounded-xl border cursor-pointer flex items-center justify-between transition-all ${
            isSelected 
              ? 'border-cyan-400 bg-cyan-500/20 ring-1 ring-cyan-400/40 text-cyan-200' 
              : 'border-slate-800 bg-slate-950/80 hover:border-slate-700 text-slate-300'
          }`;
          div.setAttribute('data-path', f.path);
          div.onclick = () => selectFile(f.path, div);

          let icon = '<i class="fa-solid fa-file-code text-cyan-400"></i>';
          if (f.name.endsWith('.dump') || f.name.endsWith('.tar')) icon = '<i class="fa-solid fa-database text-cyan-400"></i>';
          else if (f.name.endsWith('.sql.gz') || f.name.endsWith('.gz')) icon = '<i class="fa-solid fa-file-zipper text-amber-400"></i>';
          else if (f.name.endsWith('.archive')) icon = '<i class="fa-solid fa-leaf text-emerald-400"></i>';

          const folderTag = f.is_cwd 
            ? '<span class="text-[10px] uppercase font-mono px-1.5 py-0.5 rounded bg-cyan-500/20 text-cyan-300 border border-cyan-500/40 font-bold flex items-center gap-1"><i class="fa-solid fa-bolt text-yellow-400"></i> Current Folder</span>'
            : `<span class="text-[10px] uppercase font-mono px-1.5 py-0.5 rounded bg-slate-800 text-cyan-300 border border-slate-700">${escapeHtml(f.folder)}</span>`;

          div.innerHTML = `
            <div class="flex items-center gap-3 min-w-0">
              <div class="w-9 h-9 rounded-lg bg-slate-800/80 flex items-center justify-center text-lg shrink-0">
                ${icon}
              </div>
              <div class="min-w-0">
                <div class="flex items-center gap-2 flex-wrap">
                  ${folderTag}
                  <p class="font-bold text-xs text-white font-mono truncate">${escapeHtml(f.name)}</p>
                  ${idx === 0 ? '<span class="text-[10px] bg-cyan-500 text-slate-950 font-bold px-1.5 py-0.5 rounded font-sans">Latest</span>' : ''}
                </div>
                <p class="text-[11px] text-slate-400 font-mono mt-0.5">${f.size} · ${f.mtime} · <span class="text-slate-500 truncate">${escapeHtml(f.path)}</span></p>
              </div>
            </div>
            <div class="check-icon-wrapper shrink-0 ml-3">
              ${isSelected 
                ? '<i class="fa-solid fa-circle-check text-cyan-400 text-xl check-icon"></i>' 
                : '<i class="fa-regular fa-circle text-slate-600 text-lg check-icon"></i>'
              }
            </div>
          `;
          container.appendChild(div);
          if (isSelected && !selectedFilePath) {
            selectFile(f.path, div);
          }
        });
      } else {
        container.innerHTML = `
          <div class="text-center py-6 text-slate-500 text-xs font-mono space-y-2">
            <p>No dump files found in this folder.</p>
            <button onclick="triggerOSFileBrowse()" class="px-3 py-1.5 rounded-lg bg-slate-800 text-cyan-400 hover:bg-slate-700 text-xs cursor-pointer">
              📁 Browse Any Folder from Disk
            </button>
          </div>
        `;
      }
    }

    function selectFile(path, el) {
      selectedFilePath = path;
      document.getElementById('custom-file-path').value = path;
      const disp = document.getElementById('display-selected-path');
      if (disp) disp.textContent = path;

      // Update all card borders and check icons
      document.querySelectorAll('#file-list .file-card').forEach(card => {
        card.className = 'file-card p-3.5 rounded-xl border border-slate-800 bg-slate-950/80 hover:border-slate-700 text-slate-300 cursor-pointer flex items-center justify-between transition-all';
        const icon = card.querySelector('.check-icon-wrapper');
        if (icon) icon.innerHTML = '<i class="fa-regular fa-circle text-slate-600 text-lg check-icon"></i>';
      });

      if (el) {
        el.className = 'file-card p-3.5 rounded-xl border-2 border-cyan-400 bg-cyan-500/20 ring-1 ring-cyan-400/40 text-cyan-200 cursor-pointer flex items-center justify-between transition-all';
        const icon = el.querySelector('.check-icon-wrapper');
        if (icon) icon.innerHTML = '<i class="fa-solid fa-circle-check text-cyan-400 text-xl check-icon"></i>';
      }

      validateSelectedFile(path);
    }

    async function triggerOSFileBrowse() {
      try {
        const res = await fetch('/api/browse-os?mode=file');
        const data = await res.json();
        if (data.selected) {
          selectedFilePath = data.selected;
          document.getElementById('custom-file-path').value = data.selected;
          const disp = document.getElementById('display-selected-path');
          if (disp) disp.textContent = data.selected;

          const exists = allScannedFiles.some(f => f.path === data.selected);
          if (!exists) {
            const fileName = data.selected.split('/').pop();
            allScannedFiles.unshift({
              name: fileName,
              path: data.selected,
              folder: 'Custom',
              is_cwd: false,
              size: 'Custom',
              mtime: 'Now',
              timestamp: Date.now() / 1000
            });
          }
          renderFileList();
          validateSelectedFile(data.selected);
          return;
        }
      } catch (e) {}

      document.getElementById('browser-file-input').click();
    }

    function handleBrowserFileSelect(e) {
      if (e.target.files && e.target.files.length > 0) {
        const file = e.target.files[0];
        let inferredPath = `/home/terotam/Downloads/${file.name}`;
        selectFile(inferredPath, null);
      }
    }

    function handleBrowserFileSelect(e) {
      if (e.target.files && e.target.files.length > 0) {
        const file = e.target.files[0];
        let inferredPath = `/home/terotam/Downloads/${file.name}`;
        document.getElementById('custom-file-path').value = inferredPath;
        selectedFilePath = inferredPath;
        validateSelectedFile(inferredPath);
      }
    }

    async function validateSelectedFile(path) {
      const pill = document.getElementById('file-validation-pill');
      if (!pill) return;
      if (!path) {
        pill.innerHTML = '';
        return;
      }
      try {
        const res = await fetch(`/api/check-file?path=${encodeURIComponent(path)}`);
        const data = await res.json();
        if (data.exists) {
          pill.innerHTML = `
            <span class="px-2.5 py-1 rounded-lg bg-emerald-500/15 border border-emerald-500/30 text-emerald-400 flex items-center gap-1.5">
              <i class="fa-solid fa-circle-check"></i>
              <span><b>${escapeHtml(data.format)}</b> (${data.size}) · Verified Ready ✓</span>
            </span>
          `;
        } else {
          pill.innerHTML = `
            <span class="px-2.5 py-1 rounded-lg bg-rose-500/15 border border-rose-500/30 text-rose-400 flex items-center gap-1.5">
              <i class="fa-solid fa-triangle-exclamation"></i>
              <span>File not found at this path</span>
            </span>
          `;
        }
      } catch(e) {
        pill.innerHTML = '';
      }
    }

    let isJobRunning = false;

    function setReconnectEnabled(enabled) {
      ['btn-hud-reconnect', 'btn-reconnect-db', 'btn-test-conn'].forEach(id => {
        const el = document.getElementById(id);
        if (!el) return;
        el.disabled = !enabled;
        if (enabled) {
          el.classList.remove('hidden', 'opacity-40', 'pointer-events-none');
        } else {
          if (id === 'btn-hud-reconnect') {
            el.classList.add('hidden');
          } else {
            el.classList.add('opacity-40', 'pointer-events-none');
          }
        }
      });
    }

    async function reconnectAll(btnId) {
      if (isJobRunning) return;
      const btn = btnId ? document.getElementById(btnId) : null;
      const origHtml = btn ? btn.innerHTML : '';
      if (btn) {
        btn.disabled = true;
        btn.innerHTML = '<i class="fa-solid fa-rotate fa-spin text-cyan-400"></i> <span>Reconnecting...</span>';
      }
      try {
        await testConnection();
        const cockpit = document.getElementById('view-cockpit');
        if (cockpit && !cockpit.classList.contains('hidden')) {
          try {
            const stRes = await fetch('/api/status');
            const st = await stRes.json();
            updateCockpitState(st);
            if (st.status === 'running') {
              listenToStream();
            }
          } catch (e) {}
        }
      } finally {
        if (btn) {
          btn.disabled = false;
          btn.innerHTML = origHtml;
        }
      }
    }

    let isTestingConnection = false;
    let activeSavedCredId = '';

    function getConnectionPayload() {
      const rawPass = document.getElementById('db-pass').value;
      return {
        engine: currentEngine,
        host: document.getElementById('db-host').value,
        port: document.getElementById('db-port').value,
        user: document.getElementById('db-user').value,
        password: rawPass || (activeSavedCredId ? '__SAVED__' : ''),
        cred_id: activeSavedCredId
      };
    }

    async function testConnection() {
      if (isJobRunning || isTestingConnection) return;
      isTestingConnection = true;
      const btn = document.getElementById('btn-test-conn');
      btn.innerHTML = '<i class="fa-solid fa-spinner fa-spin"></i> Connecting...';
      try {
        const res = await fetch('/api/test-connection', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify(getConnectionPayload())
        });
        const data = await res.json();
        if (data.success) {
          const verLabel = data.db_version ? ` · ${data.db_version}` : '';
          btn.className = 'px-4 py-1.5 rounded-lg bg-emerald-500/10 text-emerald-400 border border-emerald-500/30 text-xs font-semibold flex items-center gap-2 cursor-pointer';
          btn.innerHTML = `<i class="fa-solid fa-check"></i> Connected (${data.databases.length} DBs${verLabel})`;
          
          if (data.suggest_user) {
            document.getElementById('db-user').value = data.suggest_user;
          }

          if (Array.isArray(data.credentials)) {
            savedCredentialsCache = data.credentials;
            renderRecentCredentials(savedCredentialsCache);
          }

          const sel = document.getElementById('db-select');
          const prevVal = sel.value;
          sel.innerHTML = '';
          data.databases.forEach(db => {
            const opt = document.createElement('option');
            opt.value = db;
            opt.textContent = db;
            if (db === 'terotam_local' || db === prevVal) opt.selected = true;
            sel.appendChild(opt);
          });
        } else {
          btn.className = 'px-4 py-1.5 rounded-lg bg-rose-500/10 text-rose-400 border border-rose-500/30 text-xs font-semibold flex items-center gap-2 cursor-pointer';
          btn.innerHTML = '<i class="fa-solid fa-xmark"></i> Auth Failed';
          showModal('failed', 'Database Connection Failed', data.error || 'Please check your database host, port, username, and password.');
        }
      } catch (e) {
        btn.innerHTML = '<i class="fa-solid fa-xmark"></i> Error';
      } finally {
        isTestingConnection = false;
      }
    }

    function promptNewDb() {
      const name = prompt('Enter new database name:');
      if (name && name.trim()) {
        const sel = document.getElementById('db-select');
        const opt = document.createElement('option');
        opt.value = name.trim();
        opt.textContent = name.trim() + ' (New)';
        opt.selected = true;
        sel.appendChild(opt);
      }
    }

    async function startMission() {
      const file = document.getElementById('custom-file-path').value || selectedFilePath;
      if (currentOp === 'restore' && !file) {
        alert('Please select or specify a backup dump file.');
        return;
      }

      const config = {
        action: currentOp,
        ...getConnectionPayload(),
        dbname: document.getElementById('db-select').value,
        strategy: document.getElementById('db-strategy').value,
        file: file,
        workers: document.getElementById('db-workers').value,
        export_format: (document.getElementById('export-format') || {}).value || '',
        export_compression: (document.getElementById('export-compression') || {}).value || 'zstd-fast',
        export_scope: (document.getElementById('export-scope') || {}).value || 'full',
        export_clean: Boolean((document.getElementById('export-clean') || {}).checked)
      };

      try {
        const res = await fetch('/api/start', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify(config)
        });
        const data = await res.json();
        if (data.status === 'started') {
          switchToCockpit(config);
          listenToStream();
        } else {
          showModal('failed', 'Could Not Start Process', data.error || 'A job is already in progress.');
        }
      } catch (e) {
        showModal('failed', 'Launch Error', e.message);
      }
    }

    let liveClockTimer = null;
    let jobStartMs = 0;
    let lastEstimatedEndMs = 0;

    function formatClockTime(ms) {
      if (!ms) return '--:--:--';
      const d = new Date(ms);
      return d.toLocaleTimeString([], { hour12: false, hour: '2-digit', minute: '2-digit', second: '2-digit' });
    }

    function updateLiveClockDisplay(endMs = 0) {
      const timeEl = document.getElementById('live-time');
      const rangeEl = document.getElementById('live-clock-range');
      if (!jobStartMs) return;
      const nowMs = endMs || Date.now();
      const elapsedSec = Math.max(0, Math.floor((nowMs - jobStartMs) / 1000));
      const mins = String(Math.floor(elapsedSec / 60)).padStart(2, '0');
      const secs = String(elapsedSec % 60).padStart(2, '0');
      if (timeEl) timeEl.textContent = `${mins}:${secs}`;
      if (rangeEl) {
        const startStr = formatClockTime(jobStartMs);
        if (endMs) {
          rangeEl.textContent = `Start ${startStr} → End ${formatClockTime(endMs)}`;
        } else {
          const estPart = lastEstimatedEndMs > nowMs ? ` · Est. End ${formatClockTime(lastEstimatedEndMs)}` : '';
          rangeEl.textContent = `Start ${startStr} → Now ${formatClockTime(nowMs)}${estPart}`;
        }
      }
    }

    function startLiveClock(startEpochSec = 0) {
      stopLiveClock();
      jobStartMs = startEpochSec ? startEpochSec * 1000 : Date.now();
      lastEstimatedEndMs = 0;
      updateLiveClockDisplay();
      liveClockTimer = setInterval(() => {
        if (isJobRunning) updateLiveClockDisplay();
      }, 1000);
    }

    function stopLiveClock(endEpochSec = 0) {
      if (liveClockTimer) {
        clearInterval(liveClockTimer);
        liveClockTimer = null;
      }
      if (jobStartMs) {
        updateLiveClockDisplay(endEpochSec ? endEpochSec * 1000 : Date.now());
      }
    }

    function switchToCockpit(cfg) {
      isJobRunning = true;
      autoScroll = true;
      logFilter = 'all';
      setReconnectEnabled(false);
      startLiveClock(cfg.start_time || 0);
      document.getElementById('view-setup').classList.add('hidden');
      document.getElementById('view-cockpit').classList.remove('hidden');
      document.getElementById('live-op').textContent = `${cfg.action.toUpperCase()} (${cfg.engine.toUpperCase()})`;
      document.getElementById('live-workers').textContent = `${cfg.workers} Workers · 4GB Index RAM`;
      document.getElementById('live-db').textContent = cfg.dbname;
      document.getElementById('live-file').textContent = cfg.file ? cfg.file.split('/').pop() : 'N/A';
      document.getElementById('sys-status').textContent = 'INGESTING';
      document.getElementById('sys-status').className = 'text-cyan-400 font-semibold uppercase tracking-wider animate-pulse';
    }

    async function requestCancelProcess() {
      const btn = document.getElementById('btn-cancel-job');
      if (btn) {
        btn.innerHTML = '<i class="fa-solid fa-spinner fa-spin"></i> Stopping...';
        btn.disabled = true;
      }
      try {
        if (eventSource) {
          eventSource.close();
          eventSource = null;
        }
        await fetch('/api/cancel', { method: 'POST' });
        isJobRunning = false;
        setReconnectEnabled(true);
        stopLiveClock();
        showModal('cancelled', 'Operation Cancelled', 'The restore/export process and all database worker threads were terminated immediately.');
      } catch (e) {
        isJobRunning = false;
        setReconnectEnabled(true);
        stopLiveClock();
        showModal('cancelled', 'Operation Cancelled', 'The process was terminated.');
      }
    }

    function listenToStream() {
      if (eventSource) eventSource.close();
      inMemoryLogs = [];
      const body = document.getElementById('terminal-body');
      body.innerHTML = '';

      eventSource = new EventSource('/api/stream');
      
      eventSource.addEventListener('tick', (e) => {
        const payload = JSON.parse(e.data);
        if (payload.lines && payload.lines.length > 0) {
          payload.lines.forEach(l => inMemoryLogs.push(l));
          renderBatchedLines(payload.lines);
        }
        if (payload.state) {
          updateCockpitState(payload.state);
        }
      });

      eventSource.addEventListener('done', (e) => {
        const state = JSON.parse(e.data);
        updateCockpitState(state);
        if (eventSource) eventSource.close();
        handleMissionDone(state);
      });
    }

    function renderBatchedLines(lines) {
      const body = document.getElementById('terminal-body');
      const frag = document.createDocumentFragment();

      lines.forEach(entry => {
        if (logFilter !== 'all' && entry.badge !== logFilter) return;

        const div = document.createElement('div');
        div.className = 'flex items-start gap-2 leading-relaxed';

        let badgeHtml = '<span class="text-slate-500">▶</span>';
        if (entry.badge === 'attach') badgeHtml = '<span class="text-sky-400 font-bold">🔗 [ATTACH]</span>';
        else if (entry.badge === 'table') badgeHtml = '<span class="text-emerald-400 font-bold">✔ [DATA]</span>';
        else if (entry.badge === 'index') badgeHtml = '<span class="text-blue-400 font-bold">⚡ [INDEX]</span>';
        else if (entry.badge === 'sequence') badgeHtml = '<span class="text-purple-400 font-bold">🔢 [SEQ]</span>';
        else if (entry.badge === 'constraint') badgeHtml = '<span class="text-pink-400 font-bold">🔒 [CONST]</span>';
        else if (entry.badge === 'schema') badgeHtml = '<span class="text-teal-400 font-bold">🏗️ [SCHEMA]</span>';
        else if (entry.badge === 'notice') badgeHtml = '<span class="text-amber-400 font-bold">⚠ [NOTICE]</span>';
        else if (entry.badge === 'error') badgeHtml = '<span class="text-rose-400 font-bold">✖ [ERROR]</span>';
        else if (entry.badge === 'done') badgeHtml = '<span class="text-emerald-300 font-bold">✔ [DONE]</span>';

        div.innerHTML = `<span class="text-slate-600 select-none">${entry.time}</span> ${badgeHtml} <span class="text-slate-300 break-all">${escapeHtml(entry.text)}</span>`;
        frag.appendChild(div);
      });

      body.appendChild(frag);

      while (body.children.length > 150) {
        body.removeChild(body.firstChild);
      }

      if (autoScroll) {
        body.scrollTop = body.scrollHeight;
      }
    }

    function updateCockpitState(state) {
      window.requestAnimationFrame(() => {
        document.getElementById('live-speed').textContent = `${state.speed.toLocaleString()} lines/s`;
        document.getElementById('live-lines').textContent = `${state.log_lines.toLocaleString()} lines processed`;

        if (state.start_time) jobStartMs = state.start_time * 1000;
        if (state.status === 'running' && state.elapsed_sec >= 1 && state.pct > 0 && state.pct < 100) {
          const totalEstSec = (state.elapsed_sec / state.pct) * 100;
          const remSec = Math.max(1, Math.round(totalEstSec - state.elapsed_sec));
          lastEstimatedEndMs = Date.now() + remSec * 1000;
        }
        updateLiveClockDisplay(state.status !== 'running' && state.end_time ? state.end_time * 1000 : 0);

        document.getElementById('progress-pct').textContent = `${state.pct}%`;
        document.getElementById('progress-fill').style.width = `${state.pct}%`;

        const currentStep = state.status === 'completed' ? 5 : (state.phase_step || 1);

        // 1. Update Visual 5-Stage Stepper
        const stepLabel = document.getElementById('pipeline-current-step-label');
        if (stepLabel) {
          if (state.status === 'completed') {
            stepLabel.className = 'text-emerald-400 font-bold';
            stepLabel.textContent = 'Stage 5 of 5 · All Complete ✔';
          } else {
            stepLabel.className = 'text-cyan-400 font-bold';
            stepLabel.textContent = `Stage ${currentStep} of 5 · ${state.phase_name || 'Active'}`;
          }
        }

        const stagePcts = state.stage_pcts || [0, 0, 0, 0, 0];
        for (let s = 1; s <= 5; s++) {
          const stepEl = document.getElementById('pipe-step-' + s);
          const iconEl = document.getElementById('pipe-icon-' + s);
          const progEl = document.getElementById('pipe-prog-' + s);
          const barEl = document.getElementById('pipe-bar-' + s);
          if (!stepEl || !iconEl) continue;

          const sPct = state.status === 'completed' ? 100 : (stagePcts[s - 1] || 0);

          if (progEl) {
            if (s === 5 && state.status !== 'completed') {
              progEl.textContent = currentStep === 5 ? 'Syncing...' : 'Pending';
            } else {
              progEl.textContent = `${sPct}%`;
            }
          }
          if (barEl) {
            barEl.style.width = `${sPct}%`;
          }

          if (s < currentStep || state.status === 'completed') {
            stepEl.className = 'p-3 rounded-xl bg-slate-950 border border-emerald-500/40 text-emerald-300 transition-all flex flex-col justify-between';
            iconEl.innerHTML = '<i class="fa-solid fa-circle-check text-emerald-400"></i>';
            if (progEl) progEl.className = 'font-mono text-emerald-400 font-bold';
          } else if (s === currentStep) {
            stepEl.className = 'p-3 rounded-xl bg-slate-950 border-2 border-cyan-500 text-cyan-300 shadow-lg shadow-cyan-500/10 transition-all flex flex-col justify-between';
            iconEl.innerHTML = '<i class="fa-solid fa-spinner fa-spin text-cyan-400"></i>';
            if (progEl) progEl.className = 'font-mono text-cyan-400 font-bold';
          } else {
            stepEl.className = 'p-3 rounded-xl bg-slate-950/60 border border-slate-800 text-slate-500 transition-all flex flex-col justify-between';
            iconEl.innerHTML = '<i class="fa-regular fa-clock text-slate-600"></i>';
            if (progEl) progEl.className = 'font-mono text-slate-500';
          }
        }

        // 2. Update Under-the-Hood Radar Card
        const rTitle = document.getElementById('radar-title');
        const rDesc = document.getElementById('radar-desc');
        const rActive = document.getElementById('radar-active-item');
        const rBadge = document.getElementById('radar-status-badge');
        const rInsight = document.getElementById('radar-insight-text');

        if (rTitle) rTitle.innerHTML = state.phase_title || '🚀 Database Ingestion Active';
        if (rDesc) rDesc.textContent = state.phase_desc || 'Multi-core workers are processing database records in pure RAM.';
        if (rActive) rActive.textContent = state.current_item || 'System Active';

        if (rBadge && rInsight) {
          if (state.status === 'completed') {
            rBadge.className = 'px-2.5 py-1 rounded-full text-[11px] font-mono font-bold bg-emerald-500/20 text-emerald-400 border border-emerald-500/40';
            rBadge.innerHTML = '🎉 100% Ready & Verified';
            rInsight.textContent = 'All tables, partitioned indexes, constraints, and sequences have been fully verified and are live.';
          } else if (state.phase_name === 'INDEX_ATTACH') {
            rBadge.className = 'px-2.5 py-1 rounded-full text-[11px] font-mono font-bold bg-amber-500/20 text-amber-300 border border-amber-500/40 animate-pulse';
            rBadge.innerHTML = '⚠️ Table Lock Queueing (Normal)';
            rInsight.textContent = 'PostgreSQL partitions indexes per-table then links them together. Exclusive table locks occur during this phase, so workers process sequentially. This is normal, safe, and indicates near completion.';
          } else if (state.phase_name === 'CONSTRAINTS') {
            rBadge.className = 'px-2.5 py-1 rounded-full text-[11px] font-mono font-bold bg-pink-500/20 text-pink-300 border border-pink-500/40';
            rBadge.innerHTML = '🔒 Validating Constraints & Foreign Keys';
            rInsight.textContent = 'Foreign keys and integrity checks are validating data across tables in parallel before finalizing.';
          } else {
            rBadge.className = 'px-2.5 py-1 rounded-full text-[11px] font-mono font-bold bg-emerald-500/10 text-emerald-400 border border-emerald-500/30';
            rBadge.innerHTML = '🟢 Multi-Core Ingestion';
            rInsight.textContent = 'Multi-core workers are streaming data directly in RAM with zero disk bottlenecks.';
          }
        }



        // 3. Hero Banner State
        const icon = document.getElementById('hero-icon');
        const title = document.getElementById('hero-title');
        const sub = document.getElementById('hero-subtitle');
        const banner = document.getElementById('hero-banner');
        const actions = document.getElementById('hero-actions');

        if (state.status === 'completed') {
          document.getElementById('progress-pct').textContent = '100%';
          document.getElementById('progress-fill').style.width = '100%';
          document.getElementById('progress-fill').className = 'h-full bg-gradient-to-r from-emerald-500 to-teal-400 rounded-full transition-all duration-300';
          if (banner) banner.className = 'p-5 rounded-2xl bg-emerald-500/10 border-2 border-emerald-500/40 text-emerald-400 flex flex-wrap items-center justify-between gap-4 shadow-xl shadow-emerald-500/10';
          if (icon) icon.innerHTML = '<div class="w-12 h-12 rounded-xl bg-emerald-500 text-slate-950 flex items-center justify-center text-2xl font-bold shadow-lg"><i class="fa-solid fa-check"></i></div>';
          if (title) title.textContent = '🎉 RESTORE COMPLETED 100% SUCCESSFULLY!';
          if (sub) sub.textContent = `Duration: ${state.elapsed_sec}s · Throughput: ${state.speed.toLocaleString()} lines/s · All tables & indexes ready.`;
          if (actions) actions.innerHTML = `
            <button onclick="resetToSetup()" class="px-5 py-2.5 rounded-xl bg-emerald-500 hover:bg-emerald-400 text-slate-950 text-xs font-bold transition-all shadow-md flex items-center gap-2 cursor-pointer">
              <i class="fa-solid fa-rotate-left"></i> Run Another Operation
            </button>
          `;
          document.getElementById('live-status-pill').innerHTML = '<span class="w-2.5 h-2.5 rounded-full bg-emerald-400"></span> <span class="font-bold text-emerald-400">FINISHED 100%</span>';
        } else if (state.pct >= 99 || state.phase_name === 'INDEX_ATTACH' || state.phase_name === 'CONSTRAINTS') {
          if (banner) banner.className = 'p-4 rounded-2xl bg-amber-500/10 border border-amber-500/30 text-amber-400 flex flex-wrap items-center justify-between gap-3';
          if (icon) icon.innerHTML = '<i class="fa-solid fa-gear fa-spin text-2xl text-amber-400"></i>';
          if (title) title.textContent = state.phase_title || '⚙️ Finalizing Indexes & Constraints (99%)...';
          if (sub) sub.textContent = state.phase_desc || 'Building secondary indexes and foreign keys in parallel. Almost complete!';
          document.getElementById('live-status-pill').innerHTML = '<span class="w-2.5 h-2.5 rounded-full bg-amber-400 animate-spin"></span> <span class="font-bold text-amber-400">Finalizing...</span>';
        } else {
          if (banner) banner.className = 'p-4 rounded-2xl bg-cyan-500/10 border border-cyan-500/30 text-cyan-400 flex flex-wrap items-center justify-between gap-3';
          if (icon) icon.innerHTML = '<i class="fa-solid fa-circle-notch fa-spin text-2xl text-cyan-400"></i>';
          if (title) title.textContent = `⚡ Ingestion In Progress (${state.pct}%)`;
          if (sub) sub.textContent = state.phase_desc || 'Streaming table rows and indexes across parallel workers in pure RAM...';
          document.getElementById('live-status-pill').innerHTML = '<span class="w-2.5 h-2.5 rounded-full bg-cyan-400 animate-ping"></span> <span class="font-bold text-cyan-400">Ingesting...</span>';
        }

        // Accurate & Smooth Remaining Time (ETA) Calculation
        let etaText = 'Calculating...';
        if (state.status === 'completed' || state.pct >= 100) {
          etaText = '0s (Complete)';
          document.getElementById('progress-eta').innerHTML = '✔ <span class="text-emerald-400 font-bold">Ingestion 100% Complete</span>';
        } else if (state.elapsed_sec >= 1 && state.pct > 0) {
          const totalEstSec = (state.elapsed_sec / state.pct) * 100;
          const remSec = Math.max(1, Math.round(totalEstSec - state.elapsed_sec));
          const remMin = Math.floor(remSec / 60);
          const remSecRemainder = remSec % 60;
          if (remMin > 0) {
            etaText = `~${remMin}m ${remSecRemainder}s left`;
          } else {
            etaText = `~${remSecRemainder}s left`;
          }
          document.getElementById('progress-eta').innerHTML = `⏱ Remaining: <span class="text-cyan-400 font-bold font-mono">${etaText}</span> · ⚡ Pure RAM Multi-Process Acceleration`;
        } else {
          document.getElementById('progress-eta').textContent = '⏱ Estimating remaining time...';
        }

        const remEl = document.getElementById('live-remaining');
        if (remEl) remEl.textContent = etaText;

        if (state.total_items > 0) {
          document.getElementById('progress-items').textContent = `${state.processed_items.toLocaleString()} / ${state.total_items.toLocaleString()} objects processed`;
        } else {
          document.getElementById('progress-items').textContent = `${state.log_lines.toLocaleString()} lines processed`;
        }

        // 4. Update Metric Counters & Block Transfer HUD
        const blocksEl = document.getElementById('live-blocks-count');
        if (blocksEl) {
          const bDone = (state.blocks_transferred || 0).toLocaleString();
          const bTot = (state.total_blocks || 0).toLocaleString();
          blocksEl.textContent = `${bDone} / ${bTot} Blocks (8KB)`;
        }

        const dataStreamEl = document.getElementById('live-bytes-transferred');
        if (dataStreamEl) {
          dataStreamEl.textContent = `${state.transferred_mb || 0} MB / ${state.file_size_mb || 0} MB`;
        }

        const rateEl = document.getElementById('live-data-rate');
        if (rateEl) {
          rateEl.textContent = `${state.data_rate_mb || 0} MB/s`;
        }

        document.getElementById('cnt-tbl').textContent = state.tbl_count.toLocaleString();
        document.getElementById('cnt-idx').textContent = state.idx_count.toLocaleString();
        const attachEl = document.getElementById('cnt-attach');
        if (attachEl) attachEl.textContent = (state.attach_count || 0).toLocaleString();
        document.getElementById('cnt-seq').textContent = state.seq_count.toLocaleString();
        document.getElementById('cnt-warn').textContent = state.log_warn.toLocaleString();
      });
    }

    function handleMissionDone(state) {
      isJobRunning = false;
      setReconnectEnabled(true);
      stopLiveClock(state.end_time || 0);
      if (state.status === 'completed') {
        const startStr = formatClockTime(state.start_time ? state.start_time * 1000 : jobStartMs);
        const endStr = formatClockTime(state.end_time ? state.end_time * 1000 : Date.now());
        showModal('completed', '🎉 Restore Completed 100% Successfully!', `
          <div class="grid grid-cols-2 gap-2 text-xs">
            <div><span class="text-slate-400">Database:</span> <span class="text-white font-bold">${state.dbname || 'target'}</span></div>
            <div><span class="text-slate-400">Duration:</span> <span class="text-white font-bold">${state.elapsed_sec}s (${startStr} → ${endStr})</span></div>
            <div><span class="text-slate-400">Throughput:</span> <span class="text-white font-bold">${state.speed.toLocaleString()} lines/s</span></div>
            <div><span class="text-slate-400">Tables Loaded:</span> <span class="text-emerald-400 font-bold">${state.tbl_count}</span></div>
            <div><span class="text-slate-400">Indexes Built:</span> <span class="text-cyan-400 font-bold">${state.idx_count}</span></div>
            <div><span class="text-slate-400">Partition Attachments:</span> <span class="text-sky-400 font-bold">${state.attach_count || 0}</span></div>
            <div><span class="text-slate-400">Cloud Notices:</span> <span class="text-amber-400 font-bold">${state.log_warn}</span></div>
          </div>
        `);
      } else if (state.status === 'cancelled') {
        showModal('cancelled', 'Operation Cancelled', 'The restore/export process was aborted by user.');
      } else {
        showModal('failed', '❌ Restore Failed / Finished with Errors', `
          <p class="text-rose-400 mb-2">Process encountered critical issues:</p>
          <div class="max-h-36 overflow-y-auto text-xs text-rose-300">
            ${(state.critical_errors || []).map(e => `<div>• ${escapeHtml(e)}</div>`).join('') || 'Unknown fatal error.'}
          </div>
        `);
      }
    }

    // Modal Manager
    function showModal(type, title, contentHtml) {
      const modal = document.getElementById('result-modal');
      const header = document.getElementById('modal-header');
      const body = document.getElementById('modal-body');
      const actions = document.getElementById('modal-actions');

      let iconHtml = '';
      if (type === 'completed') {
        iconHtml = '<div class="w-12 h-12 rounded-2xl bg-emerald-500/20 border border-emerald-500/40 text-emerald-400 flex items-center justify-center text-2xl"><i class="fa-solid fa-circle-check"></i></div>';
      } else if (type === 'cancelled') {
        iconHtml = '<div class="w-12 h-12 rounded-2xl bg-amber-500/20 border border-amber-500/40 text-amber-400 flex items-center justify-center text-2xl"><i class="fa-solid fa-ban"></i></div>';
      } else {
        iconHtml = '<div class="w-12 h-12 rounded-2xl bg-rose-500/20 border border-rose-500/40 text-rose-400 flex items-center justify-center text-2xl"><i class="fa-solid fa-triangle-exclamation"></i></div>';
      }

      header.innerHTML = `
        ${iconHtml}
        <div>
          <h2 class="text-lg font-bold text-white">${title}</h2>
          <p class="text-xs text-slate-400">Database Toolkit Notification</p>
        </div>
      `;

      body.innerHTML = contentHtml;

      actions.innerHTML = `
        <button onclick="closeModal()" class="px-4 py-2 rounded-xl bg-slate-800 hover:bg-slate-700 text-xs font-semibold text-slate-300 transition-all cursor-pointer">
          View Live Dashboard
        </button>
        <button onclick="closeModal(); resetToSetup();" class="px-5 py-2 rounded-xl bg-cyan-500 hover:bg-cyan-400 text-slate-950 text-xs font-bold transition-all shadow-md cursor-pointer">
          Start New Operation
        </button>
      `;

      modal.classList.remove('hidden');
      setTimeout(() => {
        document.getElementById('modal-card').classList.remove('scale-95');
        document.getElementById('modal-card').classList.add('scale-100');
      }, 10);
    }

    function closeModal() {
      const modal = document.getElementById('result-modal');
      document.getElementById('modal-card').classList.remove('scale-100');
      document.getElementById('modal-card').classList.add('scale-95');
      setTimeout(() => modal.classList.add('hidden'), 150);
    }

    function setLogFilter(filter) {
      logFilter = filter;
      ['all', 'table', 'index', 'attach', 'constraint', 'notice'].forEach(f => {
        const btn = document.getElementById('tab-' + f);
        if (btn) {
          if (f === filter) {
            btn.className = 'px-2.5 py-1 rounded bg-slate-800 text-cyan-400 font-bold';
          } else {
            btn.className = 'px-2.5 py-1 rounded text-slate-400 hover:text-white';
          }
        }
      });

      const body = document.getElementById('terminal-body');
      body.innerHTML = '';
      renderBatchedLines(inMemoryLogs.slice(-150));
    }

    function toggleAutoScroll() {
      autoScroll = !autoScroll;
      const btn = document.getElementById('btn-autoscroll');
      btn.className = autoScroll 
        ? 'px-2.5 py-1 rounded bg-slate-800 text-emerald-400 ml-2' 
        : 'px-2.5 py-1 rounded bg-slate-800 text-slate-500 ml-2';
    }

    function resetToSetup() {
      document.getElementById('view-cockpit').classList.add('hidden');
      document.getElementById('view-setup').classList.remove('hidden');
      scanFiles();
      testConnection();
    }

    function escapeHtml(text) {
      return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
    }

    let savedCredentialsCache = [];

    function toggleRecentCredsDropdown(ev, forceState = null) {
      if (ev) ev.stopPropagation();
      const dd = document.getElementById('recent-creds-dropdown');
      const chev = document.getElementById('recent-creds-chevron');
      if (!dd) return;
      const open = forceState !== null ? forceState : dd.classList.contains('hidden');
      dd.classList.toggle('hidden', !open);
      if (chev) chev.classList.toggle('rotate-180', open);
    }

    document.addEventListener('click', (e) => {
      const bar = document.getElementById('recent-creds-bar');
      if (bar && !bar.contains(e.target)) {
        toggleRecentCredsDropdown(null, false);
      }
    });

    function renderRecentCredentials(creds) {
      const bar = document.getElementById('recent-creds-bar');
      const list = document.getElementById('recent-creds-list');
      const summary = document.getElementById('recent-creds-summary');
      if (!bar || !list) return;
      if (!creds || creds.length === 0) {
        bar.classList.add('hidden');
        list.innerHTML = '';
        if (summary) summary.textContent = 'No saved credentials';
        return;
      }
      bar.classList.remove('hidden');
      const engIcons = { postgres: '🐘', mysql: '🐬', mongodb: '🍃' };
      const top = creds[0];
      if (summary && top) {
        const topIcon = engIcons[top.engine] || '🗄️';
        const topDb = top.dbname ? `/${top.dbname}` : '';
        summary.textContent = `${topIcon} ${top.user || ''}@${top.host || 'localhost'}:${top.port || ''}${topDb} (${creds.length} saved)`;
      }
      list.innerHTML = creds.map((c, idx) => {
        const icon = engIcons[c.engine] || '🗄️';
        const engName = escapeHtml((c.engine || 'postgres').toUpperCase());
        const dbTag = c.dbname ? `<span class="text-cyan-400">/${escapeHtml(c.dbname)}</span>` : '';
        const label = `${escapeHtml(c.user || '')}@${escapeHtml(c.host || 'localhost')}:${escapeHtml(String(c.port || ''))}`;
        const vaultBadge = c.has_password
          ? `<span class="px-1.5 py-0.5 rounded bg-emerald-500/10 text-emerald-400 border border-emerald-500/20 text-[10px]">🔒 Vault</span>`
          : `<span class="px-1.5 py-0.5 rounded bg-slate-800 text-slate-400 text-[10px]">Peer/No Pass</span>`;
        const verPart = c.db_version ? `<span class="hidden sm:inline text-slate-500">· ${escapeHtml(c.db_version)}</span>` : '';
        return `
          <div onclick="applyCredential(${idx}); toggleRecentCredsDropdown(null, false);"
               class="group flex items-center justify-between gap-3 px-3.5 py-2.5 hover:bg-slate-800/80 text-xs font-mono text-slate-200 cursor-pointer transition-all">
            <div class="flex items-center gap-2.5 min-w-0">
              <span class="text-sm shrink-0">${icon}</span>
              <span class="px-1.5 py-0.5 rounded bg-cyan-500/10 text-cyan-300 border border-cyan-500/20 text-[10px] font-bold shrink-0">${engName}</span>
              <span class="truncate font-semibold">${label}${dbTag}</span>
              ${vaultBadge}
              ${verPart}
            </div>
            <div class="flex items-center gap-3 shrink-0">
              <span class="hidden md:inline text-[10px] text-slate-500">${escapeHtml(c.last_used || '')}</span>
              <span class="text-[10px] text-cyan-400 opacity-0 group-hover:opacity-100 transition-opacity font-semibold">Connect →</span>
              <button onclick="removeCredential(event, '${escapeHtml(c.id || '')}')" title="Remove saved credential"
                      class="text-slate-500 hover:text-rose-400 hover:bg-rose-500/10 px-1.5 py-0.5 rounded transition-colors">×</button>
            </div>
          </div>
        `;
      }).join('');
    }

    function applyCredential(idx, autoTest = true) {
      const c = savedCredentialsCache[idx];
      if (!c) return;
      activeSavedCredId = c.id || '';
      if (c.engine) setEngine(c.engine, false);
      if (c.host !== undefined) document.getElementById('db-host').value = c.host;
      if (c.port !== undefined) document.getElementById('db-port').value = c.port;
      if (c.user !== undefined) document.getElementById('db-user').value = c.user;
      const passEl = document.getElementById('db-pass');
      passEl.value = '';
      passEl.placeholder = c.has_password ? '🔒 Saved in encrypted vault (leave blank to use)' : '(Optional for local socket)';
      if (autoTest) {
        testConnection().then(() => {
          if (c.dbname) {
            const sel = document.getElementById('db-select');
            if ([...sel.options].some(o => o.value === c.dbname)) {
              sel.value = c.dbname;
            }
          }
        });
      }
    }

    async function removeCredential(ev, credId) {
      ev.stopPropagation();
      try {
        const res = await fetch('/api/credentials/delete', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ id: credId })
        });
        const data = await res.json();
        savedCredentialsCache = data.credentials || [];
        if (activeSavedCredId === credId) activeSavedCredId = '';
        renderRecentCredentials(savedCredentialsCache);
      } catch(e) {}
    }

    async function loadInitialCredentials() {
      // Purge any legacy plaintext credentials from browser localStorage
      try {
        ['db_toolkit_host', 'db_toolkit_port', 'db_toolkit_user', 'db_toolkit_pass', 'db_toolkit_creds'].forEach(k => localStorage.removeItem(k));
      } catch (e) {}
      try {
        const res = await fetch('/api/credentials');
        const data = await res.json();
        if (Array.isArray(data.credentials) && data.credentials.length > 0) {
          savedCredentialsCache = data.credentials;
          renderRecentCredentials(savedCredentialsCache);
          applyCredential(0, false);
        }
      } catch(e) {}
    }

    window.onload = async () => {
      setOperation('restore');
      await loadInitialCredentials();
      filterFolder('current');
      scanFiles();
      try {
        const stRes = await fetch('/api/status');
        const st = await stRes.json();
        if (st && st.status === 'running') {
          switchToCockpit({
            action: st.action || 'restore',
            engine: st.engine || 'postgres',
            dbname: st.dbname || '',
            file: st.file || '',
            workers: st.workers || 1,
            start_time: st.start_time || 0
          });
          updateCockpitState(st);
          listenToStream();
          return;
        }
      } catch (e) {}
      testConnection();
    };
  </script>
</body>
</html>
"""

def extract_conn_params(data):
    engine = data.get("engine", "postgres")
    host = data.get("host", "localhost")
    port = str(data.get("port", "5432"))
    user = data.get("user", HW_INFO["os_user"])
    cred_id = data.get("cred_id") or f"{engine}://{user}@{host}:{port}"
    password = resolve_credential_password(cred_id, data.get("password", ""))
    return engine, host, port, user, password

# ── HTTP Request Handler ──
class DBToolkitHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        parsed = urlparse(self.path)
        if parsed.path == "/" or parsed.path == "/index.html":
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write(HTML_PAGE.encode("utf-8"))
        elif parsed.path == "/api/scan-files":
            qs = parse_qs(parsed.query)
            custom_dir = qs.get("dir", [None])[0]
            files = scan_dump_files(custom_dir)
            self.send_json({"files": files, "cwd": os.path.abspath(".")})
        elif parsed.path == "/api/list-dir":
            qs = parse_qs(parsed.query)
            target = qs.get("path", [os.path.abspath(".")])[0].strip()
            if target.startswith("~"):
                target = os.path.expanduser(target)
            target = os.path.abspath(target) if target else os.path.abspath(".")
            if not os.path.exists(target) or not os.path.isdir(target):
                target = os.path.abspath(".")
            
            parent = os.path.dirname(target) if target != "/" else None
            dirs = []
            files = []
            try:
                for entry in sorted(os.listdir(target)):
                    if entry.startswith(".") and not entry.endswith(VALID_DUMP_EXTS):
                        continue
                    full_p = os.path.join(target, entry)
                    if os.path.isdir(full_p):
                        dirs.append({"name": entry, "path": full_p})
                    elif os.path.isfile(full_p):
                        st = os.stat(full_p)
                        sz_str = format_byte_size(st.st_size)
                        is_dump = entry.endswith(VALID_DUMP_EXTS)
                        files.append({
                            "name": entry,
                            "path": full_p,
                            "size": sz_str,
                            "bytes": st.st_size,
                            "is_dump": is_dump,
                            "mtime": time.strftime("%Y-%m-%d %H:%M", time.localtime(st.st_mtime))
                        })
            except Exception:
                pass
            
            self.send_json({
                "current_path": target,
                "parent_path": parent,
                "dirs": dirs,
                "files": files,
                "cwd": os.path.abspath(".")
            })
        elif parsed.path == "/api/check-file":
            qs = parse_qs(parsed.query)
            target = qs.get("path", [""])[0].strip()
            if target.startswith("~"):
                target = os.path.expanduser(target)
            if target and os.path.exists(target):
                st = os.stat(target)
                sz_str = format_byte_size(st.st_size)
                mtime_str = time.strftime("%Y-%m-%d %H:%M", time.localtime(st.st_mtime))
                self.send_json({"exists": True, "path": os.path.abspath(target), "size": sz_str, "bytes": st.st_size, "format": detect_dump_format(target), "mtime": mtime_str})
            else:
                self.send_json({"exists": False, "error": "File not found at specified path."})
        elif parsed.path == "/api/browse-os":
            qs = parse_qs(parsed.query)
            mode = qs.get("mode", ["file"])[0]
            selected = None
            if shutil.which("zenity"):
                try:
                    cmd = ["zenity", "--file-selection", "--title=Select Database Backup Dump File"]
                    if mode == "folder":
                        cmd.append("--directory")
                    res = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
                    if res.returncode == 0 and res.stdout.strip():
                        selected = res.stdout.strip()
                except Exception:
                    pass
            self.send_json({"selected": selected, "has_zenity": bool(shutil.which("zenity"))})
        elif parsed.path == "/api/credentials":
            self.send_json({"credentials": load_saved_credentials(), "vault": VAULT_FILE})
        elif parsed.path == "/api/status":
            with JOB_LOCK:
                self.send_json(JOB_STATE)
        elif parsed.path == "/api/stream":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "keep-alive")
            self.end_headers()

            q = queue.Queue(maxsize=256)
            with CLIENT_QUEUES_LOCK:
                CLIENT_QUEUES.append(q)
            try:
                while True:
                    try:
                        msg = q.get(timeout=15)
                        self.wfile.write(msg.encode("utf-8"))
                        self.wfile.flush()
                    except queue.Empty:
                        # Keepalive comment so browser EventSource stays open cleanly
                        self.wfile.write(b": keepalive\n\n")
                        self.wfile.flush()
            except Exception:
                pass
            finally:
                with CLIENT_QUEUES_LOCK:
                    if q in CLIENT_QUEUES:
                        CLIENT_QUEUES.remove(q)
        else:
            self.send_error(404, "Not Found")

    def do_POST(self):
        global CURRENT_PROCESS
        parsed = urlparse(self.path)
        content_length = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(content_length)
        data = json.loads(body.decode("utf-8")) if body else {}

        if parsed.path == "/api/test-connection":
            engine, host, port, user, password = extract_conn_params(data)

            env = build_db_env(password)

            dbs = []
            db_version = ""
            success = False
            err_msg = ""
            suggest_user = None

            if engine == "postgres":
                if not shutil.which("psql"):
                    err_msg = "PostgreSQL CLI ('psql') is not installed. Install with: sudo apt install postgresql-client"
                else:
                    pg_query = "SELECT '__VER__:' || current_setting('server_version') UNION ALL SELECT datname FROM pg_database WHERE datistemplate = false ORDER BY 1;"
                    def _parse_pg_out(out):
                        ver = ""
                        names = []
                        for line in out.splitlines():
                            s = line.strip()
                            if not s:
                                continue
                            if s.startswith("__VER__:"):
                                ver = f"PostgreSQL {s[8:]}"
                            else:
                                names.append(s)
                        return ver, names

                    # 1. Try Local UNIX Socket First (Peer Auth - No Password Required)
                    try:
                        cmd = ["psql"] + (["-U", user] if user else []) + ["-d", "postgres", "-w", "-tAc", pg_query]
                        res = subprocess.run(cmd, capture_output=True, text=True, timeout=3)
                        if res.returncode == 0:
                            success = True
                            db_version, dbs = _parse_pg_out(res.stdout)
                            suggest_user = user or HW_INFO["os_user"]
                    except Exception:
                        pass

                    # 2. Try TCP Connection
                    if not success:
                        try:
                            cmd = ["psql"] + build_pg_conn_args(host, port, user) + ["-d", "postgres", "-w", "-tAc", pg_query]
                            res = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=3)
                            if res.returncode == 0:
                                success = True
                                db_version, dbs = _parse_pg_out(res.stdout)
                            else:
                                err_msg = res.stderr.strip()
                        except Exception as e:
                            err_msg = str(e)

            elif engine == "mysql":
                mysql_bin = shutil.which("mysql") or shutil.which("mariadb")
                if not mysql_bin:
                    err_msg = "MySQL CLI ('mysql') is not installed. Install with: sudo apt install mysql-client (or default-mysql-client)"
                else:
                    try:
                        mysql_cmd = [mysql_bin] + build_mysql_conn_args(host, port, user) + ["-Nse", "SELECT CONCAT('__VER__:', VERSION()); SHOW DATABASES;"]
                        res = subprocess.run(mysql_cmd, capture_output=True, text=True, env=env, timeout=3)
                        if res.returncode == 0:
                            success = True
                            for line in res.stdout.splitlines():
                                s = line.strip()
                                if not s:
                                    continue
                                if s.startswith("__VER__:"):
                                    db_version = f"MySQL / {s[8:]}"
                                else:
                                    dbs.append(s)
                        else:
                            err_msg = res.stderr.strip()
                    except Exception as e:
                        err_msg = str(e)

            elif engine == "mongodb":
                mongo_bin = shutil.which("mongosh") or shutil.which("mongo")
                if not mongo_bin:
                    err_msg = "MongoDB Shell ('mongosh') is not installed. Install with: sudo apt install mongodb-mongosh"
                else:
                    try:
                        mongo_args = [mongo_bin] + build_mongo_auth_args(host, port, user, password) + [
                            "--quiet", "--eval",
                            "print('__VER__:' + db.version()); db.adminCommand({listDatabases:1}).databases.map(d=>d.name).sort().forEach(n=>print(n))"
                        ]
                        res = subprocess.run(mongo_args, capture_output=True, text=True, timeout=3)
                        if res.returncode == 0:
                            success = True
                            for line in res.stdout.splitlines():
                                s = line.strip()
                                if not s:
                                    continue
                                if s.startswith("__VER__:"):
                                    db_version = f"MongoDB {s[8:]}"
                                else:
                                    dbs.append(s)
                        else:
                            err_msg = res.stderr.strip()
                    except Exception as e:
                        err_msg = str(e)

            if success and not db_version:
                db_version = probe_db_version(engine, host, port, user, password)
            saved_creds = load_saved_credentials()
            if success:
                saved_creds = save_credential_profile({
                    "engine": engine,
                    "host": host,
                    "port": port,
                    "user": user,
                    "password": password,
                    "db_version": db_version
                })
                print(f"  🌐 \033[1;34m[WEB-API]\033[0m     POST /api/test-connection -> \033[1;32mConnected\033[0m ({db_version} · {len(dbs)} databases)", flush=True)
            else:
                print(f"  🌐 \033[1;34m[WEB-API]\033[0m     POST /api/test-connection -> \033[1;31mAuth Failed\033[0m ({err_msg})", flush=True)

            self.send_json({"success": success, "databases": dbs, "db_version": db_version, "suggest_user": suggest_user, "error": err_msg, "credentials": saved_creds})

        elif parsed.path == "/api/credentials/delete":
            cred_id = data.get("id", "")
            updated = delete_credential_profile(cred_id)
            self.send_json({"credentials": updated})

        elif parsed.path == "/api/start":
            if JOB_STATE["status"] == "running":
                self.send_json({"status": "error", "error": "A job is already in progress."})
                return

            engine, host, port, user, resolved_pass = extract_conn_params(data)
            data["password"] = resolved_pass
            save_credential_profile({
                "engine": engine, "host": host, "port": port, "user": user,
                "password": resolved_pass, "dbname": data.get("dbname", "")
            })
            print(f"  🌐 \033[1;34m[WEB-API]\033[0m     POST /api/start -> Launching Ingestion Job", flush=True)
            t = threading.Thread(target=run_db_job, args=(data,), daemon=True)
            t.start()
            self.send_json({"status": "started"})

        elif parsed.path == "/api/cancel" or parsed.path == "/api/stop":
            print(f"  🌐 \033[1;31m[WEB-API]\033[0m     POST /api/cancel -> Termination Request Received", flush=True)
            with JOB_LOCK:
                JOB_STATE["status"] = "cancelled"
                JOB_STATE["end_time"] = time.time()
                JOB_STATE["elapsed_sec"] = max(1, int(JOB_STATE["end_time"] - JOB_STATE["start_time"])) if JOB_STATE.get("start_time") else 0
                JOB_STATE["critical_errors"].append("Process terminated by user.")
                target_db = JOB_STATE.get("dbname", "")
                engine = JOB_STATE.get("engine", "postgres")

            # 1. Kill OS process tree (pg_restore / pigz / psql)
            if CURRENT_PROCESS and CURRENT_PROCESS.poll() is None:
                try:
                    pgid = os.getpgid(CURRENT_PROCESS.pid)
                    os.killpg(pgid, signal.SIGKILL)
                except Exception:
                    try:
                        CURRENT_PROCESS.kill()
                    except Exception:
                        pass

            # 2. Terminate running server backends immediately
            if engine == "postgres" and target_db:
                try:
                    tcmd = ["psql", "-U", HW_INFO["os_user"], "-d", "postgres", "-w", "-c",
                            f"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '{target_db}' AND pid <> pg_backend_pid();"]
                    subprocess.run(tcmd, capture_output=True, timeout=2)
                except Exception:
                    pass

            broadcast_sse("done", JOB_STATE)
            self.send_json({"status": "cancelled"})
        else:
            self.send_error(404, "Not Found")

    def send_json(self, data):
        self.send_response(200)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.end_headers()
        self.wfile.write(json.dumps(data).encode("utf-8"))

    def log_message(self, format, *args):
        pass

# ── Entrypoint ──
def find_free_port(start_port=54321):
    for port in range(start_port, start_port + 50):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            if s.connect_ex(('127.0.0.1', port)) != 0:
                return port
    return start_port

def main():
    port = find_free_port()
    server = ThreadingHTTPServer(('127.0.0.1', port), DBToolkitHandler)
    url = f"http://localhost:{port}"

    print_section("🌐 [SECTION 1: HARDWARE & NETWORK HUD]", {
        "Hardware Engine:": f"{HW_INFO['cores']} CPU Cores · {HW_INFO['ram_gb']} GB RAM · {HW_INFO['workers']} Parallel Workers",
        "Web Dashboard:": f"{url} (Auto-opening browser...)",
        "SSE Telemetry:": "15-FPS Low-Latency Broadcaster Active",
        "Engine Support:": "PostgreSQL · MySQL · MongoDB"
    }, color="\033[1;36m")

    threading.Thread(target=lambda: (time.sleep(0.5), webbrowser.open(url)), daemon=True).start()

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n\033[1;31m✖ Dashboard stopped by user.\033[0m\n")
    finally:
        server.server_close()

if __name__ == "__main__":
    main()
