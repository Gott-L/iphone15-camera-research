# build 7：参数转发与实际渲染状态诊断

源码提交：`733e3d70ffb20d7e67819c20ed72252e59b4bce4`。
云构建：[Actions run 45946796493](https://github.com/Gott-L/iphone15-camera-research/actions/runs/45946796493)，job 140333225443，最终成功。

已完成 6 项模拟器测试（0 失败）、设备 Release 编译及 IPA 依赖检查。新增私有接口状态读取和追踪仍需真机验证；测试通过不等于实时调色修复。

| 产物 | SHA256 |
|---|---|
| PaletteCamera-build7-results.zip | 2000843da83fb1a4aa8da5e3fb7b0fb587291543f194432f837fdbf29d1901c7 |
| PaletteCamera-build7-unsigned.ipa | e97a03621d32d29217066c2e7ac1b4051e35e768c7df54abf477270b4ffaa35e |

手动打开 App → 原生实验 → 开启风格请求 → 打开相机及二维盘，调节几次参数后停留。此时自动记录本 App 进程的风格值和调用链；通过 USB 收集自身 Documents/NativeCameraLab 日志。不从全设备采集日志，不上传照片。

新增工具命令：`styleState` 读取参数和渲染状态，`styleFormats` 枚举所有本机原有格式的支持位，`syncStyles` 请求原生控制器重新同步；`traceStylesOn/Off` 启停三处 typed 方法追踪。没有替换设备格式字典或强制支持位。退出原生实验时恢复追踪的原实现。

根因判断规则及静态反汇编复现见 STYLE-PREVIEW-INVESTIGATION.md。需要再覆盖安装是因为 build 6 没有暴露这些诊断值，不能仅靠现有截图区分 UI 未转发、格式拒绝与渲染失败。

真机更新：用户已签名安装并调节参数，诊断与调用追踪已实际运行。参数进入原生模型和 capture controller，但所有枚举格式的新风格支持数为 0，session 请求风格为空、渲染关闭、active 保持标准；显式重同步未改变。已定位当前原生采集路径阻断点，实时预览仍未修复。调用追踪已关闭并恢复原实现。
