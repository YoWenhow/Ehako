# Ehako（えはこ）

Ehako 原名 Eros Native，是面向 iPhone 的 Eros FE 原生客户端，使用 SwiftUI 和 UIKit。支持画廊浏览与搜索、阅读与续读、收藏、下载和离线阅读。

## 1.46 (Build457)

- 加快首次打开画廊后连续翻页的图片加载。阅读预加载默认 5 页，最多 10 页，设为 0 可关闭。升级保留已保存的页数。预加载会增加流量和站点图片配额消耗。
- 拖动翻页时不再反复出现转圈提示。图片大小已知时，加载进度条移动更平滑。
- 优先加载屏幕内的封面，复用详情页内容显示首批缩略图。阅读历史会记住封面比例，减少网格和瀑布流滑动时的布局调整。
- 修复从画廊返回资料库时大标题短暂遮挡首项的问题，减少列表自动加载下一页时的位置跳动。
- 详情页副标题移到封面和主标题上方，最多显示两行。恢复紧凑的标签间距，调整窄屏布局，让两个收藏按钮与阅读按钮保持同排。
- 已打开的页面可跟随系统切换浅色和深色外观。下载弹窗中的文件夹和图片版本改用系统菜单选择。
- 应用日志新增本机运行诊断，默认关闭。开启后可预览并手动导出 JSON 报告。

[下载 Build457 和 SHA256SUMS](https://github.com/YoWenhow/Ehako/releases/tag/build457)

## 1.42 (Build452)

- 修复从下载列表返回后搜索框或键盘残留的问题。取消侧滑返回时保留查询，快速搜索的编辑和筛选也可以在同一弹窗内完成。
- 减少从后台回到画廊详情时的重复刷新。网站收藏刷新失败时保留当前列表和位置，方便重试。
- 修复首次打开画廊时可能无法进入阅读的问题。动图跟随系统自动播放设置，已取得的图片在临时缓存写入失败时仍可阅读。
- 改进评论草稿和网站收藏的编辑保护。删除单条阅读历史前会先确认，清空搜索历史时也会清理当前账号两站的旧记录。
- 优化长文件夹名称和大字号下的下载选项。调整登录菜单、详情标签、评论和下载行内按钮的点按范围。

[下载 Build452 和 SHA256SUMS](https://github.com/YoWenhow/Ehako/releases/tag/build452)

## 1.30 (Build428)

- 下载搜索时保留顶部操作，可以直接选择和批量处理匹配的下载，包括屏幕外的结果。确认删除前会复核任务是否已移出当前范围。
- 减少切换标签页和刷新下载进度时的卡顿。返回本地收藏或阅读历史时，保留有效的搜索结果并更新续读位置。
- 下载选项展开后，选中项左侧显示勾选标记。下载列表分开显示阅读位置和传输进度，修正 CBZ 文件大小显示跳变。
- 改进归档下载完成后的文件校验，以及在线阅读时同一页切换图片来源的处理。
- 切换账号时清除上个账号的搜索草稿。评论草稿保存失败时保留正在编辑的文字，并提示保存失败。
- 优化长列表的屏蔽规则和标签翻译。收藏与历史列表会区分正在加载、没有匹配结果和全部被规则隐藏。

[下载 Build428 和 SHA256SUMS](https://github.com/YoWenhow/Ehako/releases/tag/build428)

## 1.20 (Build421)

- 项目更名为 Ehako（えはこ），保留 EH 图标。因技术架构调整，旧版无法直接更新，请重新安装。
- 支持本地历史搜索和下载筛选。在列表查看阅读进度，使用快速搜索接续浏览。
- 登录后自动同步账号资料，需要手动验证时使用「论坛验证」。改进请求错误处理，阅读器支持多帧 GIF 与 WebP。
- 新任务默认仍保存独立图片。可为新下载选择 CBZ，也可在本机将已有下载转为 CBZ 或还原为独立图片。

[下载 Build421 和 SHA256SUMS](https://github.com/YoWenhow/Ehako/releases/tag/build421)

## 1.10 (Build397)

- 逐页下载和归档下载都可以在半屏弹窗中选择或新建文件夹，新建后自动选中。逐页下载先选图片版本，再选保存位置。
- 原始档案和重采样档案并排显示。付费档案准备好后可直接下载。请求超时时保留大小，点右上角刷新即可重新核对，应用不会自动重复购买。
- 归档传输中断后，若服务器支持分段请求且能确认文件未变，继续下载时只补缺失部分。导入时若空间不足，会保留已下载的完整压缩包供重试。
- 调整列表下载状态的更新时机。在线阅读和逐页下载遇到部分临时网络故障时，可尝试其他可用的图片来源。
- 改进多层搜索编辑后的返回处理，减少列表入场动画的重复计算。
- 画廊评分移到信息栏，优先显示个人评分，未评分时显示网站均分。日期和分类移到阅读按钮上方。

[下载 Build397 和 SHA256SUMS](https://github.com/YoWenhow/Ehako/releases/tag/build397)


## 签名与侧载

从 [GitHub Releases](https://github.com/YoWenhow/Ehako/releases) 下载未签名 IPA。此包适用于运行 iOS 27.0 或更新版本的 ARM64 iPhone。用自己的签名证书及描述文件签名后侧载。公开版的 Bundle ID 为 `org.ehako.app`。可用同一 Release 中提供的 SHA256SUMS 核对下载。

<a href="https://yowenhow.github.io/Ehako/sideload/#altstore-classic"><img alt="AltStore Classic" width="144" height="36" src="native/Distribution/badges/altstore-classic.png"></a>
<a href="https://yowenhow.github.io/Ehako/sideload/#sidestore"><img alt="SideStore" width="144" height="36" src="native/Distribution/badges/sidestore.png"></a>
<a href="https://yowenhow.github.io/Ehako/sideload/#feather"><img alt="Feather" width="144" height="36" src="native/Distribution/badges/feather.png"></a>

在 iPhone 点选客户端并打开对应 App 添加。也可复制下面的地址，在软件源页面手动添加。

```text
https://raw.githubusercontent.com/YoWenhow/Ehako/main/native/Distribution/source.json
```

## 从源码构建

在 Apple 芯片 Mac 上使用 Xcode 27.3（27C47）和 iOS 27.3 SDK。打开 [Ehako.xcodeproj](native/Ehako.xcodeproj)，选择共享方案 `Ehako` 在 iPhone 模拟器上运行。选择 `EhakoPackages` 可以运行 Swift 包测试。版本见[工具链配置](native/Configuration/toolchain-lock.json)。

从仓库根目录执行以下命令，构建并校验未签名 IPA。需要 Python 3.11 或更高版本。

    bash native/scripts/build.sh release

产物位于 `native/dist/release/ErosNative-unsigned.ipa`。Swift 包也可以在 Mac 或 Linux 上单独测试。

    bash native/scripts/test-linux.sh core persistence networking services session f21

## 许可证

本项目采用 [Apache License 2.0](LICENSE)。项目源自 [Eros FE](https://github.com/erosTeam/eros_fe)。随应用分发的第三方说明见 [ThirdPartyNotices](native/Sources/ErosNative/Resources/ThirdPartyNotices.txt)。
