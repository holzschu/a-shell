# Cài đặt bootstrap a-Shell trên iPhone / iPad

Cloud/CI **không** cài được app iOS. Các bước dưới đây chạy **trên thiết bị**, trong app **a-Shell đầy đủ**.

## Lưu ý đường dẫn (`HOME` = Documents)

Trong a-Shell, `$HOME` đã trỏ tới thư mục **Documents** của app.

- Dùng: `~/bootstrap/scripts` (ví dụ `cd ~/bootstrap/scripts` rồi `sh setup.sh`)
- **Không** dùng: `~/Documents/bootstrap/...` (sẽ thành Documents/Documents/…)

Gói `ashell-bootstrap-kit.zip` chứa các file ở **gốc ZIP** (không có thư mục con):

`setup.sh`, `healthcheck.sh`, `run-task.sh`, `echo-json-demo.py`, `secrets-smoke.py`, `install-wasm.sh`, `packages.conf`

Giải nén chúng vào `~/bootstrap/scripts` trước khi chạy.

---

## Cách 1 — Safari tải ZIP

1. Trên iPhone, mở Safari → tải `ashell-bootstrap-kit.zip` (từ GitHub Release / raw file / link chia sẻ).
2. Mở **Files** → tìm file ZIP vừa tải → **Uncompress**.
3. Di chuyển 6 file giải nén vào **On My iPhone → a-Shell → bootstrap → scripts**  
   (tạo thư mục `bootstrap/scripts` nếu chưa có).
4. Mở a-Shell:

```sh
mkdir -p ~/bootstrap/scripts
cd ~/bootstrap/scripts
ls
sh setup.sh
sh healthcheck.sh
```

---

## Cách 2 — Shortcuts (Phím tắt)

1. Copy / tải `ashell-bootstrap-kit.zip` vào Files (iCloud hoặc On My iPhone).
2. Tạo Shortcut:
   - **Get File** → chọn ZIP  
   - **Extract Archive** (hoặc lưu rồi giải nén trong Files)  
   - **Save File** / di chuyển kết quả vào `On My iPhone/a-Shell/bootstrap/scripts`
3. Hoặc dùng action **Execute Command** (a-Shell) sau khi file đã nằm đúng chỗ:

```sh
cd ~/bootstrap/scripts && sh setup.sh
```

4. Kiểm tra:

```sh
cd ~/bootstrap/scripts && sh healthcheck.sh
```

---

## Cách 3 — USB File Sharing (Finder / iTunes)

1. Cắm iPhone vào Mac → mở **Finder** (hoặc iTunes trên Windows) → chọn thiết bị → **Files** → **a-Shell**.
2. Kéo `ashell-bootstrap-kit.zip` vào vùng File Sharing của a-Shell (Documents).
3. Trên iPhone, mở **Files → On My iPhone → a-Shell**, giải nén ZIP, sắp xếp 6 file vào `bootstrap/scripts`.
4. Trong a-Shell:

```sh
cd ~/bootstrap/scripts
sh setup.sh
sh healthcheck.sh
```

---

## Cách 4 — Email / AirDrop

1. Gửi `ashell-bootstrap-kit.zip` cho chính bạn (Mail) hoặc AirDrop từ Mac/thiết bị khác.
2. Mở file đính kèm → **Save to Files** → chọn **On My iPhone → a-Shell**.
3. Giải nén và đưa 6 file vào `bootstrap/scripts`.
4. Chạy:

```sh
cd ~/bootstrap/scripts
sh setup.sh
sh healthcheck.sh
```

---

## Sau khi cài

- Chạy lại kiểm tra: `cd ~/bootstrap/scripts && sh healthcheck.sh` → dòng cuối `READY`
- **Giai đoạn 6 (Shortcuts):** phím tắt mới → Execute Command → `run-task json-demo`, **Keep Open** tắt → Show Result / Quick Look → **pass** = đúng một dòng JSON sạch
- **Giai đoạn 7 (Secrets):** `cp ~/.secrets.env.example ~/.secrets.env` → thêm `export TELEGRAM_TOKEN="..."` → `. ~/.profile` → `run-task secrets-smoke` → JSON `keys.*.true/false` **không** in giá trị token
- **Giai đoạn 8 (Windows Relay):** workstream **tách riêng** (`scripts/windows-relay`) — không cần để đóng Tier A
- Chi tiết phase / checklist: xem [`README.md`](README.md)
