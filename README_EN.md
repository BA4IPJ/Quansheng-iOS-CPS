# Quansheng-iOS-CPS — Quansheng UV-K10 Pro iOS Bluetooth Programmer

[中文说明 → README.md](README.md) | **English**

A native iOS Bluetooth programming / configuration app for the **Quansheng UV-K10 Pro (K8 firmware)**, built by reverse-engineering the official Android app (QUANSHENG 1.2.0). Implemented in SwiftUI + CoreBluetooth with zero third-party dependencies.

> Current version: 0.9.02

## Features

- **Bluetooth connection**: scan & connect to the radio, automatic handshake (K8 protocol 700/701), firmware version reading
- **Read / write frequencies**: full read of 999 channels plus the valid-channel flag area (~65 seconds), with percentage progress display
- **Channel management**:
  - Add channels (schema-driven default values, automatic band flag calculation)
  - Edit channels (name / RX & TX frequency / shift direction / CTCSS·DCS tones / power / bandwidth / squelch and all other fields)
  - Delete channels (swipe left or in-channel delete button)
  - Drag-to-reorder (entire 64-byte record + band flag move together, across empty slots)
- **Full tone support**: analog CTCSS (67.0–254.1 Hz), digital DCS (full code table), type→value linked pickers
- **VFO frequency mode** and function settings editing
- **Configuration import / export**: JSON format aligned with the official Android app's document skeleton (schemaVersion 2), for backup & restore
- **Unified write flow**: all edits / deletions / reordering go to a local cache first, then are written back to the radio at once via "Write Changes"
- **Localized UI** (Chinese & English)

## Supported Devices

| Device | Firmware | Status |
|--------|----------|--------|
| Quansheng UV-K10 Pro (K8) | 8.01.53 (tested) | ✅ |

K5/K8-family firmware sharing the same protocol should work in theory but is not individually verified.

## Installation

### Self-signing with Xcode (recommended)

1. Open `QSRadio.xcodeproj` in Xcode and set your own signing certificate & provisioning profile;
2. Connect your iPhone and press `Cmd+R`;
3. Or sign/install from the command line with `xcodebuild` + `codesign`.

### Unsigned IPA

Releases include an **unsigned IPA** (`Quansheng-iOS-CPS-x.y.z-unsigned.ipa`) that can be installed with:

- AltStore / SideStore / Sideloadly / TrollStore and similar self-signing tools;
- Or re-signed with an enterprise certificate for distribution.

### Usage flow

```
Scan → Connect (auto handshake) → Read Device Data → Edit channels/settings → Write Changes
                                                   ↘ Export config / Import config
```

## K8 Bluetooth Protocol Notes (reverse-engineered)

Protocol analysis was derived from blutter decompilation of the official Flutter APK:

- **Frame format**: `AB CD | bodyLen(u16LE) | type(u16LE) | payloadLen(u16LE) | payload | CRC16(u16LE) | DC BA`
- **CRC16**: initial value 0xFFFF, reflected polynomial 0x8408, **computed from offset 4 (the type field)** covering `type + payloadLen + payload`, result inverted
- **Handshake**: type 700 → 701, 48-byte payload (magicCode + UTC timestamp + flag=0)
- **Read / write**: type 707/708 (read), 709/710 (write); request payload `[0..3] addr | [4..5] len | [8..11] magicCode` (magicCode is session auth obtained during handshake)
- **GATT**: FF12 service (FFF2 write / FFF3 notify) plus the 5833FF01 private service; subscribe to **all** notify characteristics; writes are chunked in 20-byte pieces
- **Channel table**: 999 channels × 64-byte records; the band flag area lives at `0x11000`, one byte per channel, low nibble `0xF` = empty
- **Band flag**: must match the RX frequency's band segment (108/136/174/350/400/470 MHz), otherwise the firmware shows the segment's default frequency

## Config File Format

```json
{
  "deviceModel": "UV-K10 Pro",
  "schemaVersion": 2,
  "savedAt": "2027-01-02T00:31:13Z",
  "payload": {
    "deviceModel": "UV-K10 Pro",
    "tables": {
      "channel_list": { "type": "list", "dataList": [ { "name": "...", "receiveFrequency": "439.350", "band": 5 } ] },
      "vfo": { },
      "...": { "type": "values", "values": { } }
    }
  }
}
```

- Channel rows are `{field-key: value}` maps plus `band` (band flag byte)
- Empty channels (band low nibble = 0xF) only get their flag written on import
- Import automatically sanitizes uninitialized values (0xFF) and fetches missing data pages from the radio

## Project Layout

```
QSRadio/
├── QSRadio/
│   ├── BLE/            # RadioManager (CoreBluetooth transport), RadioController (business layer)
│   ├── Protocol/       # K8Frame (framing/CRC16), K8Messages (handshake/read/write packets)
│   ├── Models/         # RadioSchema (K8.json parser), RadioStore (data cache), RadioTransfer (import/export)
│   ├── Views/          # SwiftUI screens (Device / Channels / VFO / Function Settings / Settings)
│   └── Resources/      # K8.json (register table extracted from the official APK)
└── QSRadio.xcodeproj
```

## Build Requirements

- Xcode 15+, iOS 17.0+ deployment target (verified on iPhone 15 Pro / iOS 26)
- No third-party dependencies — no SPM / CocoaPods needed

## Disclaimer

This project is intended for personal device backup and frequency management only. Use frequencies in compliance with your local radio regulations. Reverse engineering is done solely for device interoperability.

## Credits

- [Quansheng](https://qsfj.com/) official firmware and Android app
- The open-source firmware community (egzumer / f4huv and others)
