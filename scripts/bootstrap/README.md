# a-Shell bootstrap (Phases 1–5)

Turn **full a-Shell** into a reproducible automation station: bookmarks, `pkg`/`pip`, `.profile`, Shortcuts stdout contract, healthcheck + one-shot `setup.sh`.

**Version:** 1.1.0 (device-hardened)

**References (priority):**

- [holzschu/a-shell](https://github.com/holzschu/a-shell) / this fork  
- [holzschu/a-Shell-commands](https://github.com/holzschu/a-Shell-commands) (`pkg`)  
- [holzschu/ios_system](https://github.com/holzschu/ios_system)  
- Optional Windows remote: [`../windows-relay/README.md`](../windows-relay/README.md)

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
| `install-wasm.sh` | Install / list / remove WASI `.wasm` into `~/bin` |
| `templates/profile` | `.profile` fragment |

### v1.1 device fixes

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
# Nếu đã copy cả thư mục bootstrap vào ~/Documents/bootstrap:
cd ~/Documents/bootstrap
sh setup.sh

# Gói lớn tùy chọn (llvm / texlive / jupyter):
SETUP_OPTIONAL=1 sh setup.sh

# Chỉ helpers / profile (không pkg/pip):
SETUP_SKIP_PACKAGES=1 sh setup.sh

# Thay block ASHELL_BOOTSTRAP đã có:
SETUP_FORCE=1 sh setup.sh
```

`setup.sh` sẽ:

- `mkdir -p ~/bin ~/workspace ~/shortcuts`
- `pkg install` các gói trong `packages.conf` **nếu có trên server list** (bỏ qua nếu đã có trong `~/.pkg`)
- `python3 -m pip install -U …` (pure Python / wheel sẵn có)
- Cài `healthcheck`, `run-task`, `echo-json-demo.py`, `install-wasm` vào `~/bin`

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

`setup.sh` ghi block `ASHELL_BOOTSTRAP` vào `~/Documents/.profile`:

- `PATH="$HOME/bin:$PATH"`
- nạp `~/.secrets.env` nếu có
- `jump workspace` khi `showmarks` có dòng `~workspace:`

```sh
cp ~/Documents/.secrets.env.example ~/Documents/.secrets.env
# sửa token — không commit file này
chmod +x ~/bin/*
```

Mở cửa sổ a-Shell mới để nạp `.profile`, hoặc: `. ~/.profile`

---

## Giai đoạn 4 — Shortcuts & callback

**Execute Command** (Khuyến nghị: không giữ app mở / silent khi action hỗ trợ):

| Mục đích | Lệnh |
| --- | --- |
| Smoke | `run-task demo` |
| JSON cho biến đầu ra Shortcut | `run-task json-demo` |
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

1. In sạch **một dòng JSON** ra **stdout** → Shortcut hứng output (`json-demo` bỏ stderr, lấy dòng `{…` cuối).  
2. Dữ liệu lớn → `pbcopy` hoặc ghi file trong thư mục đã `pickFolder`.  
3. Bước tiếp → `shortcuts://x-callback-url/...`.

---

## Giai đoạn 5 — Healthcheck & đóng gói

```sh
healthcheck
# hoặc
sh ~/bin/healthcheck.sh
```

Kỳ vọng dòng cuối: `READY`.

### Bootstrap một lệnh trên máy mới

Sau khi branch này có trên GitHub (thay `BRANCH`/`RAW`):

```sh
curl -fsSL https://raw.githubusercontent.com/hongsinhmediacompany-coder/a-shell/BRANCH/scripts/bootstrap/setup.sh -o ~/tmp/setup.sh
# Kèm packages.conf + helpers: clone/copy cả thư mục bootstrap, rồi:
cd ~/Documents/bootstrap && sh setup.sh
```

`curl | sh` chỉ với `setup.sh` vẫn chạy được (defaults nhúng + healthcheck / install-wasm tối thiểu); **nên copy cả thư mục** để có `packages.conf` / `run-task` / demo Python đầy đủ.

---

## Checklist nhanh

1. [ ] Full a-Shell đã cài  
2. [ ] `pickFolder` + bookmark `workspace` (`showmarks` → `~workspace: …`)  
3. [ ] Local Network + Shortcuts Execute Command  
4. [ ] `sh setup.sh` → `healthcheck` → `READY`  
5. [ ] Shortcut chạy `run-task json-demo` nhận **một** dòng JSON  
6. [ ] (Tuỳ chọn) `install-wasm` / `run-task wasm-list`  
7. [ ] (Tuỳ chọn) Windows relay — `scripts/windows-relay`  

## Giới hạn trung thực

- Không jailbreak; sandbox iOS vẫn áp dụng.  
- `pip` chủ yếu pure Python.  
- Shortcuts “In Extension” chỉ subset lệnh nhẹ; lệnh nặng cần **In App**.  
- End-to-end trên thiết bị thật vẫn do bạn xác nhận — môi trường cloud không chạy được app iOS.
