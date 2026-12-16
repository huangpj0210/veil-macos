# 登录界面预览

在仓库根目录运行以下命令。首次构建需要先用 `make browser` 准备嵌入式浏览器。

```sh
Scripts/LoginPreview/run.sh --build
Scripts/LoginPreview/run.sh
Scripts/LoginPreview/run.sh --check
```

`--build` 重新构建独立的 Debug 应用，省略时复用已有构建。`--check` 在屏幕外检查状态和交互。

默认展示 Devin 菜单。用方向键切换选项，回车模拟确认。选择「模拟未知菜单」查看无法识别选中项时的提示，点击「重试」恢复初始状态。切换到 Pi、OpenCode、Kimi 或 ZCode 后，先选择模拟目标。

预览使用模拟输入和本地回调，沙箱禁止联网和派生进程。请仅使用虚构数据。预览可验证界面状态，真实授权结果需另行验证。
