# 公共 iPhone 固件只读取证

研究日期：2026-11-26。目标机型为标准 iPhone 15 `iPhone15,4 / D37AP`、标准 iPhone 16 `iPhone17,3 / D47AP`；`iPhone17,5 / V59AP` 为 iPhone 16e 对照组。没有连接或修改真机，没有安装系统软件，没有下载整份 IPSW。

**用户所安装的 Build 尚未确认。** `samples/24B156/` 是明确选取的共同 Build 公共实验，Apple BuildManifest 实际声明 `ProductVersion=27.2.1`、`ProductBuildVersion=24B156`。不得把这个样本写成用户手机固件。

## 已实测：元数据与清单

- `raw/device-*.json` 是 IPSW.me API 原始响应。IPSW.me 是第三方索引，不是 Apple 官方 API；其中固件 URL 指向 Apple CDN。
- `firmware-table.csv` / `firmware-summary.json` 保存三个机型的下载 URL、版本、Build、签名状态、发布日期、SHA1、SHA256、size。签名状态只代表抓取时刻的索引结果。
- `raw/github-ipsw-release-latest.json` 是 blacktop 官方 GitHub release API 原始响应。
- `fetch-log.json` 保存元数据请求、响应头、时间与原始 JSON 的本地 SHA256。
- 三个公共 IPSW 的目录、BuildManifest.plist、Restore.plist 已用严格 HTTP 206 Range 读出；每个目录的 `evidence-receipt.json` 保存源站响应头、范围、实际流量、CRC 和提取文件本地 SHA256。
- 三者清单和 DeviceTree 都确认了各自 ProductType/board。它们是公开固件中的静态信息，不是从用户手机采集的信息。

重新抓取元数据：

```powershell
python fetch_metadata.py
```

只读提取明确 Build 的目录与小文件：

```powershell
python remote_zip.py --device iPhone15,4 --build 24B156 --output samples/24B156/iPhone15,4 --member BuildManifest.plist --member Restore.plist
python remote_zip.py --device iPhone17,3 --build 24B156 --output samples/24B156/iPhone17,3 --member BuildManifest.plist --member Restore.plist
python remote_zip.py --device iPhone17,5 --build 24B156 --output samples/24B156/iPhone17,5 --member BuildManifest.plist --member Restore.plist
python compare_manifests.py samples/24B156
```

脚本支持 ZIP64，拒绝服务端忽略 Range 后返回的整包 200，默认总传输上限 32MiB、单文件上限 16MiB，提取后检查 ZIP CRC。`--pattern` 只匹配 IPSW 外层 ZIP 成员，不能直接看见内部 APFS/AEA 中的 Camera.app。

## 已实测：共同组件声明与本地文件摘要的区别

`samples/24B156/manifest-comparison.json` 与 `manifest-components.csv` 只比较标准 `Customer Erase/Upgrade Install (IPSW)`，排除了 Research 和 Recovery 身份。

| 组件 | 三机清单声明 | 本地取证状态 |
|---|---|---|
| Cryptex1,AppOS | Path / SHA384 Digest / ZIP size 相同，16MiB | 只从 D37 下载一份；本地 SHA384 匹配其 Apple 清单摘要 |
| RestoreRamDisk | Erase/Upgrade 两组 Path / Digest / size 均相同 | 未下载，不声称本地文件相同 |
| OS / Cryptex1,SystemOS | 三机 Path / Digest 不同 | 未下载完整组件；它们是 AEA 封装，密文摘要不同不能证明解密后的代码不同 |
| ISP / DeviceTree / KernelCache | 三机声明不同 | 三个 DeviceTree 已实际提取解析；ISP/KernelCache 未下载 |

AppOS 的单份验证见 `samples/24B156/appos-local-hash-verification.json`。该证据不等于三份 AppOS 均本地比较，也不等于 Camera.app 或 dyld 框架已逐字节比较。

## 已实测：设备树与相机粗能力

三个 `DeviceTree.*.im4p` 已从 Apple CDN 取出，用经过 SHA256 校验的官方 `ipsw dtree --json` 解析。完整 JSON 在对应机型目录，过滤后的证据在 `devicetree-camera-isp-summary.json`。

- D37 `/arm-io/isp` compatible 包含 `isp,h13-generic`。
- D47 `/arm-io/isp` 包含 `isp,isp-generic-ex`，另有 ispRtb 和 ISP exclave 代理节点。
- V59 `/arm-io/isp` 包含 `isp,isp-generic-1`，也有 ispRtb。
- `/product/camera` 排除节点句柄 `AAPL,phandle` 后，D37 与 D47 的粗能力属性完全相同；V59 少三项。它们没有单独证明新摄影风格成像管线可运行。设备树中的粗能力键也不应直接当成镜头规格或最终 App 行为。

复现解析：

```powershell
python extract_indexed_member.py --device iPhone15,4 --build 24B156 --member Firmware/all_flash/DeviceTree.d37ap.im4p
./tools/ipsw-3.1.752-windows-x86_64/ipsw.exe --no-color dtree --json samples/24B156/iPhone15,4/Firmware/all_flash/DeviceTree.d37ap.im4p
python summarize_devicetrees.py samples/24B156
```

## 已实测：Windows 工具与 WSL

官方 blacktop/ipsw Windows x86_64 release `v3.1.752` 已下载到 `tools/`，ZIP 的 SHA256 与官方 GitHub release API digest 完全一致：`a5177ee0638e96a090c63b2ccfa2375d4088a7fa114cc02d1eda06e710dda55d`。下载与校验收据为 `tools/install-receipt.json`。

实际运行版本：`Version: 3.1.752, BuildCommit: 570f46f6faaaa4d21cb9d77993f4bb4053725aa5`。`extract`、`dyld`、`dtree`、`macho info`、`dyld extract`、`dyld str`、`macho disass` 的实际 `--help` 输出已保存到 `tools/`。

本机只读确认 Ubuntu-24.04 / WSL2 x86_64，`/dev/fuse` 存在，未找到 `apfs-fuse` 命令。没有为此修改 WSL 或系统。Linux 发行版也在官方 release 提供；传统 APFS 挂载需要额外工具，但本次优先尝试新版纯范围读取 `--ranged`，它不挂载或下载整份 DMG。

## 范围 APFS 提取：真实尝试与状态收据

官方 CLI 直接访问 Apple URL 时，HEAD 能力探测报不支持 Range；但自写脚本已经从相同 Apple URL 实际收到并校验多个 206 响应。因此这不是“固件完全不可读”。

`ranged_files.py` 用一个仅绑定 `127.0.0.1` 的临时、只读、字节不变代理，补充已经验证的 HEAD 长度/Accept-Ranges，透传 Apple 强 ETag，逐请求验证源站 ETag，处理 RFC 范围到 EOF 的裁剪。拒绝整包 GET，单请求不超过 64MiB，总上限默认 128MiB；CLI 完成或超时后关闭代理。每次尝试单独保存 `ipsw-transcript.txt` 和 `ranged-receipt.json`，失败不会被写成成功。

```powershell
python ranged_files.py --device iPhone15,4 --build 24B156 --ranged-dmg fs --pattern '^/(Applications/Camera\.app/(Info\.plist|Camera)|System/Library/CoreServices/SystemVersion\.plist|System/Library/PrivateFrameworks/(CameraUI|MediaCapture[0-9]*|AVFCapture)\.framework/.*\.(plist|json)|System/Library/MediaCapture/.*\.(plist|json))$' --output samples/24B156/ranged-camera-d37 --timeout 300 --max-total-mib 128
```

查看对应收据的 `status` / `exit_code` / `local_artifacts` 才能判断提取成功。不能因为 CLI 开始读 APFS，就说 Camera.app 已提取成功。早期失败目录已保留用于说明 HEAD、ETag、范围端点适配过程。

## 尚待取得的二进制与比较路线

本任务尚未取得用户实际 Build；本地仍没有足够证据声称已比较 Camera.app 或 dyld 成像框架字节。

1. 确认用户实际 `ProductVersion/BuildVersion`，用三个机型同一 Build 的 Apple BuildManifest 与 ZIP directory 选组件。重复上面的声明去重；AEA 密文不同不作代码差异结论。
2. 获取 Camera.app 的 executable / Info.plist；分别记录本地 SHA256、Mach-O UUID、架构、签名与 entitlements。执行 `ipsw macho info --sig --ent --loads --objc --strings Camera`，不是启动 Camera 可执行文件。
3. dyld 框架经常在 SystemOS 的 shared cache/subcache 中。先确定实际缓存路径及所有伴随子缓存，再只分析所需成像框架：CameraUI、AVFCapture、MediaCapture、CoreMedia、PhotoLibraryServices/Photos 相关框架。提取大缓存可能仍需要数 GB，尚未执行整份下载。
4. 取得缓存后，实际支持的命令形式为：

```text
ipsw dyld str DSC smartStyle smartstyle supportsSmartStyles setSmartStyleRenderingEnabled
ipsw dyld extract DSC /System/Library/PrivateFrameworks/AVFCapture.framework/AVFCapture --output extracted
ipsw macho info --objc --strings --symbols extracted/AVFCapture
ipsw macho disass extracted/AVFCapture --symbol EXACT_RESOLVED_SYMBOL --count 100
```

5. 对比代码、资源配置、硬件能力、ISP 固件各层。字符串或设置开关只算线索；需要追到配置读取与分支、会话重建、HEIC 风格辅助数据生成。最后仍需运行时验证才可证明 iPhone 15 上实际生效。没有在真机运行或修改这些组件。

官方工具来源：[安装说明](https://github.com/blacktop/ipsw/blob/master/www/docs/getting-started/installation.md)、[release](https://github.com/blacktop/ipsw/releases/tag/v3.1.752)、[提取实现](https://github.com/blacktop/ipsw/blob/v3.1.752/cmd/ipsw/cmd/extract.go)。脚本不关闭 TLS 校验，不请求账户、Cookie 或设备配对文件。
