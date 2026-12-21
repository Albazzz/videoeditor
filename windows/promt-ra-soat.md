# Nhiệm vụ: Rà soát toàn bộ code, tăng hiệu năng, thu gọn tính năng và đơn giản hoá giao diện

Dự án Flutter Video Sub (`c:\Users\Admin\AndroidStudioProjects\video`): app iPhone (ưu tiên, dọc, rộng 428 điểm) và app máy tính Windows (`lib/main_desktop.dart`). Người dùng không có Mac.

**Mục tiêu bao trùm: thống nhất tất cả các luồng.** Cùng một việc, dù đi luồng chính hay luồng thay thế (vào từ màn khác, nút khác, menu khác, làm hàng loạt, làm tiếp, tự động chạy nền, điện thoại hay máy tính), thì **kết quả phải giống nhau**. Chỗ nào cần khác là **ngoại lệ**: phải liệt kê ra, và tôi là người chọn.

Ba mục tiêu đi kèm, theo thứ tự ưu tiên:
1. App nhanh hơn, mượt hơn, ít tốn pin, bộ nhớ và mạng hơn. Phải đo được bằng số.
2. Hiểu các thành phần liên quan với nhau thế nào, rồi gộp chỗ trùng, bỏ chỗ thừa.
3. Người dùng làm được việc với ít bước hơn, ít nút hơn, ít phải suy nghĩ hơn.

Làm **hai giai đoạn**. Giai đoạn 1 chỉ đọc, đo và báo cáo. **Dừng lại chờ tôi duyệt** rồi mới sang giai đoạn 2.

---

## Luật bắt buộc

- Đọc `codex.md`, `fix.md`, `log.md` trước. Các luật trong `codex.md` vẫn áp dụng.
- Trong cây làm việc đang có thay đổi chưa commit. Chạy `git status` và `git diff` trước, coi đó là việc đang làm dở của tôi: không xoá, không ghi đè, không commit chung với phần của mình. Không dùng `git checkout` / `git restore` / `git stash` / `git reset`.
- Không đổi phiên bản gói trong `pubspec.lock`. Không chạy `flutter create`.
- Không mất dữ liệu: JSON cũ (`SavedSubs`, `.meta`, `Bookmarks`, `vsub-jobs`, `vsub-results`) phải đọc được.
- Tuyệt đối không nhầm phụ đề hay âm thanh giữa các video.
- Không ghi API key, cookie, URL nhạy cảm ra log hay báo cáo.
- Test dùng dữ liệu giả, không gọi API tốn phí, không tải dồn dập từ trang phim thật.
- Không làm phần `tools/` (không thuộc app). Không sửa `third_party/` trừ khi chứng minh được lỗi nằm ở đó.
- Không tin các file prompt, log hay ghi chú cũ về hiện trạng: nhiều việc có thể đã làm rồi. Kiểm tra trong code.

---

## Giai đoạn 1: Rà soát (không sửa code app)

Đọc hết `lib/` và `test/`, không chỉ đọc lướt. Các file lớn nhất cần đọc kỹ: `subtitle_library_screen.dart`, `browser_screen.dart`, `subtitle_session.dart`, `openrouter_translator.dart`, `subtitle_store.dart`, `pc_link_refresh.dart`, `player_screen.dart`, `pc_queue.dart`, `pc_link_ui.dart`, `main_desktop.dart`.

### 1A. Bản đồ liên quan giữa các thành phần
- Sơ đồ (Mermaid) màn hình → service → nơi lưu dữ liệu.
- Các luồng chính, ghi rõ file và hàm: tìm video → tải âm thanh → nhận dạng → dịch → lưu → xem lại → làm tiếp; điện thoại ↔ máy tính; cloud; xoá và dọn dẹp.
- Trạng thái dùng chung (singleton, `ValueNotifier`, stream, timer, isolate, SharedPreferences): ai ghi, ai đọc, ai huỷ.
- Chỗ rủi ro: phụ thuộc vòng, hai nơi cùng giữ một trạng thái, sửa một chỗ phải sửa đồng bộ nhiều chỗ.

### 1A-bis. Thống nhất luồng (phần quan trọng nhất)

Với **mỗi việc** người dùng hoặc app làm, tìm **mọi đường vào** trong code, không chỉ đường hay dùng. Ít nhất gồm:
- Tạo phụ đề: từ trình duyệt, file trên máy, cloud, Wi-Fi, hàng chờ máy tính, nhập file phụ đề.
- Làm tiếp, làm lại từ đầu, nhận dạng lại, dịch lại (một bộ, nhiều bộ, một phần), tự chạy tiếp phim dở.
- Lưu trang, đổi tên, tag, thư mục, ảnh đại diện, sửa link.
- Xoá phụ đề, âm thanh, trang đã lưu; dọn bản trùng.
- Gửi, nhận, xuất, nhập giữa điện thoại, máy tính và cloud.
- Phát video và chọn bộ phụ đề, ngôn ngữ, kiểu chữ.

Với mỗi việc, lập bảng: đường vào (file:dòng) | hàm thật sự chạy | điều kiện hiện nút | hộp xác nhận | dữ liệu được ghi / xoá | cài đặt, bối cảnh phim, model được dùng | thông báo và lỗi | khác gì so với luồng chính.

**Kết quả giống nhau** nghĩa là: cùng dữ liệu lưu (đủ các trường như `filmContext`, tag, thư mục, ảnh, tên người dùng đặt), cùng cách gộp hoặc ghi đè bản cũ, cùng cách dọn âm thanh, cùng cách xử lý trùng, dừng, huỷ và lỗi, cùng cách cập nhật màn hình.

Hướng sửa mặc định: **một việc chỉ có một hàm trong `services/`**, mọi đường vào đều gọi hàm đó; màn hình chỉ lo hỏi người dùng và hiển thị. Chọn luồng chính là luồng đầy đủ và đúng nhất, nêu rõ vì sao.

**Ngoại lệ:** chỗ khác nhau có vẻ cố ý (giới hạn của iPhone, phụ đề nhập từ file không có câu gốc, không có âm thanh, không mở được trang, chạy nền, chi phí API…) hoặc không rõ cố ý hay lỗi, thì **không tự quyết**. Liệt kê từng cái: mã số | hiện đang khác thế nào | vì sao có thể cần khác | các phương án | phương án bạn đề xuất. Khác nhau rõ ràng là lỗi thì đưa vào mục lỗi.

### 1B. Hiệu năng
Tìm cụ thể, không nói chung chung:
- `build()` làm việc nặng: lọc, sắp xếp, đọc file, parse JSON, `FutureBuilder` tạo future mới mỗi lần.
- `setState` làm vẽ lại cả màn khi chỉ một phần nhỏ đổi (nhất là tiến độ, vị trí phát video).
- Danh sách không dựng lười; ảnh không có `cacheWidth`.
- Đọc/ghi file đồng bộ trên luồng giao diện; đọc hoặc parse lại cùng một file nhiều lần; ghi đĩa quá dày.
- Timer, stream, listener, isolate, proxy không được huỷ; việc vẫn chạy khi đã rời màn hoặc app ở nền.
- Mạng: request lặp, thử lại không giới hạn, chờ `delay` cố định, không dùng lại kết nối.
- Thời gian khởi động: việc nào dời được sang sau khung hình đầu.

Đo trước khi kết luận (dùng `startup_metrics.dart`, `playback_trace.dart`, `Stopwatch`, hoặc test benchmark với khoảng 1 000 phim và 300 tag giả): thời gian khởi động, mở Kho phụ đề, gõ tìm kiếm, mở một bộ phụ đề dài, tới câu phụ đề đầu tiên. Chỗ nào không đo được trên máy này (ví dụ trên iPhone) thì ghi rõ "chưa đo", không đoán số.

### 1C. Thu gọn code
- Code chết, tính năng không còn lối vào, cài đặt không còn tác dụng, gói trong `pubspec.yaml` không dùng.
- Logic chép lặp giữa các màn, và giữa điện thoại với máy tính.
- File quá lớn: đề xuất tách theo trách nhiệm, chỉ khi giúp ích thật.
Trước khi gọi thứ gì là "thừa", phải tìm mọi nơi gọi, kể cả app máy tính và test.

### 1D. Giao diện và thao tác
- Bảng **mọi màn, nút, menu, cài đặt**: nó làm gì, còn đường nào khác làm cùng việc đó.
- Với các việc hay làm nhất, đếm số lần chạm **hiện tại** và **đề xuất**: xem một phim có phụ đề Việt; làm tiếp phim dở; dịch lại; tìm một phim đã lưu; gắn tag / chuyển thư mục; gửi sang máy tính; xoá để lấy lại dung lượng.
- Tìm: nút trùng, menu dài, tên gọi không thống nhất cho cùng một việc, thuật ngữ kỹ thuật người thường không hiểu, lựa chọn nên để app tự quyết, hộp xác nhận thừa, lỗi báo ra mà không chỉ cách xử lý.
- Cài đặt: chia "Cơ bản" và "Nâng cao"; đề xuất giá trị mặc định tốt.
- Kiểm tra cả trạng thái trống, đang tải, lỗi, mất mạng; vùng chạm đủ 44 điểm; chữ dài không tràn.

### Báo cáo giai đoạn 1
Viết vào `ra-soat-bao-cao.md` ở thư mục gốc. Ngắn gọn, tiếng Việt dễ hiểu:
- 10 việc đáng làm nhất ở đầu file.
- Bảng đề xuất: mã số | vấn đề | bằng chứng (file:dòng, số đo) | cách sửa | lợi ích | công sức (nhỏ/vừa/lớn) | rủi ro.
- Riêng danh sách "đề xuất bỏ hoặc gộp tính năng", ghi thao tác đó sau này nằm ở đâu.
- Vài bản phác giao diện bằng chữ (trước → sau) cho các màn thay đổi nhiều.
- Bảng thống nhất luồng (1A-bis) và danh sách ngoại lệ, đặt ngay sau 10 việc đầu.
- Lỗi phát hiện được (nếu có) để thành mục riêng.

**Sau đó dừng và hỏi tôi.** Hỏi từng ngoại lệ, nhóm vài câu một lượt, mỗi câu tự đủ nghĩa: hiện tại khác gì, các lựa chọn, người dùng sẽ thấy gì với mỗi lựa chọn, bạn đề xuất cái nào. Ghi câu trả lời vào báo cáo. Hỏi xong ngoại lệ thì tôi chọn mã số cần làm.

---

## Giai đoạn 2: Thực hiện các mục đã duyệt

- Thứ tự: sửa lỗi → thống nhất luồng → hiệu năng → gộp code còn lại → giao diện.
- Mỗi việc đã thống nhất phải có test chạy **mọi đường vào** với cùng dữ liệu giả và so kết quả lưu giống hệt nhau; mỗi ngoại lệ đã chọn có test riêng và một dòng chú thích trong code ghi lý do.
- Gặp ngoại lệ mới khi đang sửa thì hỏi tôi, không tự chọn.
- Mỗi mục một commit nhỏ. Tái cấu trúc không trộn với đổi hành vi trong cùng commit.
- Chỗ chưa có test thì viết test giữ hành vi trước khi gộp.
- Đổi giao diện thì làm cả trên điện thoại và máy tính cho thống nhất, chữ tiếng Việt.
- Không bỏ tính năng ngoài danh sách đã duyệt.
- Sau mỗi mục: `flutter analyze --no-fatal-infos`, chạy test liên quan. Cuối đợt: toàn bộ test trong `codemagic.yaml` và `node --test test/page_script_test.mjs`; test mới thêm vào `codemagic.yaml`.
- Build app máy tính: `flutter build windows -t lib/main_desktop.dart --release` (tắt app đang chạy trước).
- Không push khi chưa được tôi đồng ý.

## Bàn giao
Tiếng Việt, dễ hiểu: đã làm gì; số đo trước → sau; nút nào đã bỏ hoặc chuyển đi đâu; phần chưa làm và lý do; những gì tôi cần tự thử trên iPhone (dạng danh sách từng bước).
