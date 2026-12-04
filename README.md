# KeyBoardMAX

ROYALAXE（御斧）Y98 / D98 键盘的第三方 macOS 原生驱动（SwiftUI），用来替代原厂的 Electron 驱动；附带一套改进过的键盘固件，以及把这套改进移植到同芯片别家键盘的工具。

> 这是个人项目，和 ROYALAXE 及其他键盘厂商没有任何关系。文中提到的品牌和型号归各自所有者。刷第三方固件会失去原厂保修，风险自负。

## 下载

到 [Releases](https://github.com/RickeyRen/KeyBoardMAX/releases) 下载 DMG（Developer ID 签名、Apple 公证过），拖进「应用程序」即可。需要 macOS 14 或更新。

键盘用 USB 线（有线）或自带的 2.4G 接收器连接；蓝牙模式下改不了设置。灯光、改键、设置、刷机都**不需要**额外权限；只有按键测试里测 Fn、F11 这类被系统占用的键，和性能页实测回报率，要在驱动里点「开启输入监控」，跟着引导打开。

0.3.0 里 App 还叫「御斧键盘」，装新版后把旧的那个删掉就行（设置和授权都会保留）。

## 功能

- 灯光（主灯效、侧灯）、改键、按键测试、性能、设置、三个配置档、备份
- USB 有线和 2.4G 接收器
- **增强固件**（Y98 / D98 的旧款主板和 Y98 SoC 主板，已在真机上验证）：救砖入口（关掉电源开关、拔线，按住 Esc 插线进刷机模式）、更快更稳的扫键、扫键计数器、三模切换方式可选、Fn 通知等，见驱动「固件」页的更新说明
- 刷机：自动识别主板、防刷错、刷到一半中断能救回来

## 增强固件怎么分发

仓库里**没有**厂商的固件。驱动从厂商服务器下载原厂固件（校验 SHA-256），再打上仓库里的补丁（只有我们改过的字节，见 `RoyalKey/Resources/Firmware/` 和 `updates/firmware/`），在本机合成增强固件。合成结果必须和发布时的哈希一致，否则拒绝刷。

新版固件不用等新版驱动：驱动会从本仓库的 `updates/firmware/` 读在线清单，清单必须带维护者的 Ed25519 签名（公钥写在驱动里），签名对不上就不用。

## 社区测试：别家同芯片键盘

增强固件已经自动移植到 16 款和 SoC 版 Y98 同一颗芯片的别家键盘（ABKO、AttackShark、Darmoshark、EPOMAKER、Keydous、KiiBoom、Monka、Volkano、ikbc、凯酷等），但只在仿真里验证过。手上有这些键盘、愿意帮忙的话，请看 **[社区测试说明.md](社区测试说明.md)**，测试报告在 [Issues](https://github.com/RickeyRen/KeyBoardMAX/issues) 里提交。

## 编译

需要 Xcode 16+ 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)，macOS 14+。

```bash
xcodegen generate
xcodebuild -project RoyalKey.xcodeproj -scheme RoyalKey build
```

`project.yml` 里的签名团队是维护者的，自己编译时在 Xcode 里换成你的团队，或者用 ad-hoc 签名。

## 目录

- `RoyalKey/`：驱动源码；`RoyalKeyTests/`：单元测试
- [协议文档.md](协议文档.md)：键盘通信协议（逆向原厂驱动得出，在真机上验证过）
- [固件调研.md](固件调研.md)：固件逆向、补丁设计、仿真验证、移植的全部记录
- `tools/`：固件补丁（`patch_*.py`）、Unicorn 仿真检查（`emu_*.py`）、移植工具 `port_soc.py` 和型号配置 `tools/profiles/`、社区测试目录生成 `build_experimental.py`
  - 仿真和移植需要 Python 3 + `unicorn`；原厂固件会自动下载到 `firmware/stock/`（不进仓库）
- `tools/extract_layout.py` 需要原厂驱动解包出来的文件，仓库里不带

## 许可证

[MIT](LICENSE)
