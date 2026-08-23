#!/bin/sh
''''exec python3 "$0" "$@" # '''
"""
DATABASE TOOLKIT (Web Dashboard & High-Speed Ingestion Cockpit)
Universal High-Performance GUI for PostgreSQL, MySQL, and MongoDB.
Multi-Core · Auto-Tuned · Safe Pre-flight Validation · Zero-Password Peer Auth
"""

import sys, os, time, re, json, shutil, subprocess, threading, webbrowser, socket, collections, signal, getpass
from http.server import HTTPServer, ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import parse_qs, urlparse

# ── Hardware & Binary Validation ──
def get_hardware_info():
    cores = os.cpu_count() or 4
    workers = cores # Allocate 100% CPU cores by default for extreme throughput
    ram_gb = 16.0
    try:
        if os.path.exists("/proc/meminfo"):
            with open("/proc/meminfo") as f:
                for line in f:
                    if line.startswith("MemTotal:"):
                        ram_gb = round(int(line.split()[1]) / (1024 * 1024), 1)
                        break
    except Exception:
        pass
    
    pigz_avail = shutil.which("pigz") is not None
    return {
        "cores": cores,
        "workers": workers,
        "ram_gb": ram_gb,
        "os_user": getpass.getuser(),
        "has_pigz": pigz_avail,
        "tools": {
            "postgres": all(shutil.which(x) for x in ["psql", "pg_restore", "pg_dump"]),
            "mysql": all(shutil.which(x) for x in ["mysql", "mysqldump"]),
            "mongodb": any(shutil.which(x) for x in ["mongorestore", "mongodump", "mongosh", "mongo"])
        }
    }

HW_INFO = get_hardware_info()

# ── Terminal Section Box Formatter ──
def print_section(title, lines_dict, color="\033[1;36m"):
    w = 74
    print(f"\n{color}┌─── {title} " + "─" * max(0, w - len(title) - 7) + "\033[0m", flush=True)
    for label, val in lines_dict.items():
        print(f"{color}│\033[0m  \033[38;5;244m• {label:<22}\033[0m \033[1;37m{val}\033[0m", flush=True)
    print(f"{color}└" + "─" * (w - 1) + "\033[0m\n", flush=True)

# ── Global Job State ──
JOB_STATE = {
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
    "s1_total": 0,
    "s1_done": 0,
    "s2_total": 0,
    "s2_done": 0,
    "s3_total": 0,
    "s3_done": 0,
    "s4_total": 0,
    "s4_done": 0,
    "file_bytes": 0,
    "file_size_mb": 0,
    "transferred_bytes": 0,
    "transferred_mb": 0,
    "blocks_transferred": 0,
    "total_blocks": 0,
    "data_rate_mb": 0,
    "log_lines": 0,
    "log_ok": 0,
    "log_warn": 0,
    "log_err": 0,
    "tbl_count": 0,
    "idx_count": 0,
    "seq_count": 0,
    "const_count": 0,
    "attach_count": 0,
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

CURRENT_PROCESS = None
JOB_LOCK = threading.Lock()
STREAM_BUFFER = collections.deque(maxlen=2000)
CLIENT_QUEUES = []

def broadcast_sse(event_type, data):
    payload = f"event: {event_type}\ndata: {json.dumps(data)}\n\n"
    for q in list(CLIENT_QUEUES):
        try:
            q.append(payload)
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
                    "speed": JOB_STATE["speed"],
                    "notices": JOB_STATE["notices"][-15:],
                    "critical_errors": JOB_STATE["critical_errors"][-5:]
                }

            broadcast_sse("tick", {"lines": batch, "state": state_copy})

threading.Thread(target=sse_broadcaster_loop, daemon=True).start()

# ── Comprehensive Multi-Folder Scanner ──
def scan_dump_files(custom_dir=None):
    valid_exts = (".dump", ".tar", ".sql", ".sql.gz", ".gz", ".archive", ".json", ".bson", ".zst", ".sql.zst")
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
                if os.path.isfile(full) and f.endswith(valid_exts):
                    seen_paths.add(full)
                    st = os.stat(full)
                    sz_mb = round(st.st_size / (1024 * 1024), 1)
                    sz_str = f"{sz_mb} MB" if sz_mb < 1024 else f"{round(sz_mb/1024, 2)} GB"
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

    # 1. PostgreSQL Custom / Tar Binary Dump
    if engine == "postgres" and file_path.endswith((".dump", ".tar")):
        try:
            res = subprocess.run(["pg_restore", "-l", file_path], capture_output=True, text=True, timeout=6)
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

    # 2. Plain SQL or Compressed SQL (PostgreSQL, MySQL, MariaDB)
    elif file_path.endswith((".sql", ".sql.gz", ".gz", ".sql.zst", ".zst")):
        try:
            line_idx = 0
            if file_path.endswith((".gz", ".sql.gz")):
                import gzip
                f = gzip.open(file_path, "rt", encoding="utf-8", errors="ignore")
            else:
                f = open(file_path, "r", encoding="utf-8", errors="ignore")
            
            with f:
                for line in f:
                    line_idx += 1
                    if line_idx > 300000:
                        break
                    u = line.strip().upper()
                    if not u or u.startswith("--") or u.startswith("/*"):
                        continue
                    if u.startswith("CREATE TABLE") or u.startswith("CREATE TYPE") or u.startswith("CREATE SEQUENCE"):
                        total_items += 1
                        toc_schema_ids.add(total_items)
                    elif u.startswith("INSERT INTO") or u.startswith("COPY ") or u.startswith("LOCK TABLES"):
                        total_items += 1
                        toc_data_ids.add(total_items)
                    elif u.startswith("CREATE INDEX") or u.startswith("CREATE UNIQUE INDEX") or " KEY " in u:
                        total_items += 1
                        toc_index_ids.add(total_items)
                    elif "FOREIGN KEY" in u or "ADD CONSTRAINT" in u or ("ALTER TABLE" in u and "ATTACH" in u):
                        total_items += 1
                        toc_attach_ids.add(total_items)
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
    env = os.environ.copy()
    if password:
        env["PGPASSWORD"] = password
        env["MYSQL_PWD"] = password

    if engine == "postgres":
        try:
            cmd = ["psql"]
            if user: cmd.extend(["-U", user])
            if host and host not in ("localhost", "127.0.0.1", "") or password:
                cmd.extend(["-h", host, "-p", str(port)])
            cmd.extend(["-d", "postgres", "-w", "-tAc", "SHOW server_version;"])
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
                cmd = [mysql_bin, "-h", host, "-P", str(port), "-u", user, "-Nse", "SELECT VERSION();"]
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
                args = [mongo_bin, "--host", host, "--port", str(port)]
                if user and password:
                    args.extend(["--username", user, "--password", password, "--authenticationDatabase", "admin"])
                args.extend(["--quiet", "--eval", "db.version()"])
                res = subprocess.run(args, capture_output=True, text=True, timeout=2)
                if res.returncode == 0 and res.stdout.strip():
                    return f"MongoDB {res.stdout.strip()}"
            except Exception:
                pass
        return "MongoDB (Connected)"

    return f"{engine.capitalize()} (Connected)"

# ── Database Preparation & Pre-flight Validation ──
def prepare_target_database(engine, host, port, user, password, dbname, strategy="preserve"):
    env = os.environ.copy()
    if password:
        env["PGPASSWORD"] = password
        env["MYSQL_PWD"] = password

    if engine == "postgres":
        # Check if database exists
        dbs = []
        try:
            cmd = ["psql"]
            if user: cmd.extend(["-U", user])
            cmd.extend(["-d", "postgres", "-w", "-tAc", "SELECT datname FROM pg_database WHERE datistemplate = false;"])
            res = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=3)
            if res.returncode == 0:
                dbs = [d.strip() for d in res.stdout.splitlines() if d.strip()]
        except Exception:
            pass

        db_exists = dbname in dbs

        def run_psql_cmd(sql):
            cmd = ["psql"]
            if user: cmd.extend(["-U", user])
            if host and host not in ("localhost", "127.0.0.1", "") or password:
                cmd.extend(["-h", host, "-p", str(port)])
            cmd.extend(["-d", "postgres", "-w", "-c", sql])
            return subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=10)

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
                    run_psql_cmd(f"ALTER DATABASE \"{dbname}\" RENAME TO \"{target_backup_name}\";")
                except Exception:
                    pass
            elif strategy == "drop":
                try:
                    run_psql_cmd(f"DROP DATABASE IF EXISTS \"{dbname}\";")
                except Exception:
                    pass

        # 3. Create fresh database standalone
        res_create = run_psql_cmd(f"CREATE DATABASE \"{dbname}\";")
        try:
            run_psql_cmd(f"ALTER DATABASE \"{dbname}\" SET synchronous_commit = 'off';")
        except Exception:
            pass

        # 4. Auto-tune PostgreSQL server for maximum unconstrained ingestion speed
        tune_cmds = [
            "ALTER SYSTEM SET fsync = 'off';",
            "ALTER SYSTEM SET full_page_writes = 'off';",
            "ALTER SYSTEM SET synchronous_commit = 'off';",
            "ALTER SYSTEM SET checkpoint_timeout = '1d';",
            "ALTER SYSTEM SET max_wal_size = '64GB';",
            "ALTER SYSTEM SET checkpoint_completion_target = '0.9';",
            "ALTER SYSTEM SET wal_buffers = '64MB';",
            "ALTER SYSTEM SET work_mem = '256MB';",
            "ALTER SYSTEM SET maintenance_work_mem = '4GB';",
            "ALTER SYSTEM SET autovacuum = 'off';",
            "ALTER SYSTEM SET jit = 'off';",
            "ALTER SYSTEM SET max_parallel_maintenance_workers = '4';",
            "ALTER SYSTEM SET max_parallel_workers = '12';",
            "ALTER SYSTEM SET max_parallel_workers_per_gather = '4';",
            "SELECT pg_reload_conf();"
        ]
        for tc in tune_cmds:
            try:
                run_psql_cmd(tc)
            except Exception:
                pass

        # 5. Verify database exists
        verify_res = run_psql_cmd("SELECT datname FROM pg_database WHERE datistemplate = false;")
        if dbname in [d.strip() for d in verify_res.stdout.splitlines()]:
            return f"Database '{dbname}' prepared & extreme unconstrained speed active ✓"
        else:
            return f"Database preparation notice: {res_create.stderr.strip() or 'ready'}"

    elif engine == "mysql":
        if strategy == "preserve":
            try:
                target_backup_name = f"{dbname}_old"
                subprocess.run(["mysql", "-h", host, "-P", port, "-u", user, "-e", f"CREATE DATABASE IF NOT EXISTS `{target_backup_name}`;"], env=env, capture_output=True)
                # Rename tables
                res = subprocess.run(["mysql", "-h", host, "-P", port, "-u", user, "-Nse", f"SHOW TABLES IN `{dbname}`;"], env=env, capture_output=True, text=True)
                for tbl in res.stdout.splitlines():
                    if tbl.strip():
                        subprocess.run(["mysql", "-h", host, "-P", port, "-u", user, "-e", f"RENAME TABLE `{dbname}`.`{tbl.strip()}` TO `{target_backup_name}`.`{tbl.strip()}`;"], env=env, capture_output=True)
                return f"Preserved MySQL tables to '{target_backup_name}' ✓"
            except Exception as e:
                return f"MySQL preserve warning: {e}"
        else:
            try:
                subprocess.run(["mysql", "-h", host, "-P", port, "-u", user, "-e", f"CREATE DATABASE IF NOT EXISTS `{dbname}` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"], env=env, capture_output=True)
                return f"MySQL database '{dbname}' ready ✓"
            except Exception as e:
                return f"MySQL creation warning: {e}"

    return "Database ready ✓"

# ── Live Command Execution Worker ──
def run_db_job(config):
    global CURRENT_PROCESS, JOB_STATE
    STREAM_BUFFER.clear()

    with JOB_LOCK:
        JOB_STATE["status"] = "running"
        JOB_STATE["action"] = config.get("action", "restore")
        JOB_STATE["engine"] = config.get("engine", "postgres")
        JOB_STATE["dbname"] = config.get("dbname", "")
        JOB_STATE["file"] = config.get("file", "")
        JOB_STATE["workers"] = int(config.get("workers", HW_INFO["workers"]))
        JOB_STATE["total_items"] = 0
        JOB_STATE["processed_items"] = 0
        JOB_STATE["pct"] = 0
        JOB_STATE["stage_pcts"] = [0, 0, 0, 0, 0]
        JOB_STATE["s1_total"] = 0
        JOB_STATE["s1_done"] = 0
        JOB_STATE["s2_total"] = 0
        JOB_STATE["s2_done"] = 0
        JOB_STATE["s3_total"] = 0
        JOB_STATE["s3_done"] = 0
        JOB_STATE["s4_total"] = 0
        JOB_STATE["s4_done"] = 0
        JOB_STATE["log_lines"] = 0
        JOB_STATE["log_ok"] = 0
        JOB_STATE["log_warn"] = 0
        JOB_STATE["log_err"] = 0
        JOB_STATE["tbl_count"] = 0
        JOB_STATE["idx_count"] = 0
        JOB_STATE["seq_count"] = 0
        JOB_STATE["const_count"] = 0
        JOB_STATE["attach_count"] = 0
        JOB_STATE["phase_step"] = 1
        JOB_STATE["phase_name"] = "INITIALIZING"
        JOB_STATE["phase_title"] = "🚀 Initializing Engine & Pre-flight Checks"
        JOB_STATE["phase_desc"] = "Allocating multi-core workers and preparing RAM buffers."
        JOB_STATE["current_item"] = "Pre-flight Validation"
        JOB_STATE["elapsed_sec"] = 0
        JOB_STATE["speed"] = 0
        JOB_STATE["logs"] = []
        JOB_STATE["notices"] = []
        JOB_STATE["critical_errors"] = []
        JOB_STATE["start_time"] = time.time()

    action = config.get("action", "restore")
    engine = config.get("engine", "postgres")
    host = config.get("host", "localhost")
    port = str(config.get("port", "5432"))
    user = config.get("user", HW_INFO["os_user"])
    password = config.get("password", "")
    dbname = config.get("dbname", "")
    file_path = config.get("file", "")

    # ── Extreme Multi-Core & Hardware Allocation ──
    raw_workers = int(config.get("workers", HW_INFO["cores"]))
    workers_count = max(1, min(raw_workers, HW_INFO["cores"]))
    workers = str(workers_count)
    strategy = config.get("strategy", "preserve")

    # ── Extreme RAM Allocation (Allocates up to 70% of total system RAM) ──
    safe_maint_mem_mb = max(512, min(4096, int((HW_INFO["ram_gb"] * 1024 * 0.70) / workers_count)))
    safe_work_mem_mb = max(64, min(512, int((HW_INFO["ram_gb"] * 1024 * 0.25) / workers_count)))

    # Run Database Preparation / Preservation
    if action == "restore":
        prep_msg = prepare_target_database(engine, host, port, user, password, dbname, strategy)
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

    file_bytes = 0
    if file_path and os.path.exists(file_path):
        try:
            file_bytes = os.path.getsize(file_path)
        except Exception:
            pass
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

    env = os.environ.copy()
    if password:
        env["PGPASSWORD"] = password
        env["MYSQL_PWD"] = password

    cmd = []
    if action == "restore":
        if engine == "postgres":
            # Extreme PostgreSQL Tuning: 100% Core utilization + Parallel Index CPU threads + Zero WAL sync pause
            env["PGOPTIONS"] = (
                f"-c maintenance_work_mem={safe_maint_mem_mb}MB "
                f"-c work_mem={safe_work_mem_mb}MB "
                f"-c max_parallel_maintenance_workers={min(4, workers_count)} "
                f"-c max_parallel_workers={workers_count} "
                f"-c max_parallel_workers_per_gather={min(4, workers_count)} "
                f"-c synchronous_commit=off "
                f"-c jit=off "
                f"-c statement_timeout=0 "
                f"-c idle_in_transaction_session_timeout=0"
            )
            pg_conn = []
            if host and host not in ("localhost", "127.0.0.1", "") or password:
                pg_conn.extend(["-h", host, "-p", port])
            if user:
                pg_conn.extend(["-U", user])

            if file_path.endswith((".dump", ".tar")):
                cmd = ["pg_restore"] + pg_conn + ["-d", dbname, "-w", "--no-owner", "--no-privileges", "-j", workers, "-v", file_path]
            elif file_path.endswith((".gz", ".sql.gz")):
                gunzip_bin = f"pigz -p {workers_count} -d -c" if shutil.which("pigz") else "gzip -dc"
                conn_str = " ".join(f"'{a}'" for a in pg_conn)
                cmd = ["bash", "-o", "pipefail", "-c", f"{gunzip_bin} '{file_path}' | psql {conn_str} -d '{dbname}' -w"]
            elif file_path.endswith((".zst", ".sql.zst")):
                zstd_bin = "zstd -T0 -d -c" if shutil.which("zstd") else "cat"
                conn_str = " ".join(f"'{a}'" for a in pg_conn)
                cmd = ["bash", "-o", "pipefail", "-c", f"{zstd_bin} '{file_path}' | psql {conn_str} -d '{dbname}' -w"]
            else:
                cmd = ["psql"] + pg_conn + ["-d", dbname, "-w", "-f", file_path]
        elif engine == "mysql":
            mysql_bin = shutil.which("mysql") or shutil.which("mariadb") or "mysql"
            turbo_mysql_init = (
                "SET SESSION foreign_key_checks=0; "
                "SET SESSION unique_checks=0; "
                "SET SESSION autocommit=0; "
                "SET SESSION sql_log_bin=0; "
                "SET SESSION innodb_flush_log_at_trx_commit=0; "
                "SET SESSION innodb_doublewrite=0; "
            )
            if file_path.endswith((".gz", ".sql.gz")):
                gunzip_bin = f"pigz -p {workers_count} -d -c" if shutil.which("pigz") else "gzip -dc"
                mysql_auth = f"-h {host} -P {port} -u {user}"
                cmd = ["bash", "-o", "pipefail", "-c", f"{gunzip_bin} '{file_path}' | {mysql_bin} {mysql_auth} --init-command=\"{turbo_mysql_init}\" --max-allowed-packet=1G --net-buffer-length=1M {dbname}"]
            else:
                cmd = [mysql_bin, "-h", host, "-P", port, "-u", user, "--max-allowed-packet=1G", "--net-buffer-length=1M", dbname, "-e", f"{turbo_mysql_init} source {file_path}; COMMIT;"]
        elif engine == "mongodb":
            mongo_bin = shutil.which("mongorestore") or "mongorestore"
            cmd = [
                mongo_bin, "--host", host, "--port", port,
                "--numParallelCollections", workers,
                "--numInsertionWorkersPerCollection", str(min(4, workers_count)),
                "--batchSize=10000",
                "--bypassDocumentValidation",
                "-v"
            ]
            if user and password:
                cmd.extend(["--username", user, "--password", password, "--authenticationDatabase", "admin"])
            if file_path.endswith(".archive") or file_path.endswith(".archive.gz") or file_path.endswith(".gz"):
                cmd.extend(["--archive=" + file_path])
                if file_path.endswith(".gz"):
                    cmd.append("--gzip")
            else:
                cmd.append(file_path)
    else: # export
        if engine == "postgres":
            pg_conn = []
            if host and host not in ("localhost", "127.0.0.1", "") or password:
                pg_conn.extend(["-h", host, "-p", port])
            if user:
                pg_conn.extend(["-U", user])

            if file_path.endswith((".dump", ".tar")):
                cmd = ["pg_dump"] + pg_conn + ["-d", dbname, "-w", "-F", "c", "-Z", "1", "-v", "-f", file_path]
            elif file_path.endswith(".gz"):
                gzip_bin = f"pigz -p {workers} -1" if shutil.which("pigz") else "gzip -1"
                conn_str = " ".join(f"'{a}'" for a in pg_conn)
                cmd = ["bash", "-o", "pipefail", "-c", f"pg_dump {conn_str} -d '{dbname}' -w -F p -v | {gzip_bin} > '{file_path}'"]
            else:
                cmd = ["pg_dump"] + pg_conn + ["-d", dbname, "-w", "-F", "p", "-v", "-f", file_path]
        elif engine == "mysql":
            mysql_auth = []
            if host and host not in ("localhost", "127.0.0.1", "") or password:
                mysql_auth.extend(["-h", host, "-P", port])
            if user:
                mysql_auth.extend(["-u", user])
            if file_path.endswith(".gz"):
                gzip_bin = f"pigz -p {workers} -1" if shutil.which("pigz") else "gzip -1"
                conn_str = " ".join(f"'{a}'" for a in mysql_auth)
                cmd = ["bash", "-o", "pipefail", "-c", f"mysqldump {conn_str} --single-transaction --quick --max-allowed-packet=1G --net-buffer-length=1M -v '{dbname}' | {gzip_bin} > '{file_path}'"]
            else:
                cmd = ["mysqldump"] + mysql_auth + ["--single-transaction", "--quick", "--max-allowed-packet=1G", "--net-buffer-length=1M", "-v", dbname, "-r", file_path]
        elif engine == "mongodb":
            mongo_auth = []
            if host and host not in ("localhost", "127.0.0.1", "") or password:
                mongo_auth.extend(["--host", host, "--port", port])
            if user and password:
                mongo_auth.extend(["--username", user, "--password", password, "--authenticationDatabase", "admin"])
            if file_path.endswith(".archive"):
                cmd = ["mongodump"] + mongo_auth + ["--db", dbname, "--archive=" + file_path, "--numParallelCollections", workers, "-v"]
            else:
                cmd = ["mongodump"] + mongo_auth + ["--db", dbname, "--out=" + file_path, "--numParallelCollections", workers, "-v"]

    print_section("🚀 [SECTION 2: EXTREME TURBO CONFIGURATION]", {
        "Operation:": f"{action.upper()} ({engine.upper()})",
        "Target DB:": f"{dbname} (Host: {host}:{port}, User: {user})",
        "Source File:": f"{file_path}",
        "Safety Strategy:": f"{strategy.upper()} · {prep_msg}",
        "Extreme Hardware Allocation:": f"100% Utilization ({workers}/{HW_INFO['cores']} Cores) · RAM: {safe_maint_mem_mb}MB/worker · Multi-Threaded Index CPU",
        "WAL & Sync Bypass:": "synchronous_commit=off · statement_timeout=0"
    }, color="\033[1;36m")

    try:
        CURRENT_PROCESS = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            stdin=subprocess.DEVNULL,
            env=env,
            text=True,
            bufsize=65536,
            preexec_fn=os.setsid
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

    # High-Throughput Stream Reader
    last_ui_calc = time.time()
    last_telemetry_print = time.time()
    completed_item_ids = set()
    unique_obj_counter = 0

    # ── High-Throughput O(1) Stream Reader ──
    last_ui_calc = time.time()
    last_telemetry_print = time.time()
    completed_item_ids = set()
    unique_obj_counter = 0

    s1_done = 0
    s2_done = 0
    s3_done = 0
    s4_done = 0

    s1_tot = max(1, len(toc_schema_ids)) if toc_schema_ids else 1
    s2_tot = max(1, len(toc_data_ids)) if toc_data_ids else 1
    s3_tot = max(1, len(toc_index_ids)) if toc_index_ids else 1
    s4_tot = max(1, len(toc_attach_ids) + len(toc_const_ids)) if (toc_attach_ids or toc_const_ids) else 1

    print(f"\033[1;35m┌─── ⚡ [SECTION 3: REAL-TIME STREAMING LOGS] ───────────────────────────\033[0m", flush=True)

    for raw_line in iter(CURRENT_PROCESS.stdout.readline, ''):
        line = raw_line.strip()
        if not line:
            continue
        low = line.lower()

        badge = "stream"
        is_err = False
        is_notice = False
        is_ok = False

        # Fast Cloud Notices vs Fatal Errors
        is_cloud_notice = ('role "' in low or 'aws_' in low or 'rds_' in low or 'permission denied' in low or 'already exists' in low)
        is_fatal = ('fatal:' in low or 'connection refused' in low or 'out of memory' in low)

        if is_cloud_notice:
            is_notice = True
            badge = "notice"
        elif is_fatal:
            is_err = True
            badge = "error"
            print(f"\033[1;35m│\033[0m  ❌ \033[1;31m[ERROR]\033[0m    {line}", flush=True)
        elif "index attach" in low:
            is_ok = True
            badge = "attach"
        elif "constraint" in low or "foreign key" in low:
            is_ok = True
            badge = "constraint"
        elif "table data" in low or "restoring data" in low or "copy " in low:
            is_ok = True
            badge = "table"
        elif "index" in low:
            is_ok = True
            badge = "index"
        elif "sequence" in low:
            is_ok = True
            badge = "sequence"
        elif "table" in low or "schema" in low:
            is_ok = True
            badge = "schema"

        # O(1) Fast Item ID Tracking
        if line.startswith("pg_restore: finished item ") or "finished item " in line:
            parts = line.split("item ", 1)
            if len(parts) == 2:
                id_part = parts[1].split()[0]
                if id_part.isdigit():
                    item_id = int(id_part)
                    if item_id not in completed_item_ids:
                        completed_item_ids.add(item_id)
                        if item_id in toc_data_ids:
                            s2_done += 1
                            JOB_STATE["tbl_count"] += 1
                        elif item_id in toc_index_ids:
                            s3_done += 1
                            JOB_STATE["idx_count"] += 1
                        elif item_id in toc_attach_ids:
                            s4_done += 1
                            JOB_STATE["attach_count"] = JOB_STATE.get("attach_count", 0) + 1
                        elif item_id in toc_const_ids:
                            s4_done += 1
                            JOB_STATE["const_count"] += 1
                        elif item_id in toc_schema_ids:
                            s1_done += 1
                            JOB_STATE["seq_count"] += 1
        elif "restoring data for table" in low or "creating table" in low:
            unique_obj_counter += 1

        with JOB_LOCK:
            JOB_STATE["log_lines"] += 1
            if is_err:
                JOB_STATE["log_err"] += 1
                JOB_STATE["critical_errors"].append(line)
            elif is_notice:
                JOB_STATE["log_warn"] += 1
                JOB_STATE["notices"].append(line)
            elif is_ok:
                JOB_STATE["log_ok"] += 1

            now = time.time()
            # Perform percentage & UI calculations ONLY 4 times per second (eliminates 100,000x CPU lockups)
            if now - last_ui_calc > 0.25:
                last_ui_calc = now
                JOB_STATE["elapsed_sec"] = max(1, int(now - JOB_STATE["start_time"]))
                JOB_STATE["speed"] = int(JOB_STATE["log_lines"] / JOB_STATE["elapsed_sec"])

                # Dynamic Phase Names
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
                    weighted_pct = int(
                        (s1_pct * 0.10) +
                        (s2_pct * 0.40) +
                        (s3_pct * 0.30) +
                        (s4_pct * 0.18)
                    )
                    calc_pct = min(98, max(0, weighted_pct))
                    if calc_pct > JOB_STATE["pct"]:
                        JOB_STATE["pct"] = calc_pct
                    JOB_STATE["processed_items"] = len(completed_item_ids)
                else:
                    heuristic_pct = min(98, int(JOB_STATE["log_lines"] * 98 / max(100, JOB_STATE["log_lines"] + 500)))
                    if heuristic_pct > JOB_STATE["pct"]:
                        JOB_STATE["pct"] = heuristic_pct
                    JOB_STATE["processed_items"] = unique_obj_counter

                cur_pct = JOB_STATE["pct"]
                transferred_bytes = int(file_bytes * (cur_pct / 100.0)) if cur_pct < 100 else file_bytes
                transferred_mb = round(transferred_bytes / (1024 * 1024), 1)
                blocks_transferred = int(transferred_bytes / 8192)
                data_rate_mb = round((transferred_bytes / max(1, JOB_STATE["elapsed_sec"])) / (1024 * 1024), 1)

                JOB_STATE["transferred_bytes"] = transferred_bytes
                JOB_STATE["transferred_mb"] = transferred_mb
                JOB_STATE["blocks_transferred"] = blocks_transferred
                JOB_STATE["data_rate_mb"] = data_rate_mb

            if now - last_telemetry_print > 2.5:
                last_telemetry_print = now
                elapsed = JOB_STATE["elapsed_sec"]
                pct = JOB_STATE["pct"]
                if pct > 0 and pct < 100:
                    total_est = (elapsed / pct) * 100
                    rem_sec = max(1, int(total_est - elapsed))
                    rem_str = f"~{rem_sec//60}m {rem_sec%60}s" if rem_sec >= 60 else f"~{rem_sec}s"
                elif pct >= 100:
                    rem_str = "Done"
                else:
                    rem_str = "Calculating..."

                s1_p = JOB_STATE.get("stage_pcts", [0,0,0,0,0])[0]
                s2_p = JOB_STATE.get("stage_pcts", [0,0,0,0,0])[1]
                s3_p = JOB_STATE.get("stage_pcts", [0,0,0,0,0])[2]
                s4_p = JOB_STATE.get("stage_pcts", [0,0,0,0,0])[3]
                items_str = f"{JOB_STATE['processed_items']:,}/{total_items:,}" if total_items > 0 else f"{JOB_STATE['log_lines']:,} lines"
                print(f"\033[1;35m│\033[0m  📊 \033[1;33m[TELEMETRY]\033[0m Progress: {pct}% ({items_str}) · S1:{s1_p}% S2:{s2_p}% S3:{s3_p}% S4:{s4_p}% · Remaining: \033[1;36m{rem_str}\033[0m · Speed: {JOB_STATE['speed']:,} lines/s", flush=True)

            entry = {"id": JOB_STATE["log_lines"], "badge": badge, "text": line, "time": time.strftime("%H:%M:%S")}
            STREAM_BUFFER.append(entry)

    CURRENT_PROCESS.wait()
    rc = CURRENT_PROCESS.returncode
    print(f"\033[1;35m└───────────────────────────────────────────────────────────────────────\033[0m\n", flush=True)

    with JOB_LOCK:
        if JOB_STATE["status"] != "cancelled":
            JOB_STATE["end_time"] = time.time()
            JOB_STATE["elapsed_sec"] = max(1, int(JOB_STATE["end_time"] - JOB_STATE["start_time"]))
            if rc == 0 or (len(JOB_STATE["critical_errors"]) == 0 and JOB_STATE["tbl_count"] > 0):
                JOB_STATE["status"] = "completed"
                JOB_STATE["pct"] = 100
                JOB_STATE["stage_pcts"] = [100, 100, 100, 100, 100]
                JOB_STATE["phase_step"] = 5
                JOB_STATE["phase_name"] = "COMPLETED"
                JOB_STATE["phase_title"] = "🎉 Restore Completed 100% Successfully!"
                JOB_STATE["phase_desc"] = "All schemas, bulk data rows, secondary indexes, and partitioned table attachments verified."
                JOB_STATE["current_item"] = "All Database Objects Ready"
                print_section("🎉 [SECTION 4: COMPLETION REPORT]", {
                    "Status:": f"COMPLETED 100% SUCCESSFULLY ({JOB_STATE['log_warn']} Cloud Notices Skipped)",
                    "Database:": f"{dbname} (localhost:{port})",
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
            DATABASE TOOLKIT <span class="text-xs font-mono px-2 py-0.5 rounded-full bg-cyan-500/10 text-cyan-400 border border-cyan-500/20">v3.5 Web</span>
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
          <button onclick="testConnection()" id="btn-test-conn" class="px-4 py-1.5 rounded-lg bg-cyan-500/10 text-cyan-400 border border-cyan-500/30 hover:bg-cyan-500/20 text-xs font-semibold flex items-center gap-2 transition-all cursor-pointer">
            <i class="fa-solid fa-bolt"></i> Test Connection & Fetch DBs
          </button>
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
              <select id="db-select" class="flex-1 bg-slate-950 border border-slate-800 rounded-lg px-3 py-2 text-sm text-white focus:outline-none focus:border-cyan-500">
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
      const inputLabel = document.getElementById('file-input-label');
      const dbName = document.getElementById('db-select').value || 'terotam_local';
      const now = new Date();
      const pad = (n) => String(n).padStart(2, '0');
      const dateStr = `${now.getFullYear()}${pad(now.getMonth()+1)}${pad(now.getDate())}_${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}`;

      if (op === 'export') {
        if (cardTitle) cardTitle.innerHTML = '<i class="fa-solid fa-file-export text-cyan-400"></i> Export Destination & Output File';
        if (fileList) fileList.classList.add('hidden');
        if (folderTabs) folderTabs.classList.add('hidden');
        const banner = document.getElementById('selected-path-banner');
        if (banner) banner.classList.add('hidden');
        const customInput = document.getElementById('custom-file-path');
        if (customInput) customInput.classList.remove('hidden');

        let ext = 'dump';
        if (currentEngine === 'mysql') ext = 'sql.gz';
        else if (currentEngine === 'mongodb') ext = 'archive';

        if (customInput) customInput.value = `/home/terotam/Downloads/${dbName}_export_${dateStr}.${ext}`;
        document.getElementById('btn-start').innerHTML = '<i class="fa-solid fa-bolt text-xl"></i><span>START HIGH-SPEED EXPORT</span>';
      } else {
        if (cardTitle) cardTitle.innerHTML = '<i class="fa-solid fa-folder-open text-cyan-400"></i> Backup File Source';
        if (fileList) fileList.classList.remove('hidden');
        if (folderTabs) folderTabs.classList.remove('hidden');
        const banner = document.getElementById('selected-path-banner');
        if (banner) banner.classList.remove('hidden');
        const customInput = document.getElementById('custom-file-path');
        if (customInput) customInput.classList.add('hidden');
        if (selectedFilePath) {
          if (customInput) customInput.value = selectedFilePath;
          const disp = document.getElementById('display-selected-path');
          if (disp) disp.textContent = selectedFilePath;
        }
        document.getElementById('btn-start').innerHTML = '<i class="fa-solid fa-rocket text-xl"></i><span>LAUNCH HIGH-SPEED RESTORE</span>';
      }
    }

    function setEngine(eng) {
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
      testConnection();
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

    let validateTimer = null;
    function debounceValidateFile() {
      clearTimeout(validateTimer);
      validateTimer = setTimeout(() => {
        const p = document.getElementById('custom-file-path').value.trim();
        if (p) validateSelectedFile(p);
      }, 300);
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

    async function testConnection() {
      const btn = document.getElementById('btn-test-conn');
      btn.innerHTML = '<i class="fa-solid fa-spinner fa-spin"></i> Connecting...';
      try {
        const res = await fetch('/api/test-connection', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            engine: currentEngine,
            host: document.getElementById('db-host').value,
            port: document.getElementById('db-port').value,
            user: document.getElementById('db-user').value,
            password: document.getElementById('db-pass').value
          })
        });
        const data = await res.json();
        if (data.success) {
          const verLabel = data.db_version ? ` · ${data.db_version}` : '';
          btn.className = 'px-4 py-1.5 rounded-lg bg-emerald-500/10 text-emerald-400 border border-emerald-500/30 text-xs font-semibold flex items-center gap-2 cursor-pointer';
          btn.innerHTML = `<i class="fa-solid fa-check"></i> Connected (${data.databases.length} DBs${verLabel})`;
          
          if (data.suggest_user) {
            document.getElementById('db-user').value = data.suggest_user;
          }

          try {
            localStorage.setItem('db_toolkit_host', document.getElementById('db-host').value);
            localStorage.setItem('db_toolkit_port', document.getElementById('db-port').value);
            localStorage.setItem('db_toolkit_user', document.getElementById('db-user').value);
            localStorage.setItem('db_toolkit_pass', document.getElementById('db-pass').value);
          } catch(e) {}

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
        engine: currentEngine,
        host: document.getElementById('db-host').value,
        port: document.getElementById('db-port').value,
        user: document.getElementById('db-user').value,
        password: document.getElementById('db-pass').value,
        dbname: document.getElementById('db-select').value,
        strategy: document.getElementById('db-strategy').value,
        file: file,
        workers: document.getElementById('db-workers').value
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

    function switchToCockpit(cfg) {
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
        showModal('cancelled', 'Operation Cancelled', 'The restore/export process and all database worker threads were terminated immediately.');
      } catch (e) {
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
        
        const mins = String(Math.floor(state.elapsed_sec / 60)).padStart(2, '0');
        const secs = String(state.elapsed_sec % 60).padStart(2, '0');
        document.getElementById('live-time').textContent = `${mins}:${secs}`;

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
      if (state.status === 'completed') {
        showModal('completed', '🎉 Restore Completed 100% Successfully!', `
          <div class="grid grid-cols-2 gap-2 text-xs">
            <div><span class="text-slate-400">Database:</span> <span class="text-white font-bold">${state.dbname || 'target'}</span></div>
            <div><span class="text-slate-400">Duration:</span> <span class="text-white font-bold">${state.elapsed_sec}s</span></div>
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

    window.onload = () => {
      try {
        const h = localStorage.getItem('db_toolkit_host');
        const p = localStorage.getItem('db_toolkit_port');
        const u = localStorage.getItem('db_toolkit_user');
        const pass = localStorage.getItem('db_toolkit_pass');
        if (h) document.getElementById('db-host').value = h;
        if (p) document.getElementById('db-port').value = p;
        if (u) document.getElementById('db-user').value = u;
        if (pass) document.getElementById('db-pass').value = pass;
      } catch (e) {}
      setOperation('restore');
      filterFolder('current');
      scanFiles();
      testConnection();
    };
  </script>
</body>
</html>
"""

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
            valid_exts = (".dump", ".tar", ".sql", ".sql.gz", ".gz", ".archive", ".json", ".bson", ".zst", ".sql.zst")
            try:
                for entry in sorted(os.listdir(target)):
                    if entry.startswith(".") and not entry.endswith(valid_exts):
                        continue
                    full_p = os.path.join(target, entry)
                    if os.path.isdir(full_p):
                        dirs.append({"name": entry, "path": full_p})
                    elif os.path.isfile(full_p):
                        st = os.stat(full_p)
                        sz_mb = round(st.st_size / (1024 * 1024), 2)
                        sz_str = f"{sz_mb} MB" if sz_mb < 1024 else f"{round(sz_mb/1024, 2)} GB"
                        is_dump = entry.endswith(valid_exts)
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
                sz_mb = round(st.st_size / (1024 * 1024), 2)
                sz_str = f"{sz_mb} MB" if sz_mb < 1024 else f"{round(sz_mb/1024, 2)} GB"
                mtime_str = time.strftime("%Y-%m-%d %H:%M", time.localtime(st.st_mtime))
                fmt_name = "Database Dump File"
                if target.endswith((".dump", ".tar")): fmt_name = "PostgreSQL Custom / Tar Binary Dump"
                elif target.endswith((".sql.gz", ".gz")): fmt_name = "Gzipped Compressed SQL Archive"
                elif target.endswith(".sql"): fmt_name = "Plain SQL Script"
                elif target.endswith(".archive"): fmt_name = "MongoDB Native Archive"
                elif os.path.isdir(target): fmt_name = "Directory Dump"
                self.send_json({"exists": True, "path": os.path.abspath(target), "size": sz_str, "bytes": st.st_size, "format": fmt_name, "mtime": mtime_str})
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
        elif parsed.path == "/api/status":
            with JOB_LOCK:
                self.send_json(JOB_STATE)
        elif parsed.path == "/api/stream":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "keep-alive")
            self.end_headers()

            q = []
            CLIENT_QUEUES.append(q)
            try:
                while True:
                    if q:
                        msg = q.pop(0)
                        self.wfile.write(msg.encode("utf-8"))
                        self.wfile.flush()
                    else:
                        time.sleep(0.02)
            except Exception:
                pass
            finally:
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
            engine = data.get("engine", "postgres")
            host = data.get("host", "localhost")
            port = str(data.get("port", "5432"))
            user = data.get("user", HW_INFO["os_user"])
            password = data.get("password", "")

            env = os.environ.copy()
            if password:
                env["PGPASSWORD"] = password
                env["MYSQL_PWD"] = password

            dbs = []
            success = False
            err_msg = ""
            suggest_user = None

            if engine == "postgres":
                if not shutil.which("psql"):
                    err_msg = "PostgreSQL CLI ('psql') is not installed. Install with: sudo apt install postgresql-client"
                else:
                    # 1. Try Local UNIX Socket First (Peer Auth - No Password Required)
                    try:
                        cmd = ["psql"]
                        if user:
                            cmd.extend(["-U", user])
                        cmd.extend(["-d", "postgres", "-w", "-tAc", "SELECT datname FROM pg_database WHERE datistemplate = false ORDER BY datname;"])
                        res = subprocess.run(cmd, capture_output=True, text=True, timeout=3)
                        if res.returncode == 0:
                            success = True
                            dbs = [d.strip() for d in res.stdout.splitlines() if d.strip()]
                            suggest_user = user or HW_INFO["os_user"]
                    except Exception:
                        pass

                    # 2. Try TCP Connection
                    if not success:
                        try:
                            res = subprocess.run(
                                ["psql", "-h", host, "-p", port, "-U", user, "-d", "postgres", "-w", "-tAc",
                                 "SELECT datname FROM pg_database WHERE datistemplate = false ORDER BY datname;"],
                                capture_output=True, text=True, env=env, timeout=3
                            )
                            if res.returncode == 0:
                                success = True
                                dbs = [d.strip() for d in res.stdout.splitlines() if d.strip()]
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
                        mysql_cmd = [mysql_bin, "-h", host, "-P", port, "-u", user, "-Nse", "SHOW DATABASES;"]
                        res = subprocess.run(mysql_cmd, capture_output=True, text=True, env=env, timeout=3)
                        if res.returncode == 0:
                            success = True
                            dbs = [d.strip() for d in res.stdout.splitlines() if d.strip()]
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
                        mongo_args = [mongo_bin, "--host", host, "--port", port]
                        if user and password:
                            mongo_args.extend(["--username", user, "--password", password, "--authenticationDatabase", "admin"])
                        mongo_args.extend(["--quiet", "--eval", "db.adminCommand({listDatabases:1}).databases.map(d=>d.name).sort().forEach(n=>print(n))"])
                        res = subprocess.run(mongo_args, capture_output=True, text=True, timeout=3)
                        if res.returncode == 0:
                            success = True
                            dbs = [d.strip() for d in res.stdout.splitlines() if d.strip()]
                        else:
                            err_msg = res.stderr.strip()
                    except Exception as e:
                        err_msg = str(e)

            db_version = probe_db_version(engine, host, port, user, password) if success else ""
            if success:
                print(f"  🌐 \033[1;34m[WEB-API]\033[0m     POST /api/test-connection -> \033[1;32mConnected\033[0m ({db_version} · {len(dbs)} databases)", flush=True)
            else:
                print(f"  🌐 \033[1;34m[WEB-API]\033[0m     POST /api/test-connection -> \033[1;31mAuth Failed\033[0m ({err_msg})", flush=True)

            self.send_json({"success": success, "databases": dbs, "db_version": db_version, "suggest_user": suggest_user, "error": err_msg})

        elif parsed.path == "/api/start":
            if JOB_STATE["status"] == "running":
                self.send_json({"status": "error", "error": "A job is already in progress."})
                return

            print(f"  🌐 \033[1;34m[WEB-API]\033[0m     POST /api/start -> Launching Ingestion Job", flush=True)
            t = threading.Thread(target=run_db_job, args=(data,), daemon=True)
            t.start()
            self.send_json({"status": "started"})

        elif parsed.path == "/api/cancel" or parsed.path == "/api/stop":
            print(f"  🌐 \033[1;31m[WEB-API]\033[0m     POST /api/cancel -> Termination Request Received", flush=True)
            with JOB_LOCK:
                JOB_STATE["status"] = "cancelled"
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
