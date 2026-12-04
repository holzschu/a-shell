# a-Shell bootstrap (Phases 1–7 / Tier A)

Turn **full a-Shell** into a reproducible automation station: bookmarks, `pkg`/`pip`, `.profile`, Shortcuts stdout contract, secrets via env, healthcheck + one-shot `setup.sh`.

**Version:** 1.2.3 (Tier A + cwd-aware healthcheck paths)

**References (priority):**

- [holzschu/a-shell](https://github.com/holzschu/a-shell) / this fork  
- [holzschu/a-Shell-commands](https://github.com/holzschu/a-Shell-commands) (`pkg`)  
- [holzschu/ios_system](https://github.com/holzschu/ios_system)  
- Optional Windows remote (**G8 relay**): [`../windows-relay/README.md`](../windows-relay/README.md)  
- Optional Windows **local** run-task (+ dual Local|Phone) and local HTTP `POST /run` listener: [`../windows-host/README.md`](../windows-host/README.md)

> Cloud/CI cannot install the iOS app. Run these steps **on the iPhone/iPad**.

**iPhone install alternatives:** [`CAI-DAT-IPHONE.md`](CAI-DAT-IPHONE.md) (Safari ZIP / Shortcuts / USB / AirDrop) and the single-file kit [`ashell-bootstrap-kit.zip`](ashell-bootstrap-kit.zip).

## Files

| File | Role |
| --- | --- |
| `setup.sh` | Phases 2–3 installer (+ Phase 1 reminders) |
| `packages.conf` | Default `pkg` + `pip` lists (verified against upstream `list`) |
| `healthcheck.sh` | Phase 5 readiness probe |
| `run-task.sh` | Phase 4 Shortcut entrypoint |
| `echo-json-demo.py` | Clean single-line JSON stdout demo |
| `secrets-smoke.py` | Phase 7: presence-only JSON for known secret keys (no values) |
| `install-wasm.sh` | Install / list / remove WASI `.wasm` into `~/bin` |
| `templates/profile` | `.profile` fragment |

### v1.1–1.2.3 device fixes / Tier A

| Issue on real a-Shell | Fix |
| --- | --- |
| `set -e` aborts on probe misses / ash quirks | `set -u` only in setup + healthcheck |
| `[ -d ] && assign` under `set -e` | `if` / `fi` for Documents HOME remap |
| `pip` not always a binary | Accept `python3 -m pip` |
| `curl -I` / HEAD flaky | `curl -fsS -o /dev/null` GET |
| `showmarks` prints `~name: /path` | Match `~workspace:` (not bare `workspace`) |
| Re-running setup duplicates profile / reinstalls pkgs | Idempotent: skip `~/.pkg` hits; replace block only with `SETUP_FORCE=1` |
| `dirname --` / `find -exec` gaps on ash | `${0%/*}` + for-loop `chmod` |
| Shortcuts capture platform noise | `echo-json-demo` one JSON line; `json-demo` takes last `{…` line, stderr discarded |
| WASI binaries awkward to manage | `install-wasm` helper + `run-task wasm-list` |
| Secrets example missing Telegram | `TELEGRAM_TOKEN` in `.secrets.env.example`; `run-task secrets-smoke` |
| `healthcheck: command not found` / `ls ~/bin` → No such file | Setup installs to `$HOME/bin` when `$HOME` is Documents (`$BIN_DIR`). Prefer printed absolute path, or from bootstrap dir: `sh ./healthcheck.sh` / `sh ../bin/healthcheck` |
| `ls Documents/bin` from `[bootstrap]$` fails | Relative `Documents/bin` = `bootstrap/Documents/bin` (wrong). Use `../bin/…` or `cd "$HOME"` first, then `bin/…` / `Documents/bin/…` only from HOME root when HOME ≠ Documents |
| Incomplete setup (INFO missing ASHELL_BOOTSTRAP / install-wasm) | `SETUP_FORCE=1 sh ./setup.sh` then re-run healthcheck |
| `. ./.profile` → `.: command not found` | Prefer absolute `$BIN_DIR/healthcheck` / export PATH / new window; do not rely on `source` (not assumed on ash) |

Env knobs: `SETUP_FORCE=1`, `SETUP_OPTIONAL=1`, `SETUP_SKIP_PACKAGES=1`.

---

## Giai đoạn 1 — Nền tảng & quyền (thủ công trên thiết bị)

1. **App Store:** cài **a-Shell đầy đủ** (không dùng mini) — cần Clang/Python/TeX/ffmpeg native.  
2. Mở a-Shell → tạo thư mục trên **iCloud Drive** hoặc **Trên iPhone**, ví dụ `a-Shell-Workspace`.  
3. Trong a-Shell:
   ```sh
   pickFolder
   # chọn a-Shell-Workspace
   bookmark
   renamemark <tên-cũ> workspace    # nếu cần đổi tên bookmark
   showmarks
   ```
4. **Cài đặt iOS → a-Shell:** bật **Local Network** nếu dùng relay/API LAN.  
5. **Phím tắt (Shortcuts):** thêm action **Execute Command** (a-Shell) — xác nhận action hiện ra.  
6. Files tạo bởi Shortcuts nằm ở `~shortcuts` / `$SHORTCUTS` (README a-Shell).

---

## Giai đoạn 2 — Nạp gói & trình thông dịch

Trên iPhone (có mạng), copy thư mục `scripts/bootstrap` vào Documents **hoặc** chạy raw sau khi merge:

```sh
# Setup luôn ghi helpers vào Documents/bin (không phụ thuộc $HOME).
# $HOME đôi khi là Application/<UUID> — đừng tin ~/bin.
# Nếu kit đã giải nén ở cwd (thấy setup.sh), chạy tại chỗ:
sh setup.sh
# hoặc (khi thư mục tồn tại dưới Documents):
#   cd Documents/bootstrap/scripts && sh setup.sh

# Gói lớn tùy chọn (llvm / texlive / jupyter):
SETUP_OPTIONAL=1 sh setup.sh

# Chỉ helpers / profile (không pkg/pip):
SETUP_SKIP_PACKAGES=1 sh setup.sh

# Thay block ASHELL_BOOTSTRAP đã có:
SETUP_FORCE=1 sh setup.sh
```

`setup.sh` sẽ:

- `mkdir -p` **Documents**/`bin` `workspace` `shortcuts` (qua biến `DOCS` / `$BIN_DIR`)
- `pkg install` các gói trong `packages.conf` **nếu có trên server list** (bỏ qua nếu đã cài)
- `python3 -m pip install -U …` (pure Python / wheel sẵn có)
- Cài `healthcheck`, `run-task`, `echo-json-demo.py`, `secrets-smoke.py`, `install-wasm` vào **Documents/bin**

### Gói thực tế (không bịa tên)

Upstream `a-Shell-commands` **có** (trích): `yq`, `json2csv`, `git`, `rg`, `zip`, `xz`, `sqlite3`, `pandoc`, `shellcheck`, `coreutils`, `llvm-22`, …

**Không có trên list pkg** (đừng kỳ vọng `pkg install`):

| Muốn | Thay bằng |
| --- | --- |
| `jq` | `yq` / `python3 -m json.tool` / `json2csv` |
| `gh` | `curl` + token / `httpx` |
| `youtube-dl` | `pip install yt-dlp` |
| `ffmpeg` | đã có trong **full** a-Shell (native) |

### WASM (`install-wasm`)

```sh
install-wasm install ./mytool.wasm
install-wasm list
install-wasm remove mytool.wasm
# hoặc: run-task wasm-list
```

a-Shell chạy `~/bin/*.wasm` qua WASI host khi gọi basename trên PATH.

---

## Giai đoạn 3 — `.profile` & PATH

`setup.sh` ghi block `ASHELL_BOOTSTRAP` vào **Documents** `/.profile` (đường dẫn cài = `$DOCS/.profile`, thường `…/Documents/.profile` — **không** giả định bằng `$HOME/.profile`).

- Profile fragment vẫn export `PATH="$HOME/bin:$PATH"` (hữu ích khi session mới map `$HOME` → Documents)
- nạp secrets nếu có dưới Documents
- `jump workspace` khi `showmarks` có dòng `~workspace:`

```sh
# Secrets / chmod dưới HOME khi HOME=Documents (thường đúng trên device):
cp ~/.secrets.env.example ~/.secrets.env
chmod +x ~/bin/*
# Nếu đang ở [bootstrap]$: dùng ../bin hoặc cd "$HOME" trước — đừng Documents/bin từ cwd bootstrap
```

### Nạp PATH sau `setup.sh` (quan trọng trên thiết bị)

Cuối `setup.sh` in đường dẫn tuyệt đối (`$BIN_DIR/healthcheck`) và cảnh báo nếu `$HOME/bin` ≠ `$BIN_DIR`.

**Trong thư mục bootstrap** (prompt `[bootstrap]$` — cwd = `…/Documents/bootstrap`):

```sh
sh ./healthcheck.sh          # luôn OK nếu kit còn healthcheck.sh
sh ../bin/healthcheck        # sau khi setup đã copy helpers vào ~/bin
# SAI từ cwd này:  ls Documents/bin  /  sh Documents/bin/healthcheck
#   → thành bootstrap/Documents/bin (không tồn tại)
# Documents/bin/... chỉ đúng sau:  cd "$HOME"  khi $HOME chưa phải Documents
```

**Ưu tiên khác:** absolute path setup vừa in, hoặc `export PATH="$BIN_DIR:$PATH"` rồi `healthcheck`, hoặc cửa sổ a-Shell mới.

**Incomplete setup:** healthcheck INFO *missing ASHELL_BOOTSTRAP* / *install-wasm missing* / no secrets example →:

```sh
SETUP_FORCE=1 sh ./setup.sh
sh ./healthcheck.sh
```

Nếu `. ~/.profile` báo `.: command not found`, **bỏ qua** — dùng absolute / `./healthcheck.sh` / cửa sổ mới.

---

## Giai đoạn 4 — Shortcuts & callback

**Execute Command** (Khuyến nghị: không giữ app mở / silent khi action hỗ trợ):

| Mục đích | Lệnh |
| --- | --- |
| Smoke | `run-task demo` |
| JSON cho biến đầu ra Shortcut | `run-task json-demo` |
| Secrets presence (không in giá trị) | `run-task secrets-smoke` |
| Health | `run-task health` |
| WASM list | `run-task wasm-list` |
| Arbitrary | `run-task sh 'python3 -c "print(1)"'` |
| Clipboard | `run-task clipboard 'text…'` hoặc pipe |

URL scheme (mở app chạy lệnh): `ashell://run-task%20demo` (theo handler `ashell://…` trong app).

Callback ngược sau script:

```sh
RUN_CALLBACK=1 CALLBACK_SHORTCUT=TenShortcut run-task demo
# hoặc cuối script: open "shortcuts://x-callback-url/run-shortcut?name=TenShortcut"
```

**Output contract**

1. In sạch **một dòng JSON** ra **stdout** → Shortcut hứng output (`json-demo` / `secrets-smoke` bỏ stderr, lấy dòng `{…` cuối).  
2. Dữ liệu lớn → `pbcopy` hoặc ghi file trong thư mục đã `pickFolder`.  
3. Bước tiếp → `shortcuts://x-callback-url/...`.

---

## Giai đoạn 5 — Healthcheck & đóng gói

```sh
# Từ [bootstrap]$:
sh ./healthcheck.sh
sh ../bin/healthcheck
# Absolute one-liner cuối setup ($BIN_DIR/healthcheck) cũng OK
```

Kỳ vọng dòng cuối: `READY`.

### Troubleshooting — `healthcheck: command not found` / wrong relative path / incomplete setup

1. Từ **bootstrap dir**: `sh ./healthcheck.sh` hoặc `sh ../bin/healthcheck` — **không** `Documents/bin/...` (cwd-relative sai).  
2. `Documents/bin/...` chỉ dùng sau `cd "$HOME"` khi `$HOME` chưa phải Documents. Khi `$HOME` đã là Documents, dùng `~/bin/...` hoặc `../bin/...` từ bootstrap.  
3. Absolute path cuối setup / `export PATH="$BIN_DIR:$PATH"` / cửa sổ mới.  
4. INFO missing **ASHELL_BOOTSTRAP** / **install-wasm** / no secrets example → `SETUP_FORCE=1 sh ./setup.sh` rồi healthcheck lại.  
5. Nếu `. ~/.profile` lỗi `.: command not found` → bỏ qua (không dựa vào `source`).

### Bootstrap một lệnh trên máy mới

Sau khi branch này có trên GitHub (thay `BRANCH`/`RAW`):

```sh
curl -fsSL https://raw.githubusercontent.com/hongsinhmediacompany-coder/a-shell/BRANCH/scripts/bootstrap/setup.sh -o ~/tmp/setup.sh
# Kèm packages.conf + helpers: clone/copy cả thư mục bootstrap, rồi:
cd ~/bootstrap/scripts && sh setup.sh
```

`curl | sh` chỉ với `setup.sh` vẫn chạy được (defaults nhúng + healthcheck / install-wasm tối thiểu); **nên copy cả thư mục** để có `packages.conf` / `run-task` / demo Python đầy đủ.

---

## Giai đoạn 6 — Shortcuts nghiệm thu (Tier A)

**Mục tiêu:** Execute Command nhận lệnh ngoài và trả **một** dòng JSON sạch.

### Checklist nghiệm thu G6

1. [ ] Shortcuts → phím tắt mới → action **Execute Command** (a-Shell).  
2. [ ] Lệnh: `run-task json-demo` — **Keep Open** tắt.  
3. [ ] Thêm Show Result / Quick Look để xem stdout.  
4. [ ] **Pass:** app mở chớp rồi đóng; đúng **một** dòng JSON (`ok`, `task` kiểu `echo-json-demo` / `json-demo`); không lẫn log nền / stderr.  
5. [ ] **Fail →** từ bootstrap: `sh ./healthcheck.sh` / `sh ../bin/healthcheck` → `READY` (incomplete → `SETUP_FORCE=1 sh ./setup.sh`); PATH có `run-task`; thử `run-task demo` / `run-task health`.

Map checklist cũ: mục “Shortcut chạy `run-task json-demo` nhận một dòng JSON” → **Giai đoạn 6**.

---

## Giai đoạn 7 — Secrets qua `~/.secrets.env` (Tier A)

**Mục tiêu:** Token chỉ qua env; script không hardcode; không dán secret vào Shortcut.

### Checklist nghiệm thu G7

1. [ ] Copy secrets example **dưới Documents** (vd. `cp Documents/.secrets.env.example Documents/.secrets.env`). `$HOME` có thể ≠ Documents — đừng mù quáng dùng `~/…` nếu `ls` fail.  
2. [ ] Thêm ví dụ: `export TELEGRAM_TOKEN="..."` (và key khác nếu cần: `OPENAI_API_KEY`, `GITHUB_TOKEN`, `RELAY_TOKEN`).  
3. [ ] Mở cửa sổ a-Shell mới **hoặc** `export PATH="…/Documents/bin:$PATH"`. Nếu `. ~/.profile` báo `.: command not found`, bỏ qua.  
4. [ ] `run-task secrets-smoke` → một dòng JSON với `keys.TELEGRAM_TOKEN: true/false` (và các key khác) — **không** in giá trị token.  
5. [ ] (Tuỳ chọn) `python3 -c "import os; print(bool(os.environ.get('TELEGRAM_TOKEN')))"` → `True` khi đã set.  
6. [ ] **Pass:** `.profile` bootstrap nạp `.secrets.env`; `os.environ.get(...)` thấy giá trị; file secrets không commit / không dán vào Shortcut.  
7. [ ] **Fail →** kiểm tra file tại **Documents** `/.secrets.env`; block `ASHELL_BOOTSTRAP` trong Documents `/.profile`; re-run `SETUP_FORCE=1 sh setup.sh` nếu thiếu `secrets-smoke.py`.

Map checklist cũ: mục secrets / `.secrets.env` → **Giai đoạn 7**.

**Đóng Tier A:** G6 pass + G7 pass (+ `healthcheck` = `READY` như nền).

---

## Giai đoạn 8 — Windows Relay (**không** thuộc Tier A)

**Workstream riêng** tại [`scripts/windows-relay/`](../windows-relay/). Cần LAN, certs, PC client; **không** bắt buộc để đóng Tier A / phases 6–7.

Giữ queued / tách khỏi checklist đóng Tier A. Chỉ mở khi bạn yêu cầu nghiệm thu relay E2E.

**Pitfalls (device acceptance):**

- `relay` là **builtin** a-Shell — không chạy trong `sh` (`relay: not found`). `Enable-AShellRelayLan.sh` chỉ ghi Documents `.relay.json`; gõ `relay on` / `relay status` trên prompt tương tác.
- `$HOME` đôi khi ngoài Documents → đừng ghi `~/.relay.json` mù quáng; `cd` Documents, dùng path tương đối.
- Windows: **`-HostAddress`** (không `-HostIp`); `Test-NetConnection <IP> -Port 8765` trước Invoke; token OCR dễ nhầm `0`↔`O`; Files ẩn dotfile → `cp .relay-cert.pem enable/relay-cert.pem` rồi Share.

---

## Checklist nhanh (map giai đoạn)

| # | Mục | Giai đoạn |
| --- | --- | --- |
| 1 | [ ] Full a-Shell đã cài | 1 |
| 2 | [ ] `pickFolder` + bookmark `workspace` (`showmarks` → `~workspace: …`) | 1 |
| 3 | [ ] Local Network + Shortcuts Execute Command | 1 |
| 4 | [ ] `sh setup.sh` → `sh ./healthcheck.sh` / `sh ../bin/healthcheck` → `READY` | 2–5 |
| 5 | [ ] Shortcut: `run-task json-demo`, Keep Open off → **một** dòng JSON | **6** |
| 6 | [ ] `~/.secrets.env` + `run-task secrets-smoke` (presence only) | **7** |
| 7 | [ ] (Tuỳ chọn) `install-wasm` / `run-task wasm-list` | 2 / 4 |
| 8 | [ ] (**Tách / queued**) Windows relay — `scripts/windows-relay` | **8** (không đóng Tier A) |

## Giới hạn trung thực

- Không jailbreak; sandbox iOS vẫn áp dụng.  
- `pip` chủ yếu pure Python.  
- Shortcuts “In Extension” chỉ subset lệnh nhẹ; lệnh nặng cần **In App**.  
- End-to-end trên thiết bị thật vẫn do bạn xác nhận — môi trường cloud không chạy được app iOS.  
- Giai đoạn 8 / Windows Relay là workstream riêng, không gộp vào đóng Tier A.
