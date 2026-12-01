# 2026-11-27 真机启动闪退记录

设备实测：iPhone15,4，iOS 26.2 / 23C55，开发者模式已开启；用户已信任签名证书。仅提取 PaletteCamera 匹配的崩溃报告，没有读取其他 App 的报告内容或删除手机报告。

五份报告均在启动阶段退出。最新报告时间 2026-11-27 00:04:21 +0800，App 1.0 / build 1。异常为 EXC_CRASH / SIGABRT；termination namespace=DYLD、code=1、indicator=Library missing。

精确失败依赖：`/Library/Frameworks/StylePortCore.framework/StylePortCore`。框架实际嵌入 IPA 的 App/Frameworks，但 LC_ID_DYLIB 与主程序 LC_LOAD_DYLIB 使用绝对系统路径，dyld 没有从 App 沙盒加载框架。App 尚未进入相机业务代码。

完整 .ips 含设备标识，仅保留在本机 work 日志，不上传。通过新增 scripts/validate_ipa.py 读取旧 IPA 的真实 Mach-O load commands，复现同一绝对路径错误，因此不是仅凭推测修改设置。

修复：框架显式设置 DYLIB_INSTALL_NAME_BASE=@rpath、LD_DYLIB_INSTALL_NAME=@rpath/$(EXECUTABLE_PATH)，保留 App 的 @executable_path/Frameworks runpath，App build 升至 2。CI 新增打包后检查实际 IPA 中主程序依赖、框架 ID 与嵌入路径一致。

修复提交：90a389d6a5aea0a08c6dde668b70d72d579f0f18。GitHub Actions 45856159321 实际完成 5 项模拟器测试（0 失败）、真机 Release 编译和新增 IPA 依赖检查。下载后的实际 IPA 在 Windows 再次通过同一检查：build=2、framework_id=@rpath/StylePortCore.framework/StylePortCore、runpath=@executable_path/Frameworks。

交付：outputs/PaletteCamera-build2-unsigned.ipa，SHA256=332f4142f2f897e778c81539a75511fccf41e4f353b0345cb5bce7add8daf080。GitHub artifact 15135453372 的 ZIP 摘要 7d1df8a71c0b9780b1f7322600bfce20bc47b58c51da53486ea855018cc2ca06 已在本机匹配。

修复版真机结果仍待覆盖签名安装后验证；静态检查不代表签名和运行成功。
