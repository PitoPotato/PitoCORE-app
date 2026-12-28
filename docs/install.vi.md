# Cài PitoCORE từng bước

[English](install.md)

Bạn cần một tài khoản [Tailscale](https://tailscale.com) (gói miễn phí là đủ). Mọi máy và điện thoại dùng PitoCORE phải
đăng nhập cùng tailnet.

## 1. Máy chủ Linux

Chạy được trên bản có systemd và Python 3.11 trở lên trong kho phần mềm: Ubuntu, Debian, Fedora, RHEL và họ hàng, Arch,
openSUSE; máy x86_64 và ARM 64-bit. Đăng nhập bằng tài khoản thường sẽ dùng PitoCORE, không dùng root, rồi chạy:

```sh
curl -fsSL https://github.com/PitoPotato/PitoCORE-app/releases/latest/download/install.sh | bash
```

Bộ cài làm lần lượt:

1. Xem máy còn thiếu gì, rồi **in cả danh sách** gói, file, dịch vụ và cổng sẽ thêm. Bạn trả lời `y` thì nó mới làm.
2. Cài phần còn thiếu: Python, tmux, restic, Tailscale.
3. Nếu máy chưa vào Tailscale, nó in một địa chỉ. Mở địa chỉ đó trên trình duyệt để đăng nhập.
4. Cài lõi, cho chạy cùng máy và mở một địa chỉ HTTPS chỉ có trong tailnet.
5. In mã QR để ghép thiết bị.

Muốn xem trước mà chưa đổi gì, tải file về rồi chạy với `--dry-run`:

```sh
curl -fsSLO https://github.com/PitoPotato/PitoCORE-app/releases/latest/download/install.sh
bash install.sh --dry-run
```

| Tùy chọn | Ý nghĩa |
|---|---|
| `--lang vi` hoặc `--lang en` | Chọn ngôn ngữ |
| `--yes` | Đồng ý danh sách, không hỏi lại |
| `--with-docker` | Cài thêm Docker. Người trong nhóm `docker` có quyền ngang root |
| `--no-pair` | Chưa ghép thiết bị |

**Nếu bộ cài báo tailnet chưa bật HTTPS:** mở [trang DNS của Tailscale](https://login.tailscale.com/admin/dns), bật
**MagicDNS**, bấm **Enable HTTPS** ở cuối trang, rồi chạy lại.

## 2. App trên Windows

1. Tải `PitoCORE-Setup.exe` ở trang [Releases](https://github.com/PitoPotato/PitoCORE-app/releases/latest) và mở nó.
2. Windows có thể hiện "Windows protected your PC" vì bộ cài chưa mua chứng thư ký số. Bấm **More info**, rồi **Run anyway**.
3. Chọn ngôn ngữ, bấm **Tiến** rồi **Cài đặt**. Không cần quyền quản trị.

PitoCORE xuất hiện trong Start Menu và trong Settings, mục Apps. Nếu bạn đang dùng bản giải nén, bộ cài tự đóng nó, giữ
nguyên các máy đã ghép và chuyển mục chạy cùng Windows sang bản mới. Thư mục giải nén cũ bạn xóa lúc nào cũng được.

### Điều khiển chính PC này

Tick **Điều khiển chính PC này (cài lõi)** trong bộ cài. Một cửa sổ riêng sẽ mở ra, nói rõ từng thứ sắp làm rồi hỏi: cài
Python và Tailscale nếu thiếu, thêm một tác vụ chạy lõi khi bạn đăng nhập, mở một địa chỉ Tailscale Serve. Bạn có thể
chạy lại bộ cài sau này để thêm phần này. PC phải đang bật và đã đăng nhập thì mới điều khiển được.

## 3. App trên Android

1. Mở trang [Releases](https://github.com/PitoPotato/PitoCORE-app/releases/latest) trên điện thoại, tải `PitoCORE.apk`.
2. Mở file vừa tải. Android hỏi quyền cài ứng dụng từ trình duyệt: cho phép, rồi bấm **Cài đặt**.
3. Điện thoại cần có app Tailscale đang bật, và khóa màn hình bằng PIN hoặc vân tay.

## 4. Ghép thiết bị

1. Trong app, chọn **Ghép máy mới**, quét mã QR hoặc dán liên kết `pitocore://pair`. Mã dùng được 5 phút.
2. App và máy chủ cùng hiện sáu số. Nếu giống nhau, gõ `yes` trên máy chủ.

**PC Windows:** mở PitoCORE trên PC, bấm **Ghép máy mới**, chọn **Cho điện thoại điều khiển PC này** rồi quét mã. Không cần gõ lệnh.
Nếu lõi chưa cài, đang tắt hoặc cũ, app có nút để xử lý ngay tại đó.

Ghép thêm thiết bị với máy Linux sau này:

```sh
~/.local/share/pitocore-venv/bin/pitocore pair --allow control,files,terminal,agents,ports
```

Chỉ ghi những quyền bạn muốn cho. `terminal` nghĩa là thiết bị đó làm được mọi việc tài khoản Linux này làm được. Xem và
thu hồi thiết bị bằng `pitocore devices` và `pitocore revoke MÃ`.

### Thêm thiết bị vào mọi máy cùng lúc

Khi đã có một thiết bị ghép với các máy, thiết bị mới chỉ cần được đồng ý một lần là dùng được tất cả:

- **Thêm điện thoại:** trên thiết bị đã ghép, mở **Thiết bị của tôi**, **Thêm thiết bị**, **Hiện mã QR**. Quét mã bằng điện
  thoại mới rồi bấm **Đồng ý** trên thiết bị đã ghép.
- **Thêm PC:** trên PC mới, chọn **Dùng các máy đã ghép** để hiện mã. Dùng điện thoại đã ghép quét mã rồi bấm **Đồng ý**.
- **Thêm máy:** ghép máy mới với một thiết bị như ở trên. Các thiết bị khác của bạn tự thấy máy đó.

Các thiết bị ghép từ trước cần làm bước này với nhau một lần. Các máy đã ghép vẫn được giữ. Mọi lõi phải là bản có tính
năng này; máy chạy lõi cũ hơn hiện **Cần cập nhật lõi**.

**Mất thiết bị:** mở **Thiết bị của tôi** trên thiết bị khác và bấm **Gỡ**. Máy đang tắt chỉ biết việc này khi một thiết bị của
bạn kết nối lại với nó. Trước lúc đó, thiết bị bị mất vẫn có thể đăng nhập vào máy ấy. Trên Android, mở file và terminal
còn cần vân tay hoặc mã khóa màn hình. Trên Windows, app không hỏi gì.

App đã có máy ghép không nhận liên kết thêm thiết bị mở từ trình duyệt hay tin nhắn. Hãy mở **Ghép máy mới** rồi tự quét
hoặc dán mã. Nhờ vậy một trang web lạ không thể đưa thiết bị của người khác vào nhóm của bạn.

Thiết bị có quyền terminal thêm và gỡ được các thiết bị khác, nên chỉ đồng ý với thiết bị của bạn.

## 5. Cập nhật

- **App**: khi có bản mới, app hiện thông báo. Bấm **Cập nhật ngay**, app tải, kiểm chữ ký, cài rồi mở lại. Trên Android
  hệ thống luôn hỏi xác nhận một lần nữa, app không được phép bỏ qua bước này.
- **Lõi**: vào **Hệ thống**, phần cập nhật, bấm một nút. Nếu bản mới không chạy, lõi tự quay về bản cũ.
- **Mọi máy**: cập nhật app trên thiết bị bạn đang cầm trước. Sau đó bấm **Cập nhật tất cả** ở **Trang chính** hoặc trong
  **Cài đặt**, **Cập nhật** để cập nhật lõi của mọi máy và app trên mọi máy Windows. Thiết bị cần quyền điều khiển và
  terminal trên các máy đó. Máy đang tắt hoặc đang bận được bỏ qua và ghi rõ lý do. App có việc chưa lưu thì không bị
  đóng. Điện thoại và app chạy từ file ZIP vẫn phải cập nhật trên chính thiết bị.

App tìm bản mới lúc mở và vài giờ một lần. Tắt hoặc đổi nguồn trong phần cập nhật. Chỉ bản được ký bằng khóa phát hành của
PitoCORE mới cài được.

## 6. Gỡ

- **Linux**: `bash install.sh uninstall`. Cài đặt và dữ liệu được giữ lại; thêm `--delete-data` để xóa luôn.
- **Windows**: Settings, Apps, PitoCORE, Uninstall. Trình gỡ hỏi có gỡ lõi và xóa cài đặt hay không.
- **Android**: gỡ như mọi app khác.

Gỡ app không thu hồi khóa trên máy chủ. Dùng `pitocore revoke` nếu bạn bỏ hẳn thiết bị đó.

## Khi có trục trặc

Chạy lệnh này trên máy chủ. Nó kiểm tra mọi thứ, không đổi gì, và ghi sẵn lệnh sửa dưới mỗi lỗi:

```sh
~/.local/share/pitocore-venv/bin/pitocore doctor --lang vi
```

| Hiện tượng | Thử |
|---|---|
| App không thấy máy | Bật Tailscale trên cả hai thiết bị, cùng tailnet |
| Terminal báo thiếu tmux | Chạy lại bộ cài |
| Mã ghép hết hạn | Chạy lại lệnh `pair` |
| Play Protect chưa cho cài trên Android | Bấm cập nhật lại, chờ quét xong rồi cho phép. App không nằm trên Google Play nên Android hỏi thêm |
| Android báo xung đột gói khi cài | Bản đang có không phải từ trang Releases này: gỡ rồi cài lại |
| Lõi không chạy | `journalctl --user -u pitocore.service -n 50` |
