# Quansheng-iOS-CPS — 泉盛 UV-K10 Pro iOS 蓝牙写频软件

**English** | [中文](#中文说明) | [README in English → README_EN.md](README_EN.md)

基于对泉盛官方 Android App（QUANSHENG 1.2.0）的逆向工程，为 **UV-K10 Pro（K8 固件）** 打造的原生 iOS 蓝牙写频 / 参数设置 App。SwiftUI + CoreBluetooth 实现，无需任何第三方依赖。

> 当前版本：0.9.02（未签名为 0.9.02 (1)）

## 功能特性

- **蓝牙连接**：扫描、连接对讲机，自动握手（K8 协议 700/701），支持固件版本读取
- **读频 / 写频**：全量读取 999 信道（含有效信道标志区，约 65 秒），支持百分比进度显示
- **信道管理**：
  - 新增信道（自动按 schema 铺默认值、频段标志自动计算）
  - 编辑信道（名称 / 收发频率 / 频差方向 / CTCSS·DCS 亚音 / 功率 / 带宽 / 静噪等全字段）
  - 删除信道（左滑或编辑页内删除）
  - 拖动排序（整条记录 + 频段标志一起搬移，支持跨空槽位）
- **亚音完整支持**：模拟亚音（CTCSS 67.0~254.1Hz）、数字亚音（DCS 全码表），类型→数值联动
- **VFO 频率模式**与功能设置编辑
- **配置导入 / 导出**：JSON 格式，与安卓官方 App 文档骨架对齐（schemaVersion 2），支持备份恢复
- **统一写入流程**：所有编辑 / 删除 / 排序先写入本地缓存，通过「写入修改」一次性写回对讲机
- **中英双语界面**

## 支持设备

| 设备 | 固件 | 状态 |
|------|------|------|
| 泉盛 UV-K10 Pro（K8） | 8.01.53 实测通过 | ✅ |

理论兼容同协议的 K5/K8 系列固件，未逐一验证。

## 安装使用

### 自行签名安装（推荐）

1. 用 Xcode 打开 `QSRadio.xcodeproj`，配置自己的开发者证书与描述文件；
2. 连接 iPhone，`Cmd+R` 直接运行；
3. 或使用 Fastlane / `xcodebuild` + `codesign` 命令行签名安装。

### 未签名 IPA

Release 中提供 **未签名 IPA**（`Quansheng-iOS-CPS-x.y.z-unsigned.ipa`），可配合：

- AltStore / SideStore / Sideloadly / TrollStore 等自签工具安装；
- 或解包后用企业证书 / 超级签重签分发。

### 使用流程

```
扫描 → 连接（自动握手）→ 读取设备数据 → 编辑信道/设置 → 写入修改
                                        ↘ 导出配置备份 / 导入配置恢复
```

## K8 蓝牙协议要点（逆向成果）

本项目的协议分析来自对官方 APK（Flutter）的 blutter 反编译，关键结论：

- **帧格式**：`AB CD | bodyLen(u16LE) | type(u16LE) | payloadLen(u16LE) | payload | CRC16(u16LE) | DC BA`
- **CRC16**：初值 0xFFFF，多项式 0x8408 反射，**从 offset 4（type 字段）开始计算**，覆盖 `type + payloadLen + payload`，结果取反
- **握手**：type 700 → 701，payload 48 字节（magicCode + UTC 时间戳 + flag=0）
- **读 / 写**：type 707/708（读）、709/710（写），请求 payload `[0..3] addr | [4..5] len | [8..11] magicCode`（magicCode 为会话鉴权，来自握手）
- **GATT**：FF12 服务（FFF2 写 / FFF3 通知）+ 5833FF01 私有服务，需订阅全部 notify 特征；写入按 20 字节分片
- **信道表**：999 信道 × 64 字节记录；频段标志区位于 `0x11000`，每信道 1 字节，低 4 位 `0xF` 表示空信道
- **频段标志**：必须与接收频率所在频段一致（108-136-174-350-400-470 MHz 分段），否则固件显示频段默认频率

## 配置文件格式

```json
{
  "deviceModel": "UV-K10 Pro",
  "schemaVersion": 2,
  "savedAt": "2027-01-02T00:31:13Z",
  "payload": {
    "deviceModel": "UV-K10 Pro",
    "tables": {
      "channel_list": { "type": "list", "dataList": [ { "name": "...", "receiveFrequency": "439.350", "band": 5, ... } ] },
      "vfo": { ... },
      "...": { "type": "values", "values": { ... } }
    }
  }
}
```

- 信道行为「字段 key: 值」的 Map，额外带 `band`（频段标志字节）
- 空信道（band 低 4 位为 0xF）导入时只写标志、跳过记录区
- 导入时自动净化未初始化值（0xFF）并自动补读缺失数据页

## 工程结构

```
QSRadio/
├── QSRadio/
│   ├── BLE/            # RadioManager（CoreBluetooth 传输层）、RadioController（业务层）
│   ├── Protocol/       # K8Frame（帧编解码/CRC16）、K8Messages（握手/读写报文）
│   ├── Models/         # RadioSchema（K8.json 解析）、RadioStore（数据缓存）、RadioTransfer（导入导出）
│   ├── Views/          # SwiftUI 界面（设备/信道/VFO/功能设置/设置）
│   └── Resources/      # K8.json（从官方 APK 提取的寄存器表定义）
└── QSRadio.xcodeproj
```

## 构建要求

- Xcode 15+，iOS 17.0+ 部署目标（真机开发于 iPhone 15 Pro / iOS 26 验证）
- 无第三方依赖，无需 SPM / CocoaPods

## 免责声明

本项目仅用于个人设备的数据备份与频率管理，请遵守当地无线电管理法规合法使用频率。逆向分析仅出于设备互操作目的。

## 致谢

- [Quansheng](https://qsfj.com/) 官方固件与 Android App
-极高的性价比手持电台生态（egzumer / f4huv 等开源固件社区）
