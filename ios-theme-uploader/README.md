# 米系主题上传 iOS 版

这是从 `miosflasher` 的 `.ntm` 主题管理功能重写的原生 SwiftUI 工程。第一版只做：

- 连接车机主题服务 TCP/UDP `16869`
- 校验并选择 `.ntm` 主题
- 上传、启用、刷新、删除主题槽位
- 显示试跑中 / 已启用 / 异常回退状态

不包含固件 OTA、BLE 认证、Wi‑Fi Direct 自动连接和 `.nbui` 插件上传。

## 使用前提

1. 车机已刷入支持 MTH 主题服务的米系 `mios-tft` 固件。
2. iPhone 已连上车机 Wi‑Fi / 热点，IP 通常是 `192.168.49.1` 或 BLE 信息中显示的 `192.168.1.1`，以车机实际地址为准。
3. 车辆停稳、车速归零，否则车机会返回安全锁错误。
4. 主题必须是米系 `.ntm`，不是九号 NBUI 的 `.nbui`。

## GitHub Actions 出 IPA

推送本目录到 GitHub 仓库后：

1. 打开仓库 **Actions**。
2. 选择 **Build unsigned IPA**。
3. 点 **Run workflow**。
4. 完成后在 Artifacts 下载 `MiosThemeUploader-unsigned-ipa.zip`，解压得到 `MiosThemeUploader-unsigned.ipa`。

该 IPA 未签名，需要用 Sideloadly、AltStore、Apple Developer 证书或其他自签工具签名后安装。免费 Apple ID 签名通常 7 天有效。

也可以在 Mac 上用 Xcode 打开 `project.yml` 生成的工程：

```bash
brew install xcodegen
xcodegen generate
open MiosThemeUploader.xcodeproj
```

然后在 Xcode 的 Signing & Capabilities 中选择自己的开发者 Team。

## 协议要点

- MTH 魔数：`MTH1`
- 端口：TCP/UDP `16869`
- 分片大小：384 B
- 主题头：128 B，NTM1/ABI 1，854×480
- 指令：HELLO=1、LIST=2、BEGIN=16、DATA=17、COMMIT=18、SELECT=32、DELETE=33

提交阶段如果网络中断，App 会提示“结果待确认”。此时应先刷新目录核对，不要立刻重复上传。
