<h1 align="center"><picture>
<source media="(prefers-color-scheme: dark)" srcset="docs/images/logo-dark.png">
<img src="docs/images/logo-light.png" width="380" alt="PitoCORE">
</picture></h1>
<p align="center">Điều khiển máy chủ và PC của bạn từ điện thoại hoặc Windows, qua mạng Tailscale riêng.<br>
<a href="README.md">English</a> · <a href="docs/install.vi.md">Hướng dẫn cài</a> · <a href="CHANGELOG.md">Có gì mới</a></p>

## Làm được gì

- **Terminal** sống tiếp khi mất mạng hoặc tắt app, gõ tiếng Việt được, dùng chung giữa các thiết bị.
- **AI**: hai nút lớn Claude và Codex kèm hạn mức còn lại. Trò chuyện với Codex chạy trên máy của bạn theo từng thư mục
  dự án, duyệt từng việc nó xin làm; bật Claude Remote Control để dùng máy từ app Claude; hỏi Codex về một cảnh báo sau
  khi xem lại phần sẽ gửi.
- **File**: duyệt, sửa, tải lên, tải về, thùng rác (Linux). PC Windows chia sẻ thư mục người dùng, hoặc mọi ổ đĩa gắn
  trong nếu bạn bật ngay trên PC.
- **Docker**: container, Compose, image, cập nhật có tự quay lại khi bản mới lỗi, cài sẵn chín ứng dụng như Immich,
  Jellyfin, Nextcloud.
- **Log** của Docker và dịch vụ hệ thống ở một chỗ.
- **Tự khắc phục**: chạy lại container bị lỗi, dọn ổ đĩa sắp đầy rồi báo cho bạn. Mặc định tắt.
- **Giao diện theo ý bạn**: bốn phong cách, chọn mẫu cho từng mục và tinh chỉnh từng chi tiết trong Cài đặt, Giao diện.
- **Widget Android**: tài nguyên và cảnh báo ngay trên màn hình chính, bốn kích thước và bốn mẫu.
- **Theo dõi**: CPU, RAM, nhiệt độ, ổ đĩa, dịch vụ, cổng đang mở, lịch sử tới một năm.
- **Thông báo**: chọn riêng cho từng máy: tài nguyên vượt ngưỡng, nguồn điện và pin, Docker, sao lưu, bản mới, mất kết nối,
  báo cáo hằng ngày. Điện thoại nhận được cả khi đóng app nếu bạn cho phép.
- **Sao lưu** bằng restic, có thể gửi sang một PC khác của bạn.
- **12 ngôn ngữ**, đổi trong Cài đặt, Hiển thị.
- **Tự cập nhật**: có bản mới thì app báo, bấm một lần là xong. **Cập nhật tất cả** làm việc đó cho mọi máy từ một
  thiết bị, kể cả app trên máy Windows.

## Hai phần

| Phần | Cài ở đâu | Để làm gì |
|---|---|---|
| **App** | Windows 10 trở lên, Android 11 trở lên | Màn hình bạn dùng để điều khiển |
| **Lõi** | Máy cần điều khiển: Linux có systemd, hoặc Windows | Nhận lệnh từ app đã ghép |

Máy chủ không mở cổng nào ra internet. App và lõi gặp nhau trong tailnet của bạn, mỗi thiết bị có khóa riêng và phải
được bạn duyệt trên máy chủ. Không có máy chủ trung gian của PitoCORE, không thu thập dữ liệu.

## Cài nhanh

1. Trên máy chủ Linux, chạy bằng tài khoản thường. Lệnh sẽ in mọi thứ sắp cài rồi mới hỏi bạn:

   ```sh
   curl -fsSL https://github.com/PitoPotato/PitoCORE-app/releases/latest/download/install.sh | bash
   ```

2. Tải app ở trang [Releases](https://github.com/PitoPotato/PitoCORE-app/releases/latest): `PitoCORE-Setup.exe` cho Windows,
   `PitoCORE.apk` cho Android.
3. Mở app, chọn **Ghép máy mới**, quét mã QR mà bước 1 in ra.

Từng bước chi tiết, cài lõi trên Windows, cập nhật, gỡ và xử lý lỗi: [docs/install.vi.md](docs/install.vi.md).

## Giấy phép

Mã nguồn mở để xem, phi thương mại (source-available), theo [PolyForm Noncommercial 1.0.0](LICENSE).

- Bạn được dùng, sửa và chia sẻ cho mục đích phi thương mại.
- Bản bạn chia sẻ hoặc làm tiếp từ PitoCORE phải kèm giấy phép này và dòng ghi công trong [NOTICE](NOTICE).
- Muốn dùng cho mục đích thương mại thì cần xin phép trước.

Thư viện và phông chữ của bên khác giữ giấy phép riêng của chúng: [THIRD_PARTY.md](THIRD_PARTY.md).

## Phát triển

`app/` là app Flutter, `core/pitocore` là lõi Python. API nằm trong [docs/core-api.md](docs/core-api.md), cách dựng
app trong [app/README.md](app/README.md), cách đóng gói một bản phát hành trong
[docs/core-setup.md](docs/core-setup.md).
