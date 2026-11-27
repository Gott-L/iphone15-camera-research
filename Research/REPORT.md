# iPhone 15 摄影风格与成像研究：阶段报告

研究目标：iPhone15,4 / A16；参考：iPhone17,3 / A18；对照：iPhone17,5（16e）。更新：2026-11-27。本报告为进行中的实证记录，不是项目完成或算法移植成功声明。

## 设备连接

已从苹果官方安装包取得 Mobile Device Support 与 Apple USB 驱动，验证签名后安装，解决原先仅绑定 MTP 驱动、usbmux 枚举为 0 的问题。pymobiledevice3 11.64.0 已实际配对，读到 ProductType=iPhone15,4、HardwareModel=D37AP、ProductVersion=26.2、BuildVersion=23C55。配对记录仅在本机研究目录保存，不上传仓库。

用户已明确批准真机验证，并亲自开启开发者模式、重启确认、在本机签名安装原型、信任开发者证书。已用 userspace USB tunnel 连接 RSD 并实际建立 DVT；未挂载开发者镜像。没有刷机、降级、擦除数据或替换系统文件。初版闪退已修复，build 3 全屏取景和实际拍摄已验证，已从本 App 备份两张 8064×6048 HDR HEIC。系统“照片”的原生二维风格盘及保存重开已由用户实测确认，见 NATIVE-PHOTOS-TEST.md。

## 固件与静态证据

已整理三个机型共 113 条固件索引，找到 25 个共同 Build。IPSW.me 仅作为第三方下载索引；实际文件来自 Apple CDN。初期 24B156 为公共共同 Build 实验，绝非用户手机版本；确认真机后，已获取三个机型的 23C55 BuildManifest/Restore，并完整下载、校验 15/16 的 23C55 IPSW，保留整包和摘要。

初期 24B156 已通过 HTTP 206、ZIP CRC 提取三个 BuildManifest、Restore 清单及 DeviceTree，并保留来源范围与文件摘要。已验证官方 blacktop/ipsw 3.1.752 发行包 SHA256，并用其解析设备树。以下四项设备树/16MiB AppOS 观察属于 24B156，不能当作 23C55 二进制比较：

- 三机 Cryptex1,AppOS 在 Apple 清单中的路径、摘要及尺寸相同。只下载了一份 16MiB 组件，并验证本地 SHA384 匹配清单；未声称三份本地文件逐字节比较。
- OS 与 SystemOS 的 AEA 封装摘要不同。封装不同不能证明解密后的 Camera.app 或框架代码不同。
- iPhone 15 与 16 的 `/product/camera` 粗能力属性排除句柄后相同；这些属性不足以定位新摄影风格的启用条件。
- ISP 节点与固件标识不同。iPhone 15 为 h13-generic；iPhone 16 为 isp-generic-ex，并有额外 ISP/exclave 相关节点。这证明相关硬件/固件层有差异，不能单独证明摄影风格 2 必须依赖 A18。

23C55 的 15/16/16e AppOS 清单路径、摘要、尺寸相同，SystemOS AEA 尺寸均为 1,912,602,624 字节，但密文摘要不同。两台主研究机的完整 IPSW 均已完成 SHA256 校验，已提取真实 Camera、CameraUI、CMImaging、dyld 缓存与资源。Camera 主程序逐字节相同；CameraUI UUID 和全部 __TEXT 节相同。CMImaging UUID/尺寸相同但部分代码与元数据节不同，差异尚未归因。已反汇编入口和 Smart Style 能力分支；没有声称所有框架相同、降噪链已完整还原或参考真机实验已完成。详细摘要见 FIRMWARE-23C55-FINDINGS.md 和 firmware-23C55-summary.json。

## HEIC 文件实验

已获取并保留 43 张公开原始 HEIC，包含标准 iPhone 15、16。标准 iPhone 16 的 IMG_0036（iOS 18.5）包含原生 styles、linearthumbnail、StyleDeltaMap、HDR 和语义辅助图，作为文件结构阳性对照。完整来源、EXIF 型号、iOS 字符串及 SHA256 见证据索引；照片没有上传仓库。

在两张标准 iPhone 15 和一张 iPhone 15 Pro 原片上实际运行 Shalielie，三例均满足主 HEVC 载荷逐字节相同、相关编码属性相同、同一 libheif SDR 解码像素 SHA256 相同。原有 item 中仅 Exif 变化，新增风格与线性缩略图等辅助数据。此结果验证文件机制，不代表 Apple Photos 的 EDR/HDR 渲染或真机编辑已经验证。

实际发现：上游以 grid tiles 判断 HDR，可能把单个 hvc1 HDR 增益图误分类为 SDR。两张标准 iPhone 15 样片须显式使用实验性 `--sdr` 才通过；原有 HDR 载荷依旧保留。此标记不能解释为原图真的没有 HDR。

原生 16 样片的系数与曲线不是 identity，而移植版使用 identity/估算或 donor 统计。因此当前证据支持“增补可编辑数据”，不支持“复制完整 iPhone 16 色彩、降噪或实时预览算法”。样片并非同场景成对采集，不计算无意义的跨照片 PSNR/色差作为画质等同性证据。

## 原型与构建

后备相机使用公开 AVFoundation 拍摄，原始文件与 JSON 配方在 App 内分离保存。自定义 Core Image 调色、系统照片风格移植是两条独立路径。当前尚未验证苹果风格实时取景预览，自定义调色不得当作 iPhone 16 私有算法。build 5 已签名安装，新增原生 CameraUI 宿主和本 App 进程内风格能力实验，回读确认请求值生效，重新冷启动恢复原值，不改系统能力缓存或偏好。用户手动进入基线组已确认出现正常苹果相机界面。DVT 自动启动导致普通模式也黑屏，不能将此归因于风格算法；详见 NATIVE-CAMERA-RUNTIME.md。build 6 正补充标准 UIKit 宿主及无需重启的限定 USB 诊断通道。

工程结构检查通过。私有仓库已提交源码与经用户明确批准的公开派生 Profiles；Live Photo 模板未提交。已修正跨平台 Path 排序以及两处上游 Swift 表达式类型检查超时。GitHub Actions run 45849752053（提交 b7bd7cea719f40ae4234cfc9df3df29093399307，Xcode 16.4）实际完成：5 项模拟器测试 0 失败、真机 Release 编译成功、未签名 IPA 打包成功。下载 ZIP 的 SHA256 匹配 GitHub artifact digest；IPA SHA256 为 48f1bd3fdd5e6cc0a85254e6723dcd8b58d8b4d48233d72bc96ad97cfc44dc0c。IPA CRC、iPhoneOS 平台、最低 iOS 17、内嵌框架及未包含 Live 模板已检查。未签名 IPA 不等于已安装或真机验证。

## 可行性边界与下一步

### 启动缺陷修复状态

初版虽然编译与模拟器测试通过，实际真机 build 1 在 dyld 阶段崩溃：嵌入的 StylePortCore 被错误链接到 /Library/Frameworks 绝对路径。已从真机提取五份本 App 的崩溃报告并在旧 IPA 的 Mach-O 中复现问题。build 2 修正 @rpath，云端测试、真机编译和 IPA 依赖检查通过，用户已确认可以打开。build 3 全屏取景已验证，build 5 也已签名覆盖安装。DVT 启动展示问题单独追踪，不混同早期已修复的 dyld 崩溃。证据与 IPA 摘要见 LAUNCH-CRASH.md。

1. 已确认真实系统 26.2/23C55，继续同 Build 固件比较。
2. 比较实际 Camera/框架代码、能力配置与资源；相同文件优先追能力条件，不做文件替换。
3. 真机写入范围与备份恢复方案已获用户明确批准；先修复并验证独立原型启动，再采集实验照片。
4. 原生二维盘及保存重开已通过；继续核对生成副本的主图/HDR 保留、人物背景响应和性能。优先 1× 物理主摄与同主摄 2×，原始硬件标定保持 15 版本。
5. 实时预览和拍摄降噪必须另行定位输入、接口、权限及 ISP 依赖；不能从照片编辑算法可运行推导整个采集链可移植。

依用户最新补充，空间照片/视频、微距与超广角自动对焦允许作为独立可选实验，仍须保留 15 的驱动、ISP、传感器配置、镜头与双摄标定；不能将软件模拟标成原生光学能力。分层范围、依赖与恢复边界见 PORTING-BOUNDARIES.md。整体尚未完成，未取得的运行时和参考真机数据保持明确缺失。
