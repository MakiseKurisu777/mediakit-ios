# MediaKit

MediaKit 把 Slate Stream、Clipnest 和 Stillup 合并为一个原生 SwiftUI 媒体工具箱。iPhone 和 iPad 共用同一个 IPA，最低版本为 iOS / iPadOS 18。底部栏随时切换下载、提取和超分，新版系统使用 Liquid Glass，iPadOS 18 使用系统半透明材质。

- **下载**支持粘贴 HLS 地址，也可在内置多标签浏览器里选择并预览嗅探到的画质。下载完成后，MP4 可在 App 内播放，或在系统「文件」的「我的 iPhone／iPad → MediaKit → MP4」查看。打开右上角的「添加」菜单可新建文件夹。点「选择」勾选多个视频，再点「移动」，或从单个视频的菜单打开同一个文件夹选择器。打开目标文件夹后也可以直接开始下载。
- **提取**支持抖音、小红书和 B 站的公开分享链接，可复制文案、预览并保存媒体。B 站支持可访问画质切换。抖音多动图图集逐项显示，平台提供动态轨时可预览并按 MP4 保存。平台仅提供静态图时可保存图片。
- **超分**使用四款离线 Real-ESRGAN 模型，分别覆盖照片和动漫插画，支持 2×、4× 放大、滑块对比和 PNG 导出。

MediaKit 独立安装。要带入原 Slate Stream 的文件，可在系统「文件」里把视频复制到 MediaKit 的 MP4 目录，回 App 后列表会刷新。

HLS 支持前台下载未加密的点播。常见 MPEG-TS、fMP4、字节范围分片和默认的独立音轨均有处理路径。导出沿用原始编码。播放列表加密、直播、缺失分片或无法封装为 MP4 时，任务会显示失败原因。

## 在 macOS 打包

使用 Xcode 26 或更新版本及 Python 3.11。在工程目录运行以下命令，生成 `Build/MediaKit-unsigned.ipa`。构建脚本会校验并编译 FFmpeg 8.1.3。

```sh
bash Scripts/models.sh --convert
bash Scripts/models.sh
bash Scripts/build-ipa.sh
```

## 从 Windows 用托管 macOS 打包

从 **Actions → Build MediaKit IPA → Run workflow** 手动构建。下载 **MediaKit-unsigned** 构建产物，解压得到 IPA。Apple ID 和签名证书只用于安装。 [GitHub 托管 macOS 环境](https://docs.github.com/en/actions/reference/runners/github-hosted-runners)

## Windows 爱思助手自签

1. 用数据线连接 iPhone，解锁并按系统提示信任电脑。
2. 在爱思助手「工具箱 → IPA 文件签名」添加 `MediaKit-unsigned.ipa`，选择「使用 Apple ID 签名」并选中连接的设备。在爱思助手内完成 Apple ID 验证。
3. 在爱思助手安装签名后生成的 IPA。按 iPhone 的提示启用「设置 → 隐私与安全性 → 开发者模式」，按系统指引重启并确认。若系统提示需信任开发者，按提示在「设置 → 通用 → VPN 与设备管理」操作。
4. 免费账号的签名有效期通常为 7 天。到期前先把要保留的视频复制到 App 目录之外，再重新签名安装。 [爱思助手 IPA 签名教程](https://m.i4.cn/article/38195.html) · [Apple 开发者模式说明](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)

## 用自带网页做真机验收

让 Windows 电脑和 iPhone 连接同一个 Wi-Fi。在工程目录运行以下命令。测试服务器需要 Node.js 18 或更新版本。

```sh
node Demo/serve.mjs
```

1. 把终端显示的电脑局域网地址输到 App 的内置浏览器。如果 iPhone 请求局域网权限，允许访问这个测试服务器。若 Windows 防火墙弹出提示，可对当前专用网络放行测试服务。
2. 依次点击测试页的「TS 音画合一」「fMP4 独立音轨」「fMP4 字节范围」或「无后缀的播放列表」。在右上角打开「发现的视频」，选择对应资源并下载。独立音轨示例应提供 360p 和 180p 两档。
3. 返回下载首页，打开输出的约 8 秒 MP4 检查有画面和声音，再点分享按钮，试一次「存储到文件」。可以在首页直接粘贴测试服务器地址加 `ts/index.m3u8` 来单独检查下载链路。
4. 测试自己的视频网页时，先点击播放，再看发现列表。网页脚本加载的流可由请求或响应识别，系统播放器内部的请求可见范围取决于 iOS 和网站的播放方式。已有链接时也可直接粘贴到首页。遇到 401、403 或过期链接，可先在内置浏览器重新登录或播放，再选新发现的结果。

## 工程验证

`Tests/PlaylistTests.swift` 覆盖清晰度、音轨、重写分片、字节范围、直播和加密过滤。`Tests/test-resolver.sh` 覆盖三平台解析及抖音静态、动态和仅有封面的混合图集。工作流还检查包内的 iPhone 和 iPad 设备族、最低系统版本和四款模型。
