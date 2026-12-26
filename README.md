# ComfyUI 多实例管理器

一个用纯 PowerShell + WinForms 写的 **Windows 桌面管理工具**，用于在一台电脑上管理多个互相独立的 ComfyUI 实例（不同 Conda 环境、不同端口、不同模型目录），并在「创作平台」标签页里用内嵌的 WebView2 浏览器直接打开对应端口的 ComfyUI 界面、自动嵌入它真实的命令行控制台。

> 单文件脚本 `manager.ps1`，无需安装，不修改系统，所有配置保存在 `%TEMP%\ComfyUI_Manager_Config.json`。

![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-blue) ![Platform](https://img.shields.io/badge/Platform-Windows%2010%2F11-lightgrey) ![License](https://img.shields.io/badge/License-MIT-green) ![Sponsor](https://img.shields.io/badge/%E8%B5%9E%E5%8A%A9-Alipay-1677FF)

> ☕ 如果这个工具帮到了你，欢迎到文末 [赞助支持](#赞助支持-) 请作者喝杯咖啡。

## 界面预览

| 管理器主界面（实例配置 / 环境与 CUDA 工具 / 插件管理） | 创作平台（单实例：内嵌浏览器 + 命令行控制台） | 创作平台（双实例：按端口分标签，互不覆盖） |
| --- | --- | --- |
| ![管理器主界面](docs/screenshots/manager-main.png) | ![创作平台单实例](docs/screenshots/platform-single.png) | ![创作平台多实例](docs/screenshots/platform-multi.png)

## 演示视频

<video src="docs/demo/demo.mp4" controls width="100%" poster="docs/screenshots/manager-main.png"></video>

> 视频约 75 秒：先在管理器中查看多实例配置与功能按钮，再切到创作平台查看内嵌的 ComfyUI 界面与右侧真实命令行控制台。

## 功能一览

### 管理器（实例管理）
- **多实例配置**：每个实例保存 ComfyUI 路径、Conda 环境、Python 路径、启动 bat；切换实例一键加载
- **建立 / 删除虚拟环境**：调用 conda 创建（Python 3.12）或删除指定环境
- **激活虚拟环境**：打开已激活该环境的命令行窗口
- **安装轮子文件（.whl）**：批量安装本地 `.whl` 到指定实例的环境
- **CUDA 13.0 / 12.8 完整安装**：一键安装 PyTorch（cu130 / cu128 对应版本）、triton-windows、核心依赖、音视频库、Web 框架、可选人脸识别/OpenAI 等模块，并在末尾强制把 PyTorch 钉回对应 CUDA 版本，防止被 requirements.txt 换成 CPU 版
- **依赖冲突检测**：在实例环境中运行 `pip check` 并扫描 site-packages 与 ComfyUI 根目录下的「同名空壳目录」（无 `__init__.py` 且无代码却占用包名的文件夹），逐条列出版本冲突 / 缺少依赖 / 空壳目录，可勾选后删除或重装（默认全部不勾选，执行前二次确认）
- **卸载依赖包**：按包名卸载（支持空格分隔多个包名）
- **拉取 ComfyUI / 更新 ComfyUI / 安装核心依赖**
- **修复 Git 游离状态（detached HEAD）**：把当前提交固定回默认分支（master / main）并切回分支
- **启动 ComfyUI**：通过实例配置的启动 bat 启动
- **查看 Python / Torch / CUDA**：快速输出解释器版本与 `torch.cuda.is_available()`
- **插件管理**：批量克隆内置推荐插件列表并安装依赖、拉取单个插件并装依赖、一键更新所有插件、打开 `custom_nodes` 文件夹
- **背景图**：可为管理器设置背景图，自适应窗口大小且保持图片比例不变形

### 创作平台（内嵌浏览器 + 控制台）
- **按端口分标签**：每个 ComfyUI 端口一个独立 WebView2 子标签，可多开互不覆盖
- **自动加载**：实例启动脚本通过 `%TEMP%` 信号文件通知「加载页已生成」「服务已就绪」，管理器自动切到对应端口标签并加载，不弹出系统浏览器
- **自动嵌入真实控制台**：按窗口标题中的 ComfyUI + 端口号找到实例自己的 cmd 控制台窗口并嵌入右侧面板，可拖拽调整大小；切换标签时其他实例控制台自动隐藏
- **停止服务**：定位监听该端口的进程并连同其 cmd 外壳一起结束，彻底释放端口
- **离线加固**：内嵌浏览器只允许访问 `127.0.0.1 / localhost / file://`，其余请求一律拦截；用户主动点击的外部链接转交系统默认浏览器打开；禁止下载、拒绝所有权限请求

## 目录结构

```
管理器4/
├── manager.ps1            # 主程序（单文件，约 3100 行）
├── ceshi.bat              # 启动脚本（双击运行）
├── 启动管理器.bat         # 启动脚本（与 ceshi.bat 等价，二选一即可）
├── docs/sponsor/         # 赞助收款码
│   └── alipay.png
├── docs/screenshots/     # README 界面预览截图
└── webview2/              # WebView2 托管 DLL（已附带，开箱即用）
    ├── Microsoft.Web.WebView2.Core.dll
    ├── Microsoft.Web.WebView2.WinForms.dll
    └── WebView2Loader.dll 等
```

## 运行要求

- Windows 10 / 11
- Windows PowerShell 5.1（系统自带）或 PowerShell 7
- **WebView2 Runtime**：Windows 11 已自带；Windows 10 若没有，请安装微软官方的 [WebView2 Runtime](https://developer.microsoft.com/microsoft-edge/webview2/)（「创作平台」标签需要它，缺失时会给出提示）
- 管理器本身使用 .NET Framework WinForms，无需安装额外依赖

## 快速开始

1. 把整个文件夹放到任意位置（路径中最好不要有括号等特殊字符）
2. 双击 `ceshi.bat` 启动管理器
3. 点击 **新建实例** → 输入实例名 → **浏览**选择 ComfyUI 根目录（含 `main.py` 的文件夹）→ 输入 Conda 环境名 → **浏览 BAT** 选择启动脚本 → **保存并连接**
4. 点击 **启动 ComfyUI**，创作平台标签页会自动出现对应端口的子标签并显示加载页 / 界面

### 与启动脚本的约定（可选）

若想让启动脚本与「创作平台」自动加载、自动嵌入控制台联动，启动 bat 可以：

- 用 `title` 把窗口标题设为包含 `ComfyUI` 和端口号，例如：`title [qwen] ComfyUI 服务端口8189`
- 生成加载页后，把 HTML 文件路径写入 `%TEMP%\ComfyUI_Manager_LoadingPage_<端口>.flag`
- 检测到服务就绪后，把 URL 写入 `%TEMP%\ComfyUI_Manager_Ready_<端口>.flag`

没有这些信号文件也能正常使用，只是需要手动在地址栏输入 `http://127.0.0.1:<端口>` 并回车。

## 注意事项

- 所有 pip 安装默认使用阿里云镜像（可在执行前取消）；CUDA 版 PyTorch 走 `download.pytorch.org` 官方源
- 「CUDA 完整安装」耗时长（约 25–40 分钟），会修改所选实例的 Python 环境，请确认实例后再执行
- 依赖冲突检测 / 空壳目录删除默认不勾选任何项，执行前会再次弹窗确认；删除操作带路径安全检查（仅允许 site-packages 或 ComfyUI 根目录下的同名目录）
- 本项目只是本地管理脚本，不包含 ComfyUI 本体及任何模型文件
- 使用本工具产生的任何环境变更风险由使用者自行承担

## 赞助支持 ❤

本项目完全免费、开源（MIT），没有任何付费墙或广告。如果它为你节省了折腾环境的时间，欢迎自愿赞助，金额随意，完全不影响任何功能。

<table>
<tr>
<td align="center">
<img src="docs/sponsor/alipay.png" alt="支付宝收款码" width="220"><br>
<b>支付宝扫码赞赏</b>
</td>
</tr>
</table>

赞助时可以在备注里留一句你想说的（比如希望增加的功能），我会优先考虑。感谢每一位支持者 🙏

## 许可证

[MIT](LICENSE)