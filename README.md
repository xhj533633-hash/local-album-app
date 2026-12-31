# 本地相册 LocalAlbum

只做 HashPhotos 的 Local Library（本地图库）：照片/视频副本存 App 自己的
本地图库，不进系统相册。相册像文件夹，一张照片同时只属于一个相册
（移动 = 换相册）。核心用法：从其他 App / 系统相册分享图片或视频到
「本地相册」，在相册选择器里选相册即存入。

- Objective-C / UIKit，部署目标 iOS 15.0
- Bundle ID `app.celery2320.parsnip828`，共享扩展 `app.celery2320.parsnip828.share`
- App Group `group.2a364fe17b46ec35.1`（主 App 与扩展共用容器）
- 界面布局与操作逻辑参考 HashPhotos 本地图库，原创实现，
  不含其图标/素材/商标

## ⚠️ 数据警告

本地图库数据只存在本 App 的容器里。**删除 App = 删除本地图库全部数据，
无法恢复。** 重要内容请先分享出去或存回系统相册。

## ⚠️ 签名注意（头号真机验证项）

自签工具必须保留主 App 与共享扩展的 App Group 权限
（`LocalAlbum.entitlements` / `ShareExtension/LocalAlbumShare.entitlements`），
否则扩展拿不到共享容器：扩展会明确报错、拒绝存入（不会假装成功）；
主 App 会回退到私有目录并在设置页提示。

## 云端编译

GitHub Actions（macos-latest，官方 Xcode + iPhoneOS SDK）自动编译：
push 到 main 或手动 Run workflow，`build.sh` 产物固定为
`LocalAlbum-unsigned.ipa`，workflow 同时上传 Artifacts 并把 IPA 以
base64 分片发布到 `dist` 分支（`ipa.b64.*` + `sha256.txt` + `list.txt`）。

图标以 base64 文本存放在 `Resources/*.png.b64`，构建时解码。

## 功能（v1）

- 悬浮液态玻璃侧边栏：所有照片 / 未分类 / 收藏夹 / 最近删除、固定、本地相册、私密相册、
  文件夹（一级）、底部 + 新建、红色锁、设置
- 缩略图网格：捏合改列数（记住）、排序（日期/名称/大小）、搜索文件名/备注、
  视频时长与收藏徽标、多选批量分享/移动/删除
- 全屏查看器：左右滑、双指缩放、双击还原、视频播放、相册栏点选移动、
  信息面板（备注可搜索）、收藏、删除、分享、存回系统相册
- 相册管理：新建/重命名/删除、长按菜单、固定、最近使用、相册选择器
  （封面/数量/搜索/新建）
- 导入：系统相册多选（PHPicker）、文件、剪贴板、共享扩展（图片+视频多选）
- 私密相册：密码 + Face ID、手动锁、进后台自动锁、伪密码空间
- 最近删除：恢复 / 永久删除

<!-- v2.11 build retrigger 2026-12-14 -->
<!-- retrigger 2 -->

<!-- v2.16 build retrigger -->
<!-- retrigger 3 -->
<!-- v2.16 build retrigger 4 -->
<!-- v2.16 build retrigger 5 -->

<!-- v2.20 build retrigger -->

<!-- v2.20 build retrigger 2 -->

<!-- v2.57 retrigger -->

<!-- v2.57 retrigger 2 -->

<!-- v2.57 retrigger 3 -->

<!-- v2.57 retrigger 4 -->

<!-- v2.57 retrigger 5 -->

<!-- v2.57 retrigger 6 -->

<!-- v2.57 retrigger 7 -->





<!-- v2.92 retrigger -->

<!-- v3.07 retrigger after runner queue -->

<!-- v3.08 retrigger after runner queue -->

<!-- v3.08 retrigger 2 -->

<!-- v4.32 retrigger after runner queue -->

<!-- v4.38 retrigger 3 after runner queue -->

<!-- v4.39 retrigger -->

<!-- v4.40 retrigger -->

<!-- v4.41 retrigger -->

<!-- v4.43 retrigger -->

<!-- v4.43 retrigger 2 -->

<!-- v4.43 retrigger 3 -->

<!-- v4.43 retrigger 4 -->

<!-- v4.44 retrigger -->

<!-- v4.44 retrigger 2 -->

<!-- v4.44 retrigger 3 -->

<!-- v4.44 retrigger 4 -->

<!-- v4.45 retrigger -->

<!-- v4.45 retrigger 2 -->

<!-- v4.46 retrigger -->


<!-- v4.47 retrigger -->

<!-- v4.49 retrigger -->

<!-- v4.49 retrigger 2 -->

<!-- v4.50 retrigger -->

<!-- v4.50 retrigger 2 -->

<!-- v4.51 retrigger -->

<!-- v4.51 retrigger 2 -->

<!-- v4.51 retrigger 3 -->

<!-- v4.51 retrigger 4 -->

<!-- v4.52 retrigger -->
<!-- v4.52 retrigger 2 -->
<!-- v4.52 retrigger 3 -->
<!-- v4.52 retrigger 4 -->
<!-- v4.52 retrigger 5 -->

<!-- v4.53 retrigger build -->

<!-- v4.53 retrigger build 2 -->

<!-- v4.54 retrigger build -->

<!-- v4.54 retrigger build 2 -->

<!-- v4.54 retrigger build 3 -->

<!-- v4.54 retrigger build 4 -->

<!-- v4.54 retrigger build 5 -->

<!-- v4.54 retrigger build 6 -->

<!-- v4.55 retrigger 1 -->

<!-- v4.55 retrigger 2 -->

<!-- v4.55 retrigger 3 -->

<!-- v4.55 retrigger 4 -->

<!-- v4.55 retrigger 5 -->

<!-- v4.55 retrigger 6 -->

<!-- v4.56 retrigger 1 -->

<!-- v4.56 retrigger 2 -->

<!-- retrigger v4.58 -->

<!-- retrigger v4.58 build 2 -->

<!-- retrigger v4.58 build 3 -->

<!-- retrigger v4.58 build 4 -->

<!-- retrigger v4.59 build -->

<!-- retrigger v4.59 build 2 -->

<!-- retrigger v4.59 build 3 -->

<!-- retrigger v4.59 build 4 -->

<!-- retrigger v4.59 build 5 -->

<!-- retrigger v4.59 build 6 -->

<!-- retrigger v4.59 build 7 -->

<!-- retrigger v4.59 build 8 -->

<!-- retrigger v4.59 build 9 -->

<!-- retrigger v4.59 build 10 -->

<!-- v4.60 retrigger 1 -->

<!-- v4.60 retrigger 2 -->

<!-- v4.60 retrigger 3 -->

<!-- v4.60 retrigger 4 -->

<!-- retrigger v4.63 -->

<!-- retrigger v4.64 -->

<!-- retrigger v4.64 2 -->

<!-- retrigger v4.66 -->

<!-- retrigger v4.67 -->

<!-- retrigger v4.67 b -->

<!-- retrigger v4.67 c -->

<!-- retrigger v4.67 d -->

<!-- retrigger v4.67 e -->

<!-- retrigger v4.67 f -->

<!-- retrigger v4.67 g -->

<!-- retrigger v4.67 h -->

<!-- retrigger v4.67 i -->

<!-- retrigger v4.67 j -->

<!-- retrigger v4.68 -->

<!-- retrigger v4.69 -->

<!-- retrigger v4.69 b -->

<!-- retrigger v4.70 -->

<!-- retrigger v4.70 b -->

<!-- retrigger v4.70 c -->

<!-- retrigger v4.70 d -->

<!-- retrigger v4.70 e -->

<!-- retrigger v4.70 f -->

<!-- retrigger v4.76 -->

<!-- v4.88 retrigger -->

<!-- v4.88 storage retrigger -->
<!-- v4.88 storage retrigger 2 -->
<!-- v4.88 storage retrigger 3 -->

<!-- v4.93 retrigger 4 -->

<!-- retrigger v4.96 build -->

<!-- retrigger v4.96 build 2 -->

<!-- retrigger v4.96 build 3 -->

<!-- retrigger v5.00 build 3 -->

<!-- retrigger v5.00 build 4 -->

<!-- retrigger v5.01 build 2 -->

<!-- retrigger v5.01 build 3 -->

<!-- retrigger v5.01 build 4 -->

<!-- retrigger v5.01 build 5 -->

<!-- v5.02 retrigger -->
<!-- v5.02 retrigger 2 -->

<!-- retrigger v5.04 build 4 -->
retrigger v5.05 1798611745
retrigger2 v5.05 1798612022
retrigger v5.07 build
retrigger2 v5.07 build
retrigger v5.08 build
retrigger v5.09 build
retrigger2 v5.09 build
retrigger3 v5.09 build
retrigger4 v5.09 build
retrigger6 v5.09 build
retrigger7 v5.09 build
retrigger8 v5.09 build
retrigger9 v5.09 build
retrigger10 v5.09 build
retrigger11 v5.09 build
retrigger12 v5.09 build
retrigger13 v5.09 build
retrigger14 v5.09 build
retrigger15 v5.09 build
retrigger16 v5.09 build
retrigger17 v5.09 build
retrigger18 v5.09 build
retrigger19 v5.09 build
retrigger20 v5.09 build
retrigger21 v5.09 build
retrigger22 v5.09 build
retrigger23 v5.09 build
retrigger24 v5.09 build
retrigger25 v5.09 build

<!-- retrigger v5.11 build -->
<!-- retrigger2 v5.11 -->

<!-- retrigger v5.12 build -->

<!-- retrigger2 v5.12 -->

<!-- retrigger v5.13 -->

<!-- retrigger2 v5.13 -->

<!-- retrigger3 v5.13 -->

<!-- retrigger v5.15 -->

<!-- v5.42 build retrigger -->
