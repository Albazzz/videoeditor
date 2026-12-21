# Báo Cáo Rà Soát Tổng Thể — Giai Đoạn 1 (Chưa Sửa Code)

> **Mục tiêu bao trùm**: **Thống nhất tất cả các luồng** (từ trình duyệt, trình phát, thư viện, dịch lại/tóm tắt hàng loạt, làm tiếp/tự làm tiếp, đồng bộ PC ↔ Điện thoại ↔ Cloud, nhập `.srt`) để cùng một hành động luôn cho ra **cùng một kết quả** (`filmContext`, tag, thư mục, ảnh đại diện, tiêu đề người dùng đặt, `AudioSource`, gộp/ghi đè, xoá âm thanh đi kèm, chống trùng, xử lý lỗi/dừng, cập nhật giao diện).
> **Mục tiêu đi kèm**: (1) Nhanh, mượt, nhẹ pin/RAM/mạng có số đo; (2) Gọn code, xoá trùng lặp & code chết; (3) UI/UX tối giản (iPhone 428pt làm chuẩn + Windows desktop).

---

## Top 10 Việc Tác Động Cao Nhất

| Hạng | Mã số | Tóm tắt việc cần làm | Lợi ích chính | Công sức |
|---|---|---|---|---|
| 1 | **F1 + F3 + F6 + B1** | Thống nhất **1 cổng tạo/lưu/nhập/dịch lại/tóm tắt bối cảnh** cho cả Browser, Player, Library, SubtitleLibrary, nhập từ file (`.srt`/local `file:`), Batch và PC Queue. | Hết mất dữ liệu trên Player; phụ đề nhập từ file cũng làm lại được bối cảnh/tag/tiêu đề đầy đủ. | Lớn |
| 2 | **B2 + B3** | Sửa deadlock **chế độ Nghe theo (`follow`) + `filmPlanning`** và **race condition giữa `ActiveWork._finish` và `PcQueue._run`**. | Tránh treo vô hạn khi tạm dừng ở chế độ Nghe theo; tránh PC làm xong bị ghi đè/đóng nhầm session. | Vừa |
| 3 | **P1** | Tái sử dụng **HTTP Keep-Alive pool** ở `Net._single`, `SubtitleRevisionManager._runJob`, `PcLink` / `PcWifi` (thay vì mở/đóng client mỗi request/mỗi 15 câu). | Giảm bắt tay TLS, đỡ nóng máy/tốn pin, tăng tốc tải HLS & dịch 20–40%. | Nhỏ |
| 4 | **P2 + P3** | Cache kết quả `SubtitleStore.summaries()` & `pageMarks()`, sửa lỗi miss cache `Bookmarks.folders()` (dùng dirty flag thay vì `identical`), và đọc song song `AppSettings.load()`. | Giảm tải quét lại 1000 file (`240–320 ms` mỗi lần chạm danh sách); mở tab Đã lưu tức thì hơn. | Vừa |
| 5 | **P4 + P5 + B8** | Ngừng dựng lại toàn bộ `VideoPlayer` 30–60 lần/giây trong `PlayerScreen._onTick`, cache future ở `_LocalList`, và ngừng tính lại `SubtitleCleanupPlan` mỗi `build()`. | Video phát mượt trên iPhone, giảm sụt pin/giật khung hình và mở thư viện 1000 phim nhanh hơn. | Vừa |
| 6 | **P6 + B4 + B5** | Sửa `FullAudioDownload` (`boundedGapDone`) tránh retry vòng lặp vô hạn, reset `HlsProxy.lastError`/`_playlistRefreshed`, gộp 2 timer lưu 5 giây và ghi log bất đồng bộ. | Hết kẹt tải audio/HLS lỗi giả; giảm CPU & ghi flash liên tục khi chạy nền. | Vừa |
| 7 | **C1 + U1** | Gộp `BookmarksView` / `_entryAction` / `_webAction` / `_SubtitleView` phần trùng lặp, xoá màn hình/sheet chết; chuẩn hoá menu thao tác thẻ về 1 sheet gọn. | Giảm vài nghìn dòng UI thừa, giảm 1–2 lần chạm cho các thao tác hay dùng. | Lớn |
| 8 | **F4 + F5 + F7 + B9 + B10** | Thống nhất khoá SPA `#/...`, chặn Cloud ghi đè `userTitled`, đồng bộ đổi tên/thư mục/PC parity, và **tải trước trên máy tính tất cả âm thanh** hàng chờ. | Hết mất tên sau khi sync R2; phim chờ trên PC không còn bị hết hạn link khi tới lượt. | Vừa |
| 9 | **B6 + B7 + F2** | Sửa `SubtitleRevisionManager.cancel` (chờ save xong trước khi xoá), sửa `_RateGate` thundering herd + giới hạn `_traces`, sửa `carryOnUnfinished` & `_relistenSaved` mất trường. | Hết hồi sinh job đã huỷ; hết lỗi làm lại/nghe lại bị rơi mất `speed`, `aiTitled`, phim nguyên bản chưa dịch. | Vừa |
| 10 | **U2 + B12** | Gọn màn hình Cài đặt (Cơ bản / Nâng cao), bật thông báo lỗi quan trọng ngay cả khi tắt `bottomNotifications`, dọn rò rỉ `TextEditingController` và crash `switchStreamLabel!`. | Người dùng thấy ngay lý do lỗi thay vì app "im lặng"; giảm rối mắt trên iPhone 428pt. | Vừa |

---

## 1A-bis. Bảng Thống Nhất Luồng (Flow Unification) & Danh Sách Ngoại Lệ

### Bảng so sánh tất cả các luồng hiện tại vs chuẩn thống nhất đề xuất

| Nhóm luồng | Các điểm vào hiện tại | Sai lệch hiện đang xảy ra | Chuẩn thống nhất đề xuất | Ngoại lệ |
|---|---|---|---|---|
| **1. Tạo phụ đề mới & Nhập `.srt`** | 1) Browser nút CC (`browser_screen.dart:1763-1940`)<br>2) Player tạo mới (`player_screen.dart:351-439`)<br>3) PC Queue `make`/`redo` (`pc_queue.dart:326-390,920-1014`)<br>4) Nhập `.srt`: Browser (`:1638`), Player (`:669`), Local (`library_screen.dart:215`), Card (`subtitle_library_screen.dart:2152`), Chi tiết (`:4651`) | - Browser hỏi `<90s`, truyền `filmDescription`, tự chụp ảnh + gợi ý thư mục; Player bỏ qua cả 4.<br>- Player ép `subWhole` cho file máy; Browser theo cài đặt.<br>- PC Queue `make` không lưu `tags` vào `SubtitleStore`; `SessionSaver` rơi `speed`.<br>- Nhập `.srt` trên Player (`_keepCues`) xoá sạch `filmContext`/`tags`/`covered`/`userTitled` của phim web; Local `.subs.json` không chứa `filmContext`/`tags`/`folder`; `_importSrtReplace` không hỏi xác nhận ghi đè. | Gom qua **1 bộ điều phối lưu/nhập chuẩn**: giữ nguyên `filmContext`, `tags`, `userTitled`, `aiTitled`, `speed`, `folder` (trừ khi xoá hết để làm lại từ đầu); mọi chỗ ghi đè phụ đề sẵn có đều hỏi xác nhận trước. | **E1, E2, E3, E4** |
| **2. Làm tiếp / Tự làm tiếp / Nghe lại / Làm lại từ đầu** | 1) `SubtitleResume.resume` (`subtitle_resume.dart`)<br>2) `carryOnUnfinished` khi mở/rời app (`carry_on.dart:59,97-105`)<br>3) Browser `_stopMaking` / `_onWorkStopped` (`:1032,2142`)<br>4) Card `_relistenSaved` / `_relistenMany` (`:1104,1284`)<br>5) `restartSubtitles` (đơn) vs `_openQuickRedoSheet` (nhiều) | - `autoCarryOn == false` bỏ rơi phim nghe hết (`isWholeVideo`) nhưng chưa dịch xong (`untranslated > 0`).<br>- Resume trả `needsSource` tạo `StoppedWork` dùng `title/page` cũ của bản dừng.<br>- `_relistenSaved`/`_relistenMany` rơi `aiTitled`, `replaceCues`, `replaceTags`, `speed`.<br>- Browser `_stopMaking` thiếu `storeId`, đặt `_canCarryOn` chỉ theo `_video.playable` dù đã có âm thanh giữ trên máy.<br>- Làm lại từ đầu (1 phim) xoá bản cũ trước; bản nhiều phim trong quick sheet chỉ mở tab. | 1 hàm `buildSavedSeed` giữ đủ toàn bộ trường; `carryOnUnfinished` kiểm tra cả `untranslated > 0`; `canCarryOn` tính cả âm thanh đã giữ trên đĩa; thống nhất hành vi khi chọn "Làm lại từ đầu". | **E5** |
| **3. Dịch lại / Sửa dòng / AI làm lại tiêu đề & tag** | 1) `showSubtitleRevision` từ Browser (`:2056`), Player (`:539`), Card details (`subtitle_details.dart:177`), `_SubtitleView`<br>2) `live_summary_sheet` nút `'Dịch lại các câu đã dịch'` (`autoApply: true`)<br>3) Card `'Dịch lại sang tiếng Việt'` kể cả 1 phim (`_retranslateMany:2457` → `BatchRetranslate`)<br>4) Nền sau nhập `.srt` (`enqueueImportedSubtitleTranslation`)<br>5) `_retitleWithAi` (`enqueueRetitle`)<br>6) PC `_again` (`PcRunMode.retranslate`) | - Browser/Player/details thiếu callback lưu `filmContext`/AI title/tag.<br>- Player `_revise` gọi `_keepCues` làm mất sạch metadata bản web.<br>- `_retranslateMany` (dù chọn 1 phim) bắt buộc có AI summary (`requireSummary: true`), đặt `aiTitled: true`, không có checkbox `replaceTags`; ngược lại `enqueueImportedSubtitleTranslation` cho qua nếu thiếu summary (`requireSummary: false`).<br>- PC `_retranslate` có đủ 2 checkbox (làm lại metadata + thay tag cũ), không gọi `translator.prepare()`, thiếu undo draft. | Thống nhất pipeline AI metadata + dịch lại qua 1 cấu hình tuỳ chọn chung (giữ hoặc cập nhật `filmContext`, giữ hoặc thay `tags`, bảo vệ `userTitled`, lưu `undo`), không rớt dữ liệu trên Player/Browser. | **E6, E7, E8** |
| **4. Lưu trang, đổi tên, tag, thư mục, ảnh đại diện, link** | 1) Đổi tên từ Card (`_renameCard`)<br>2) Đổi tên trong `_SubtitleView._rename`<br>3) `BookmarksView` / `LibraryScreen._LocalList._rename`<br>4) Gán thư mục `askBookmarkPlace` (`:2609`)<br>5) `CloudBookmarks._sync` (`:61-63`) | - `_renameCard` sửa cả `Bookmark` + mọi `SavedSubs`; `_SubtitleView._rename` chỉ sửa `SavedSubs` (lệch tên với trang đã lưu).<br>- `CloudBookmarks._sync` ghi đè `Bookmark.title = video.name` dù người dùng đã tự đặt tên (`userTitled`).<br>- `askBookmarkPlace` ở library thiếu `page` nên mất gợi ý thư mục & bỏ rơi ảnh vừa chọn.<br>- `Bookmarks.key` cắt `#...` trong khi `SubtitleStore.pageKey` giữ `#/...` (SPA). | Chung 1 helper chuẩn hoá URL SPA & đồng bộ hai chiều (hoặc rõ quy tắc) giữa `Bookmark`, `SavedSubs`, tôn trọng `userTitled` khi đồng bộ Cloud. | **E9** |
| **5. Xoá phụ đề, âm thanh, trang đã lưu & dọn trùng** | 1) Xoá từ Card / Chọn nhiều / `_SubtitleView` (`_deleteSubtitlesAndAudio`)<br>2) `restartSubtitles`<br>3) `SubtitleCleanupPlan` (`subtitle_cleanup.dart:153-192`)<br>4) `BookmarksView` xoá đơn vs nhiều | - Xoá ở Card / Chi tiết xoá cả **Phụ đề + Âm thanh**, nhưng vẫn để sót `AudioSource` trong Keychain & file `video_links/*.json`.<br>- `SubtitleCleanupPlan` mặc định `deleteOrphanAudio = false`, gom nhóm lỏng hơn `sameFilm` (±5s vs ±1–2s, tiêu đề rỗng cũng ghép).<br>- `BookmarksView` xoá 1 mục không hỏi xác nhận. | Thống nhất rule nhận diện trùng (`sameFilm`), dọn sạch cả `video_links` & `AudioSource` hết tham chiếu khi xoá dứt điểm, luôn hỏi xác nhận thao tác xoá. | **E10** |
| **6. Gửi / Nhận / Xuất / Nhập (Phone ↔ PC ↔ Cloud)** | 1) Phone `PcLink` (`phoneQueue`, `syncPhoneQueue`, `refresh`)<br>2) Desktop `PcHomeScreen` (`claimFromPhone`, `PcQueue`, `_again`)<br>3) Cloud R2 (`CloudLibrary`, `CloudUploads`, `CloudBookmarks`, `CloudOptimizer`) | - `folder` & `thumbnail` không đồng bộ qua PC (chỉ Cloud lưu bookmark/thumb).<br>- Desktop `CloudCard` thiếu tuỳ chọn tăng tốc `1.5x/2x` (`allowSpeedUp`) như trên iPhone.<br>- `PcLink.refresh()` nhập lại job `needsRelink` lỗi mỗi 15s nếu đã có >0 dòng.<br>- `CloudLibrary` cache hit & `CloudOptimizer` làm rớt `speed`. | Giữ đồng nhất toàn bộ metadata (`speed`, `folder`, `tags`, `userTitled`, trạng thái relink) trên cả 3 nơi Phone ↔ PC ↔ Cloud. | **E3, E11** |
| **7. Phát video, chọn phụ đề, ngôn ngữ, vị trí xem** | 1) Web overlay trong `BrowserScreen` (`kPageScript`)<br>2) Native `PlayerScreen` (`VideoPlayer` + `SubtitleText`)<br>3) Đổi ngôn ngữ ở Browser/Player vs `showSessionDetails` | - Cả hai dùng chung `WatchPosition.idFor(page)` (tốt).<br>- `PlayerScreen` không giữ `filmDescription`, không chụp ảnh bìa, không gợi ý thư mục.<br>- Browser/Player mở dialog `chooseVideoLanguage`; `showSessionDetails` dùng `DropdownButton` tại chỗ. | Giữ chung 1 chuẩn hiển thị/đồng bộ `WatchPosition` & metadata; bổ sung phần thiếu cho `PlayerScreen` nếu người dùng đồng ý. | **E12** |

---

### Danh sách Ngoại lệ đã chốt (theo phương án khuyên dùng của bạn)

> Bạn đã **chấp nhận toàn bộ phương án khuyên dùng** cho `E1–E12` (và bổ sung thêm 2 yêu cầu mới **`F6`**, **`F7`** ở bảng bên dưới).

| Mã | Khác biệt / Lựa chọn | Quyết định đã chốt (Stage 2) |
|---|---|---|
| **E1** | Cảnh báo `< 90 giây` ("Có thể là quảng cáo") | **Chốt (A)**: Hỏi ở cả Browser & Player nếu nguồn là link web; bỏ qua với file cá nhân/ngắn. |
| **E2** | Video cá nhân trên máy (`VideoLibrary`) vs Kho web (`SubtitleStore`) | **Chốt (B + phần `F6`)**: Giữ `.subs.json` gọn cho video máy (bổ sung giữ `speed` + dịch nền + lưu bối cảnh/tóm tắt khi làm lại bối cảnh từ file `F6`). |
| **E3** | Desktop `claimFromPhone` mặc định `mode: 'redo'` | **Chốt (A)**: Đổi mặc định sang `'make'` để giữ tiếp tiến độ nếu tương thích (thiếu nguồn vẫn tải lại phần khuyết). |
| **E4** | `ActiveWork._finish` tự xoá thư mục về `''` (`active_work.dart:97`) | **Chốt (A)**: Bỏ dòng tự xoá thư mục để giữ nguyên thư mục người dùng đã xếp. |
| **E5** | Nút "Làm tiếp" khi không còn link gốc (`retainedOnly`) | **Chốt (A)**: Cho phép nút Làm tiếp chạy từ âm thanh đã giữ trên máy ngay cả khi link web hết hạn. |
| **E6** | Nút `'Dịch lại sang tiếng Việt'` cho 1 phim trên Card vs Chi tiết | **Chốt (A)**: Thống nhất cơ chế xem trước / Hoàn tác khi dịch lại 1 phim. |
| **E7** | Dịch lại có bắt buộc AI tóm tắt bối cảnh không? | **Chốt (A)**: Cho phép dịch tiếp kèm cảnh báo nhẹ nếu AI tóm tắt lỗi/chưa cấu hình. |
| **E8** | Sửa `filmContext` / tóm tắt AI trong `showSubtitleRevision` từ Browser/Player | **Chốt (A)**: Luôn lưu thẳng thay đổi vào `SubtitleStore`. |
| **E9** | Đổi tên trong `_SubtitleView._rename` & `CloudBookmarks._sync` | **Chốt (A)**: Đổi tên đồng bộ hai chiều Bookmark ↔ `SavedSubs`, chặn Cloud ghi đè khi `userTitled == true`. |
| **E10** | Xoá bản trùng có xoá luôn âm thanh đã giữ? | **Chốt (A)**: Dọn trùng cho chọn rõ bằng ô tick và mặc định dọn âm thanh của bản trùng/rỗng để giải phóng dung lượng. |
| **E11** | Đồng bộ Thư mục/Ảnh sang PC & Tăng tốc 1.5x/2x trên Cloud Desktop | **Chốt (A)**: Bổ sung đủ đồng bộ `folder` + `thumbnail` cho PC Queue và tuỳ chọn `1.5x/2x` ở Cloud Desktop. |
| **E12** | Chụp ảnh bìa & gợi ý thư mục cho `PlayerScreen` | **Chốt (B)**: Giữ chụp thumbnail & gợi ý thư mục nhẹ gọn chỉ ở `BrowserScreen`. |

---

### Bổ sung mới theo yêu cầu của bạn (`F6`, `F7`)

- **`F6` — Thiếu làm lại bối cảnh cho phụ đề nhập từ file**:
  - **Hiện trạng (`subtitle_revision.dart:182-189`, `subtitle_library_screen.dart:2199,4385-4425,4673`, `subtitle_import.dart:329-360`, `batch_retranslate.dart:197`)**:
    1. Khi nhập `.srt`/`.ass`/`.vtt` không qua dịch (hoặc file đã là tiếng Việt), `Cue.source` rỗng → vào bảng dịch lại bấm **Tóm tắt** bị báo `'Chưa có lời gốc để tóm tắt.'` (`subtitle_revision.dart:186`).
    2. Hộp thoại `_editContext` trong chi tiết phụ đề (`subtitle_library_screen.dart:4385`) chỉ cho gõ tay, không có nút **AI tóm tắt/làm lại bối cảnh**; còn khi nhập file đè lên mục cũ (`_importSrtEntry:2199`, `_importSrtReplace:4673`) lại giữ nguyên `filmContext` cũ của file trước.
    3. `SubtitleImportSheet` chưa có tuỳ chọn tạo/làm lại bối cảnh bằng AI khi tắt dịch (ví dụ nhập phụ đề tiếng Việt); `BatchRetranslate._one` cho video máy (`file:` at `:197`) cũng chưa lưu lại `filmContext`/`tags`/`title`.
  - **Đề xuất sửa (`F6`)**: Fallback `source -> text` trong `SubtitleRevisionSheet._summarizeContext`; thêm nút **AI làm lại bối cảnh** ngay trong `_editContext` + hỗ trợ tạo/cập nhật bối cảnh ngay trong `SubtitleImportSheet` (kể cả `.srt` đã dịch sẵn) và lưu được trạng thái bối cảnh/tag cho cả `file:` local qua `VideoLibrary`.
- **`F7` — Tải trước trên máy tính tất cả âm thanh trong hàng chờ (`PcQueue` / `PcHomeScreen`)**:
  - **Hiện trạng (`pc_queue.dart:131,621-637`, `main_desktop.dart:730-810`)**: PC chạy từng phim tuần tự (`atOnce = 1`). Các phim #2, #3… đứng chờ hoàn toàn không tải âm thanh trước, dẫn đến hết hạn link CDN (`403`/`404` → `needsRelink`) khi mới đến lượt ASR/dịch.
  - **Đề xuất sửa (`F7` — Đã chốt phương án B)**: Bổ sung nút **"Tải trước tất cả âm thanh"** trên thẻ hàng chờ `PcHomeScreen` (chỉ chạy khi người dùng bấm nút): dùng `FullAudioDownload` tải song song (2–3 luồng) toàn bộ âm thanh của các job `queued` có link HTTP vào `RetainedAudioStore` trên PC (tôn trọng dừng/huỷ/relink), để khi tới lượt ASR thì 100% phim đọc trực tiếp từ đĩa không sợ hết hạn link.

---

## 1A. Bản Đồ Kiến Trúc, Luồng Chính, Trạng Thái Dùng Chung & Rủi Ro

### Sơ đồ quan hệ Màn hình → Dịch vụ → Lưu trữ

```mermaid
flowchart LR
  subgraph UI["Màn hình & Điều hướng"]
    Home["HomeScreen (3 tab)"]
    Browser["BrowserScreen (WebView + JS Overlay)"]
    Player["PlayerScreen (VideoPlayer)"]
    SavedTab["SubtitleLibraryScreen (Thư viện tổng)"]
    LibTab["LibraryScreen (Máy / Cloud / PC)"]
    Desktop["PcHomeScreen (main_desktop.dart)"]
    Settings["Settings & Sub-settings"]
  end

  subgraph Core["Dịch vụ Điều phối & Xử lý"]
    Active["ActiveWork / CarryOn / SubtitleResume"]
    Session["SubtitleSession (Audio + ASR + Translate)"]
    Rev["SubtitleRevisionManager + BatchRetranslate"]
    PcSync["PcLink (Phone) / PcQueue (PC)"]
    CloudSvc["CloudLibrary / CloudUploads / CloudBookmarks / CloudOptimizer"]
    AiSvc["OpenRouterTranslator + Google/OnDevice Translator"]
  end

  subgraph Store["Lưu trữ & Trạng thái"]
    SubStore[("subs/*.jsonz + _infos + video_links")]
    AudioStore[("retained_audio (WAV + timeline.json)")]
    Prefs[("SharedPreferences (bookmarks, folders, stopped, settings)")]
    Vault[("Keychain / SecureStorage (Keys, AudioSource)")]
    LocalDisk[("Thư mục Video máy (.mp4, .srt, .subs.json)")]
  end

  Home --> Browser & SavedTab & Settings
  Settings --> LibTab
  Browser & Player & Active --> Session
  Active & LibTab --> SubStore
  Session --> AudioStore & AiSvc & SubStore & Vault
  SavedTab --> SubStore & Prefs & AudioStore & Rev & PcSync
  LibTab --> LocalDisk & CloudSvc & PcSync
  Desktop --> PcSync & CloudSvc
  PcSync --> Session & Rev & SubStore & Prefs & Vault
  Rev --> AiSvc & SubStore & LocalDisk
  CloudSvc --> SubStore & Prefs
```

### Các luồng chính (`file:hàm`)
- **Khởi động & Vòng đời nền**: `main.dart:main` → `StartupMetrics` → `_AppState.initState` (`KeyStore`, `AppSettings.load`, `CloudLibrary`, `PcLink`, `BackgroundSubtitles`) → `HomeScreen._warmSaved` (delay 350ms tải trước trang lưu) → `didChangeAppLifecycleState` (`ActiveWork.enterBackground` / `leaveBackground` / `carryOnUnfinished`).
- **Tạo phụ đề trên Web / Player**: `BrowserScreen._toggleSubtitles` (`browser_screen.dart:1763`) / `PlayerScreen._startSubtitles` (`player_screen.dart:351`) → `ActiveWork.begin` (`active_work.dart`) → `SubtitleSession.start` (`subtitle_session.dart`) → `FullAudioDownload` / `AudioFeed` (ffmpeg + `HlsProxy`) → `AsrWorker` (Sherpa-ONNX isolate) → `SubtitleSession._planFilm` + `_translate` (`OpenRouterTranslator` / dịch máy) → `SessionSaver.save` (`subtitle_store.dart:1310`) → `ActiveWork._finish` (`active_work.dart:80`).
- **Làm tiếp / Tự làm tiếp**: `SubtitleResume.resume` (`subtitle_resume.dart:1`) đọc `SavedSubs` + `RetainedAudioStore` + `AudioSource` → quyết định dùng audio giữ trên máy hay phát trực tuyến → mở lại `SubtitleSession`.
- **Dịch lại & Tóm tắt**: Thủ công dùng `showSubtitleRevision` → `SubtitleRevisionManager.start` (`subtitle_revision.dart`); Hàng loạt / nền `.srt` dùng `BatchRetranslate.enqueue` / `enqueueRetitle` (`batch_retranslate.dart`).
- **Đồng bộ Điện thoại ↔ PC ↔ Cloud**: Phone `PcLink` mở HTTP server trên LAN + giữ hàng đợi (`phoneQueue`), Desktop `PcHomeScreen` (`main_desktop.dart`) kéo job vào `PcQueue` (`pc_queue.dart`), chạy `SubtitleSession` trên PC (hoặc `BatchRetranslate` tự dịch/retitle), đẩy `SavedSubs` về Phone và dọn trạng thái.

### Bảng Trạng thái Dùng Chung
| Kho lưu trữ | File / Service quản lý | Dữ liệu chính | Ai đọc / Ai ghi |
|---|---|---|---|
| `subs/*.jsonz`, `*.info.json`, `video_links/*.json` | `SubtitleStore` (`subtitle_store.dart`) | Phụ đề (`SavedSubs`), tóm tắt (`SubsInfo`), liên kết video | Đọc/Ghi từ `SessionSaver`, `ActiveWork`, `BatchRetranslate`, `Revision`, `PcQueue`, UI Thư viện |
| `retained_audio/` | `RetainedAudioStore` (`retained_audio.dart`) | File WAV tách 16kHz + `timeline.json` | Ghi: `FullAudioDownload`; Đọc: `SubtitleSession`, `SubtitleResume`, UI Thư viện |
| `SharedPreferences` | `AppSettings`, `Bookmarks`, `ActiveWork`, `PcQueue`, `Downloads` | Cài đặt không nhạy cảm, bookmark, thư mục, `stoppedWorks`, `pcNeedsPhone` | Nhiều service ghi đè độc lập nhau (nguy cơ lệch với `SubtitleStore`) |
| `FlutterSecureStorage` (Keychain) | `KeyStore`, `AppSettings`, `AudioSource` | App/Vault key hash, API keys, R2 keys, header/cookie `AudioSource` | Đọc tuần tự khi mở app (`AppSettings.load`) và mỗi lần sync PC queue |
| `revisions/*.json` | `SubtitleRevisionManager` (`subtitle_revision.dart`) | Tiến độ dịch lại & bản nháp `undo` | Ghi/Xoá nội bộ trong manager (chỉ đồng bộ trên RAM bằng `notifyListeners`) |

### Rủi ro vòng lặp, bất đồng bộ & tranh chấp trạng thái
1. **Deadlock logic trong `SubtitleSession`**: Ở `SubtitleMode.follow`, `_planning` (`filmPlanning == true`) chặn dịch cho đến khi `finalPass` (`subtitle_session.dart:591`), nhưng chế độ `follow` chủ động tạm dừng nghe ở mốc 240s phía trước → không bao giờ đạt `finalPass` → câu phụ đề đứng yên mãi.
2. **Race condition giữa `ActiveWork._finish` và `PcQueue._run`**: Cả hai cùng nghe sự kiện hoàn thành của `SubtitleSession` (`active_work.dart:80-112` vs `pc_queue.dart:958-1071`). `ActiveWork._finish` có thể gọi `closeAudio()`, `Bookmarks.moveSubtitles([id], '')` và `session.dispose()` **trước khi** `PcQueue._run` đọc xong `session.cues`/`tags` hoặc gọi `onComplete`.
3. **File resurrection ở `SubtitleRevisionManager`**: `cancel()` kiểm tra `_deleteJobFile` đồng thời với `_runJob` gọi `unawaited(_saveJob(job))`, dễ tạo lại file `.json` mồ côi vừa xoá (`subtitle_revision.dart:682,721,739-744`).
4. **Sửa chéo trạng thái không nguyên tử**: Đổi tên, xoá, chuyển thư mục ghi tách rời giữa `SubtitleStore` (file `.jsonz`), `Bookmarks` (`SharedPreferences`), `RetainedAudioStore` (thư mục đĩa) và `AudioSource` (Keychain).

---

## 1B. Hiệu Năng & Số Đo Thực Tế

### Bảng kết quả kiểm tra & đo đạc (Windows Desktop & Log iPhone thực tế)

| Hạng mục đo | Công cụ / Môi trường | Kết quả đo được | Ghi chú / Nguồn |
|---|---|---|---|
| Phân tích tĩnh toàn dự án | `flutter analyze --no-fatal-infos` | **0 lỗi / 0 cảnh báo** (`150.7s`) | Đạt sau khi có WIP |
| Bộ test Dart/Flutter CI | `flutter test --no-pub` (58 file theo `codemagic.yaml:44`) | **396 / 396 đạt** (`54s`) | Không gồm `export_ffmpeg_test`, `relay_benchmark` |
| Bộ test script trình duyệt | `node --test test/page_script_test.mjs test/web_navigation_test.mjs` | **12 / 12 đạt** (`0` lỗi) | Chạy trên Node máy tính |
| Lưu 1.000 phim (`SubtitleStore.save`) | Scratch benchmark trên Windows | **6.789 ms** | Đĩa tạm cục bộ, mỗi phim 10 câu |
| Tải danh sách 1.000 phim (`summaries`) | Scratch benchmark (copy sang thư mục lạnh / ấm) | **Lạnh: 320 ms · Ấm: 240 ms** | Bản ấm vẫn tốn 240 ms vì `stat()` tuần tự 1000 file! |
| Đánh dấu trang (`pageMarks`, 1.000 phim) | Scratch benchmark | **259 ms** | Chạy lại sau mỗi lần autosave 5 giây |
| Tải 1.000 Bookmark + 20 Thư mục (`folders` ×50) | Scratch benchmark (`SharedPreferences` mock) | **`load`: 30 ms · `folders` ×50: 16 ms** | Trong app thật `getStringList` miss cache tham chiếu mỗi lần gọi |
| Gộp danh sách (`mergeSavedLibrary`, 1.000 mục) | Scratch benchmark | **7 ms** | Nhanh, nhưng đang bị gọi lại nhiều lần dư trong `build()` |
| Đọc/Ghi/Parse file dài **3.000 câu** (~2h) | Scratch benchmark (`save` / `load` / `parseSubtitleFile`) | **Ghi: 28 ms · Đọc: 35 ms · Parse SRT: 91 ms** | File thật tới 20 MB chạy trên UI isolate sẽ khựng rõ hơn |
| Tìm câu phụ đề (`cueAt`, 1.000 lần / 3.000 câu) | Scratch benchmark | **4.419 µs** (~4,4 µs/lần) | Dù nhanh nhưng `PlayerScreen._onTick` gọi 30–60Hz & kích `setState` toàn trang |
| Thời gian tới câu dịch đầu tiên (giả lập) | Scratch benchmark (`_InstantWorker` + `_InstantFeed`) | **195 ms** | Không qua mạng/ffmpeg/Sherpa-ONNX thật |
| Mở `SubtitleLibraryScreen` (1.000 phim / 300 tag) + Tìm kiếm | Widget test trên viewport 428×926 | **Mở: 1.477 ms · Tìm `'VIP-001'`: 246 ms** | Chưa gồm I/O đĩa + Audio store |
| Startup & Trang lưu trên **iPhone thật** (`iOS 27.2.1`) | Nhật ký `log.md:3,72-78` | **Khung đầu: 34 ms · Tương tác: 35 ms · Trang lưu (175 mục): 489 ms · Web: 1.418 ms** | Thời lượng phim log: `281.062 ms` |
| Thời gian tới câu đầu & nhận dạng 2h trên **iPhone thật**, RAM/Pin đỉnh | Không có iPhone & model thật trên máy Windows | **Chưa đo** | Cần thiết bị iOS thật để đo ASR/ffmpeg trực tiếp |

### Các nút thắt cổ chai lớn nhất & cách xử lý cụ thể
1. **Không tái sử dụng HTTP Client (tốn pin/mạng/TLS)**:
   - `Net._single` (`net.dart:160-184`) tạo và đóng mới `http.Client()` cho từng request (trên non-iOS).
   - `SubtitleRevisionManager._runJob` (`subtitle_revision.dart:605-672`) tạo & huỷ mới `OpenRouterTranslator` + `http.Client` mỗi lô 15 câu.
   - `PcLink` / `PcWifi` tạo `PcSyncClient` mới cho mỗi RPC (`refresh()` tạo 3 client tuần tự; tick 15s quét `StoppedWork` đọc SecureStorage).
   → **Cách sửa**: Dùng `http.Client` pool dùng chung có vòng đời theo phiên/singleton.
2. **`SubtitleStore` không cache ấm & đọc ghi tuần tự (`subtitle_store.dart:1054-1101`)**:
   - Benchmark chứng minh gọi `summaries()` lần 2 vẫn mất **240 ms** (so với 320 ms lạnh) do vẫn `stat()` tuần tự 1000 file; `pageMarks()` (259 ms) xây lại sau mỗi autosave 5 giây; `load(id)` không cache khiến `BatchRetranslate` tải lại cùng 1 file nhiều lần; `_linkedVideo` quét toàn bộ `video_links/*.json`.
   → **Cách sửa**: Giữ cache `summaries`/`pageMarks` trên RAM được cập nhật ngay tại `save()`/`delete()`, chỉ đọc đĩa 1 lần khi khởi động; song song hoá bằng `Future.wait` theo batch vừa phải khi khởi tạo.
3. **`Bookmarks.folders()` luôn miss cache (`bookmarks.dart:181-201`)**:
   - `prefs.getStringList('bookmarkFolders')` luôn cấp phát `List` mới nên `identical(_cachedExtraFoldersRaw, extra)` luôn `false`.
   - `AppSettings.load()` (`app_settings.dart:431-439`) `await` tuần tự 5 lần đọc Keychain lúc khởi động.
   → **Cách sửa**: Cache theo cờ dirty khi `Bookmarks` ghi sửa; đọc song song `Future.wait` các key cài đặt.
4. **Rebuild UI & I/O đồng bộ quá dày**:
   - `PlayerScreen._onTick` (`player_screen.dart:348`) gọi `setState()` mỗi khung hình (30–60Hz) miễn `_showControls == true`, dựng lại cả `VideoPlayer`!
   - `LibraryScreen._LocalList` (`library_screen.dart:444-450`) tạo mới `(LocalMediaCache.info, stat, exists).wait` ngay trong `itemBuilder` mỗi lần progress mạng/Wi-Fi nhảy chunk (chưa throttle).
   - `SubtitleLibraryScreen.build()` tính lại `SubtitleCleanupPlan.build` và `_rows` mỗi `setState`, lại nghe 4 notifier + timer 3s gây `_reload`; gọi `existsSync()` ở UI isolate.
   - `AppLog._line` (`app_log.dart:111-121`) gọi `writeAsStringSync(..., flush: true)` + chạy 6 regex trên UI thread cho **mỗi dòng log**.
   → **Cách sửa**: Tách `ValueListenableBuilder` cho dòng phụ đề/thanh điều khiển ở Player; cache metadata item trong `_LocalList`; throttle progress UI (100–200ms); gom ghi log bất đồng bộ theo buffer.
5. **Trùng lặp tác vụ nền trong `SubtitleSession`**:
   - Vừa có `ActiveWork` vừa có `SessionSaver` đặt timer 5 giây lưu trùng; `_tick` 1 giây gọi `notifyListeners()` kể cả khi đang tạm dừng; `_pump` 400ms dư thừa; `_addCue`/`_replaceText` quét tuyến tính $O(N)$; `_pumpRetained` copy WAV ra `tmp/vsub` rồi `AsrWorker` lại đọc & xoá.
   - `AudioFeed.start` (`audio_feed.dart:206-215,249`) chạy `ffprobe` chờ tối đa 8 giây trước khi bật `ffmpeg` (và không cancel/kill tiến trình khi timeout).

---

## 1C. Dọn Dẹp, Xoá & Gộp Code Trùng Lặp

### 1. Code chết & thành phần có thể xoá ngay (kèm nơi chuyển chức năng)

| Thành phần đề xuất xoá / dọn | Vị trí | Chức năng cũ chuyển đi đâu? |
|---|---|---|
| `bookmarks_sheet.dart` (`BookmarksView`, `showBookmarks`, `SubsMark`, `editBookmark`) | `lib/widgets/bookmarks_sheet.dart` | Đã có `SubtitleLibraryScreen` (tab `Đã lưu` gộp chung trang đã lưu & phụ đề) đảm nhiệm toàn bộ; `BookmarksView` hiện không có đường mở nào từ giao diện người dùng (chỉ còn trong test). |
| `_entryAction` (10 nhánh), `_webAction` (13 nhánh), nhánh `includeBookmarks: false` | `lib/screens/subtitle_library_screen.dart` | Toàn bộ thao tác chuyển qua `_openCardActions` thống nhất; gộp 2 chế độ màn hình thành 1 flow duy nhất. |
| `translateImportedCues` & `_TranslateDialog` | `lib/widgets/subtitle_import.dart` | Đã được WIP mới thay thế bằng `enqueueImportedSubtitleTranslation` (dịch nền không chặn); chuyển test sang test luồng nền mới hoặc xoá helper cũ. |
| Hàm/trường không còn caller trong pipeline | `hls.dart:resolveAudioSource`, `net.dart:Net.get`, `pc_sync.dart:encodeJobsFile`, `subtitle_revision.dart:CueRevision.generate/apply/remainingCount`, `subtitle_session.dart:_Run.releaseRecognition/lastChunk/hasOpenRouterTranslator/skipContextApproval` & `r.retained == null`, `pc_queue.dart:q.resummarize = false` dư | Không có hành vi nào dùng đến trong app, bỏ an toàn sau khi rà test. |
| Package không dùng | `pubspec.yaml` → `cupertino_icons: ^1.0.8` | Không import/dùng icon Cupertino nào. |

### 2. Logic trùng lặp cần gộp về 1 chỗ

| Nhóm trùng lặp | Đang nằm rải rác ở đâu | Hướng gộp |
|---|---|---|
| **Tóm tắt AI + gắn metadata + cập nhật Bookmark** | `SubtitleSession._planFilm`, `BatchRetranslate._one`, `PcQueue._summarizeMetadata` | 1 service `FilmMetadataService` duy nhất, trả về `title/tags/context` chuẩn và cập nhật đồng bộ `SubtitleStore` + `Bookmarks`. |
| **Dịch lại & Đổi tiêu đề/tag** | `SubtitleRevisionManager`, `BatchRetranslate`, `PcQueue._retranslate/_retitle` | `BatchRetranslate` & `PcQueue` dùng chung lõi batch + rate-gate + `SubtitleStore` updater; giữ `undo` draft nếu muốn (theo E6). |
| **Nhập `.srt` & kích hoạt dịch nền** | `BrowserScreen._importForPage`, `PlayerScreen._importFile`, `LibraryScreen._LocalList._importSubs`, `SubtitleLibraryScreen._importSrtEntry` & `_importSrtReplace` | 1 helper `SubtitleImportController` lo xác nhận ghi đè, đọc cues, lưu đủ trường (tuỳ chọn E2 cho local) và xếp hàng dịch nền. |
| **Tạo phụ đề & chuẩn bị nguồn/lưu kết quả** | `BrowserScreen._toggleSubtitles` vs `PlayerScreen._startSubtitles` vs `SubtitleLibraryScreen._relistenSaved` | 1 `SubtitleLaunchService` chuẩn bị seed `SavedSubs`, tránh mỗi UI tự dựng `SavedSubs(...)` làm rơi `speed`/`aiTitled`/`filmDescription`. |
| **Tiện ích hạ tầng lặp** | Khóa hàng đợi tuần tự (`_serial`/`_change`/`_pending`) và ghi file an toàn (`temp + rename`) lặp ở ~5 service; hàm JS `site()`/`otherSite()` lặp giữa `ad_block.dart` & `web_navigation.dart`; fake `_Worker/_Feed/_Translator` lặp ở 6 file test | Tách `SerialQueue` + `writeFileAtomic` dùng chung trong `services/`; tách JS helper; tạo `test/support/fake_pipeline.dart`. |

---

## 1D. Giao Diện / Trải Nghiệm (Ưu tiên iPhone 428pt + Windows Desktop)

### Thống kê bề mặt UI hiện tại
- **Phone**: 3 tab chính (`Trang web`, `Đã lưu`, `Cài đặt`) + ~13 màn hình con (`PlayerScreen`, `LibraryScreen`, `CloudSettings`, `TranslationSettings`, `Downloads`, `LogScreen`, v.v.) + nhiều modal sheet (`_SubtitleView`, `_openCardActions`, `showSubtitleRevision`, `live_summary_sheet`, `SubtitleImportSheet`, `chooseUploadMode`, `askBookmarkPlace`).
- **Desktop**: `PcHomeScreen` (`main_desktop.dart`) gồm thẻ Ghép đôi, Kéo từ điện thoại (`phoneQueue`), Hàng đợi PC (`PcQueue`), Thư mục chia sẻ, Gửi sang điện thoại, Cloud R2.

### Bảng Số Thao Tác Chạm (Hiện tại → Đề xuất)

| Tác vụ người dùng | Hiện tại (số chạm) | Đề xuất (số chạm) | Cách giảm chạm |
|---|---|---|---|
| Phát & làm phụ đề từ web (Browser) | **2–4 chạm** (mở trang → bấm CC → có thể hiện popup `<90s` + sheet bối cảnh) | **1–2 chạm** | Chỉ hỏi popup khi thật sự cần; gộp cài đặt nhanh vào 1 thanh nổi gọn. |
| Nhập `.srt` cho phim đã lưu | **3–4 chạm** (mở Thư viện → chạm thẻ/3 chấm → Chọn Nhập `.srt` → Chọn ngôn ngữ → Dịch) | **2–3 chạm** | Đặt nút Nhập `.srt` gọn trong menu thẻ thống nhất; giữ nguyên ngôn ngữ AI đoán đúng + chạy nền ngay. |
| Đổi tên + xếp thư mục + sửa tag cho phim | **5–7 chạm** (mở riêng Đổi tên, riêng Thư mục, riêng Sửa tag) | **2–3 chạm** | Gộp thành 1 sheet **"Thông tin phim"** (Tên, Thư mục, Tag, Ảnh) khi chạm Sửa từ thẻ. |
| Dịch lại 1 phim từ Thư viện Đã lưu | **3 chạm** (tùy bấm Card hay Chi tiết mà ra 2 luồng khác nhau) | **2 chạm** | Thống nhất 1 đường vào rõ ràng (tuỳ kết quả E6). |
| Tìm & bật cài đặt hay dùng (Ngôn ngữ / API Key) | **2–3 chạm** | **1–2 chạm** | Đưa mục hay dùng lên đầu nhóm **Cơ bản**, thu gọn nhóm **Nâng cao** trên `SettingsScreen`. |

### Phác thảo màn hình (Trước → Sau)

#### 1. Màn hình chính & Trình duyệt (iPhone 428pt)
```text
TRƯỚC (dễ rối nút ở đáy trình duyệt):
+------------------------------------------+
| [ URL bar           ] [Tab(2)] [Bookmark]|
|                                          |
|              WebView / Video             |
|                                          |
|  [Trạng thái nổi có thể ẩn mất nếu tắt]  |
+------------------------------------------+
| [<] [>] [Làm phụ đề] [Phát riêng] [Menu] |
| [ Trang web ]  [ Đã lưu ]   [ Cài đặt ]  |
+------------------------------------------+

SAU (gọn hơn, chữ dễ hiểu, báo lỗi luôn thấy):
+------------------------------------------+
| [ URL / Tìm kiếm    ] [Tab 2] [Lưu ⭐]  |
|------------------------------------------|
| [Banner gọn khi có lỗi hoặc tiến độ nền] |
|              WebView / Video             |
|        [CC đang chạy: 42% · Tạm dừng]    |
+------------------------------------------+
| [<] [>]  [ Bật/Tắt Phụ đề ]  [ ⋯ Thêm ]  |
| [ Trang web ]  [ Đã lưu ]   [ Cài đặt ]  |
+------------------------------------------+
(Nhập .srt, Phát riêng, Làm lại từ đầu gom gọn trong [⋯ Thêm])
```

#### 2. Tab Đã lưu (`SubtitleLibraryScreen` — iPhone 428pt)
```text
TRƯỚC (nhiều bộ lọc/thanh trạng thái chồng chéo, 2 luồng action cũ+mới):
+------------------------------------------+
| Tìm tên, mã phim, tag...       [Chọn][⋯] |
| [Tất cả][Chưa xong][Có âm thanh][Thư mục]|
| [Card: Ảnh + Tên + 4 dòng chip + 3 chấm] |
|  -> Bấm 3 chấm ra list 9-12 mục dài      |
+------------------------------------------+

SAU (gọn 3 nút nhanh + sheet thao tác phân nhóm rõ):
+------------------------------------------+
| Tìm phim, mã, tag...          [Dọn] [✓]  |
| [Tất cả ▾] [Chưa xong] [Thư mục ▾]      |
| [Card gọn: Ảnh | Tên | Tiến độ | Nút ▶️] |
|  -> Bấm thẻ: Mở chi tiết / Phát ngay     |
|  -> Giữ / ⋯: Sheet 3 nhóm gọn:          |
|     • Phát / Làm tiếp / Mở trang         |
|     • Dịch lại / Nghe lại / Nhập .srt    |
|     • Thông tin (Tên, Thư mục, Tag) / Xoá|
+------------------------------------------+
```

#### 3. Cài đặt (`SettingsScreen` — Cơ bản vs Nâng cao)
```text
TRƯỚC: Danh sách phẳng 1 màn hình dài lẫn cả Khung ảnh đại diện, Độ nhạy nghe,
       Song song, Log, Vault Key, Cloudflare R2, Máy tính...

SAU:
- CƠ BẢN (hiện sẵn ở trên):
  1. Ngôn ngữ video & Bật/tắt dịch tiếng Việt
  2. Cách dịch & AI (Tóm tắt / Dịch)
  3. Bộ nhận dạng giọng nói (Tải / Đã sẵn sàng)
  4. Tự làm tiếp khi mở app
  5. Thư viện Video (Máy / Cloud / PC) & Ghép đôi Máy tính
- NÂNG CAO (nhóm thu gọn / ExpansionTile):
  • Làm phụ đề song song (tốn pin/RAM)
  • Độ nhạy nghe (VAD threshold)
  • Thông báo tiến trình nền hệ thống & Thông báo nổi
  • Cloudflare R2 (chi tiết) & Tình trạng tải về
  • Khung ảnh đại diện & Mở link tab mới
  • Khoá app / Kho ẩn & Nhật ký lỗi (Log)
```

---

## Phát Hiện Lỗi (Bugs)

| Mã | Mức độ | Vấn đề & Bằng chứng (`file:dòng`) | Nguyên nhân & Tác động |
|---|---|---|---|
| **B1** | **Nghiêm trọng** | `PlayerScreen._keepCues` mất sạch metadata bản web (`player_screen.dart:552,738-756`) | Sửa/nhập phụ đề trong Player tạo `SavedSubs` mới bỏ rơi `covered`, `filmContext`, `tags`, `userTitled` và ép `imported: true`. |
| **B2** | **Nghiêm trọng** | Deadlock `SubtitleMode.follow` + `filmPlanning: true` (`subtitle_session.dart:221,591,1702-1708`) | Chế độ Nghe theo dừng nghe ở +240s không bao giờ qua `finalPass`, trong khi `filmPlanning` khoá dịch chờ `finalPass`. |
| **B3** | **Nghiêm trọng** | Race `ActiveWork._finish` vs `PcQueue._run` (`active_work.dart:80-112` vs `pc_queue.dart:958-1071`) | `ActiveWork._finish` có thể `closeAudio()` + `dispose()` session khi `PcQueue` chưa đọc xong kết quả; đồng thời xoá thư mục sang `''` (`active_work.dart:97`). |
| **B4** | **Cao** | `FullAudioDownload` lặp vô tận `boundedGapDone` (`full_audio_download.dart:223-235`) | So sánh tổng `after.seconds` với `gap.$2 - 1`; nếu gặp điều kiện sai lệch sẽ throw/retry lặp dày. |
| **B5** | **Cao** | `HlsProxy.lastError` kẹt mãi & `_playlistRefreshed` chỉ chạy 1 lần (`hls_proxy.dart:135-141,201,224-226`) | Lỗi 404/502 thoáng qua giữ `lastError` làm phiên hoàn tất báo lỗi giả; hết token HLS lần 2 không tự làm mới playlist nữa. |
| **B6** | **Cao** | `SubtitleRevisionManager.cancel` vs `_runJob` hồi sinh file `.json` (`subtitle_revision.dart:682,721,739-744`) | `_runJob` gọi `unawaited(_saveJob)` ghi lại file vừa bị `cancel()` xoá; `BatchRetranslate` bật `replaceExisting` cũng không `await cancel`. |
| **B7** | **Cao** | `_RateGate` thundering herd + `_traces` phình không giới hạn (`openrouter_translator.dart:587,1169,1433-1438`) | Nhiều request cùng tỉnh sau 429 bắn ồ ạt vì không lặp kiểm tra `while (true)`; `_traces` không dọn; `askModel` không huỷ được khi cancel. |
| **B8** | **Cao** | `PlayerScreen._onTick` rebuild toàn video 30–60Hz & `_LocalList` tạo Future trong `itemBuilder` (`player_screen.dart:348`, `library_screen.dart:444-450`) | Sụt FPS, hao pin iPhone khi xem có thanh điều khiển hoặc đang truyền file. |
| **B9** | **Cao** | Lệch khoá trang SPA `#/...` (`bookmarks.dart:102` vs `saved_library.dart:67`) & `VideoLibrary.setHidden` rớt `WatchPosition`/`file:` ID | Các trang SPA `#/video/1` bị tách làm 2 thực thể riêng; chuyển video vào/ra Kho ẩn làm đứt ID phụ đề & mất vị trí xem. |
| **B10** | **Cao** | `CloudBookmarks._sync` ghi đè tên `userTitled` (`cloud_bookmarks.dart:61-63`) & `SessionSaver`/`_relisten`/`CloudLibrary` rơi `speed`/`aiTitled` (`subtitle_store.dart:1315-1337`) | Người dùng đặt tên xong bị Cloud đổi ngược về tên file; tốc độ phát phụ đề bị reset về 1.0x. |
| **B11** | **Trung bình** | `Downloads` pause rồi resume trong lúc chờ retry mở 2 `_fetch` vào cùng `.part` (`transfer/downloads.dart:241-345`); `PcLink.refresh` nhập lại job `needsRelink` mỗi 15s; `sendFreshLink` không lưu `_needsPhone.remove`; `PcQueue.load` mất `_lines` | Hỏng file tải dở trên Cloud nếu pause/resume đúng nhịp backoff; PC báo lặp job hỏng lên điện thoại mỗi 15 giây. |
| **B12** | **Trung bình** | Lỗi UI & An toàn dữ liệu: `bottomNotifications == false` nuốt luôn `toast` báo lỗi; rò rỉ `TextEditingController`; `PlayerScreen._showPlaybackStats` crash `switchStreamLabel!`; `AudioFeed` `ffprobe` không bị kill khi timeout; `_SubtitleView._importSrtReplace` thiếu hỏi xác nhận (`:4651`); `KeyStore` có `_masterHash` cứng (`key_store.dart:30-35`); `AppLog.sanitize` chưa che `summaryKey` / key không bắt đầu bằng `sk-` (`app_log.dart:134`) | Người dùng không thấy thông báo lỗi; tràn bộ nhớ nhẹ khi mở dialog nhiều lần; nguy cơ crash nếu stream label null. |

---

## Bảng Đề Xuất Tổng Hợp

| Mã số | Vấn đề | Bằng chứng (`file:dòng`, số đo) | Cách sửa | Lợi ích | Công sức | Rủi ro |
|---|---|---|---|---|---|---|
| **F1** | Luồng Tạo/Lưu/Nhập `.srt` lệch nhau giữa Browser, Player, Library, Card, PC | `browser_screen.dart:1638,1763-1940`, `player_screen.dart:351-439,552,669,738-756`, `library_screen.dart:215`, `pc_queue.dart:326-390`, `subtitle_library_screen.dart:2152,4651` | Tạo 1 luồng lưu/nhập chuẩn giữ nguyên `filmContext`, `tags`, `userTitled`, `aiTitled`, `speed`, `folder`; hỏi xác nhận trước khi ghi đè ở mọi nơi (tuỳ chọn **E1–E4**). | Không bao giờ mất metadata khi đổi nơi thao tác | Lớn | Trung bình (cần test kỹ cả 5 điểm vào) |
| **F2** | Luồng Làm tiếp / Tự làm tiếp / Nghe lại làm rớt trường & bỏ sót phim nghe đủ chưa dịch | `carry_on.dart:59,97-105`, `subtitle_library_screen.dart:1104,1284`, `browser_screen.dart:1032,2142` | Dùng helper dựng `SavedSubs` chung (giữ `speed`, `aiTitled`, `replaceCues/Tags`); `carryOnUnfinished` xét cả `untranslated > 0`; tính `canCarryOn` cả khi chỉ còn audio trên máy (**E5**). | Làm tiếp liền mạch, không rơi dữ liệu | Vừa | Thấp |
| **F3** | Luồng Dịch lại / AI làm lại tiêu đề & tag có 5–6 biến thể khác luật | `browser_screen.dart:2056`, `player_screen.dart:539`, `subtitle_details.dart:177`, `subtitle_library_screen.dart:2457`, `batch_retranslate.dart:197`, `pc_queue.dart` | Thống nhất pipeline summary + retranslate + bảo vệ `userTitled` + truyền đủ callback lưu `filmContext`/metadata cho Browser/Player/Details (**E6–E8**). | Chất lượng dịch & metadata giống nhau giữa đơn lẻ, hàng loạt, PC | Lớn | Trung bình |
| **F4** | Tên, Thư mục, Khoá SPA, Xoá & Dọn trùng bị lệch giữa `SubtitleStore`, `Bookmarks`, `CloudBookmarks`, `SubtitleCleanup` | `bookmarks.dart:102`, `saved_library.dart:67`, `subtitle_library_screen.dart:2609`, `cloud_bookmarks.dart:61-63`, `subtitle_cleanup.dart:23-32` | Chuẩn hoá URL SPA dùng chung; đồng bộ đổi tên hai chiều + chặn Cloud ghi đè `userTitled` (**E9**); dùng `sameFilm` khi dọn trùng; dọn sạch `video_links`/Keychain khi xoá (**E10**). | Dữ liệu gọn, hết nhân đôi mục & hết mất tên tự đặt | Vừa | Trung bình |
| **F5** | Đồng bộ Phone ↔ PC ↔ Cloud thiếu parity (`folder`, `thumbnail`, `speed`, `allowSpeedUp`) | `pc_link.dart:350-440`, `cloud_bookmarks.dart`, `main_desktop.dart` | Giữ đủ `speed`, đồng bộ `PcLink` relink/persist `_needsPhone`; bổ sung `folder`/`thumb`/`allowSpeedUp` (**E11** đã chốt A). | Trải nghiệm liền mạch Điện thoại ↔ PC ↔ R2 | Vừa | Thấp |
| **F6** | Thiếu làm lại bối cảnh cho phụ đề nhập từ file (`.srt` không dịch/đã tiếng Việt, `_editContext`, file máy `file:`) | `subtitle_revision.dart:182-189`, `subtitle_library_screen.dart:2199,4385-4425,4673`, `subtitle_import.dart:329-360`, `batch_retranslate.dart:197` | Fallback `source -> text` khi tóm tắt; thêm nút AI làm lại bối cảnh ở `_editContext` & tuỳ chọn tạo bối cảnh lúc nhập `.srt`; lưu bối cảnh/tag cho cả `file:` local. | Nhập file kiểu nào cũng tạo/làm lại được bối cảnh chuẩn | Vừa | Thấp |
| **F7** | PC chỉ chạy tuần tự 1 phim, không tải trước âm thanh các phim đang chờ dẫn tới hết hạn link | `pc_queue.dart:131,621-637`, `main_desktop.dart:730-810` | Thêm nút **"Tải trước tất cả âm thanh"** (chốt B) tải song song 2–3 luồng toàn bộ âm thanh hàng chờ `PcQueue` vào `RetainedAudioStore`. | Phim chờ lâu trên PC không bị chết link khi tới lượt ASR | Vừa | Trung bình (quản lý đồng bộ khi dừng/xoá/relink) |
| **P1** | Mở/đóng `http.Client()` mới liên tục ở `Net._single`, `SubtitleRevisionManager`, `PcLink`/`PcWifi` | `net.dart:160-184`, `subtitle_revision.dart:605-672`, `pc_link.dart` | Dùng shared persistent client / pool, chỉ đóng khi đổi proxy/shutdown. | Tải HLS & dịch nhanh hơn, giảm bắt tay TLS & đỡ hao pin | Nhỏ | Thấp |
| **P2** | `SubtitleStore.summaries()` & `pageMarks()` quét đĩa tuần tự lặp lại | Đo thực tế 1000 phim: **320 ms lạnh / 240 ms ấm**, `pageMarks` **259 ms** (`subtitle_store.dart:1054-1101`) | Cache danh sách trên RAM cập nhật trực tiếp ở `save`/`delete`; khởi tạo ban đầu đọc song song theo batch. | Mở danh sách gần như 0 ms sau lần đầu | Vừa | Thấp |
| **P3** | `Bookmarks.folders()` luôn miss cache; `AppSettings.load()` đọc Keychain tuần tự | `bookmarks.dart:181-201` (`getStringList` tạo List mới mỗi lần), `app_settings.dart:431-439` | Dùng dirty flag/value equality trong `Bookmarks`; `Future.wait` 5 khoá trong `AppSettings.load()`. | Giảm giật UI & rút ngắn thời gian mở app | Nhỏ | Thấp |
| **P4** | `PlayerScreen._onTick` rebuild 30–60Hz & `_LocalList` tạo Future trong `itemBuilder` | `player_screen.dart:348`, `library_screen.dart:444-450` | Tách `ValueNotifier` cho phụ đề/timeline; memoize future info file trong state; throttle progress notify (150ms). | Xem phim & kéo cuộn mượt, tiết kiệm pin iPhone | Nhỏ | Thấp |
| **P5** | `SubtitleLibraryScreen` dựng lại CleanupPlan & quét notifier/sync I/O quá dày | Đo widget 1000 phim: **Mở 1.477 ms**, Tìm **246 ms**; `subtitle_library_screen.dart:656,2267,3600,4223` | Chỉ tính `SubtitleCleanupPlan` khi mở sheet dọn trùng; gom listener + debounce reload; bỏ `existsSync()` ở UI. | Mở & cuộn thư viện lớn nhẹ hơn rõ rệt | Vừa | Thấp |
| **P6** | `AppLog._line` ghi đồng bộ `flush: true` & `AudioFeed` đợi `ffprobe`/copy WAV thừa | `app_log.dart:111-121`, `audio_feed.dart:206-215,249`, `subtitle_session.dart` | Buffered async log flush; cancel/kill `ffprobe` khi timeout; bỏ timer 5s thừa & giảm `_tick` khi pause. | Giảm I/O flash & CPU chạy nền | Nhỏ | Thấp |
| **C1** | Xoá code chết & màn hình/action dư (`bookmarks_sheet.dart`, `_entryAction`/`_webAction`, `cupertino_icons`, helper test-only) | `lib/widgets/bookmarks_sheet.dart`, `subtitle_library_screen.dart`, `pubspec.yaml`, `subtitle_import.dart` | Xoá nhánh chết sau khi chuyển hết caller sang UI thẻ thống nhất; tách fake pipeline test. | Code nhẹ, dễ đọc, ít chỗ phát sinh lệch luồng mới | Vừa | Thấp |
| **U1** | Giản lược giao diện Thư viện Đã lưu & Browser (1 sheet thao tác rõ nhóm, sửa thông tin tại 1 chỗ) | `subtitle_library_screen.dart`, `browser_screen.dart` | Gom Đổi tên + Thư mục + Tag vào 1 sheet; giảm số nút rời rạc ở chân Browser trên màn 428pt. | Giảm 1–4 lần chạm mỗi tác vụ | Vừa | Thấp |
| **U2** | Chia Cài đặt thành **Cơ bản** & **Nâng cao** + luôn hiện lỗi quan trọng | `settings_screen.dart:145-415` | Thu gọn nhóm ít dùng (VAD, song song, log, vault, R2 nâng cao); thông báo lỗi luôn hiển thị banner/toast thay vì bị `bottomNotifications == false` nuốt mất. | Người dùng phổ thông không bị ngợp, luôn thấy lỗi | Nhỏ | Thấp |
| **B1–B12** | 12 lỗi logic, race condition, memory/UI leak & bảo mật log đã xác nhận | Xem chi tiết bảng **Phát hiện lỗi (Bugs)** ở trên | Sửa dứt điểm từng lỗi theo ưu tiên Top 10 (ưu tiên B1–B5 trước). | Ổn định pipeline, hết mất dữ liệu & kẹt nền | Vừa–Lớn | Trung bình (giữ test cũ xanh + thêm test hồi quy) |
