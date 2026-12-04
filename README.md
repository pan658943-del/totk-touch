# TOTK Direct Touch

给 TOTK iOS 移植加「用手指直接点游戏画面」的能力。

- `src/bridge.m` — 触屏 HLE 桥接（hook `nn::hid::GetTouchScreenState<N>`）
- `.github/workflows/build.yml` — 云端 macOS 编译，产出 `libTotkTouch.dylib`

## 用法

Actions → build-totk-touch → Run workflow → 下载 Artifacts 里的 `libTotkTouch`。

把 dylib 注入 IPA 后签名安装。游戏内三指双击可切换「直接触屏 / 虚拟按键」，
也可以从 设置 → TOTK → 直接触屏 开关控制。

日志写在 App 的 `Documents/totk_touch.log`。