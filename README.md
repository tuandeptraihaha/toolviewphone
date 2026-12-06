# PhoneView iOS — Điều Khiển iPhone & Đẩy Video Hàng Loạt (Sileo + Python)

Bộ công cụ gồm 2 phần:
1. **`ios-tweak/`**: Mã nguồn tweak + daemon (`phoneviewd`) + app companion (`PhoneView.app`) build thành file `.deb` cài qua **Sileo** (hỗ trợ cả **Rootless `/var/jb`** như Dopamine/palera1n và **Rootful** iOS 14–17+), kèm GitHub Actions tự động đóng gói thành **Sileo APT Repo** trên GitHub Pages.
2. **`pc-client/`**: Tool Python (**PyQt6**) chạy trên Windows/macOS/Linux để xem màn hình iPhone thời gian thực, điều khiển chuột/phím, xem lưới nhiều máy và đẩy **1 hoặc nhiều video cùng lúc** thẳng vào **Ảnh (Camera Roll)** trên iPhone.

---

## Phần 1: Đưa lên GitHub & Cài qua Sileo

1. Repository GitHub: `https://github.com/tuandeptraihaha/toolviewphone` (nhánh `main`).
2. Vào **GitHub Repo → Settings → Pages**, mục **Source** chọn **GitHub Actions**.
3. Workflow `.github/workflows/build-sileo.yml` sẽ tự chạy, biên dịch bằng Theos + iOS 16.5 SDK ra 2 bản `.deb` (`iphoneos-arm64` rootless và `iphoneos-arm` rootful) và publish APT repo lên `https://tuandeptraihaha.github.io/toolviewphone/`.
4. Trên iPhone đã jailbreak:
   - Mở **Sileo** → tab **Sources** → bấm `+` → nhập `https://tuandeptraihaha.github.io/toolviewphone/` (hoặc mở link đó trên Safari và bấm **Add to Sileo**).
   - Tìm gói **PhoneView Remote & Video Push** và cài đặt (sau đó Respring nếu được yêu cầu).
   - Mở app **PhoneView** trên màn hình chính để xem IP Wi-Fi, kiểm tra trạng thái `Daemon: ONLINE (Port 27183)` và cấp quyền **Grant Photos Access** (lần đầu).

---

## Phần 2: Chạy Tool Python trên Máy Tính

### Cài thư viện (nếu chưa có)
```bash
cd pc-client
pip install -r requirements.txt
```

### Khởi chạy giao diện điều khiển
```bash
python pc-client/main.py
```

### Tính năng chính
- **Kết nối USB trực tiếp (`usbmuxd`)**: Hỗ trợ cắm cáp trực tiếp qua Apple Mobile Device Service (`127.0.0.1:27015` trên Windows khi đã cài iTunes/Apple Devices) mà không cần chạy `iproxy` rời.
- **Kết nối Wi-Fi / LAN**: Bấm **Tìm LAN** để tự quét iPhone trong mạng hoặc nhập IP hiển thị trên app `PhoneView` (cổng `27183`).
- **Điều khiển iPhone từ PC**:
  - Click trái / kéo thả: chạm & vuốt trực tiếp trên màn hình.
  - Cuộn chuột: lướt lên/xuống.
  - Chuột phải hoặc thanh nút bên dưới: `Home`, `Switcher`, `Control Center`, `Lock`, `Wake`, `Vol +`, `Vol -`, chụp ảnh màn hình.
  - Nhập văn bản / dán link trực tiếp sang iPhone.
  - Chế độ **Lưới Nhiều Máy (Grid)** + **Đồng bộ điều khiển tất cả máy**.
- **Đẩy 1 video hoặc nhiều video (Batch Upload)**:
  - Kéo thả 1 file, nhiều file, hoặc cả thư mục video (`.mp4`, `.mov`, `.m4v`, `.mkv`, `.avi`, `.webm`...) vào bảng bên phải.
  - File không phải `.mp4/.mov/.m4v` sẽ tự động được convert sang `.mp4` (H.264/AAC) bằng `PyAV` trước khi gửi.
  - Chọn đẩy lên **Máy đang chọn** hoặc **TẤT CẢ máy đang kết nối**, tự động verify SHA-256 và lưu thẳng vào **Ảnh (Camera Roll)** trên iPhone.

---

## Kiểm thử nhanh không cần iPhone (Mock Mode)

Chạy thử server giả lập iPhone ở terminal 1:
```bash
python pc-client/tools/mock_ios_device.py
```
Mở app chính ở terminal 2 và nhập IP `127.0.0.1` cổng `27183`:
```bash
python pc-client/main.py
```

Hoặc chạy test tự động giao thức & đẩy hàng loạt video:
```bash
python pc-client/tools/test_protocol.py
```
