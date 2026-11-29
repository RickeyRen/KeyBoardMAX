# 御斧键盘（RoyalKey）

ROYALAXE Y98 的 Mac 原生驱动，替代原厂 Electron 驱动。

- 协议：见 [协议文档.md](协议文档.md)，从原厂驱动解包得到，并在真机上验证过
- 工程：`xcodegen generate` 生成 `RoyalKey.xcodeproj`
- 布局数据：`python3 tools/extract_layout.py` 从 `原厂驱动解包/` 重新生成 `RoyalKey/Resources/y98.json`

目前只支持 USB 有线连接。
