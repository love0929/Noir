# Noir

当前版本：v2.9.5（build 295）

2.9.5：修 2.9.4 真机回归——长文件名番号不再撑爆列表格子（封面/标题不再叠到相邻格，番号标题截断省略号）；一个气泡恒跟番号同行（番号截断让位），两个气泡落到番号下方第二行，文字字号不变；胶囊进度蓝色填充宽度严格等于百分比，低百分比不再是圆球；重进加载修复——派生缓存改下标格式、命中后预热不再全量重算、封面预载只暖首屏量级不再全库排队解码；「无预览图」只显示女优的影片（女演员与无分类不进，计数同口径）。备份格式不变。

2.9.4：备份导出后、导入前完整质检（逐文件 CRC + 清单引用对数），坏包导入前拦住不动现有片库；导入/导出胶囊大字进度按真实工作量 1→100 实时走（含质检）；完成页显示当场数出的真实影片/图片/女优/女演员数量；导入后建索引缓存，重进直接读不再重数；列表气泡移到番号后（蓝「预览图N」、红「字幕」，不遮封面）；类型分类新增「有预览图/无预览图」，前两排六标签全实底。备份格式不变，旧包照常导入。

115 网盘 iOS 媒体库。海报墙、自动刮削、按女优/类型/格式分类，点开播放、挂字幕、记进度。iPhone、iPad、横竖屏、深浅色适配。

功能：115 导入同步、JavDB 刮削、剧照/预告片、内置播放、演员归类、核对影片、备份恢复、面容上锁。数据只存本机。

## 构建

macOS + Xcode 15+ + XcodeGen + CocoaPods，最低 iOS 16。

1. `xcodegen generate`
2. `pod install`
3. 打开 `MediaPlayer.xcworkspace`，Scheme 选 `MediaPlayer`
4. 无签名构建，`.app` 放 `Payload/` 压缩即未签名 IPA

云端：GitHub Actions 推 main 自动编；Codemagic 用 `codemagic.yaml`。

别改 Bundle ID `com.av115.app`、备份名 `KinoBackup`/`.kinobackup`、产品名 `MediaPlayer`、模块名 `MediaLibraryApp`。覆盖安装别删旧 App，先备份。改版本号四处一起改：project.yml 两处、ContentView versionText、LibraryStore+Backup appVersion。
