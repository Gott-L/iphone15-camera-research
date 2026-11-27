# Palette 相机原型

面向 iPhone、最低 iOS 17 的独立 SwiftUI 相机。提供原生高质量拍摄、可逆的自定义调色，以及向 HEIC 副本添加苹果摄影风格辅助数据的实验入口。它不会把 iPhone 15 的硬件或原生相机管线变成 iPhone 16。

## 当前验证状态

Build 17 已在 iPhone15,4 / iOS 26.2 / 23C55 上验证固定参考图的原生目标渲染及学习/应用；曲线解析和黑块已修复。同参数跨两次运行像素一致。此证据不等于拍前实时预览、真实 iPhone 15 输入、HDR 或原始风格撤销完成。

Build 18 接入原生二维盘的取景页入口、真实 Live Photo 采集/本地配对/系统照片保存、120/240 fps 慢动作原片及慢速副本、间隔采帧延时摄影、设备实际支持的防抖选择、原片 HDR 显示、本机语义图/深度及原始 HEIC 增益图检查。新增三项媒体与存储测试，合计九项；编译、测试及真机结果应以对应构建记录为准，不能从源码存在推定成功。

用户指定的完整目标是：新一代摄影风格、新版相册调色盘、人像肤色优化、色彩映射、主摄降噪、HDR 效果优化、超广角自动对焦、微距摄影。前六项需验证真实场景输入和像素效果；后两项不能以能力位改写、数码裁切或界面按钮冒充。已取得的超广角原生能力读数为自动/连续/触点对焦均 false，minimumFocusDistance=-1；全部枚举格式空间视频支持数为 0。

本批真机清单从“更多 → 本批功能验证清单”或拍摄控制的清单按钮打开。勾选仅记录用户亲自观察的结果。检查完成后回到原生相机适配页，可经 USB 取回本 App 的有限诊断键/类型/长度；不导出新拍摄的照片或视频。

## 使用流程

1. 拍摄照片，或通过“原始文件”导入原始 HEIC。也可从系统选择器选单张静态照片；选择器使用当前编码，文件导入更适合保留已有原始文件。不会读取整个照片库；Live Photo 通过本 App 原生相机采集，外部导入仍限静态照片。
2. 原片首先按原始字节保存在 App 的 `Documents/Captures/<UUID>/`；同目录另存 `record.json` 与 `recipe.json`。调整配方不会改写原片。
3. “自定义风格”预览使用 App 自己的 Core Image 调色，二维盘控制色调与色彩；冷暖和强度另有滑块。预览异步去抖，旧任务不会覆盖较新的配方预览。
4. 点击“保存自定义风格副本”才添加一张 SDR 副本到系统照片。这种重渲染不保证保留 HDR 增益图、深度或完整元数据。“保存原片”则写入原片容器字节。
5. “苹果风格（实验）”只调用本地 `StylePortCore` 为原始 HEIC 的副本附加辅助数据，再添加到系统照片。到系统“照片→编辑→风格”检查实际结果。App 不模拟苹果的原生风格渲染；`eligibility = port` 也不保证你的系统能够编辑。
6. “允许 SDR”默认关闭。开启只放宽辅助数据移植条件，不会生成 HDR。失败会显示原因，并保留 App 内原片。
7. “导出原片与配方供研究”通过系统分享面板导出原文件、配方和诊断 JSON。诊断包含运行系统、实际编码尺寸、EXIF 方向和两个 eligibility 结果。原片可能保留原有拍摄信息，导出给谁由你选择。

相机的 2× 使用物理主摄裁切变焦，不是独立光学长焦。请求最大受支持的 12/48MP 类尺寸；48MP 的实际像素约为 48.8 百万。24MP 融合及 deferred 交付未启用；Live Photo 和语义辅助图采集改用受支持的约 12MP 请求，实际输出尺寸以拍摄后的诊断为准。空间照片/视频、微距、超广角自动对焦作为独立实验继续探测，未宣称增加了光学或机械能力；所有原始硬件配置与标定保持不变。

重要照片请主动导出。删除 App 会同时删除其本地原片。App 通过 Files 文件共享开放自己的 Documents 目录，不需要相册全库读取权限。

## Mac 构建与实机测试

需要 Mac、Xcode 16 或更新版本及相应 iOS SDK。Xcode 的版本还需支持真机当前系统。Windows 可以维护源码与重新生成工程，但不能用 Apple 官方工具链在本机编译 iOS App。

在工程根目录运行：

```sh
python3 scripts/generate_project.py
python3 scripts/validate_project.py
open PaletteCamera.xcodeproj
```

在 Xcode 选择 `PaletteCamera` scheme，给 App target 设置自己的唯一 Bundle Identifier 和开发团队，连接自己的 iPhone 后运行。免费 Personal Team 可用于个人实机测试，描述文件通常 7 天过期，需要重新部署。不要把账号密码或签名私钥写进仓库。

项目使用本地动态框架 `StylePortCore.framework`，资源 `Profiles` 作为完整文件夹复制到框架 bundle；不依赖 Swift Package、CocoaPods、Homebrew 或 MediaPipe。

### 模拟器单元测试

先用 `xcrun simctl list devices available` 查看已安装模拟器，再执行，例如：

```sh
xcodebuild test -project PaletteCamera.xcodeproj -scheme PaletteCamera \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  -derivedDataPath work/Simulator CODE_SIGNING_ALLOWED=NO
```

测试覆盖 EXIF 方向只应用一次、强度 0、导出解码和尺寸、修改配方不改原片字节、框架资源路径及实验容器归档保留原片。测试不能替代相机、权限、HDR 辅助数据或系统照片风格编辑的实机检查。

### 无签名设备构建

```sh
xcodebuild build -project PaletteCamera.xcodeproj -scheme PaletteCamera \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath work/Device CODE_SIGNING_ALLOWED=NO
```

`.github/workflows/ios.yml` 在 `macos-15` 上执行结构验证、选择可用 iPhone 模拟器跑测试、编译设备 App，然后打包 `PaletteCamera-unsigned.ipa`。这是未签名构建产物，安装前需本地签名。工程和用户明确批准的公开派生资源已上传私有研究仓库；原始照片、固件与配对记录未上传。已获用户授权安装独立测试 App、添加少量实验照片，原始照片不替换、不删除。

添加、删除 Swift 文件后重新运行生成器。`--check` 模式验证现有 PBX 工程与源文件清单一致。生成器只使用 Python 标准库。

## 文件结构

- `PaletteCamera/CameraService.swift`、`CameraPreview.swift`：原生摄像头会话、焦点转换与拍摄。
- `CaptureModel.swift`、`CameraHomeView.swift`：文件/单张照片导入、相机页与 App 内原片列表。
- `PhotoEditorModel.swift`、`PhotoEditorView.swift`：异步预览、显式保存、诊断与研究导出。
- `StyleEngine.swift`、`StyleControls.swift`：App 自定义风格及二维盘。
- `PhotoStore.swift`：原片与配方持久化，只在显式保存时请求照片“仅添加”权限。
- `StyleTransferService.swift`：独立的苹果风格实验调用，失败返回可读原因。
- `Vendor/StylePortCore/`：MIT 开源组件快照，来源及许可见 `THIRD_PARTY_NOTICES.md`。

## Apple 接口资料

- [照片尺寸请求](https://developer.apple.com/documentation/avfoundation/avcapturephotosettings/maxphotodimensions)
- [照片质量优先级](https://developer.apple.com/documentation/avfoundation/avcapturephotosettings/photoqualityprioritization)
- [保存原始拍摄数据](https://developer.apple.com/documentation/avfoundation/saving-captured-photos)
- [仅添加照片权限](https://developer.apple.com/documentation/photos/phaccesslevel)
- [Xcode 系统要求](https://developer.apple.com/xcode/system-requirements/)
