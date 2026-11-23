# Slate Stream · iPhone HLS 下载器

Slate Stream 是一个原生 SwiftUI 下载器。内置浏览器支持多个标签页，每个标签页保留自己的网页和嗅探结果。选定清晰度后，App 在手机上下载分片并封装成独立 MP4。完成的视频可以在 App 中播放，也可以在系统「文件」的「我的 iPhone → Slate Stream → MP4」里找到。

0.3.0 支持 iPhone 和 iPad。iPhone 的浏览器把地址和主要操作集中在底栏，向下浏览时收起，回滚或点击底部域名时展开。iPad 宽窗口把浏览工具栏和横向标签条放在顶部，较窄窗口使用紧凑底栏。播放器使用同一套按键和进度条，支持按压反馈、淡入淡出、全屏以及横竖屏请求。iPhone 从手动横屏退出播放器时保持该方向，设备旋转后恢复自动旋转。iPad 分屏等场合由系统管理窗口方向。

0.2.0 在下载任务中显示按字节计算的速度。完成列表展示文件大小和时长，长按视频可查平均码率、分辨率、帧率和完成时间。播放器支持全屏和横竖屏切换。嗅探列表会解析 HLS 主清单、归并可匹配的分档并显示最高画质，打开画质详情可播放开头片段。独立清单缺少画质字段时，可点「比较画质」从首片读取分辨率和帧率。

面向 iPhone、iOS 17 或更新版本，支持前台下载未加密的 HLS 点播。常见 MPEG-TS、fMP4、字节范围分片和默认的独立音轨均有处理路径。导出沿用原始编码。播放列表加密、直播、缺失分片或不能直接封装为 MP4 的流会显示失败原因。下载队列保存在当前会话内，完成的 MP4 保存在本地文件中。

0.1.1 使用 Safari 风格的移动端标识。分片遇到通用 TLS 握手错误时，App 会用新连接逐片补传，并保留这次任务已下载的完整分片。证书校验沿用系统设置，失败时可在下载任务里查看服务器域名和错误码。

## 在 macOS 15 上打包

1. 将整个工程解压到 macOS 分区。使用与系统小版本兼容的完整 Xcode。macOS 15.6 或更新的 15.x 可以用 Xcode 26.3，较早的 macOS 15 可查 Apple 兼容表选择 Xcode 16.x。第一次启动时让 Xcode 安装 iOS SDK。 [Apple 的 Xcode 兼容表](https://developer.apple.com/xcode/system-requirements/)
2. 在工程目录打开终端，确认 `xcrun --sdk iphoneos --show-sdk-path` 能输出 SDK 路径，然后运行下方命令。

   ```sh
   bash Scripts/build-ipa.sh
   ```

3. 把 `Build/HLSDownload-unsigned.ipa` 拷回 Windows。此命令编译 iPhone 的 arm64 版本，并生成带标准 `Payload` 目录的 IPA。Xcode 16.x 或 26.x 可以构建面向 iOS 17 起的应用。iOS 27 上的安装和运行以真机结果为准。

脚本首次运行会下载固定版本的 FFmpeg 8.1.3 源码、核对 SHA-256 并编译所需静态库。打开 Xcode 工程前也可以单独执行 `bash Scripts/build-ffmpeg.sh iphoneos`。若系统选择了仅命令行工具，可用 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer bash Scripts/build-ipa.sh` 指向实际安装的完整 Xcode。

## 从 Windows 用托管 macOS 打包

工程自带 `.github/workflows/ios.yml`。把解压后的工程文件放入有 GitHub Actions 权限的仓库，保留隐藏的 `.github` 目录。从 **Actions → Build iPhone IPA → Run workflow** 手动构建。成功后下载 **HLSDownload-unsigned** 构建产物，解压得到 IPA。工作流在 Xcode 27 runner 上运行，全程无需提供 Apple ID 或签名证书。 [GitHub 的 macOS runner 列表](https://github.com/actions/runner-images#available-images)

## Windows 爱思助手自签

1. 用数据线连接 iPhone，解锁并按系统提示信任电脑。
2. 在爱思助手「工具箱 → IPA 文件签名」添加 `HLSDownload-unsigned.ipa`，选择「使用 Apple ID 签名」并选中连接的设备。在爱思助手内完成 Apple ID 验证。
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

`Tests/PlaylistTests.swift` 覆盖清晰度、音轨、重写分片、字节范围、直播和加密过滤。托管构建会先运行这些检查。自带网页和样本使用生成的测试图形和音调。此工程还需在实际的 macOS Xcode 环境中完成 IPA 构建，并在 iOS 27 设备上验证安装、嗅探和导出。
