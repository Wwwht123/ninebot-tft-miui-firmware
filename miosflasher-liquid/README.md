# miosflasher for iOS

> 当前维护版：内置 `mios-tft v1.3.0` 与新版 EVA 战术蜂窝主题，SwiftUI 界面改为兼容 iOS 16 的液态玻璃材质；支持一键清除本机保存的全部车辆配对密钥。
>
> 深度自查修复：对齐安卓的 IAP 命令号与 ACK 状态位置、BLE 单字节读取长度、会话计数器、TFT 版本回退寄存器；修复主题 BEGIN/COMMIT CRC 与目录序号、热点状态竞争，并增加刷写和删除二次确认。
>
> 配对修复：SN 按安卓实现解析为 14 位 ASCII 字母数字；握手帧只解密一次；握手 SN 无效时使用经过格式校验的蓝牙广播 SN，并拒绝发送空 SN 配对请求。
>
> 连接修复：蓝牙连接、发现服务、特征值和开启通知的超时计时器按连接代次隔离，旧连接超时不会误中断新连接；忽略非当前外设的迟到回调。BLE 写入优先使用带 GATT 应答模式并逐包等待，临时配对三帧认证的间隔严格对齐 Android（第三帧后同样等待 510ms 再发配对请求）。
>
> 主题协议修复：对齐安卓 v7.0 的 MTH1 传输顺序，优先走 UDP 16869、无响应再回退 TCP 16869，重连时自动切换优先传输；上传中断会自动重连、重新 HELLO 并从车机最后确认的偏移续传，支持 status=1 会话失步重新 BEGIN 对齐、status=5 分片重试（最多 24 次会话重连 + 2 次整包重启）；提交响应异常时用全新会话核对目录；主题目录、切换、删除、上传完成后均使用独立新连接刷新；切换/删除携带目录 seq 与槽位 CRC 校验；错误日志附带异常包头原始字节。

把 Android 版 `miosflasher v7.0`（`com.mios.flasher`，九号 TFT 仪表刷机工具）移植成原生 iOS 工程。
纯本地运行：BLE 直连车辆 + 加入车机热点走本地网络（刷机 TCP 16868，主题优先 UDP 16869 / 回退 TCP 16869），不经过任何服务器。

> 刷机有风险。仪表刷坏需要 BES2003 线刷救砖，请确认自己承担得起再动手。

## 一、目录结构

```
MiosFlasher-iOS/
├── MiosFlasher.xcodeproj/          # 可直接打开的 Xcode 工程（含共享 Scheme）
├── project.yml                     # XcodeGen 备选（可选）
├── Scripts/make_project.py         # 纯 Python 重新生成 pbxproj，不依赖 Xcode
└── MiosFlasher/
    ├── App/
    │   ├── MiosFlasherApp.swift    # @main
    │   └── AppModel.swift          # 状态机：连接→认证→取 IP→刷写→主题
    ├── BLE/BLEVehicleClient.swift  # CoreBluetooth：握手/配对/认证/寄存器读写
    ├── Core/
    │   ├── Bytes.swift             # 字节/小端读写
    │   ├── FrameCodec.swift        # Ninebot 明文帧、TCP 帧、校验和
    │   ├── NinebotCrypto.swift     # Encryption2（AES-ECB + SHA1 派生）
    │   ├── CRC32.swift             # zlib CRC32 / MD5 / SHA256
    │   ├── ZipReader.swift         # D2X5 包内 ZIP（stored + deflate）
    │   ├── FirmwarePackage.swift   # D2X5 四分区 + MD5 + BES/A7/ROMFS 校验
    │   ├── ThemePackage.swift      # NTM1 主题包校验
    │   ├── VehicleModelCatalog.swift
    │   └── PairingKeychain.swift   # 配对密钥存 Keychain
    ├── Net/
    │   ├── TCPSocket.swift         # 阻塞式 TCP socket + 帧流解析
    │   ├── UDPSocket.swift         # 阻塞式 UDP 数据报 socket（主题 16869）
    │   ├── WiFiOTAFlashClient.swift# TCP 16868：BEGIN/WRITE/CRC/RESET
    │   ├── ThemeClient.swift       # MTH1 协议：16869（优先 UDP，回退 TCP）
    │   └── HotspotJoiner.swift     # NEHotspotConfiguration + 可达性探测
    ├── UI/                         # SwiftUI 液态玻璃界面（Material、柔和高光与圆角浮层）
    ├── Resources/                  # 三个内置包（从 APK assets 原样取出）
    ├── Info.plist
    └── MiosFlasher.entitlements
```

## 二、编译与安装

**必须有一台 Mac**（macOS 13+，Xcode 15+），iOS 端没有绕过签名的办法。

1. 双击打开 `MiosFlasher.xcodeproj`。
2. 选中 target → **Signing & Capabilities** → Team 选自己的 Apple ID。
   - 免费个人账号即可，**Bundle Identifier 要先改成全局唯一**（如 `com.你的名字.miosflasher`）。
3. iPhone 用数据线连上，选中设备，`⌘R`。
4. 首次运行后到 iPhone「设置 → 通用 → VPN与设备管理」信任开发者证书。

免费账号限制：签名 7 天过期（重连一次 Xcode 重签即可）、最多 3 个 App、**没有 Hotspot Configuration 权限**（见第四节）。
想长期使用可花 688 元/年买开发者账号，或用 AltStore / Sideloadly 做自动续签。

### 没有 Mac 的三条路

| 方式 | 说明 |
| --- | --- |
| 云 Mac 租赁 | MacinCloud / Scaleway Apple silicon，按小时计费，远程桌面里装 Xcode 编译 |
| GitHub Actions | `macos-14` runner 可以 `xcodebuild` 出未签名 `.ipa`，再用 Sideloadly 在 Windows 上签名安装 |
| 借一台 Mac | 只用来编译一次也行，装好后 7 天内可用 |

`project.yml` 是给 XcodeGen 用的备选方案（`brew install xcodegen && xcodegen generate`）；
不想装 XcodeGen 也可以用 `python3 Scripts/make_project.py` 重新生成工程文件（加了新 Swift 文件之后跑一次）。

## 三、使用流程（与 Android 版一致）

1. **扫描车辆 → 连接**：自动做 BLE 握手，读出 SN 与车型。
2. **临时配对**：按提示按车把上的确认键（60 秒超时），成功后 16 字节密钥存进 Keychain，下次自动登录。
3. **取 Wi-Fi 信息**：认证通过后自动读 TFT 寄存器 `0x23/0xE3,0xEB,0xEF,0xF3`，得到 SSID / 密码 / IP / 端口。
4. **加入热点**：点「加入热点」（有权限时自动）或手动到「设置 → 无线局域网」连接。
5. **探测车机**：确认 `IP:16868` 可达，同时自动拉取主题目录。
6. **刷写**：选 `mios-tft v1.3.0` 或 `Stock 2.5.15 回滚`，也可从文件 App 导入自定义包。
7. **主题**：8 个槽位，可显示/删除/上传（内置 EVA 战术蜂窝）。

## 四、iOS 与 Android 的差异（重点）

| 能力 | Android 版 | iOS 版 |
| --- | --- | --- |
| 车机 Wi-Fi 直连 | Wi-Fi Direct（P2P） | **iOS 无 P2P API**，改为加入车机热点（SoftAP 客户端），入口不同、传输层相同 |
| 自动加入热点 | 无需授权 | `NEHotspotConfiguration` 需要 **Hotspot Configuration entitlement**，免费签名拿不到 → 手动连热点，App 里会显示 SSID/密码 |
| BLE 分包 | 请求 MTU 517，按 mtu-3 切 | 用 `maximumWriteValueLength` 自动协商（通常 182），写入逻辑相同 |
| 配对密钥存储 | Keystore AES-GCM 包裹后落盘 | 直接放 Keychain，`ThisDeviceOnly`（Secure Enclave 保护） |
| 后台传输 | 前台 Service | 不允许，**刷写过程中不要切后台/锁屏**，否则连接会断 |
| 主题 16869 传输 | 默认先 UDP，探测失败回退 TCP；重连时优先切换另一种传输 | 对齐安卓：优先 UDP（原始 MTH1 报文），失败回退 TCP（4 字节长度前缀）；重连时自动切换优先传输 |
| 界面 | 原生 View 拼装 | SwiftUI，配色/文案沿用安卓 |

默认构建**不带** Hotspot Configuration entitlement（`MiosFlasher/MiosFlasher.entitlements` 里两行 key 被注释掉了），
这样免费账号也能正常签名。如果你已经在 Apple Developer 后台给 App ID 勾上 Hotspot Configuration，
把这两行从注释里放出来，就没必要手动连热点了。

## 五、协议要点

**BLE 帧**：`5A A5 | len | src | dst | cmd | index | payload`，`len` 只表示 payload 长度。
**加密帧**：`3 字节头 | 加密 body | 4 字节 MAC | 2 字节计数器`，整帧长度 = payload + 13。

Encryption2：

- 初始密钥 `sha1(蓝牙名前16字节 + 97CFB802…0A5D)` 取前 16 字节，初始掩码 = `AES-ECB(key, 常量)`；
- 会话密钥 = `sha1(配对密钥 + auth)` 前 16 字节；
- 计数器 XOR 的 nonce = `[0,0,counter高,counter低] + auth[0..8]`，块首字节 `1`、末字节为块序号；
- MAC 用 `89` 打头、末字节为 body 长度的分组，CBC-MAC 结构，最后与 `1/0` 掩码异或取 4 字节。

**D2X5 固件包**：128 字节明文头（`D2X5` + 8 字节魔数 + 头长 128 + fwVer 必须是 `0x0002050F` = 2.5.15）+ 标准 ZIP，
必须同时含 `nuttx_ota.bin / nuttx_ap.bin / nuttx_a7.bin / nuttx_a7_psram_xip.bin` 及各自 `.md5`，
还要过 BES 尾部魔数 `1D 34 57 BE`、A7 长度头/4KB 对齐、MMU RX 边界、PSRAM 堆不重叠、`-rom1fs-` 校验和为 0。

**OTA 时序**（TCP 16868，`cmd` 为协议号）：

1. `cmd 7` BEGIN：`[int32 总长][16B MD5]` → 统一应答 `cmd 11`，`index=status`，`payload[1..2]=每 N 包回一次 ACK`，可选续传索引在 `payload[3..6]`；
2. `cmd 8` DATA：128 字节/包，`index = 包号 % N`，按 N 或最后一包等 ACK；
3. ACK `cmd 11`：`index=5` 表示乱序，`payload[0..3]=已确认包号`，从下一包重传（最多 10 次）；
4. `cmd 9` CRC：`[int32 累加和取反]` → 应答 `index` 必须为 0，车机开始写 Flash（最长等 35 秒）；
5. `cmd 10` RESET：`[0]`，等 600ms 后由仪表继续写入四个分区并自动重启。

**主题 MTH1**（16869，优先 UDP，回退 TCP）：24 字节头 `magic | ver | op | slot | pad | reqId | offset | length | crc32`；UDP 直接发送 MTH1 报文，TCP 前加 4 字节小端长度前缀；
上传 = `HELLO`（建会话时探测缓存）→ `BEGIN(20 字节 slug，slot=是否立即激活，整包 CRC32)` → `DATA(384 字节/片)` → `COMMIT(整包 CRC32)`；目录序号取响应头 `crc32` 字段；失败且尚未提交时发送 `ABORT`；长传断链后重连并核对返回的 offset 续传。

## 六、内置资源

| 文件 | 大小 | SHA-256 |
| --- | --- | --- |
| mios-tft_v1.3.0.bin | 4,157,087 B | `61187cdf92924d143caefe75765c594297f892c66281cc9c59ebff5d23452858` |
| Stock_TFT_2.5.15_FullAB_Rollback.bin | 3,995,664 B | `5e1ad2ce64c94f03183f2679c8ab5abc6c83dca2040d34332291b1be55db0a6a` |
| eva_system01.ntm | 377,384 B | `47f6f244526065359ea5bc022e020a531b33f977c7ac74720f11d3dd20080df0` |

Stock 回滚包来自原 APK `assets/`；当前 mios-tft 与 EVA 主题为本维护版替换资源。App 会在操作前运行 D2X5 / NTM1 全量校验。

## 七、已经验证到什么程度

在 Linux 上用 Swift 5.9.2 对本工程的核心代码做了实际编译与运行（CoreBluetooth / SwiftUI / Security 用替身模块，AES/MD5/SHA1/zlib 用 OpenSSL 替代 CommonCrypto/Compression）：

- Encryption2：初始帧与会话帧输出与「按 Java 源码独立写的 Python 参考实现」**逐字节一致**，加解密与 MAC 校验往返通过；
- `FirmwarePackage.validate` 对上面两个真实 D2X5 包**全部通过**（含解压、四分区 MD5、BES 魔数、A7 头、MMU 边界、ROMFS 校验和），说明偏移量常量是对的；
- `ThemePackage.validate` 对 EVA 主题通过（slug/title/854×480/两处 CRC）；
- 帧编解码、TCP 帧拆分/校验和往返通过。

**验证边界**：macOS GitHub Actions 可完成 Xcode 编译并生成 arm64 未签名 IPA；真车 BLE、热点和刷写仍必须实车验收。首次上车先只做连接、版本与热点信息读取，确认 SN、TFT/DIS 版本和 4 个 Wi-Fi 寄存器正常，再决定是否刷写。

## 八、安全边界

- 只在 `0x23/0x01` 读到 2.5.15 时才提示可以刷写；非 D2X5、非 2.5.15、缺分区、MD5 不符的包一律拒绝；
- 不提供 BLE 直接写 Flash 的路径（安卓 7.0 也只走 Wi-Fi OTA），避免半包变砖；
- 密钥只存本机 Keychain，App 不联网、不埋点、不上传任何车辆数据；
- 刷写过程中保持车辆通电、手机不锁屏。

## 九、后续可以补的

- 用 `Network.framework` 重写传输层，支持后台续传；
- 仪表 `0x23` 版本匹配表扩展（当前硬编码 2.5.15）；
- XCTest：把 `SwiftCheck` 里那几组向量固化成单测（`Encryption2Tests`、`FirmwareValidationTests`）。
