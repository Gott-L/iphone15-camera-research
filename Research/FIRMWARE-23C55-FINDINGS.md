# 23C55 同 Build 固件与原生接口证据

目标 iPhone15,4 / iOS 26.2 / 23C55 已由 USB lockdown 实测。参考为 iPhone17,3。以下均为离线提取与静态分析，不含参考 iPhone 16 的运行时观察。

## 原始固件

两份完整 IPSW 均来自 Apple `updates.cdn-apple.com`，已下载完成，整包 SHA256 与索引期望摘要匹配，并保留在本机研究目录。

| 设备 | 字节数 | SHA256 |
|---|---:|---|
| iPhone15,4 | 10109818999 | c6f5d1aeb475bed6ec9e42f4e8c39a48d9b4f80bf9b1ca844d31df523f0e87e5 |
| iPhone17,3 | 10779588784 | 7094c8c6af4ea544492b9c2717495107c4f65c4437046fb3082fc892d1b22928 |

IPSW.me 仅用于索引。BuildManifest/Restore、设备树、范围读取及整包校验回执保留在 work；没有刷机、挂载手机文件系统或执行恢复。为避免 C 盘空间不足，参考机 dyld 缓存与生成的符号索引已移至 D 盘专属研究目录，迁移位置另有本机记录。

## 实际文件差异

Camera 的实际固件路径为 `/private/var/staged_system_apps/Camera.app/Camera`。最初只搜索 `/Applications/Camera.app` 没有命中属于路径不完整，不代表固件不含相机。

- 两机 Camera 主程序均为 100624 字节，SHA256 同为 `f6e9978bdbd1123cd0c2cc50e68d36e6a5025f12d0f865b9ef970669c8cd85bb`，逐字节相同。
- CameraUI 从两机 dyld 缓存分别导出。UUID 同为 `2fab7be7422b369aa0c772d8a7729819`，包括执行代码 `__text` 在内的全部 `__TEXT` 节摘要相同。导出文件整体摘要不同，不能把它们描述为整个文件完全相同。
- CMImaging UUID 和导出尺寸相同，但 `__text`、stubs、部分 ObjC 元数据及 unwind 节存在差异，尚未对差异逐条归因；目前不判断它们代表算法变化还是缓存构建/布局调整。
- `SmartStyleV1` 处理器、其 default.metallib、两份 Smart Style tuning plist 等实际文件相同。CameraUI/Camera 的 Assets.car、ShutterLiquid.metallib 等不同，参考提取中还出现额外 onboarding HEIC 和 binaryArchive.g17p。不能把所有资源不加分析地替换到 A16。

两次文件检索范围并不完全相同。交集中的 107 个文件相同、7 个不同；9 个仅在参考检索结果出现。这些统计限于已提取路径，不是整个 IPSW 的文件统计。机器可读摘要与逐节哈希见 firmware-23C55-summary.json。

## 已定位的调用与门控

Camera 入口反汇编中，`0x10000171c` 调用 `CAMApplicationMain`，该符号由 CameraUI 导入。大量界面与采集逻辑因此位于框架，替换相同的 Camera 主程序没有意义。

CameraUI 的真实接口包括：

- `CAMCameraViewController`，含 `initWithNibName:bundle:`、`capturePhoto`、`startRecording`、`stopRecording` 和 viewfinder/capture controller 关联。
- `CAMCaptureCapabilities` 的 `smartStylesSupported`、`semanticStylesSupport`、`semanticStylesVersion`、`semanticStyleSupportForMode:devicePosition:`。
- `CAMFullscreenViewfinder` 的 Smart Style 控件加载、显示和选择器方法。

已实际反汇编：

1. `smartStylesSupported` 读取对象偏移 `0x84` 的布尔值。
2. `semanticStyleSupportForMode:devicePosition:` 根据该布尔值选择 Smart Style 或旧 Semantic Style 支持逻辑，再与 `semanticStylesSupport` 取按位与。
3. `initWithHostProcess:` 的相关分支查询 `AVGQDeviceSupportsSemanticStyles`，设置支持掩码 `0xf`，并通过一个整数 AVGestalt 查询、`CAMFeatureDevelopmentAllowSmartStyles` 偏好值及其他布尔门控计算 Smart Style 状态。尚未完全还原其他布尔门控来源，不能把单一偏好键当作充分条件。
4. 默认 `CAMCameraViewController initWithNibName:bundle:` 调用 common initialization，使用 overrides=nil、emulation=0、设备初始布局、privateOptions=0。新适配器按这个已观察到的初始化路径调用。
5. 单例初始化 block（`0x1a3a85004`）按主 Bundle ID 分配 hostProcess：`com.apple.camera` 与 `com.apple.dt.xctest.tool` 为 0，CameraMessagesApp 为 2，MobileSMS 为 1，Photo-Booth 为 3，其余路径继续区分 4/5。常量通过缓存 CFString 的字符串指针核对，未篡改本 App 的身份或写系统偏好。直接使用基础控制器的类方法 `isEmulatingImagePicker` 返回 0。当前原生宿主只显示部分模式，宿主分类与其他初始化依赖仍需分开验证，不能只从界面外观断言它处于某种模拟模式。

没有向 `com.apple.camera` 的系统偏好域写入开发开关。实验请求仅通过已验证类型的对象属性，调整本测试 App 进程内的能力对象并记录前后值；关闭实验恢复原值。请求掩码与 version 来自静态代码分支，不是伪造的 iPhone 16 运行时测量。

## 原生渲染器的输入线索

在 iPhone 15 的 CMImaging 中已实际找到 `CMISmartStyleV1`、`CMISmartStylePixelBufferRendererV1`、`CMISmartStyleMetalRendererV1` 及多个 StyleEngine 统计/系数阶段。像素缓冲渲染器有 `isStreaming`、inputStyle、主图、线性图、HDR gain map、人物/皮肤/天空 mask、统计矩形等输入，并提供 setup/prepare/process 接口。

这些接口与输入说明了后续适配方向，但没有证明仅喂普通 RGB 预览就能得到原生成像；仍需核对格式、元数据、语义图、调色参数、权限和真实运行结果。

## 已验证与缺失证据

已验证 A16 目标机的原生“照片”新版二维盘及保存重开，见 NATIVE-PHOTOS-TEST.md。build 5 手动启动的 CameraUI 基线组和风格请求组均可显示原生相机控件；请求组右上角控件被 App 的 X 遮挡，修复见 NATIVE-CAMERA-RUNTIME.md。拍前二维盘操作、原生实时预览、实际风格拍摄，以及 iPhone 16 主摄色彩/降噪等同性仍未通过。没有参考 iPhone 16 的实机运行数据。
