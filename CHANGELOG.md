# Các phiên bản / Changes

## 0.4.3

- Windows: chạy lại bộ cài để cập nhật lõi, gỡ lõi và nút cập nhật lõi trong app không còn báo nhầm "The recorded
  scheduled task changed". Lõi từ 0.4.2 trở về trước cần mở `PitoCORE-Setup.exe` mới một lần. / Windows: updating or
  removing the core no longer fails with "The recorded scheduled task changed". Cores up to 0.4.2 need the new
  `PitoCORE-Setup.exe` once.
- Windows: cập nhật lõi từ trong app không còn hỏng ở bước dừng lõi cũ. Setup cứu được lõi không chạy lại sau một lần
  cập nhật hỏng. / Windows: updating the core from the app no longer fails while the old core stops, and Setup repairs a
  core that did not start again after a failed update.
- Lần cài hoặc cập nhật lõi bị ngắt giữa chừng được tự dọn hoặc khôi phục ở lần chạy sau. / An installation or update of
  the core that was cut short is cleaned up or recovered on the next run.
- Tác vụ chạy lõi đã bị sửa hoặc xóa: bộ cài nói rõ khác ở đâu và đề nghị thay bằng tác vụ chuẩn. / When the task that
  starts the core was changed or deleted, Setup says how and offers the usual one.

## 0.4.2

- Bản công khai đầu tiên. App và lõi tìm bản mới ở `PitoPotato/PitoCORE-app`. / The first public release. App and core look
  for new versions at `PitoPotato/PitoCORE-app`.
- Bỏ bot giám sát cũ khỏi mã nguồn. Gói lõi nay tên là `pitocore`; lõi 0.4.1 trở về trước không nhận gói tên mới, nên
  cần cài lại lõi bằng bộ cài một lần. / The old monitoring bot is gone and the core package is now named `pitocore`.
  Cores up to 0.4.1 refuse the new name, so run the installer once to update them.
- `tools/keys.ps1` cất khóa ký vào một tệp có mật khẩu và khôi phục trên máy khác. / `tools/keys.ps1` keeps the signing
  keys in one encrypted file and restores them on another computer.

## 0.4.1

- Nút **Cho điện thoại điều khiển PC này**: chọn quyền, quét mã QR, so số và đồng ý ngay trong app Windows. App cũng cài,
  cập nhật hoặc bật lõi trên PC khi cần. / A button in the Windows app pairs a phone with this PC, and installs, updates
  or starts the core on it when needed.
- Sửa lỗi bấm **Quét mã** mà camera không mở trên bản phát hành Android. / The QR scanner opens again in the released
  Android app.
- Điện thoại: nút **Ghép với PC hoặc máy chủ** ở Trang chính mở thẳng camera. / A button on the phone's main page goes
  straight to the camera.
- Trang AI trên điện thoại có hàng phím Esc, Tab, Shift+Tab, mũi tên, Ctrl. Terminal có thêm Shift+Tab. / The AI page on
  a phone has helper keys, and the terminal gains Shift+Tab.

## 0.4.0

- Bộ cài Windows `PitoCORE-Setup.exe`, không cần quyền quản trị. / A Windows installer that needs no administrator.
- Một lệnh cài lõi và mọi thứ cần thiết trên Linux, có gỡ và `pitocore doctor`. / One command installs the core and all it
  needs on Linux, with removal and `pitocore doctor`.
- App và lõi tự báo bản mới từ nguồn công khai, bấm một lần để cập nhật. Lõi trên Windows cũng tự cập nhật được. / App and
  core find new versions at a public source and update with one press, now also for the core on Windows.
- Khóa ký Android mới, vẫn cài đè được lên bản cũ. / A new Android signing key that still installs over older versions.
- Biểu tượng riêng, giấy phép, hướng dẫn cài bằng hai ngôn ngữ. / An icon, a license and install guides in two languages.

## 0.3.0

- Quản lý Docker đầy đủ: container, Compose, image, cập nhật tự quay lại khi lỗi. / Full Docker management, with updates
  that go back when the new image fails.
- Sao lưu bằng restic, kể cả sang một PC khác. / Backups with restic, also to another PC.
- Lõi chạy trên Windows, terminal Windows. / The core and its terminal on Windows.
- Phát hành có chữ ký, app và lõi cập nhật qua máy chủ. / Signed releases; app and core update through a server.

## 0.2.x

- App Android và Windows đầu tiên: ghép thiết bị, terminal, file, dịch vụ, AI, cổng, cảnh báo. / The first Android and
  Windows apps: pairing, terminal, files, services, AI, ports, alerts.
