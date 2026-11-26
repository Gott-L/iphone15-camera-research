# StylePortCore

- 上游：[nathanatgit/Shalielie](https://github.com/nathanatgit/Shalielie)
- 快照 commit：`d8bb7ad593fcab0f6a98c2e13a131477d1b6598b`（2026-11-05）
- 组件版本字符串：`0.7.5-swift`
- 许可：MIT；完整许可保留在 `Vendor/StylePortCore/LICENSE`。
- 本工程使用上游 Swift Sources 和 Profiles 数据，并以本地 Xcode 动态 framework 打包。非 Swift Package 构建的资源通过框架 bundle 定位。
- 未引入 MediaPipe 外部依赖；实验调用关闭人物检测、纹理和 Live Photo，仅处理用户选中的单张静态图片。

此组件修改 HEIC 的辅助结构，不等于安装 Apple 的相机应用或搬入其他芯片的私有图像处理管线。兼容性和系统“照片”的实际行为需要真机验证。
