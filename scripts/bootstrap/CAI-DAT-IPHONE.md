# Cài đặt bootstrap a-Shell trên iPhone / iPad

Cloud/CI **không** cài được app iOS. Các bước dưới đây chạy **trên thiết bị**, trong app **a-Shell đầy đủ**.

**Bootstrap kit:** v1.2.3

## Lưu ý đường dẫn (cwd + `$HOME`)

`setup.sh` cài helpers vào `$BIN_DIR` (thường `$HOME/bin` khi `$HOME` = Documents).

- Trong thư mục **bootstrap** (prompt `[bootstrap]$`): dùng `sh ./healthcheck.sh` hoặc `sh ../bin/healthcheck`.
- **Không** chạy `Documents/bin/...` từ trong bootstrap — path tương đối thành `bootstrap/Documents/bin` (sai). `Documents/bin/...` chỉ đúng sau `cd "$HOME"` khi `$HOME` chưa phải Documents.
- Một số session để `$HOME` = `Application/<UUID>/` → `ls ~/bin` fail; dùng absolute path setup in ra.

Kit ZIP chứa các file ở **gốc ZIP** (không có thư mục con):

`setup.sh`, `healthcheck.sh`, `run-task.sh`, `echo-json-demo.py`, `secrets-smoke.py`, `install-wasm.sh`, `packages.conf`

Giải nén vào `Documents/bootstrap/scripts` **hoặc** cwd rồi chạy `sh setup.sh` tại chỗ.

---

## Cách 1 — Safari tải ZIP

1. Trên iPhone, mở Safari → tải `ashell-bootstrap-kit.zip` (từ GitHub Release / raw file / link chia sẻ).
2. Mở **Files** → tìm file ZIP vừa tải → **Uncompress**.
3. Di chuyển các file giải nén vào **On My iPhone → a-Shell → bootstrap → scripts**  
   (tạo thư mục `bootstrap/scripts` nếu chưa có).
4. Mở a-Shell:

```sh
# Từ cwd dưới Documents (hoặc đã cd vào bootstrap/scripts):
sh setup.sh
```

Sau setup, **đừng** kỳ vọng `healthcheck` / `~/bin` — xem [Sau khi cài](#sau-khi-cài).

---

## Cách 2 — Shortcuts (Phím tắt)

1. Copy / tải `ashell-bootstrap-kit.zip` vào Files (iCloud hoặc On My iPhone).
2. Tạo Shortcut:
   - **Get File** → chọn ZIP  
   - **Extract Archive** (hoặc lưu rồi giải nén trong Files)  
   - **Save File** / di chuyển kết quả vào `On My iPhone/a-Shell/bootstrap/scripts`
3. Hoặc dùng action **Execute Command** (a-Shell) sau khi file đã nằm đúng chỗ:

```sh
sh setup.sh
```

4. Kiểm tra bằng absolute / relative path — xem bên dưới.

---

## Cách 3 — USB File Sharing (Finder / iTunes)

1. Cắm iPhone vào Mac → mở **Finder** (hoặc iTunes trên Windows) → chọn thiết bị → **Files** → **a-Shell**.
2. Kéo `ashell-bootstrap-kit.zip` vào vùng File Sharing của a-Shell (Documents).
3. Trên iPhone, mở **Files → On My iPhone → a-Shell**, giải nén ZIP, sắp xếp file vào `bootstrap/scripts`.
4. Trong a-Shell: `sh setup.sh` (từ thư mục kit).

---

## Cách 4 — Email / AirDrop

1. Gửi `ashell-bootstrap-kit.zip` cho chính bạn (Mail) hoặc AirDrop từ Mac/thiết bị khác.
2. Mở file đính kèm → **Save to Files** → chọn **On My iPhone → a-Shell**.
3. Giải nén và đưa file vào `bootstrap/scripts` (hoặc cwd rồi `sh setup.sh`).
4. Chạy `sh setup.sh`.

---

## Sau khi cài

### Healthcheck (từ `[bootstrap]$`)

```sh
sh ./healthcheck.sh          # ưu tiên — chạy được ngay từ kit
sh ../bin/healthcheck        # sau khi helpers đã vào ~/bin
# SAI tại cwd bootstrap:  sh Documents/bin/healthcheck
```

Hoặc absolute one-liner cuối setup (`$BIN_DIR/healthcheck`). Kỳ vọng dòng cuối: `READY`.

### Incomplete setup

Nếu healthcheck báo INFO *missing ASHELL_BOOTSTRAP*, *install-wasm missing*, hoặc không có secrets example:

```sh
SETUP_FORCE=1 sh ./setup.sh
sh ./healthcheck.sh
```

### Nếu `. ~/.profile` lỗi

Một số session ash báo `.: command not found`. **Bỏ qua** — dùng `sh ./healthcheck.sh` / absolute `$BIN_DIR` / cửa sổ mới.

### Tiếp theo (Tier A)

- **Giai đoạn 6 (Shortcuts):** Execute Command → `run-task json-demo`, **Keep Open** tắt → **pass** = một dòng JSON sạch
- **Giai đoạn 7 (Secrets):** `cp ~/.secrets.env.example ~/.secrets.env` (khi `$HOME` = Documents) → cửa sổ mới / PATH → `run-task secrets-smoke`
- **Giai đoạn 8 (Windows Relay):** workstream **tách riêng** — không cần để đóng Tier A. Toolkit: [`../windows-relay/README.md`](../windows-relay/README.md).
  - `Enable-AShellRelayLan.sh` **chỉ ghi** Documents `.relay.json` (`bind 0.0.0.0`, `mutualTLS false`) — **không** gọi builtin `relay` trong `sh` (`relay: not found`).
  - Sau script, gõ tương tác: `relay on` / `relay status`.
  - Windows: tham số **`-HostAddress`** (không `-HostIp`); `Test-NetConnection IP -Port 8765`; token dễ nhầm `0`/`O`; Files ẩn file `.` → đổi tên khi Share.
- Chi tiết: [`README.md`](README.md)
