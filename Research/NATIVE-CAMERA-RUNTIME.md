# 原生拍前摄影风格：23C55 真机阶段记录

目标为 iPhone15,4 / A16，iOS 26.2 / 23C55。参考 iPhone17,3 同 Build 固件仅用于静态分析，没有 iPhone 16 运行时测量。

## 已测结果与边界

1. build 5 能在本机加载系统 CameraUI，读取 `CAMCaptureCapabilities` 单例和控制器方法类型编码。未安装参考机 Camera.app 或覆盖系统框架。
2. 冷启动读到 `semanticStylesSupport=0`、`semanticStylesVersion=0`、`smartStylesSupported=false`，Picker/ExtraControls 也为 false。
3. 按同 Build 初始化函数分支，在本 App 进程内请求 support=15、version=1 及三个 BOOL=true，回读为请求值。这不是参考机运行值，也不证明实时风格可工作。
4. 基线与风格请求组通过 DVT 启动时，屏幕为黑色；但同样方式启动普通相机、仅诊断页面也未显示内容。用户确认工具出现黑屏时实屏也黑，手动打开 App 则正常且可以拍照。因此实验受启动/前台展示路径干扰，不能将黑屏归因于 Smart Styles、A16 或缺少私有 entitlement。
5. 风格请求组的进程栈中，主线程在 UIKit/SwiftUI/CFRunLoop 正常等待事件，没有观察到它阻塞在 CameraUI 初始化函数。未采集到该次仅目标 PID 日志，不等于没有错误。
6. 再次冷启动诊断，五个字段全部回到原始值。普通模式重启已发出，但通过 DVT 截图不能确认恢复可用。用户的手动打开/拍照反馈是目前可用性依据。
7. 随后改用手动打开 build 5 → 实验页 → 保持风格开关关闭 → 打开原生实验的路径，用户明确反馈“出现正常苹果相机界面”。这项基线通过来自用户实屏观察；采集截图时已回到实验页，因此没有把该截图冒充原生取景阳性证据。原生界面可展示，尚不能据此推定全部模式、采集与保存成功。
8. 手动风格请求组也能打开。用户反馈疑似二维盘入口与 X 叠加，无法点击。即时 USB 截图证实右上角原生控件被 App 关闭 X 遮挡；画面包含系统取景网格、变焦、快门及照片/视频切换，尚未展开二维盘。画面预览偏黑，未据此判定有正常场景采集。五个风格字段再次回读为请求值。不能将被挡控件的出现记录为二维盘或实时风格验证成功。
9. build 6 安装后，用户已实际打开拍前二维盘并调整参数；即时截图确认二维盘、真实场景和非默认颜色参数。会话快照运行正常，但用户报告取景不随参数变化。二维盘展示与操作通过，实时风格渲染不通过；静态找到下游格式支持门控，正在用 build 7 进一步取证。详见 STYLE-PREVIEW-INVESTIGATION.md。
10. build 7 真机已完成参数、格式、会话与调用链取证：UI 值变化且采集控制器接收；当前格式及所有枚举格式均无新 Smart Style 支持，会话渲染关闭、active 标准；显式重同步也未应用。已确认当前采集格式门控是直接阻断点，仍未修复，也未证明 A18 为算法必要条件。追踪已关闭恢复，证据见 style-preview-runtime-evidence.json。

以上均不能替代拍前风格菜单、二维盘、实时预览、实际拍摄和保存重开的逐项验证。拍后系统“照片”原生二维盘、调节保存、重开继续编辑已由用户验证，属于另一条成功路径。

## build 6 的诊断改动与验证范围

- 将私有控制器放入独立 UIKit 容器，使用标准子控制器生命周期、四边约束、明确满屏尺寸；移除所有覆盖原生控件的关闭按钮，改为双指长按 0.8 秒退出，并提供辅助功能退出动作与 USB close。
- 分别记录宿主可见、开始初始化、初始化返回、嵌入完成以及 1/3/8 秒后的状态。日志记录视图类、尺寸、隐藏/透明度、窗口和场景状态、会话自动管理开关，排除文本和图像内容。
- 增加手动进入实验页面后的限定 USB 命令通道，绕开有疑问的 DVT 自动启动路径。仅当前 App 活跃时接收固定动作，不接受任意 selector、代码、系统路径或配置值。
- 独立读取公共设备枚举、镜头自动对焦/最近对焦距离、MultiCam 及空间视频格式支持位。只有实机返回后才能填入结论；格式能力位也不是成功拍摄证据。

build 6 已通过编译及 6 项测试，用户已签名安装并成功展开二维盘；快照与 USB snapshot 命令已在真机执行。退出手势、全部镜头/空间能力及实时调色尚未全部验证，后者用户报告不生效。build 7 的进一步诊断见 STYLE-PREVIEW-INVESTIGATION.md。

## 可复现操作

安装 build 6 后，手动打开 App，从菜单进入“原生拍前风格适配（研究）”，保持亮屏。Windows 使用已配对的 pymobiledevice3 环境执行：

```powershell
python scripts/native_lab_usb.py inspect --pair-records <本机配对记录目录> --output <本机日志目录>
python scripts/native_lab_usb.py hardware --pair-records <本机配对记录目录> --output <本机日志目录>
python scripts/native_lab_usb.py openBaseline --pair-records <本机配对记录目录> --output <本机日志目录>
python scripts/native_lab_usb.py snapshot --pair-records <本机配对记录目录> --output <本机日志目录>
python scripts/native_lab_usb.py close --pair-records <本机配对记录目录> --output <本机日志目录>
python scripts/native_lab_usb.py openStyles --pair-records <本机配对记录目录> --output <本机日志目录>
```

`sessionOn/sessionOff` 只设置当前私有控制器的已校验 BOOL setter；`showStylePicker` 只对已知 `CAMFullscreenViewfinder` 的零参数 void 方法调用。先保留基线日志，再按需要逐项尝试。命令写入成功和方法返回均不标为功能成功。`close` 关闭实验；退出实验页停止轮询，冷启动清除所有进程内能力请求。旧命令不会在下次进入时重放。

不触及系统分区、驱动、ISP 固件、传感器及双摄标定，不要求刷机或修改设备能力缓存。不采集全设备日志、不上传手机照片或配对记录。

接口资料：[Apple minimumFocusDistance](https://developer.apple.com/documentation/avfoundation/avcapturedevice/minimumfocusdistance)、[Apple isSpatialVideoCaptureSupported](https://developer.apple.com/documentation/avfoundation/avcapturedevice/format/isspatialvideocapturesupported)。这些接口仅用于记录本机能力，不预设实验结果。
