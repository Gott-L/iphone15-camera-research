# 拍前二维盘可操作，但预览不变：排查记录

目标：iPhone15,4，iOS 26.2 / 23C55。2026-11-27，build 6。

## 已观察到的事实

- 用户反馈已展开原生二维盘，调整参数但取景不变。即时 USB 截图确认这是原生拍前风格界面，显示色调 00、颜色 -50、调色盘 100，画面有真实场景。此前 X 遮挡问题已消失。
- 本 App 快照：`CAMCameraViewController` 和 viewfinder 均为 393×852，自动管理会话为 true；初始配置完成、可拍摄、可配置；会话运行，无中断、无配置失败、预览未禁用。
- 当前输入是本机 `AVCaptureDeviceTypeBuiltInDualWideCamera` 虚拟后摄，设备 zoom=2、captureMode=0、captureDevice=6。不能把它写成已隔离的物理单摄实验，亦不能仅凭这些原始枚举推定已完成双摄融合依赖验证。本机原有标定没有替换。
- 五个 App 进程内 UI/风格能力请求均回读成功。没有向驱动、ISP 固件或设备格式能力字典写入参数。
- 仅目标 PID 的 15 秒脱敏 OS 日志返回 0 条；不能将没有日志当成没有拒绝分支。

因此可排除“二维盘未展开”及该快照时“取景会话未运行”；尚不能确定参数具体在哪一层失效。

## 静态定位到的独立门控

以下地址来自目标机同 Build 的本地 dyld 缓存反汇编，未在 iPhone 16 真机验证。

```mermaid
flowchart TD
    A[原生二维盘参数] --> B[CEKSmartStyle / 当前选中风格]
    B --> C[_updateSmartStyleOnSession]
    C --> D[CUCaptureController changeToSmartStyle]
    D --> E[CAMSessionSmartStyleCommand]
    E --> F{当前格式支持 Smart Style 渲染?}
    F -- 否 --> G[跳过 setSmartStyle 并走错误日志分支]
    F -- 是 --> H[AVCaptureSession setSmartStyle]
    H --> I[Fig Capture Session SmartStyle 属性]
    I --> J[实际渲染像素，仍须实测]
```

| 位置 | 代码证据 | 含义 |
|---|---|---|
| `0x1a3b1a9b8` | `handleSmartStylePadValueChanged:` 从二维值构造 CEKSmartStyle，再更新选中风格 | UI 数值不等于底层已应用 |
| `0x1a3b3ea3c` | `_updateSmartStyleOnSession` 检查 smartStylesSupported、重配置、在途配置、初始配置，再取预览风格 | UI 能力位以外还有运行状态门控 |
| `0x1a3bfce28` | `changeToSmartStyle:` 创建命令并入队 capture engine | 参数应用是异步采集链 |
| `0x1a3b8612c` | 命令读取 currentVideoDeviceFormat；只有 `isSmartStyleRenderingSupported=true` 才调会话 setter | 独立格式支持检查，build 6 未绕过 |
| `0x1a9643074` | AVCaptureDeviceFormat 转发到 FigCaptureSourceVideoFormat | 不是 CAMCaptureCapabilities 中那五个 UI 字段 |
| `0x1aceb84cc` | Fig 格式对象读取其格式字典的 `SmartStyleRenderingSupported` 并 boolValue；CFString 指针 `0x1f2491e28` → 字符串 `0x1ad5d4540`，实际读取 28 字节核对 | 不应直接复制参考机传感器/格式字典来强行打开 |
| `0x1a9718b8c` | 会话将参数转为 FigCaptureSmartStyle，传入 `kFigCaptureSessionProperty_SmartStyle` | setter 返回仍不保证最终像素被渲染 |

目前“当前格式拒绝渲染”是有代码依据的候选原因，**尚没有本机该支持位的实际返回值，不能写成已确认根因，更不能推定一定依赖 A18**。

## build 7 的验证路径

增加限定的 `styleState`、`styleFormats`、`syncStyles`、`traceStylesOn/Off` 命令。自动记录当前 UI 风格、供预览/拍摄的风格、会话请求值与 active 值、AVFoundation 渲染状态、配置门控，以及各镜头所有原有格式的支持数量。不存在 getter 时记录 null，不伪造 false。

对三处已校验参数类型的方法进行本 App 进程内调用追踪：viewfinder 更新、capture controller 转发、session setter。每次调用都原样转给原实现；退出时恢复原 IMP，最多保存 240 条事件，避免持续高频写日志。记录追踪是否安装及实际类型编码，防止将未安装探针误当作函数没有执行。

下一步依结果处理：如果参数没有从 UI 转发，修复适配连接；如果格式/会话不支持，先区分物理主摄、虚拟双摄、照片格式和会话配置，再研究独立的原生软件渲染路径。保留所有本机传感器、ISP 和标定，禁止用强制返回 true 冒充渲染成功。

截至本记录，实时风格渲染仍未通过。新代码和构建成功也不能替代下一轮真机结果。

## 复现关键静态检查

使用已校验的 blacktop/ipsw 3.1.752，参数中的缓存为目标机 23C55 的完整 arm64e 缓存（含伴随子缓存），index 为已生成的符号索引。以下命令只读，不使用在线反编译服务。

```powershell
ipsw dyld disass <cache> --vaddr 0x1a3b8612c --count 50 --cache <index.a2s> --no-color
ipsw dyld disass <cache> --vaddr 0x1a9643074 --count 10 --cache <index.a2s> --no-color
ipsw dyld disass <cache> --vaddr 0x1aceb84cc --count 13 --cache <index.a2s> --no-color
ipsw dyld dump <cache> 0x1f2491e28 --count 4 --addr --no-color
ipsw dyld dump <cache> 0x1ad5d4540 --size 28 --bytes --no-color
```

build 7 手动进入原生实验页后，日志自动记录状态变化及三处调用；`scripts/native_lab_usb.py styleState/styleFormats/syncStyles` 可按需读状态或请求原生重新同步。`syncStyles` 保留格式支持检查，并非强制渲染开关。所有日志留在本机；只上传源代码及不含照片的研究记录。
