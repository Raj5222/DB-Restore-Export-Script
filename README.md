# 🗄️ Database Toolkit (`db-toolkit`)

[![Python 3](https://img.shields.io/badge/Language-Python%203%20%2F%20POSIX%20Shell-3776AB.svg?logo=python&logoColor=white)](https://www.python.org/)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-Supported-336791.svg?logo=postgresql&logoColor=white)](https://www.postgresql.org/)
[![MySQL](https://img.shields.io/badge/MySQL-Supported-4479A1.svg?logo=mysql&logoColor=white)](https://www.mysql.com/)
[![MongoDB](https://img.shields.io/badge/MongoDB-Supported-47A248.svg?logo=mongodb&logoColor=white)](https://www.mongodb.com/)
[![Web GUI](https://img.shields.io/badge/Interface-Web%20Dashboard%20%2B%20CLI-06b6d4.svg)](https://tailwindcss.com/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

**Database Toolkit** is a high-speed ingestion cockpit and universal web dashboard for **PostgreSQL**, **MySQL**, and **MongoDB**.

Engineered for extreme data throughput, `db-toolkit` eliminates the complexity of native backup and restore commands (`pg_restore`, `pg_dump`, `mysqldump`, `mongorestore`, `mongodump`). It features hardware-aware auto-tuning, multi-core parallel processing, pre-flight safety validations, and an embedded modern Web Mission Control with real-time SSE telemetry.

---

## ✨ Key Features

- **⚡ Extreme Multi-Core Acceleration**:
  - Automatically allocates 100% of available CPU cores for multi-threaded ingestion.
  - Dynamically calculates RAM buffers (allocating up to 70% of system RAM for parallel index and maintenance work).
  - Utilizes multi-threaded decompression engines (`pigz`, `zstd`) for fast streaming of compressed archives.
  - Bypasses bottlenecking WAL syncs (`synchronous_commit = off`, `fsync = off`) during imports for maximum throughput.

- **🖥️ Embedded Web Dashboard & Cockpit**:
  - Zero-dependency built-in web server with automatic browser launch (`http://localhost:54321+`).
  - Sleek, dark-mode Tailwind UI with instant responsiveness.
  - Real-time 15-FPS Server-Sent Events (SSE) telemetry pipeline.

- **🌐 Universal Multi-Engine Support**:
  - **PostgreSQL**: Native binary integration (`psql`, `pg_restore`, `pg_dump`).
  - **MySQL / MariaDB**: Turbo session initialization (`foreign_key_checks=0`, `unique_checks=0`, `1G` packet buffers).
  - **MongoDB**: Parallel collection streaming (`--numParallelCollections`, `--numInsertionWorkersPerCollection`, `--batchSize=10000`).

- **🔍 Dynamic Dump Manifest Inspector**:
  - Deep pre-inspection of dump manifests (TOC analysis for PostgreSQL, SQL statement scanner, and MongoDB BSON catalog).
  - Calculates proportional weights across schema, data, indexes, and constraints for accurate remaining time ETAs.

- **📊 5-Stage Visual Lifecycle Stepper**:
  - **Stage 1: Schema & DDL** — Tables, Types, Sequences, and Enums.
  - **Stage 2: Table Data** — High-speed parallel row ingestion.
  - **Stage 3: Build Indexes** — Parallel multi-threaded secondary B-Tree indexing.
  - **Stage 4: Attach & Constraints** — Partition linking and Foreign Key validation.
  - **Stage 5: Finalize** — Transaction verification and catalog commit.

- **📡 Live Telemetry & Radar Engine**:
  - Real-time block transfer counter (8KB blocks) and data stream volume (MB/s).
  - Under-The-Hood Engine Radar providing plain-language explanations of active database operations.
  - Live object counters for Tables, Indexes, Partition Attachments, Sequences, and Skipped Cloud Notices.
  - Filterable live terminal stream with category tabs (All, Tables, Indexes, Attachments, Constraints, Notices) and auto-scroll locking.

- **🛡️ Safe Restore & Database Preservation**:
  - **Safe Clean (Preserve)**: Automatically renames existing databases to `_old` (or timestamped) and initializes a clean target database.
  - **Fast Ingest (Direct)**: Imports directly into existing database structures.
  - **Drop & Recreate**: Wipes and rebuilds the target database from scratch.

- **🔑 Zero-Password Peer Authentication**:
  - Automatically leverages local Unix socket peer authentication on PostgreSQL (`postgres` / local OS user).
  - Probes live server versions and fetches active databases with a single click.
  - On-the-fly "+ New DB" database creation.

- **📁 Multi-Folder File Discovery & OS File Picker**:
  - Smart automatic scanning across Current Working Directory, `~/Downloads`, `~/Desktop`, `~/Documents`, and `~`.
  - Native OS File Picker support via `zenity` as well as manual file path entry.

---

## 📂 Supported Formats

| Engine | Restore / Import Formats | Export / Backup Formats |
| :--- | :--- | :--- |
| **PostgreSQL** | Custom Binary (`.dump`), Tar (`.tar`), Plain SQL (`.sql`), Gzipped SQL (`.sql.gz`, `.gz`), Zstandard (`.sql.zst`, `.zst`) | Custom Binary (`.dump`), Plain SQL (`.sql`), Compressed Gzip (`.gz`, `.sql.gz`) |
| **MySQL** | Plain SQL (`.sql`), Gzipped SQL (`.sql.gz`, `.gz`) | Plain SQL (`.sql`), Compressed Gzip (`.sql.gz`, `.gz`) |
| **MongoDB** | Archive (`.archive`, `.archive.gz`, `.gz`), BSON Directory | Archive (`.archive`), BSON Directory Dump |

---

## 🛠️ Prerequisites

`db-toolkit` is a polyglot executable with **zero external Python package dependencies** (uses standard library modules only).

- **Python 3**: Python 3.7+ installed (`python3`).
- **Database Client Binaries** (for the database engines you use):

### PostgreSQL
```bash
sudo apt install postgresql-client  # Ubuntu / Debian
# Requires: psql, pg_restore, pg_dump
```

### MySQL / MariaDB
```bash
sudo apt install mysql-client       # Ubuntu / Debian (or default-mysql-client)
# Requires: mysql, mysqldump
```

### MongoDB
```bash
sudo apt install mongodb-mongosh mongodb-database-tools  # Ubuntu / Debian
# Requires: mongosh (or mongo), mongorestore, mongodump
```

### ⚡ Recommended Performance Boosters (Optional)
```bash
sudo apt install pigz zstd zenity   # Multi-core gzip, Zstandard, and native file dialog
```

---

## 🚀 Installation

### Quick Install (Recommended)

Run the one-line installer in your terminal:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/raj5222/DB-Restore-Export-Script/main/install.sh)
```

#### What does the installer do?
1. **Downloads the Tool**: Fetches the latest `db-toolkit.sh` executable from the `main` branch.
2. **Global Availability**: Installs the binary to `/usr/local/bin/db-toolkit`.
3. **Applies Permissions**: Grants executable permissions (`chmod +x`).
4. **Version Check**: Backs up previous installations and validates system path integration.

### Manual Installation

Alternatively, clone the repository and install manually:

```bash
git clone https://github.com/raj5222/DB-Restore-Export-Script.git
cd DB-Restore-Export-Script
sudo cp db-toolkit.sh /usr/local/bin/db-toolkit
sudo chmod +x /usr/local/bin/db-toolkit
```

---

## 💻 Usage

Start the toolkit from any folder in your terminal:

```bash
db-toolkit
```
*(or run `./db-toolkit.sh` directly from the cloned repository)*

Upon launch:
1. The hardware engine probes available CPU cores, RAM, and database client tools.
2. An embedded HTTP server starts on an open local port (e.g. `http://localhost:54321`).
3. Your default web browser automatically opens the Mission Control Cockpit.
4. Telemetry and live status stream concurrently to both your Web Dashboard and your Terminal.

```text
┌─── 🌐 [SECTION 1: HARDWARE & NETWORK HUD] ──────────────────────────
│  • Hardware Engine:       16 CPU Cores · 32.0 GB RAM · 16 Parallel Workers
│  • Web Dashboard:         http://localhost:54321 (Auto-opening browser...)
│  • SSE Telemetry:         15-FPS Low-Latency Broadcaster Active
│  • Engine Support:        PostgreSQL · MySQL · MongoDB
└─────────────────────────────────────────────────────────────────────
```

---

## 🎯 Step-by-Step Workflow

1. **Select Operation**: Choose **Restore (Import)** 📥 or **Export (Backup)** 📤.
2. **Select Database Engine**: Choose **PostgreSQL** 🐘, **MySQL** 🐬, or **MongoDB** 🍃.
3. **Connection & Authentication**:
   - Enter `Host`, `Port`, `Username`, and `Password` (or leave blank for local peer socket authentication).
   - Click **⚡ Test Connection & Fetch DBs** to verify credentials and list available databases.
4. **Target Database**: Select an existing database or click **+ New DB** to create one on the fly.
5. **Safety Strategy**: Choose **Safe Clean** (renames existing DB to `_old`), **Fast Ingest**, or **Drop & Recreate**.
6. **File Selection**:
   - For **Restore**, pick from scanned files in Current Folder or `~/Downloads`, or click **📁 Browse File...**.
   - For **Export**, specify the target backup file name and location.
7. **Launch & Monitor**:
   - Click **🚀 LAUNCH HIGH-SPEED INGESTION**.
   - Monitor the 5-stage pipeline, under-the-hood engine radar, live throughput rate (MB/s), and filtered log streams.

---

## 🛟 Safe Restore Strategy

Accidental overwrites can cause catastrophic data loss. When restoring into an existing database:

- **🛡️ Safe Clean (Recommended)**: Safely terminates existing connections, renames the current database to `<dbname>_old` (or `<dbname>_YYYYMMDD_HHMMSS`), and initializes a fresh database before importing.
- **⚡ Fast Ingest**: Streams data directly into the active database without dropping or renaming.
- **🗑️ Drop & Recreate**: Automatically drops the existing database and creates a fresh instance.

---

## 📋 Error Classification & Cloud Notice Filtering

During database migrations (especially from cloud environments like AWS RDS, Google Cloud SQL, or Supabase), tools like `pg_restore` often emit harmless role/permission warnings.

`db-toolkit` parses and categorizes output in real time:
- **✅ Object Success**: Tracks tables, indexes, partition attaches, and sequences.
- **⚠️ Skipped Cloud Notices**: Non-fatal notices (e.g. `role "rdsadmin" does not exist`, `already exists`, `permission denied for schema`) are filtered into a dedicated counter without breaking the restore pipeline.
- **❌ Fatal Errors**: Genuine network failures, syntax errors, or corrupted archives are highlighted immediately with actionable error details.

---

## 🤝 Contributing

Contributions, feature requests, and bug reports are welcome!

1. Fork the Project (`https://github.com/raj5222/DB-Restore-Export-Script`)
2. Create your Feature Branch (`git checkout -b feature/MyFeature`)
3. Commit your Changes (`git commit -m 'Add MyFeature'`)
4. Push to the Branch (`git push origin feature/MyFeature`)
5. Open a Pull Request

---

## 📜 License

Distributed under the MIT License. See `LICENSE` for more information.
