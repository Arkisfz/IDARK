# IPA 图标名称

一个轻量 iOS 工具，只做三件事：导入 IPA、修改应用显示名称和图标、导出修改后的 IPA。

- iOS 15+
- 无联网、无账号、无签名、无安装、无注入功能
- 不修改 Bundle ID
- 导出的是待重新签名的 IPA；旧签名和描述文件会被移除
- 适合自签后放进 LiveContainer 使用

构建 unsigned IPA：

```sh
sh scripts/build_ipa.sh
```
