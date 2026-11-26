# iPhone 15 摄影风格与成像研究：阶段报告

研究目标：iPhone15,4 / A16；参考：iPhone17,3 / A18；对照：iPhone17,5（16e）。更新：2026-11-27。本报告为进行中的实证记录，不是项目完成或算法移植成功声明。

## 设备连接

已从苹果官方安装包取得 Mobile Device Support 与 Apple USB 驱动，验证签名后安装，解决原先仅绑定 MTP 驱动、usbmux 枚举为 0 的问题。pymobiledevice3 11.64.0 已实际配对，读到 ProductType=iPhone15,4、HardwareModel=D37AP、ProductVersion=26.2、BuildVersion=23C55。配对记录仅在本机研究目录保存，不上传仓库。

用户已明确批准真机验证，并亲自开启开发者模式、重启确认、在本机签名安装原型、信任开发者证书。已用 userspace USB tunnel 连接 RSD 并实际建立 DVT；未挂载开发者镜像。没有刷机、降级、擦除数据或替换系统文件。初版原型启动闪退，详见下文；尚未验证拍摄或导入实验照片。

## 固件与静态证据

已整理三个机型共 113 条固件索引，找到 25 个共同 Build。IPSW.me 仅作为第三方下载索引；实际文件来自 Apple CDN。初期 24B156 为公共共同 Build 实验，绝非用户手机版本；确认真机后，已获取三个机型的 23C55 BuildManifest/Restore，并开始下载 15/16 的完整 23C55 IPSW。未完成整包 SHA256 验证前，不标记整包下载成功。

初期 24B156 已通过 HTTP 206、ZIP CRC 提取三个 BuildManifest、Restore 清单及 DeviceTree，并保留来源范围与文件摘要。已验证官方 blacktop/ipsw 3.1.752 发行包 SHA256，并用其解析设备树。以下四项设备树/16MiB AppOS 观察属于 24B156，不能当作 23C55 二进制比较：

- 三机 Cryptex1,AppOS 在 Apple 清单中的路径、摘要及尺寸相同。只下载了一份 16MiB 组件，并验证本地 SHA384 匹配清单；未声称三份本地文件逐字节比较。
- OS 与 SystemOS 的 AEA 封装摘要不同。封装不同不能证明解密后的 Camera.app 或框架代码不同。
- iPhone 15 与 16 的 `/product/camera` 粗能力属性排除句柄后相同；这些属性不足以定位新摄影风格的启用条件。
- ISP 节点与固件标识不同。iPhone 15 为 h13-generic；iPhone 16 为 isp-generic-ex，并有额外 ISP/exclave 相关节点。这证明相关硬件/固件层有差异，不能单独证明摄影风格 2 必须依赖 A18。

23C55 的 15/16/16e AppOS 清单路径、摘要、尺寸相同，SystemOS AEA 尺寸均为 1,912,602,624 字节，但密文摘要不同。23C55 范围提取已取得 iPhone 15 的 SystemVersion.plist；首次 fs 镜像精确路径搜索没有返回 Camera 文件，不能据此断言相机不存在。正在查找其他系统镜像路径，尚未获得可供完整比较的 Camera.app、CameraUI、CameraKit、AVFoundation 或 dyld 成像框架。因此目前没有二进制相同、调用关系或完整降噪算法已定位的结论。

## HEIC 文件实验

已获取并保留 43 张公开原始 HEIC，包含标准 iPhone 15、16。标准 iPhone 16 的 IMG_0036（iOS 18.5）包含原生 styles、linearthumbnail、StyleDeltaMap、HDR 和语义辅助图，作为文件结构阳性对照。完整来源、EXIF 型号、iOS 字符串及 SHA256 见证据索引；照片没有上传仓库。

在两张标准 iPhone 15 和一张 iPhone 15 Pro 原片上实际运行 Shalielie，三例均满足主 HEVC 载荷逐字节相同、相关编码属性相同、同一 libheif SDR 解码像素 SHA256 相同。原有 item 中仅 Exif 变化，新增风格与线性缩略图等辅助数据。此结果验证文件机制，不代表 Apple Photos 的 EDR/HDR 渲染或真机编辑已经验证。

实际发现：上游以 grid tiles 判断 HDR，可能把单个 hvc1 HDR 增益图误分类为 SDR。两张标准 iPhone 15 样片须显式使用实验性 `--sdr` 才通过；原有 HDR 载荷依旧保留。此标记不能解释为原图真的没有 HDR。

原生 16 样片的系数与曲线不是 identity，而移植版使用 identity/估算或 donor 统计。因此当前证据支持“增补可编辑数据”，不支持“复制完整 iPhone 16 色彩、降噪或实时预览算法”。样片并非同场景成对采集，不计算无意义的跨照片 PSNR/色差作为画质等同性证据。

## 原型与构建

原型使用公开 AVFoundation 拍摄，原始文件与 JSON 配方在 App 内分离保存。自定义 Core Image 调色、系统照片风格移植是两条独立路径。当前没有苹果风格的实时取景预览；自定义调色也不得当作 iPhone 16 私有算法。

工程结构检查通过。私有仓库已提交源码与经用户明确批准的公开派生 Profiles；Live Photo 模板未提交。已修正跨平台 Path 排序以及两处上游 Swift 表达式类型检查超时。GitHub Actions run 45849752053（提交 b7bd7cea719f40ae4234cfc9df3df29093399307，Xcode 16.4）实际完成：5 项模拟器测试 0 失败、真机 Release 编译成功、未签名 IPA 打包成功。下载 ZIP 的 SHA256 匹配 GitHub artifact digest；IPA SHA256 为 48f1bd3fdd5e6cc0a85254e6723dcd8b58d8b4d48233d72bc96ad97cfc44dc0c。IPA CRC、iPhoneOS 平台、最低 iOS 17、内嵌框架及未包含 Live 模板已检查。未签名 IPA 不等于已安装或真机验证。

## 可行性边界与下一步

### 启动缺陷修复状态

初版虽然编译与模拟器测试通过，实际真机 build 1 在 dyld 阶段崩溃：嵌入的 StylePortCore 被错误链接到 /Library/Frameworks 绝对路径。已从真机提取五份本 App 的崩溃报告并在旧 IPA 的 Mach-O 中复现问题。build 2 已修正 @rpath，云端 5 项测试、真机编译和打包后依赖检查通过，本机检查一致。修复版待用户覆盖签名安装后继续真机验证，不能把此次构建成功视为启动成功。证据与 IPA 摘要见 LAUNCH-CRASH.md。

1. 已确认真实系统 26.2/23C55，继续同 Build 固件比较。
2. 比较实际 Camera/框架代码、能力配置与资源；相同文件优先追能力条件，不做文件替换。
3. 真机写入范围与备份恢复方案已获用户明确批准；先修复并验证独立原型启动，再采集实验照片。
4. 用原生 16 HEIC、15 原片、15 移植版分别作为阳性、阴性、实验组，验证换风格、二维盘、保存重开、人物背景响应、HDR 与崩溃日志。
5. 实时预览和拍摄降噪必须另行定位输入、接口、权限及 ISP 依赖；不能从照片编辑算法可运行推导整个采集链可移植。

目前证据不足以判断“完整可移植”或“必定不可移植”。未取得的运行时和参考真机数据保持明确缺失。
