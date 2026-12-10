# FBSaver

Tweak (rootless) lấy toàn bộ ảnh của bài viết trong **Facebook** (cả bản clone) và **Zalo**.

## Cách dùng
- **Nút tròn ở góc ảnh** của mỗi bài/album: tải nhanh các ảnh đang hiện.
- **Nút xanh trong menu "…"** của bài viết (và khi giữ lâu vào ảnh): tải đủ, tự mở trang ảnh và cuộn để lấy cả ảnh ẩn sau ô "+N".
- **Nút nổi** (có thể tắt): tải đủ như menu "…"; giữ lâu 1 giây để copy thông tin chẩn đoán.

Ảnh được lưu vào app Ảnh và/hoặc copy vào bộ nhớ tạm.

## Cài đặt (Cài đặt → FBSaver)
Bật/tắt từng cách kích hoạt, vị trí/kích thước/độ đậm của nút nổi, lưu vào Ảnh, copy bộ nhớ tạm, chỉ lấy ảnh bài viết, tự mở ảnh để lấy ảnh ẩn.

## Build
```
make package FINALPACKAGE=1
```
Tweak chỉ build arm64 và chỉ nạp vào Facebook/Zalo (xem `FBSaver.plist`).
