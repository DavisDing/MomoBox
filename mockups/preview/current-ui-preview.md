> 2026-10-31：移动端UI已重构，以下所有 `current-*` 图片均为历史预览，尚未重新渲染，不能代表新代码。新布局与验证限制见 DESIGN 第33节。

# 当前代码预览（2026-10-25）

`current-ui-overview.png` 汇总首页、库存、设置的浅色和深色页面；对应单页见 `current-{home,inventory,settings}-{light,dark}.png`。

旧导航概念图 `momo_floating_dock_preview.png` 的源脚本归档在 `scripts/render_dock_preview.py`。

这些图片来自当前 Flutter 组件的离线渲染，使用隔离的内存演示数据、默认蓝皮肤、390×844dp 视口、2倍像素密度、本地中文替代字体和 Material 图标。不是 AI 概念图，也不是 Android/iOS 真机截图；字体、系统安全区及实际设备毛玻璃效果以安装包为准。没有读取或写入用户真实库存、模型密钥或服务配置。

本地静态检查与回归证据见 `docs/DESIGN.md` 第24.4节。真机性能、系统读屏和真实模型连通性未在本轮验证。

2026-10-25 顶部背景修复后尚未重新生成这些预览；图中的旧白色/深灰顶部不代表本次修复后的代码效果，原因及验证边界见 `docs/DESIGN.md` 第24.5节。
