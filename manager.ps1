Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic

# ==========================================================
# ---- 全局崩溃日志：捕获未处理异常并写入日志/弹窗，而不是让整个
#      管理器无声无息地闪退，方便定位真正的崩溃原因 ----
# ==========================================================
$script:CrashLogPath = Join-Path $env:TEMP "ComfyUI_Manager_Crash.log"

function Write-CrashLog([string]$title, $ex) {
    try {
        $msg = "==== $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $title ====`r`n"
        if ($ex) { $msg += ($ex | Out-String) }
        $msg += "`r`n"
        Add-Content -Path $script:CrashLogPath -Value $msg -Encoding UTF8
    } catch { }
}

# 大多数托管异常（按钮点击、Timer Tick、事件回调里没被 try/catch 兜住的）
# 会走这里，弹窗提示并记录日志，程序本身不会因此退出
[System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)
[System.Windows.Forms.Application]::add_ThreadException({
    param($s0, $e0)
    Write-CrashLog "UI线程未处理异常" $e0.Exception
    try {
        [System.Windows.Forms.MessageBox]::Show("发生了一个未处理的错误，已记录到日志：`n$($script:CrashLogPath)`n`n$($e0.Exception.Message)", "管理器错误（已捕获，程序不会退出）")
    } catch { }
})

# 极少数情况下（比如非 UI 线程/CLR 级别的致命异常）程序仍可能终止，
# 但至少会先把异常信息写进日志，方便事后查看崩溃原因
[System.AppDomain]::CurrentDomain.add_UnhandledException({
    param($s0, $e0)
    Write-CrashLog "AppDomain未处理异常（进程可能即将终止）" $e0.ExceptionObject
})

# 脚本主体（控件搭建等，不在任何 UI 事件回调里）出错时，PowerShell 默认的终止性错误
# 有可能在某些宿主环境下不会打印到控制台就直接退出进程；这里加一层 trap 把这类
# "脚本顶层"的错误也记到同一份日志里，并尽量让脚本继续往下走而不是直接消失
trap {
    Write-CrashLog "脚本顶层未处理错误（不在UI事件回调中，可能发生在窗体尚未显示前）" $_
    try {
        [System.Windows.Forms.MessageBox]::Show("启动过程中出错，已记录到日志：`n$($script:CrashLogPath)`n`n$($_.Exception.Message)", "启动出错")
    } catch { }
    continue
}

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$script:Configs = @{}
$script:CurrentConfig = $null
$script:Connected = $false
$script:ConfigFile = Join-Path $env:TEMP "ComfyUI_Manager_Config.json"

$script:BackgroundImagePath = $null

# ---- 内嵌浏览器（WebView2）支持 ----
# 需要把 Microsoft.Web.WebView2.Core.dll 和 Microsoft.Web.WebView2.WinForms.dll
# 放到 manager.ps1 同目录下的 webview2 文件夹里，下载地址：
# https://www.nuget.org/packages/Microsoft.Web.WebView2 （下载 .nupkg 用压缩软件打开，
# lib\net45 里的两个 dll 拷出来即可；Windows 10/11 一般已自带 WebView2 运行时，不用额外装）
$script:WebView2Dir = Join-Path $PSScriptRoot "webview2"
$script:WebView2Available = $false
$script:WebView2Error = $null
try {
    $coreDll = Join-Path $script:WebView2Dir "Microsoft.Web.WebView2.Core.dll"
    $winformsDll = Join-Path $script:WebView2Dir "Microsoft.Web.WebView2.WinForms.dll"
    if (!(Test-Path $coreDll) -or !(Test-Path $winformsDll)) {
        throw "找不到 dll 文件，请确认路径：`n$coreDll`n$winformsDll"
    }
    # 原生 WebView2Loader.dll 靠 PATH 环境变量被找到（不是靠和托管dll同目录），
    # 这里把 webview2 目录加进当前进程的 PATH，确保能被解析到。
    if ($env:PATH -notlike "*$($script:WebView2Dir)*") {
        $env:PATH = "$($script:WebView2Dir);$env:PATH"
    }
    # 从网上下载解压出来的 dll 常被 Windows 标记为“不受信任”，
    # .NET 会拒绝加载并报错，这里自动解除标记。
    Unblock-File -Path $coreDll -ErrorAction SilentlyContinue
    Unblock-File -Path $winformsDll -ErrorAction SilentlyContinue
    Get-ChildItem -Path $script:WebView2Dir -Filter "*.dll" -ErrorAction SilentlyContinue | ForEach-Object {
        Unblock-File -Path $_.FullName -ErrorAction SilentlyContinue
    }
    Add-Type -Path $coreDll
    Add-Type -Path $winformsDll
    $script:WebView2Available = $true
} catch {
    $script:WebView2Available = $false
    if ($_.Exception.InnerException -is [System.Reflection.ReflectionTypeLoadException]) {
        $loaderMsgs = $_.Exception.InnerException.LoaderExceptions | ForEach-Object { $_.Message } | Select-Object -Unique
        $script:WebView2Error = ($loaderMsgs -join "`n")
    } elseif ($_.Exception -is [System.Reflection.ReflectionTypeLoadException]) {
        $loaderMsgs = $_.Exception.LoaderExceptions | ForEach-Object { $_.Message } | Select-Object -Unique
        $script:WebView2Error = ($loaderMsgs -join "`n")
    } else {
        $script:WebView2Error = $_.Exception.Message
        if ($_.Exception.InnerException) { $script:WebView2Error += "`n内部错误: $($_.Exception.InnerException.Message)" }
    }
}

function Save-ConfigsToFile {
    try {
        $data = @{ Configs = $script:Configs; LastSelected = $script:CurrentConfig; BackgroundImagePath = $script:BackgroundImagePath }
        $json = $data | ConvertTo-Json -Depth 10
        [System.IO.File]::WriteAllText($script:ConfigFile, $json, [System.Text.Encoding]::UTF8)
    } catch { }
}

function Load-ConfigsFromFile {
    if (!(Test-Path $script:ConfigFile)) { return $false }
    try {
        $json = [System.IO.File]::ReadAllText($script:ConfigFile, [System.Text.Encoding]::UTF8)
        $data = $json | ConvertFrom-Json
        $script:Configs = @{}
        foreach ($key in $data.Configs.PSObject.Properties.Name) {
            $cfg = $data.Configs.$key
            $script:Configs[$key] = @{
                Name = $cfg.Name
                Path = $cfg.Path
                Env = $cfg.Env
                PythonExe = $cfg.PythonExe
                StartBat = $cfg.StartBat
                Connected = $cfg.Connected
                CustomNodes = $cfg.CustomNodes
            }
        }
        $script:CurrentConfig = $data.LastSelected
        if ($data.PSObject.Properties.Name -contains "BackgroundImagePath") {
            $script:BackgroundImagePath = $data.BackgroundImagePath
        }
        return $true
    } catch { return $false }
}

function Find-EnvPython($envName) {
    $roots = @(
        "$env:USERPROFILE\anaconda3",
        "$env:USERPROFILE\miniconda3",
        "C:\ProgramData\anaconda3",
        "C:\ProgramData\miniconda3"
    )
    foreach ($root in $roots) {
        $python = Join-Path $root "envs\$envName\python.exe"
        if (Test-Path $python) { return $python }
    }
    return $null
}

function Get-PromptSetCmd($envName) {
    return "set PROMPT=($envName) `$P`$G"
}

function Run-BatCommand($batContent) {
    $batPath = Join-Path $env:TEMP ("comfy_" + [guid]::NewGuid().ToString("N") + ".bat")
    $gbk = [System.Text.Encoding]::GetEncoding(936)
    $bytes = $gbk.GetBytes($batContent)
    [System.IO.File]::WriteAllBytes($batPath, $bytes)
    Start-Process cmd.exe "/k `"$batPath`""
}

function Run-Python($configName, $pyArgs) {
    $config = $script:Configs[$configName]
    if (!$config) { [System.Windows.Forms.MessageBox]::Show("配置不存在"); return }
    if (!$config.Connected) { [System.Windows.Forms.MessageBox]::Show("请先连接环境"); return }
    if (!(Test-Path $config.Path)) { [System.Windows.Forms.MessageBox]::Show("路径不存在"); return }
    $cmd = "chcp 936>nul && " + (Get-PromptSetCmd $config.Env) + " && cd /d `"$($config.Path)`" && `"$($config.PythonExe)`" $pyArgs"
    Start-Process cmd.exe "/k $cmd"
}

function Run-Git($configName, $gitCmd) {
    $config = $script:Configs[$configName]
    if (!$config) { [System.Windows.Forms.MessageBox]::Show("配置不存在"); return }
    if (!$config.Connected) { [System.Windows.Forms.MessageBox]::Show("请先连接环境"); return }
    if (!(Test-Path $config.Path)) { [System.Windows.Forms.MessageBox]::Show("路径不存在"); return }
    $cmd = "chcp 936>nul && " + (Get-PromptSetCmd $config.Env) + " && cd /d `"$($config.Path)`" && $gitCmd"
    Start-Process cmd.exe "/k $cmd"
}

function Start-ComfyUI($configName) {
    $config = $script:Configs[$configName]
    if (!$config) { [System.Windows.Forms.MessageBox]::Show("配置不存在"); return }
    if (!$config.Connected) { [System.Windows.Forms.MessageBox]::Show("请先连接环境"); return }
    if ([string]::IsNullOrWhiteSpace([string]$config.StartBat) -or !(Test-Path -LiteralPath $config.StartBat)) {
        [System.Windows.Forms.MessageBox]::Show("请先选择启动文件")
        return
    }
    $cmd = "chcp 936>nul && " + (Get-PromptSetCmd $config.Env) + " && cd /d `"$($config.Path)`" && `"$($config.StartBat)`""
    Start-Process cmd.exe "/k $cmd"
}

function Show-InputBox($prompt, $title, $defaultText) {
    $f = New-Object Windows.Forms.Form
    $f.Text = $title
    $f.Size = New-Object Drawing.Size(420, 160)
    $f.StartPosition = "CenterScreen"
    $f.FormBorderStyle = "FixedDialog"
    $f.MaximizeBox = $false
    $l = New-Object Windows.Forms.Label
    $l.Text = $prompt
    $l.Location = New-Object Drawing.Point(20, 20)
    $l.Size = New-Object Drawing.Size(360, 30)
    $f.Controls.Add($l)
    $t = New-Object Windows.Forms.TextBox
    $t.Location = New-Object Drawing.Point(20, 55)
    $t.Size = New-Object Drawing.Size(360, 25)
    $t.Text = $defaultText
    $f.Controls.Add($t)
    $ok = New-Object Windows.Forms.Button
    $ok.Text = "确定"
    $ok.Location = New-Object Drawing.Point(180, 90)
    $ok.Size = New-Object Drawing.Size(90, 30)
    $ok.DialogResult = "OK"
    $f.Controls.Add($ok)
    $cancel = New-Object Windows.Forms.Button
    $cancel.Text = "取消"
    $cancel.Location = New-Object Drawing.Point(280, 90)
    $cancel.Size = New-Object Drawing.Size(90, 30)
    $cancel.DialogResult = "Cancel"
    $f.Controls.Add($cancel)
    $f.AcceptButton = $ok
    $f.CancelButton = $cancel
    if ($f.ShowDialog() -eq "OK") { return $t.Text.Trim() }
    return $null
}

function Load-Config($configName) {
    if (!$configName) { return }
    $config = $script:Configs[$configName]
    if (!$config) { return }
    $textPath.Text = $config.Path
    $textEnv.Text = $config.Env
    $comboStartBat.Items.Clear()
    $comboStartBat.Tag = $null
    if (-not [string]::IsNullOrWhiteSpace([string]$config.StartBat) -and (Test-Path $config.StartBat)) {
        [void]$comboStartBat.Items.Add([System.IO.Path]::GetFileName($config.StartBat))
        $comboStartBat.SelectedIndex = 0
        $comboStartBat.Tag = $config.StartBat
    }
    $script:CurrentConfig = $configName
    $script:Connected = $config.Connected
    if ($config.Connected) {
        $status.Text = "已连接: $configName`n环境: $($config.Env)"
        $status.ForeColor = [System.Drawing.Color]::Green
    } else {
        $status.Text = "未连接: $configName"
        $status.ForeColor = [System.Drawing.Color]::OrangeRed
    }
}

function Save-CurrentConfig {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }
    $path = $textPath.Text.Trim()
    $env = $textEnv.Text.Trim()
    if (!$path) { $status.Text = "请选择 ComfyUI 路径"; return }
    if (!$env) { $status.Text = "请输入 Conda 环境名称"; return }
    if (Test-Path "$path\ComfyUI") { $path = "$path\ComfyUI" }
    if (!(Test-Path "$path\main.py")) { $status.Text = "未找到 main.py，请检查路径"; return }
    $python = Find-EnvPython $env
    if (!$python) {
        $candVenv = Join-Path $path "venv\Scripts\python.exe"
        $candVenv2 = Join-Path $path "Scripts\python.exe"
        if (Test-Path $candVenv) { $python = $candVenv }
        elseif (Test-Path $candVenv2) { $python = $candVenv2 }
    }
    if (!$python) { $status.Text = "找不到 Conda 环境或 venv: $env"; return }
    $batFile = $comboStartBat.Tag
    $script:Configs[$configName] = @{
        Name = $configName
        Path = $path
        Env = $env
        PythonExe = $python
        StartBat = $batFile
        Connected = $true
        CustomNodes = Join-Path $path "custom_nodes"
    }
    $script:CurrentConfig = $configName
    $script:Connected = $true
    $status.Text = "已保存: $configName"
    $status.ForeColor = [System.Drawing.Color]::Green
    Save-ConfigsToFile
    [System.Windows.Forms.MessageBox]::Show("配置保存成功！")
}

function Do-ActivateEnv {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }
    $config = $script:Configs[$configName]
    if (!$config) { [System.Windows.Forms.MessageBox]::Show("配置不存在"); return }
    if (!$config.Connected) { [System.Windows.Forms.MessageBox]::Show("请先连接环境"); return }
    
    $envName = $config.Env
    $pythonExe = $config.PythonExe
    
    $bat = @"
@echo off
chcp 936>nul
echo ==========================================
echo 激活 Conda 虚拟环境
echo 环境名称: $envName
echo Python 路径: $pythonExe
echo ==========================================
echo.

echo [1/2] 初始化 Conda...
CALL conda init cmd.exe 2>nul

echo.
echo [2/2] 激活环境 $envName...
CALL conda activate $envName

echo.
echo ==========================================
echo 环境已激活！
echo 当前环境: $envName
echo 提示：可以直接在此窗口执行 pip install / pip uninstall 等命令
echo ==========================================
echo.
echo 输入 exit 可退出此窗口

cmd /k
"@
    Run-BatCommand $bat
}

function Do-UninstallPackage {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }
    $config = $script:Configs[$configName]
    if (!$config -or !$config.Connected) { [System.Windows.Forms.MessageBox]::Show("请先连接环境"); return }
    
    $packageName = Show-InputBox "请输入要卸载的包名（如：pywt, llama-cpp-python）：`n`n提示：可输入多个包名，用空格分隔" "卸载依赖包" ""
    if ($packageName -eq "" -or $packageName -eq $null) { return }
    
    $r = [System.Windows.Forms.MessageBox]::Show("将卸载以下包：`n`n$packageName`n`n环境: $($config.Env)`n`n是否继续？", "确认卸载", [System.Windows.Forms.MessageBoxButtons]::YesNo)
    if ($r -ne "Yes") { return }
    
    $bat = @"
@echo off
chcp 936>nul
echo ==========================================
echo 卸载依赖包
echo 环境: $($config.Env)
echo 包名: $packageName
echo ==========================================
echo.

$(Get-PromptSetCmd $config.Env)
cd /d "$($config.Path)"

echo [1/2] 激活环境...
CALL conda activate $($config.Env) 2>nul

echo.
echo [2/2] 正在卸载 $packageName ...
"$($config.PythonExe)" -m pip uninstall $packageName -y

echo.
echo ==========================================
echo 卸载完成！
echo ==========================================
pause
"@
    Run-BatCommand $bat
}

# ==========================================================
# 依赖冲突检测
# 在选中实例的 Python 环境里做两类检查，把结果逐条列出来，由你自己勾选要处理哪些：
#   1. 版本冲突 / 缺少依赖：用 pip check 找出「哪个包 要求 哪个包 什么版本，但现在装的是什么版本」
#   2. 同名空壳目录：没有 __init__.py、也没有任何 Python 代码的文件夹，却占着某个包名。
#      典型症状——ComfyUI 启动到一半在 import 阶段崩溃，日志里出现类似
#        ImportError: cannot import name 'JSONDecodeError' from 'simplejson' (unknown location)
#      "(unknown location)" 就是这种空壳目录被 Python 当成了命名空间包，顶替了真正的包。
# 检测本身不会改动任何东西；所有修复动作默认都不勾选，执行前会再确认一次。
# ==========================================================
$script:ConflictScanPy = @'
import sys, os, re, json, subprocess

root = sys.argv[1] if len(sys.argv) > 1 else ""
res = {"python": sys.version.split()[0], "conflicts": [], "missing": [],
       "shells": [], "pipcheck_ok": False, "errors": []}

def norm(n):
    return re.sub(r"[-_.]+", "_", n).lower()

# ---------- 1. pip check：谁要求什么版本、现在装的是什么 ----------
try:
    p = subprocess.run([sys.executable, "-m", "pip", "check"],
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=240)
    text = p.stdout.decode("utf-8", "replace")
    re_ver = re.compile(r"^(\S+) (\S+) has requirement (.+?), but you have (\S+) (\S+?)\.?$")
    re_miss = re.compile(r"^(\S+) (\S+) requires (.+?), which is not installed\.?$")
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        m = re_ver.match(line)
        if m:
            a, av, req, b, bv = m.groups()
            res["conflicts"].append({"pkg": a, "pkgver": av, "req": req, "dep": b, "depver": bv})
            continue
        m = re_miss.match(line)
        if m:
            a, av, req = m.groups()
            d = re.match(r"[A-Za-z0-9_.\-]+", req)
            res["missing"].append({"pkg": a, "pkgver": av, "req": req, "dep": d.group(0) if d else req})
            continue
        if "No broken requirements" in line:
            res["pipcheck_ok"] = True
        else:
            res["errors"].append(line)
except Exception as e:
    res["errors"].append("pip check 执行失败: " + repr(e))

# ---------- 2. 同名空壳目录：没有 __init__.py、也没有任何 Python 代码的文件夹 ----------
installed = {}
try:
    import importlib.metadata as md
    for d in md.distributions():
        try:
            nm = d.metadata["Name"]
            if not nm:
                continue
            ver = d.version
            installed[norm(nm)] = (nm, ver)
            tl = d.read_text("top_level.txt")
            if tl:
                for t in tl.split():
                    installed.setdefault(norm(t), (nm, ver))
        except Exception:
            pass
except Exception as e:
    res["errors"].append("读取已安装包信息失败: " + repr(e))

sites = []
try:
    import site
    sites += list(site.getsitepackages())
    sites.append(site.getusersitepackages())
except Exception:
    pass
for pth in sys.path:
    if pth and os.path.isdir(pth) and pth.lower().endswith("site-packages"):
        sites.append(pth)
seen = set()
sites2 = []
for s in sites:
    try:
        k = os.path.normcase(os.path.abspath(s))
    except Exception:
        continue
    if k not in seen and os.path.isdir(s):
        seen.add(k)
        sites2.append(s)

CODE_EXT = (".py", ".pyd", ".so", ".dll", ".pyc")
SKIP_SUFFIX = (".dist-info", ".egg-info", ".data", ".egg")
PROTECT = {"models", "input", "output", "temp", "user", "custom_nodes", "web", "comfy",
           "app", "utils", "tests", "script_examples", "comfy_extras", "api_server",
           "middleware", "blueprints", "comfy_api", "comfy_api_nodes", "comfy_execution"}

def inspect_dir(d):
    """返回 (has_code, real_files)；__pycache__ 里的文件不算。"""
    has_code = False
    real = 0
    n = 0
    for dp, dns, fns in os.walk(d):
        dns[:] = [x for x in dns if x != "__pycache__"]
        for f in fns:
            real += 1
            if f.lower().endswith(CODE_EXT):
                has_code = True
        n += 1
        if has_code or n > 400:
            return True, real
    return has_code, real

def scan(d, is_site):
    try:
        names = os.listdir(d)
    except Exception:
        return
    for n in names:
        full = os.path.join(d, n)
        if not os.path.isdir(full):
            continue
        low = n.lower()
        if n.startswith((".", "_")) or low.endswith(SKIP_SUFFIX):
            continue
        if (not is_site) and low in PROTECT:
            continue
        if os.path.isfile(os.path.join(full, "__init__.py")):
            continue
        has_code, real = inspect_dir(full)
        if has_code:
            continue
        info = installed.get(norm(n))
        if info:
            if (not is_site) and real > 0:
                continue          # ComfyUI 根目录下只处理完全空的目录，避免误伤数据文件夹
            reason = "installed"
        elif is_site and real == 0:
            reason = "orphan"
        else:
            continue
        res["shells"].append({"name": n, "path": full, "reason": reason, "files": real,
                              "dist": info[0] if info else "", "ver": info[1] if info else ""})

for s in sites2:
    scan(s, True)
if root and os.path.isdir(root):
    scan(root, False)

print("@@JSON@@" + json.dumps(res))
'@

function Get-ConflictReport($config) {
    $scan = Join-Path $env:TEMP "comfy_conflict_scan.py"
    [System.IO.File]::WriteAllText($scan, $script:ConflictScanPy, (New-Object System.Text.UTF8Encoding($false)))
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $out = ""
    try {
        $env:PYTHONIOENCODING = "utf-8"
        $out = (& $config.PythonExe $scan $config.Path 2>$null | Out-String)
    } catch {
        $out = ""
    } finally {
        $ErrorActionPreference = $oldEap
    }
    $idx = $out.IndexOf("@@JSON@@")
    if ($idx -lt 0) { return $null }
    try { return ($out.Substring($idx + 8).Trim() | ConvertFrom-Json) } catch { return $null }
}

# 删除空壳目录前的安全检查：目录必须存在、名字和检测结果一致，
# 并且必须直接位于 site-packages 或该实例的 ComfyUI 根目录下
function Test-SafeShellPath([string]$path, [string]$name, $config) {
    try {
        if (-not (Test-Path -LiteralPath $path -PathType Container)) { return $false }
        if ((Split-Path -Leaf $path) -ine $name) { return $false }
        $parent = (Split-Path -Parent $path).TrimEnd('\')
        $root = ([string]$config.Path).TrimEnd('\')
        if ($parent -like "*site-packages") { return $true }
        if ($parent -ieq $root) { return $true }
        return $false
    } catch { return $false }
}

function Do-CheckPackageConflicts {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }
    $config = $script:Configs[$configName]
    if (!$config -or !$config.Connected) { [System.Windows.Forms.MessageBox]::Show("请先连接环境"); return }
    if (!(Test-Path $config.Path)) { [System.Windows.Forms.MessageBox]::Show("路径不存在"); return }
    if (!(Test-Path $config.PythonExe)) { [System.Windows.Forms.MessageBox]::Show("找不到该环境的 python.exe"); return }

    $wait = New-Object Windows.Forms.Form
    $wait.Text = "依赖冲突检测"
    $wait.Size = New-Object Drawing.Size(460, 120)
    $wait.StartPosition = "CenterScreen"
    $wait.FormBorderStyle = "FixedDialog"
    $wait.ControlBox = $false
    $wait.TopMost = $true
    $wl = New-Object Windows.Forms.Label
    $wl.Text = "正在检测环境 $($config.Env) 的依赖冲突...`n大型环境可能需要十几秒，请稍候。"
    $wl.Dock = "Fill"
    $wl.TextAlign = "MiddleCenter"
    $wait.Controls.Add($wl)
    $wait.Show()
    [System.Windows.Forms.Application]::DoEvents()
    $report = $null
    try { $report = Get-ConflictReport $config } finally { $wait.Close(); $wait.Dispose() }

    if (-not $report) {
        [System.Windows.Forms.MessageBox]::Show("检测脚本没有返回结果，可能是该环境的 python 无法正常运行。`n`n可以先用「查看 Python / Torch / CUDA」确认环境是否正常。", "依赖冲突检测")
        return
    }

    $mirror = "-i https://mirrors.aliyun.com/pypi/simple/"
    $rows = New-Object System.Collections.ArrayList

    $depCount = @{}
    foreach ($c in @($report.conflicts)) {
        $k = ([string]$c.dep).ToLower()
        $depCount[$k] = 1 + [int]$depCount[$k]
    }
    foreach ($c in @($report.conflicts)) {
        $req = ([string]$c.req) -replace '"', ''
        $detail = "{0} {1} 要求 {2}，但当前装的是 {3} {4}。" -f $c.pkg, $c.pkgver, $c.req, $c.dep, $c.depver
        $danger = $false
        if ($depCount[([string]$c.dep).ToLower()] -gt 1) {
            $detail += "另外还有其它包也对 $($c.dep) 有要求，改动前请确认不会互相矛盾。"
        }
        if ($c.dep -match '^(?i)(torch|torchvision|torchaudio|xformers|triton)$') {
            $detail += "涉及 PyTorch 系列，不建议在这里改，可能把 CUDA 版换成 CPU 版。"
            $danger = $true
        }
        [void]$rows.Add(@{
            Kind = "版本冲突"; Pkg = [string]$c.dep; Ver = [string]$c.depver; Detail = $detail
            Action = ("安装满足要求的版本：" + $req)
            Cmd = ('install "' + $req + '" ' + $mirror)
            DeletePath = ""; Name = ""; Danger = $danger
        })
    }
    foreach ($m in @($report.missing)) {
        $req = ([string]$m.req) -replace '"', ''
        $detail = "{0} {1} 需要 {2}，但环境里没有安装它。" -f $m.pkg, $m.pkgver, $m.req
        $danger = ($m.dep -match '^(?i)(torch|torchvision|torchaudio|xformers|triton)$')
        if ($danger) { $detail += "涉及 PyTorch 系列，不建议在这里单独安装。" }
        [void]$rows.Add(@{
            Kind = "缺少依赖"; Pkg = [string]$m.dep; Ver = "未安装"; Detail = $detail
            Action = ("安装 " + $req)
            Cmd = ('install "' + $req + '" ' + $mirror)
            DeletePath = ""; Name = ""; Danger = $danger
        })
    }
    foreach ($s in @($report.shells)) {
        $nm = [string]$s.name
        if ($s.reason -eq "installed") {
            $ver = "{0}（记录显示已安装）" -f $s.ver
            $detail = "文件夹 {0} 里没有 __init__.py，也没有任何 Python 代码，却占着包名 {1}（环境记录里已安装 {2} {3}）。Python 会把它当成空的命名空间包，导致 cannot import name ... (unknown location) 一类的导入错误。" -f $s.path, $nm, $s.dist, $s.ver
            $action = "删除该空壳文件夹，并重装 {0} {1}" -f $s.dist, $s.ver
            $cmd = 'install --force-reinstall --no-deps "{0}=={1}" {2}' -f $s.dist, $s.ver, $mirror
        } else {
            $ver = "-"
            $detail = "文件夹 {0} 是没有任何内容的空目录，疑似卸载残留，可能顶替同名包 {1}。" -f $s.path, $nm
            $action = "删除该空目录"
            $cmd = ""
        }
        if ([int]$s.files -gt 0) { $detail += "里面还有 {0} 个非代码文件，删除前请确认。" -f $s.files }
        [void]$rows.Add(@{
            Kind = "同名空壳目录"; Pkg = $nm; Ver = $ver; Detail = $detail
            Action = $action; Cmd = $cmd; DeletePath = [string]$s.path; Name = $nm; Danger = $false
        })
    }
    foreach ($line in @($report.errors)) {
        [void]$rows.Add(@{
            Kind = "其它提示"; Pkg = "-"; Ver = "-"; Detail = [string]$line
            Action = "仅提示，无可执行操作"; Cmd = ""; DeletePath = ""; Name = ""; Danger = $false
        })
    }

    if ($rows.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show(("环境 {0} 没有发现依赖冲突（pip check 通过），也没有发现同名空壳目录。`n`n如果 ComfyUI 仍然启动失败，请把启动窗口里的完整报错发出来继续排查。" -f $config.Env), "依赖冲突检测") | Out-Null
        return
    }
    Show-ConflictDialog $config $report $rows
}

function Show-ConflictDialog($config, $report, $rows) {
    $script:CcConfig = $config
    $script:CcUpdating = $false

    $nConf = @($rows | Where-Object { $_.Kind -eq "版本冲突" }).Count
    $nMiss = @($rows | Where-Object { $_.Kind -eq "缺少依赖" }).Count
    $nShell = @($rows | Where-Object { $_.Kind -eq "同名空壳目录" }).Count

    $f = New-Object Windows.Forms.Form
    $f.Text = "依赖冲突检测 - " + $config.Env
    $f.Size = New-Object Drawing.Size(1200, 720)
    $f.MinimumSize = New-Object Drawing.Size(960, 560)
    $f.StartPosition = "CenterScreen"
    $f.Font = New-Object Drawing.Font("Microsoft YaHei UI", 9)
    $script:CcForm = $f

    $lblTop = New-Object Windows.Forms.Label
    $lblTop.Dock = "Top"
    $lblTop.Height = 56
    $lblTop.Padding = New-Object Windows.Forms.Padding(10, 8, 10, 0)
    $lblTop.Text = ("环境：{0}    Python {1}    共发现 {2} 项：版本冲突 {3} / 缺少依赖 {4} / 同名空壳目录 {5}`n默认全部不勾选。请看清每一项的「问题说明」，只勾选你确定要处理的，再点「执行所选」；选中某一行可以在下方查看完整说明和将要执行的命令。" -f $config.Env, $report.python, $rows.Count, $nConf, $nMiss, $nShell)

    $pnl = New-Object Windows.Forms.Panel
    $pnl.Dock = "Bottom"
    $pnl.Height = 190

    $lblCmd = New-Object Windows.Forms.Label
    $lblCmd.Location = New-Object Drawing.Point(10, 8)
    $lblCmd.Size = New-Object Drawing.Size(1150, 20)
    $lblCmd.Anchor = "Top,Left,Right"
    $lblCmd.Text = "将执行的 pip 命令（可直接修改，执行时以这里的内容为准；实际运行的是：该环境的 python -m pip 加上下面这段）："

    $txtCmd = New-Object Windows.Forms.TextBox
    $txtCmd.Location = New-Object Drawing.Point(10, 30)
    $txtCmd.Size = New-Object Drawing.Size(1150, 24)
    $txtCmd.Anchor = "Top,Left,Right"
    $txtCmd.Font = New-Object Drawing.Font("Consolas", 9.5)

    $lblInfo = New-Object Windows.Forms.Label
    $lblInfo.Location = New-Object Drawing.Point(10, 62)
    $lblInfo.Size = New-Object Drawing.Size(1150, 70)
    $lblInfo.Anchor = "Top,Left,Right"
    $lblInfo.ForeColor = [System.Drawing.Color]::FromArgb(60, 60, 60)

    $btnRun = New-Object Windows.Forms.Button
    $btnRun.Text = "执行所选"
    $btnRun.Location = New-Object Drawing.Point(10, 140)
    $btnRun.Size = New-Object Drawing.Size(120, 34)
    $btnAll = New-Object Windows.Forms.Button
    $btnAll.Text = "全选"
    $btnAll.Location = New-Object Drawing.Point(140, 140)
    $btnAll.Size = New-Object Drawing.Size(80, 34)
    $btnNone = New-Object Windows.Forms.Button
    $btnNone.Text = "全不选"
    $btnNone.Location = New-Object Drawing.Point(230, 140)
    $btnNone.Size = New-Object Drawing.Size(80, 34)
    $btnCopy = New-Object Windows.Forms.Button
    $btnCopy.Text = "复制报告"
    $btnCopy.Location = New-Object Drawing.Point(320, 140)
    $btnCopy.Size = New-Object Drawing.Size(100, 34)
    $btnClose = New-Object Windows.Forms.Button
    $btnClose.Text = "关闭"
    $btnClose.Location = New-Object Drawing.Point(430, 140)
    $btnClose.Size = New-Object Drawing.Size(80, 34)
    foreach ($ctl in @($lblCmd, $txtCmd, $lblInfo, $btnRun, $btnAll, $btnNone, $btnCopy, $btnClose)) { $pnl.Controls.Add($ctl) }

    $lv = New-Object Windows.Forms.ListView
    $lv.Dock = "Fill"
    $lv.View = "Details"
    $lv.FullRowSelect = $true
    $lv.GridLines = $true
    $lv.CheckBoxes = $true
    $lv.HideSelection = $false
    $lv.MultiSelect = $false
    $lv.ShowGroups = $true
    [void]$lv.Columns.Add("涉及的包", 190)
    [void]$lv.Columns.Add("当前版本", 170)
    [void]$lv.Columns.Add("问题说明（选中查看完整内容）", 560)
    [void]$lv.Columns.Add("建议操作", 240)

    $groups = @{}
    foreach ($kind in @("版本冲突", "缺少依赖", "同名空壳目录", "其它提示")) {
        $cnt = @($rows | Where-Object { $_.Kind -eq $kind }).Count
        if ($cnt -gt 0) {
            $g = New-Object Windows.Forms.ListViewGroup(("{0}（{1} 项）" -f $kind, $cnt))
            [void]$lv.Groups.Add($g)
            $groups[$kind] = $g
        }
    }
    foreach ($r in $rows) {
        $it = New-Object Windows.Forms.ListViewItem([string]$r.Pkg)
        [void]$it.SubItems.Add([string]$r.Ver)
        [void]$it.SubItems.Add([string]$r.Detail)
        [void]$it.SubItems.Add([string]$r.Action)
        $it.Group = $groups[$r.Kind]
        $it.Tag = $r
        if ($r.Danger) { $it.ForeColor = [System.Drawing.Color]::Firebrick }
        [void]$lv.Items.Add($it)
    }

    $f.Controls.Add($lblTop)
    $f.Controls.Add($pnl)
    $f.Controls.Add($lv)
    $lv.BringToFront()

    $script:CcLv = $lv
    $script:CcTxt = $txtCmd
    $script:CcInfo = $lblInfo

    $lv.Add_SelectedIndexChanged({
        $script:CcUpdating = $true
        try {
            if ($script:CcLv.SelectedItems.Count -gt 0) {
                $r = $script:CcLv.SelectedItems[0].Tag
                $script:CcTxt.Text = [string]$r.Cmd
                $script:CcTxt.ReadOnly = [string]::IsNullOrEmpty([string]$r.Cmd)
                $t = [string]$r.Detail
                if ($r.DeletePath) { $t += "`n执行时会先删除文件夹：" + $r.DeletePath }
                $script:CcInfo.Text = $t
            } else {
                $script:CcTxt.Text = ""
                $script:CcInfo.Text = ""
            }
        } finally { $script:CcUpdating = $false }
    })
    $txtCmd.Add_TextChanged({
        if (-not $script:CcUpdating -and $script:CcLv.SelectedItems.Count -gt 0) {
            $script:CcLv.SelectedItems[0].Tag.Cmd = $script:CcTxt.Text
        }
    })
    $btnAll.Add_Click({ foreach ($it in $script:CcLv.Items) { $it.Checked = $true } })
    $btnNone.Add_Click({ foreach ($it in $script:CcLv.Items) { $it.Checked = $false } })
    $btnClose.Add_Click({ $script:CcForm.Close() })

    $btnCopy.Add_Click({
        $sb = New-Object System.Text.StringBuilder
        foreach ($it in $script:CcLv.Items) {
            $r = $it.Tag
            [void]$sb.AppendLine(("[{0}] {1}  {2}  -  {3}" -f $r.Kind, $r.Pkg, $r.Ver, $r.Detail))
        }
        try {
            [System.Windows.Forms.Clipboard]::SetText($sb.ToString())
            [System.Windows.Forms.MessageBox]::Show("报告已复制到剪贴板。", "依赖冲突检测") | Out-Null
        } catch {
            [System.Windows.Forms.MessageBox]::Show("复制失败：" + $_.Exception.Message, "依赖冲突检测") | Out-Null
        }
    })

    $btnRun.Add_Click({
        $cfg = $script:CcConfig
        $checked = @($script:CcLv.CheckedItems | ForEach-Object { $_.Tag })
        if ($checked.Count -eq 0) {
            [System.Windows.Forms.MessageBox]::Show("请先勾选要处理的条目。", "依赖冲突检测") | Out-Null
            return
        }
        $dels = @($checked | Where-Object { $_.DeletePath })
        $cmds = @($checked | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_.Cmd) })
        if ($dels.Count -eq 0 -and $cmds.Count -eq 0) {
            [System.Windows.Forms.MessageBox]::Show("勾选的条目只是提示信息，没有可执行的操作。", "依赖冲突检测") | Out-Null
            return
        }

        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine("即将执行以下操作（环境：" + $cfg.Env + "）：")
        [void]$sb.AppendLine("")
        foreach ($d in $dels) { [void]$sb.AppendLine("· 删除文件夹  " + $d.DeletePath) }
        foreach ($c in $cmds) { [void]$sb.AppendLine("· python -m pip " + ([string]$c.Cmd).Trim()) }
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine("是否继续？")
        $ans = [System.Windows.Forms.MessageBox]::Show($sb.ToString(), "确认执行", "YesNo", "Warning")
        if ($ans -ne "Yes") { return }

        $failed = @()
        foreach ($d in $dels) {
            if (Test-SafeShellPath $d.DeletePath $d.Name $cfg) {
                try { Remove-Item -LiteralPath $d.DeletePath -Recurse -Force -ErrorAction Stop }
                catch { $failed += ("{0}（{1}）" -f $d.DeletePath, $_.Exception.Message) }
            } else {
                $failed += ("{0}（安全检查未通过，已跳过）" -f $d.DeletePath)
            }
        }
        if ($failed.Count -gt 0) {
            [System.Windows.Forms.MessageBox]::Show("下面这些文件夹没有删除成功（可能有 ComfyUI / python 进程还在占用，先停掉相关实例再试）：`n`n" + ($failed -join "`n"), "依赖冲突检测") | Out-Null
        }

        if ($cmds.Count -gt 0) {
            $lines = New-Object System.Collections.ArrayList
            [void]$lines.Add("@echo off")
            [void]$lines.Add("chcp 936>nul")
            [void]$lines.Add("echo ==========================================")
            [void]$lines.Add("echo 依赖冲突修复")
            [void]$lines.Add("echo 环境: " + $cfg.Env)
            [void]$lines.Add("echo ==========================================")
            [void]$lines.Add("echo.")
            [void]$lines.Add((Get-PromptSetCmd $cfg.Env))
            [void]$lines.Add('cd /d "' + $cfg.Path + '"')
            [void]$lines.Add("CALL conda activate " + $cfg.Env + " 2>nul")
            $i = 0
            foreach ($c in $cmds) {
                $i++
                $label = ([string]$c.Pkg) -replace '[^A-Za-z0-9_.\- ]', ''
                [void]$lines.Add("echo.")
                [void]$lines.Add(("echo [{0}/{1}] 处理 {2}" -f $i, $cmds.Count, $label))
                [void]$lines.Add('"' + $cfg.PythonExe + '" -m pip ' + ([string]$c.Cmd).Trim())
            }
            [void]$lines.Add("echo.")
            [void]$lines.Add("echo ==========================================")
            [void]$lines.Add("echo 执行完毕。请回到管理器再点一次依赖冲突检测，确认问题是否已经消失。")
            [void]$lines.Add("echo ==========================================")
            [void]$lines.Add("pause")
            Run-BatCommand ($lines -join "`r`n")
        }

        [System.Windows.Forms.MessageBox]::Show("操作已执行（pip 命令在新打开的命令行窗口里运行，请等它显示执行完毕）。`n完成后请再点一次「依赖冲突检测」确认结果。", "依赖冲突检测") | Out-Null
    })

    [void]$f.ShowDialog()
}

function Do-CreateEnv {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }
    
    $envName = $textEnv.Text.Trim()
    if (!$envName) { [System.Windows.Forms.MessageBox]::Show("请先输入 Conda 环境名称"); return }
    
    $r = [System.Windows.Forms.MessageBox]::Show("将创建 Conda 虚拟环境：`n环境名称: $envName`nPython 版本: 3.12`n`n是否继续？", "建立虚拟环境", [System.Windows.Forms.MessageBoxButtons]::YesNo)
    if ($r -ne "Yes") { return }
    
    $bat = @"
@echo off
chcp 936>nul
echo ==========================================
echo 正在创建 Conda 虚拟环境...
echo 环境名称: $envName
echo Python 版本: 3.12
echo ==========================================
echo.

echo [1/3] 初始化 Conda...
CALL conda init cmd.exe 2>nul

echo.
echo [2/3] 检查并删除旧环境（如果存在）...
CALL conda remove -n $envName --all -y 2>nul

echo.
echo [3/3] 创建新环境 $envName (Python 3.12)...
CALL conda create -n $envName python=3.12 -y

echo.
echo ==========================================
echo 环境创建完成！
echo 激活命令: conda activate $envName
echo ==========================================
echo.
pause
"@
    Run-BatCommand $bat
}

function Do-DeleteEnv {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }
    
    $envName = $textEnv.Text.Trim()
    if (!$envName) { [System.Windows.Forms.MessageBox]::Show("请先输入 Conda 环境名称"); return }
    
    $r = [System.Windows.Forms.MessageBox]::Show("将删除 Conda 虚拟环境：`n环境名称: $envName`n`n⚠️ 此操作不可恢复！`n`n是否继续？", "删除虚拟环境", [System.Windows.Forms.MessageBoxButtons]::YesNo)
    if ($r -ne "Yes") { return }
    
    $bat = @"
@echo off
chcp 936>nul
echo ==========================================
echo 正在删除 Conda 虚拟环境...
echo 环境名称: $envName
echo ==========================================
echo.

echo [1/2] 初始化 Conda...
CALL conda init cmd.exe 2>nul

echo.
echo [2/2] 删除环境 $envName...
CALL conda remove -n $envName --all -y

echo.
echo ==========================================
echo 环境删除完成！
echo ==========================================
echo.
pause
"@
    Run-BatCommand $bat
}

function Do-PullComfyUI {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }
    
    $path = $textPath.Text.Trim()
    if (!$path) { [System.Windows.Forms.MessageBox]::Show("请先选择 ComfyUI 路径"); return }
    $path = $path.TrimEnd('\', '/')

    $parent = Split-Path $path -Parent
    $folderName = Split-Path $path -Leaf
    if (!$parent -or !$folderName) {
        [System.Windows.Forms.MessageBox]::Show("路径格式不正确：`n$path")
        return
    }
    $isComfyUINamed = ($folderName -ieq "ComfyUI")
    $subPath = Join-Path $path "ComfyUI"
    
    if ($isComfyUINamed) {
        $hint = "你选的文件夹名字就是 ComfyUI，会直接把它当成 ComfyUI 根目录：`n$path"
    } else {
        $hint = "你选的文件夹名字不是 ComfyUI，会当成上级目录，把 ComfyUI 克隆到它的子文件夹：`n$subPath"
    }
    $r = [System.Windows.Forms.MessageBox]::Show("将拉取 ComfyUI`n`n$hint`n`n（如果目标位置已经是装好的 ComfyUI，会改为 git pull 更新）`n`n是否继续？", "拉取 ComfyUI", [System.Windows.Forms.MessageBoxButtons]::YesNo)
    if ($r -ne "Yes") { return }
    
    $bat = @"
@echo off
chcp 936>nul
echo ==========================================
echo 拉取 ComfyUI
echo 选择的路径: $path
echo ==========================================
echo.

set "FINALPATH="

if exist "$path\main.py" (
    echo [1/2] 检测到 ComfyUI 已存在于该路径，正在更新...
    cd /d "$path"
    git pull
    echo.
    echo 更新完成！
    set "FINALPATH=$path"
    goto :DONE
)

if exist "$subPath\main.py" (
    echo [1/2] 检测到 ComfyUI 已存在于子文件夹，正在更新...
    cd /d "$subPath"
    git pull
    echo.
    echo 更新完成！
    set "FINALPATH=$subPath"
    goto :DONE
)

echo [1/2] 未找到已安装的 ComfyUI，准备克隆...

"@

    if ($isComfyUINamed) {
        $bat += @"
echo 文件夹名字是 ComfyUI，直接克隆为该文件夹本身: $path
if not exist "$parent" mkdir "$parent"
cd /d "$parent"
echo [2/2] 正在克隆...
git clone https://github.com/comfyanonymous/ComfyUI.git "$folderName"
echo.
echo 克隆完成！
set "FINALPATH=$path"
"@
    } else {
        $bat += @"
echo 文件夹名字不是 ComfyUI，将克隆到它的子文件夹: $subPath
if not exist "$path" mkdir "$path"
cd /d "$path"
echo [2/2] 正在克隆...
git clone https://github.com/comfyanonymous/ComfyUI.git
echo.
echo 克隆完成！
set "FINALPATH=$subPath"
"@
    }

    $bat += @"

:DONE
echo.
echo ==========================================
echo ComfyUI 拉取完成！
echo 实际路径: %FINALPATH%
echo ==========================================
echo.
pause
"@
    Run-BatCommand $bat
}

function Do-FixDetachedHead {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }

    $config = $script:Configs[$configName]
    if (!$config) { [System.Windows.Forms.MessageBox]::Show("配置不存在"); return }

    $path = $textPath.Text.Trim()
    if (!$path -or !(Test-Path $path)) { [System.Windows.Forms.MessageBox]::Show("请先选择有效的 ComfyUI 路径"); return }

    $r = [System.Windows.Forms.MessageBox]::Show("将检测并修复 Git 游离 HEAD (detached HEAD) 状态：`n路径: $path`n`n如果检测到游离状态，会把当前提交固定到默认分支（master/main）并切换回该分支，不会丢弃任何提交。`n`n是否继续？", "修复 Git 游离状态", [System.Windows.Forms.MessageBoxButtons]::YesNo)
    if ($r -ne "Yes") { return }

    $bat = @"
@echo off
chcp 936>nul
echo ==========================================
echo 修复 Git 游离 HEAD 状态
echo 路径: $path
echo ==========================================
echo.

cd /d "$path"

git rev-parse --is-inside-work-tree >nul 2>&1
if errorlevel 1 (
    echo 错误: 当前目录不是 Git 仓库
    echo.
    pause
    exit /b 1
)

echo [1/3] 检测当前 HEAD 状态...
git symbolic-ref -q HEAD >nul 2>&1
if not errorlevel 1 (
    echo 当前已经在正常分支上，无需修复。
    echo.
    git status
    echo.
    pause
    exit /b 0
)

echo 检测到游离 HEAD ^(detached HEAD^) 状态！
echo 当前提交:
git log -1 --oneline
echo.

set DEFBR=
for /f "tokens=4 delims=/" %%b in ('git symbolic-ref refs/remotes/origin/HEAD 2^>nul') do set DEFBR=%%b
if "%DEFBR%"=="" (
    git show-ref --verify --quiet refs/remotes/origin/master
    if not errorlevel 1 (set DEFBR=master) else (set DEFBR=main)
)

echo 默认分支: %DEFBR%
echo.

echo [2/3] 将本地分支 %DEFBR% 强制指向当前游离提交...
git branch -f %DEFBR% HEAD

echo [3/3] 切换到分支 %DEFBR%...
git checkout %DEFBR%

echo.
echo ==========================================
echo 修复完成！当前状态:
echo ==========================================
git status
echo.
pause
"@
    Run-BatCommand $bat
}

function Do-InstallWheel {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }
    $config = $script:Configs[$configName]
    if (!$config -or !$config.Connected) { [System.Windows.Forms.MessageBox]::Show("请先连接环境"); return }
    
    $openFileDialog = New-Object Windows.Forms.OpenFileDialog
    $openFileDialog.Title = "请选择要安装的 .whl 轮子文件"
    $openFileDialog.Filter = "轮子文件 (*.whl)|*.whl|所有文件 (*.*)|*.*"
    $openFileDialog.Multiselect = $true
    
    if ($openFileDialog.ShowDialog() -ne "OK") { return }
    $selectedFiles = $openFileDialog.FileNames
    
    if ($selectedFiles.Count -eq 0) { return }
    
    $fileList = ($selectedFiles | ForEach-Object { "`n  - " + [System.IO.Path]::GetFileName($_) }) -join ""
    $r = [System.Windows.Forms.MessageBox]::Show("将安装以下轮子文件到环境 $($config.Env)：$fileList`n`n是否继续？", "安装轮子文件", [System.Windows.Forms.MessageBoxButtons]::YesNo)
    if ($r -ne "Yes") { return }
    
    $lines = @()
    $lines += "@echo off"
    $lines += "chcp 936>nul"
    $lines += "echo =========================================="
    $lines += "echo 安装轮子文件"
    $lines += "echo 环境: $($config.Env)"
    $lines += "echo =========================================="
    $lines += "echo."
    $lines += (Get-PromptSetCmd $config.Env)
    $lines += "cd /d `"$($config.Path)`""
    $lines += ""
    
    foreach ($file in $selectedFiles) {
        $fileName = [System.IO.Path]::GetFileName($file)
        $lines += "echo."
        $lines += "echo [安装] $fileName"
        $lines += "`"$($config.PythonExe)`" -m pip install `"$file`" -i https://mirrors.aliyun.com/pypi/simple/"
    }
    
    $lines += ""
    $lines += "echo."
    $lines += "echo =========================================="
    $lines += "echo 所有轮子安装完成！"
    $lines += "echo =========================================="
    $lines += "pause"
    
    $batContent = $lines -join "`r`n"
    Run-BatCommand $batContent
}

function Do-CUDA13Install {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }
    $config = $script:Configs[$configName]
    if (!$config -or !$config.Connected) { [System.Windows.Forms.MessageBox]::Show("请先连接环境"); return }
    $r = [System.Windows.Forms.MessageBox]::Show("将安装 CUDA 13.0 完整环境：`n环境: $($config.Env)`n路径: $($config.Path)`n`n包含所有缺失模块：`nspandrel, simpleeval, OpenGL (PyOpenGL, PyOpenGL-accelerate)`npydantic-settings, scikit-image, gguf, deepdiff, boto3`nav, aiohttp, torchsde, alembic, sqlalchemy, blake3`npydantic, pydantic-core, fastapi, uvicorn`n以及可选模块：mediapipe, uniface, insightface`nopenai, redis, qrcode, pymediainfo, omegaconf`npytoshop, matplotlib, imageio-ffmpeg, comfyui-frontend-package`n`n安装末尾会强制把 PyTorch 重新钉回 CUDA 13.0 版本，`n防止 requirements.txt 或其他依赖把它悄悄换回 CPU 版。`n`n（已移除 dlib：在 Windows 上没有预编译轮子，`n需要 C++ 编译工具链，常年安装失败又拖慢流程，`n如确需人脸相关功能请用「安装轮子文件」单独装）`n`n预计耗时: 25-40 分钟`n`n是否继续？", "CUDA 13.0 一键安装", [System.Windows.Forms.MessageBoxButtons]::YesNo)
    if ($r -ne "Yes") { return }
    $bat = @"
@echo off
chcp 936>nul
echo ==========================================
echo ComfyUI CUDA 13.0 一键安装（完整版）
echo 环境: $($config.Env)
echo 路径: $($config.Path)
echo ==========================================
echo.

$(Get-PromptSetCmd $config.Env)
cd /d "$($config.Path)"

echo [1/16] 安装 PyTorch 2.9.1 + cu130...
"$($config.PythonExe)" -m pip install torch==2.9.1 torchvision==0.24.1 torchaudio==2.9.1 --index-url https://download.pytorch.org/whl/cu130

echo [2/16] 安装 triton-windows...
"$($config.PythonExe)" -m pip install -U "triton-windows<3.6" -i https://mirrors.aliyun.com/pypi/simple/

echo [3/16] 安装核心依赖...
"$($config.PythonExe)" -m pip install einops safetensors accelerate transformers diffusers opencv-python pillow numpy scipy tqdm -i https://mirrors.aliyun.com/pypi/simple/

echo [4/16] 安装音频/视频处理库...
"$($config.PythonExe)" -m pip install librosa soundfile moviepy decord kornia==0.7.1 av imageio-ffmpeg -i https://mirrors.aliyun.com/pypi/simple/

echo [5/16] 安装 OpenGL 相关 (nodes_glsl.py 需要)...
"$($config.PythonExe)" -m pip install PyOpenGL PyOpenGL-accelerate -i https://mirrors.aliyun.com/pypi/simple/

echo [6/16] 安装 Web 框架和数据库...
"$($config.PythonExe)" -m pip install fastapi uvicorn alembic sqlalchemy pydantic pydantic-core pydantic-settings -i https://mirrors.aliyun.com/pypi/simple/

echo [7/16] 安装异步和网络库...
"$($config.PythonExe)" -m pip install aiohttp boto3 redis -i https://mirrors.aliyun.com/pypi/simple/

echo [8/16] 安装图像处理库 (spandrel, scikit-image, deepdiff, simpleeval)...
"$($config.PythonExe)" -m pip install scikit-image spandrel deepdiff matplotlib simpleeval -i https://mirrors.aliyun.com/pypi/simple/

echo [9/16] 安装 GGUF、其他工具库和 comfy-angle...
"$($config.PythonExe)" -m pip install gguf blake3 torchsde omegaconf qrcode pymediainfo pytoshop comfy-angle -i https://mirrors.aliyun.com/pypi/simple/

echo [10/16] 安装人脸识别相关 (可选，失败不影响主流程)...
"$($config.PythonExe)" -m pip install insightface uniface mediapipe -i https://mirrors.aliyun.com/pypi/simple/ 2>nul

echo [11/16] 安装 OpenAI API 相关...
"$($config.PythonExe)" -m pip install openai -i https://mirrors.aliyun.com/pypi/simple/ 2>nul

echo [12/16] 更新 ComfyUI 到最新版本...
git pull

echo [13/16] 升级 pip 并安装 ComfyUI 核心依赖...
"$($config.PythonExe)" -m pip install --upgrade pip setuptools wheel -i https://mirrors.aliyun.com/pypi/simple/
echo 尝试从阿里云镜像安装 requirements.txt...
"$($config.PythonExe)" -m pip install -r requirements.txt -i https://mirrors.aliyun.com/pypi/simple/ --default-timeout=120 --retries 3
if errorlevel 1 (
    echo 镜像安装失败，尝试从官方源安装...
    "$($config.PythonExe)" -m pip install -r requirements.txt -i https://pypi.org/simple/ --default-timeout=120 --retries 3
)

echo [14/16] 确保前端/工作流模板为所需版本（放在 requirements.txt 之后，避免被其中的旧版本覆盖）...
"$($config.PythonExe)" -m pip install "comfyui-workflow-templates==0.11.43" comfyui-frontend-package -i https://mirrors.aliyun.com/pypi/simple/
if errorlevel 1 "$($config.PythonExe)" -m pip install "comfyui-workflow-templates>=0.11.43" comfyui-frontend-package -i https://pypi.org/simple/

echo [15/16] 强制把 PyTorch 重新钉回 CUDA 13.0 版本...
echo （requirements.txt 或前面任何一步如果隐式装了不带 CUDA 标记的 torch，
echo   这里会用 --force-reinstall --no-deps 把它换回正确的 cu130 版本）
"$($config.PythonExe)" -m pip install --force-reinstall --no-deps torch==2.9.1 torchvision==0.24.1 torchaudio==2.9.1 --index-url https://download.pytorch.org/whl/cu130

echo [16/16] 验证 CUDA 和依赖...
"$($config.PythonExe)" -c "import torch; print('PyTorch:',torch.__version__); print('CUDA可用:',torch.cuda.is_available())"
"$($config.PythonExe)" -m pip check

echo.
echo ==========================================
echo 安装完成！
echo 对于 pywt、dlib 等无法从镜像直接安装的包，请使用「安装轮子文件」功能手动安装 .whl 文件。
echo 如果之后再安装插件依赖导致 CUDA 又变成 False，
echo 可以先用「依赖冲突检测」看是哪个包造成的，再决定怎么处理。
echo ==========================================
pause
"@
    Run-BatCommand $bat
}

$script:CudaTorchMap = @{
    "13.0" = @{ Torch = "2.9.1"; Vision = "0.24.1"; Audio = "2.9.1"; Index = "https://download.pytorch.org/whl/cu130" }
    "12.8" = @{ Torch = "2.7.1"; Vision = "0.22.1"; Audio = "2.7.1"; Index = "https://download.pytorch.org/whl/cu128" }
}

function Do-CUDA128Install {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }
    $config = $script:Configs[$configName]
    if (!$config -or !$config.Connected) { [System.Windows.Forms.MessageBox]::Show("请先连接环境"); return }
    $t = $script:CudaTorchMap["12.8"]
    $r = [System.Windows.Forms.MessageBox]::Show("将安装 CUDA 12.8 完整环境：`n环境: $($config.Env)`n路径: $($config.Path)`n`nCUDA 12.8 是低于 13.0 中官方驱动兼容性最好、最稳定成熟的一档，`n老一些的显卡驱动也能通过 CUDA 次版本兼容正常运行，`n如果 13.0 装完不稳定/驱动较老，建议改用这个版本。`n`n包含所有缺失模块：`nspandrel, simpleeval, OpenGL (PyOpenGL, PyOpenGL-accelerate)`npydantic-settings, scikit-image, gguf, deepdiff, boto3`nav, aiohttp, torchsde, alembic, sqlalchemy, blake3`npydantic, pydantic-core, fastapi, uvicorn`n以及可选模块：mediapipe, uniface, insightface`nopenai, redis, qrcode, pymediainfo, omegaconf`npytoshop, matplotlib, imageio-ffmpeg, comfyui-frontend-package`n`n安装末尾会强制把 PyTorch 重新钉回 CUDA 12.8 版本 ($($t.Torch))，`n防止 requirements.txt 或其他依赖把它悄悄换回 CPU 版。`n`n（已移除 dlib：在 Windows 上没有预编译轮子，`n需要 C++ 编译工具链，常年安装失败又拖慢流程，`n如确需人脸相关功能请用「安装轮子文件」单独装）`n`n预计耗时: 25-40 分钟`n`n是否继续？", "CUDA 12.8 一键安装", [System.Windows.Forms.MessageBoxButtons]::YesNo)
    if ($r -ne "Yes") { return }
    $bat = @"
@echo off
chcp 936>nul
echo ==========================================
echo ComfyUI CUDA 12.8 一键安装（完整版）
echo 环境: $($config.Env)
echo 路径: $($config.Path)
echo ==========================================
echo.

$(Get-PromptSetCmd $config.Env)
cd /d "$($config.Path)"

echo [1/16] 安装 PyTorch $($t.Torch) + cu128...
"$($config.PythonExe)" -m pip install torch==$($t.Torch) torchvision==$($t.Vision) torchaudio==$($t.Audio) --index-url $($t.Index)

echo [2/16] 安装 triton-windows...
"$($config.PythonExe)" -m pip install -U triton-windows -i https://mirrors.aliyun.com/pypi/simple/

echo [3/16] 安装核心依赖...
"$($config.PythonExe)" -m pip install einops safetensors accelerate transformers diffusers opencv-python pillow numpy scipy tqdm -i https://mirrors.aliyun.com/pypi/simple/

echo [4/16] 安装音频/视频处理库...
"$($config.PythonExe)" -m pip install librosa soundfile moviepy decord kornia==0.7.1 av imageio-ffmpeg -i https://mirrors.aliyun.com/pypi/simple/

echo [5/16] 安装 OpenGL 相关 (nodes_glsl.py 需要)...
"$($config.PythonExe)" -m pip install PyOpenGL PyOpenGL-accelerate -i https://mirrors.aliyun.com/pypi/simple/

echo [6/16] 安装 Web 框架和数据库...
"$($config.PythonExe)" -m pip install fastapi uvicorn alembic sqlalchemy pydantic pydantic-core pydantic-settings -i https://mirrors.aliyun.com/pypi/simple/

echo [7/16] 安装异步和网络库...
"$($config.PythonExe)" -m pip install aiohttp boto3 redis -i https://mirrors.aliyun.com/pypi/simple/

echo [8/16] 安装图像处理库 (spandrel, scikit-image, deepdiff, simpleeval)...
"$($config.PythonExe)" -m pip install scikit-image spandrel deepdiff matplotlib simpleeval -i https://mirrors.aliyun.com/pypi/simple/

echo [9/16] 安装 GGUF、其他工具库和 comfy-angle...
"$($config.PythonExe)" -m pip install gguf blake3 torchsde omegaconf qrcode pymediainfo pytoshop comfy-angle -i https://mirrors.aliyun.com/pypi/simple/

echo [10/16] 安装人脸识别相关 (可选，失败不影响主流程)...
"$($config.PythonExe)" -m pip install insightface uniface mediapipe -i https://mirrors.aliyun.com/pypi/simple/ 2>nul

echo [11/16] 安装 OpenAI API 相关...
"$($config.PythonExe)" -m pip install openai -i https://mirrors.aliyun.com/pypi/simple/ 2>nul

echo [12/16] 更新 ComfyUI 到最新版本...
git pull

echo [13/16] 升级 pip 并安装 ComfyUI 核心依赖...
"$($config.PythonExe)" -m pip install --upgrade pip setuptools wheel -i https://mirrors.aliyun.com/pypi/simple/
echo 尝试从阿里云镜像安装 requirements.txt...
"$($config.PythonExe)" -m pip install -r requirements.txt -i https://mirrors.aliyun.com/pypi/simple/ --default-timeout=120 --retries 3
if errorlevel 1 (
    echo 镜像安装失败，尝试从官方源安装...
    "$($config.PythonExe)" -m pip install -r requirements.txt -i https://pypi.org/simple/ --default-timeout=120 --retries 3
)

echo [14/16] 确保前端/工作流模板为所需版本（放在 requirements.txt 之后，避免被其中的旧版本覆盖）...
"$($config.PythonExe)" -m pip install "comfyui-workflow-templates==0.11.43" comfyui-frontend-package -i https://mirrors.aliyun.com/pypi/simple/
if errorlevel 1 "$($config.PythonExe)" -m pip install "comfyui-workflow-templates>=0.11.43" comfyui-frontend-package -i https://pypi.org/simple/

echo [15/16] 强制把 PyTorch 重新钉回 CUDA 12.8 版本...
echo （requirements.txt 或前面任何一步如果隐式装了不带 CUDA 标记的 torch，
echo   这里会用 --force-reinstall --no-deps 把它换回正确的 cu128 版本）
"$($config.PythonExe)" -m pip install --force-reinstall --no-deps torch==$($t.Torch) torchvision==$($t.Vision) torchaudio==$($t.Audio) --index-url $($t.Index)

echo [16/16] 验证 CUDA 和依赖...
"$($config.PythonExe)" -c "import torch; print('PyTorch:',torch.__version__); print('CUDA可用:',torch.cuda.is_available())"
"$($config.PythonExe)" -m pip check

echo.
echo ==========================================
echo 安装完成！
echo 对于 pywt、dlib 等无法从镜像直接安装的包，请使用「安装轮子文件」功能手动安装 .whl 文件。
echo 如果之后再安装插件依赖导致 CUDA 又变成 False，
echo 可以先用「依赖冲突检测」看是哪个包造成的，再决定怎么处理。
echo ==========================================
pause
"@
    Run-BatCommand $bat
}

function Do-ClonePlugins {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }
    $config = $script:Configs[$configName]
    if (!$config -or !$config.Connected) { [System.Windows.Forms.MessageBox]::Show("请先连接环境"); return }
    
    $cnPath = Join-Path $config.Path "custom_nodes"
    if (!(Test-Path $cnPath)) { New-Item -ItemType Directory -Path $cnPath -Force | Out-Null }
    
    $plugins = @(
        @{ Name = "ComfyUI_EasySize"; Url = "https://github.com/balu112121/ComfyUI_EasySize.git"; Desc = "简单尺寸" }
        @{ Name = "ComfyUI_Lam"; Url = "https://github.com/yanlang0123/ComfyUI_Lam"; Desc = "Lam翻译插件" }
        @{ Name = "ComfyUI_RH_SeedXPro"; Url = "https://github.com/HM-RunningHub/ComfyUI_RH_SeedXPro.git"; Desc = "种子随机控制" }
        @{ Name = "ComfyUI-Chinese-Translation"; Url = "https://github.com/a63976659/ComfyUI-Chinese-Translation.git"; Desc = "界面中文翻译" }
        @{ Name = "ComfyUI-Crystools"; Url = "https://github.com/crystian/ComfyUI-Crystools.git"; Desc = "Crystools工具箱" }
        @{ Name = "ComfyUI-Custom-Scripts"; Url = "https://github.com/pythongosssss/ComfyUI-Custom-Scripts.git"; Desc = "自定义脚本" }
        @{ Name = "Comfyui-HAIGC-Extension"; Url = "https://github.com/HAIGC/Comfyui-HAIGC-Extension.git"; Desc = "节点高亮/呼吸灯" }
        @{ Name = "ComfyUI-Manager"; Url = "https://github.com/ltdrdata/ComfyUI-Manager.git"; Desc = "管理器（必装）" }
        @{ Name = "ComfyUI-ModelFrisk"; Url = "https://github.com/squarewulf/ComfyUI-ModelFrisk.git"; Desc = "自动检测并修复工作流中缺失的模型路径" }
        @{ Name = "Dapao-Toolbox"; Url = "https://github.com/paolaoshi/Dapao-Toolbox.git"; Desc = "炮老师工具箱" }
        @{ Name = "Goohaitools-comfyui"; Url = "https://github.com/goohai/Goohaitools-comfyui.git"; Desc = "孤海插件" }
        @{ Name = "LanPaint"; Url = "https://github.com/scraed/LanPaint.git"; Desc = "图像修复采样器" }
        @{ Name = "quick-connections"; Url = "https://github.com/niknah/quick-connections.git"; Desc = "连线插件" }
        @{ Name = "RES4LYF"; Url = "https://github.com/ClownsharkBatwing/RES4LYF.git"; Desc = "采样器/调度器" }
        @{ Name = "rgthree-comfy"; Url = "https://github.com/rgthree/rgthree-comfy.git"; Desc = "rgthree工具箱" }
        @{ Name = "SGUNLoadImage"; Url = "https://github.com/SGUN-father/SGUNLoadImage.git"; Desc = "加载图像" }
    )
    
    $plugins = $plugins | Sort-Object { $_.Name }
    
    $displayNames = $plugins | ForEach-Object { "$($_.Name) - $($_.Desc)" }
    
    $selected = Show-CheckedListDialog $displayNames "选择要克隆的插件" "请勾选需要克隆的插件（推荐全选）：`n`n提示：点击复选框勾选，确定后自动克隆并安装依赖"
    
    if ($selected -eq $null -or $selected.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("未选择任何插件")
        return
    }
    
    $lines = @()
    $lines += "@echo off"
    $lines += "chcp 936>nul"
    $lines += "echo =========================================="
    $lines += "echo 批量克隆 ComfyUI 插件"
    $lines += "echo 路径: $cnPath"
    $lines += "echo =========================================="
    $lines += "echo."
    $lines += (Get-PromptSetCmd $config.Env)
    $lines += "cd /d `"$cnPath`""
    $lines += ""
    $lines += "set `"CLONEFAIL=%TEMP%\comfy_clone_fail.txt`""
    $lines += "if exist `"%CLONEFAIL%`" del `"%CLONEFAIL%`""
    $lines += "set `"DEPFAIL=%TEMP%\comfy_clone_depfail.txt`""
    $lines += "if exist `"%DEPFAIL%`" del `"%DEPFAIL%`""
    $lines += ""
    
    foreach ($display in $selected) {
        $name = ($display -split " - ")[0]
        $plugin = $plugins | Where-Object { $_.Name -eq $name }
        if ($plugin) {
            $lines += "if not exist `"$name`" ("
            $lines += "  echo [克隆] $name"
            $lines += "  git clone $($plugin.Url) `"$name`""
            $lines += "  if errorlevel 1 ("
            $lines += "    echo $name>>`"%CLONEFAIL%`""
            $lines += "    echo [失败] $name 克隆失败，见上面的报错信息"
            $lines += "  ) else ("
            $lines += "    echo [成功] $name"
            $lines += "  )"
            $lines += ") else ("
            $lines += "  echo [跳过] $name (已存在)"
            $lines += ")"
        }
    }
    
    $lines += ""
    $lines += "echo."
    $lines += "echo =========================================="
    $lines += "echo 安装插件依赖..."
    $lines += "echo =========================================="
    $lines += ""
    $lines += "for /d %%D in (*) do ("
    $lines += "  if exist `"%%D\requirements.txt`" ("
    $lines += "    echo."
    $lines += "    echo [安装依赖] %%D"
    $lines += "    `"$($config.PythonExe)`" -m pip install -r `"%%D\requirements.txt`" -i https://mirrors.aliyun.com/pypi/simple/ --default-timeout=120 --retries 3"
    $lines += "    if errorlevel 1 ("
    $lines += "      echo %%D>>`"%DEPFAIL%`""
    $lines += "      echo [失败] %%D 依赖安装失败"
    $lines += "    )"
    $lines += "  )"
    $lines += ")"
    
    $lines += ""
    $lines += "echo."
    $lines += "echo =========================================="
    $lines += "echo 插件克隆完成！"
    $lines += "echo =========================================="
    $lines += "if exist `"%CLONEFAIL%`" ("
    $lines += "  echo."
    $lines += "  echo [!] 以下插件克隆失败（多半是网络中断），可以直接再点一次「批量克隆插件」，"
    $lines += "  echo     已存在的会自动跳过，只会重试这些失败的："
    $lines += "  type `"%CLONEFAIL%`""
    $lines += ") else ("
    $lines += "  echo 本次勾选的插件全部克隆成功（或本来就已存在）。"
    $lines += ")"
    $lines += "if exist `"%DEPFAIL%`" ("
    $lines += "  echo."
    $lines += "  echo [!] 以下插件依赖安装失败，可以用「拉取单个插件并装依赖」输入该插件的仓库地址单独重装："
    $lines += "  type `"%DEPFAIL%`""
    $lines += ")"
    $lines += "echo."
    $lines += "pause"
    
    $batContent = $lines -join "`r`n"
    Run-BatCommand $batContent
}

function Show-CheckedListDialog($items, $title, $prompt) {
    $dlg = New-Object Windows.Forms.Form
    $dlg.Text = $title
    $dlg.Size = New-Object Drawing.Size(500, 580)
    $dlg.StartPosition = "CenterScreen"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    
    $lbl = New-Object Windows.Forms.Label
    $lbl.Text = $prompt
    $lbl.Location = New-Object Drawing.Point(15, 10)
    $lbl.Size = New-Object Drawing.Size(460, 55)
    $lbl.Font = New-Object Drawing.Font("Microsoft YaHei", 9)
    $dlg.Controls.Add($lbl)
    
    $clb = New-Object Windows.Forms.CheckedListBox
    $clb.Location = New-Object Drawing.Point(15, 70)
    $clb.Size = New-Object Drawing.Size(460, 380)
    $clb.CheckOnClick = $true
    $clb.Font = New-Object Drawing.Font("Consolas", 9)
    foreach ($it in $items) { [void]$clb.Items.Add($it, $true) }
    $dlg.Controls.Add($clb)
    
    $btnAll = New-Object Windows.Forms.Button
    $btnAll.Text = "全选"
    $btnAll.Location = New-Object Drawing.Point(15, 465)
    $btnAll.Size = New-Object Drawing.Size(95, 30)
    $btnAll.Add_Click({ for ($i = 0; $i -lt $clb.Items.Count; $i++) { $clb.SetItemChecked($i, $true) } })
    $dlg.Controls.Add($btnAll)
    
    $btnNone = New-Object Windows.Forms.Button
    $btnNone.Text = "全不选"
    $btnNone.Location = New-Object Drawing.Point(120, 465)
    $btnNone.Size = New-Object Drawing.Size(95, 30)
    $btnNone.Add_Click({ for ($i = 0; $i -lt $clb.Items.Count; $i++) { $clb.SetItemChecked($i, $false) } })
    $dlg.Controls.Add($btnNone)
    
    
    $ok = New-Object Windows.Forms.Button
    $ok.Text = "确定"
    $ok.Location = New-Object Drawing.Point(285, 465)
    $ok.Size = New-Object Drawing.Size(95, 30)
    $ok.DialogResult = "OK"
    $dlg.Controls.Add($ok)
    
    $cancel = New-Object Windows.Forms.Button
    $cancel.Text = "取消"
    $cancel.Location = New-Object Drawing.Point(390, 465)
    $cancel.Size = New-Object Drawing.Size(85, 30)
    $cancel.DialogResult = "Cancel"
    $dlg.Controls.Add($cancel)
    
    $dlg.AcceptButton = $ok
    $dlg.CancelButton = $cancel
    
    if ($dlg.ShowDialog() -eq "OK") {
        $selected = @()
        for ($i = 0; $i -lt $clb.Items.Count; $i++) {
            if ($clb.GetItemChecked($i)) { $selected += $clb.Items[$i] }
        }
        return $selected
    }
    return $null
}

function Do-UpdatePlugins {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }
    $config = $script:Configs[$configName]
    if (!$config -or !$config.Connected) { [System.Windows.Forms.MessageBox]::Show("请先连接环境"); return }
    $cnPath = Join-Path $config.Path "custom_nodes"
    if (!(Test-Path $cnPath)) { [System.Windows.Forms.MessageBox]::Show("未找到 custom_nodes 文件夹"); return }
    $bat = @"
@echo off
chcp 936>nul
echo ==========================================
echo 一键更新所有插件...
echo ==========================================
echo.
$(Get-PromptSetCmd $config.Env)
cd /d "$cnPath"
for /d %%D in (*) do (
    if exist "%%D\.git" (
        echo 更新插件: %%D
        cd "%%D"
        git pull
        cd ..
    )
)
echo.
echo 所有插件更新完成！
pause
"@
    Run-BatCommand $bat
}

function Do-CloneSinglePlugin {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }
    $config = $script:Configs[$configName]
    if (!$config -or !$config.Connected) { [System.Windows.Forms.MessageBox]::Show("请先连接环境"); return }
    if (!(Test-Path $config.Path)) { [System.Windows.Forms.MessageBox]::Show("路径不存在"); return }

    $cnPath = Join-Path $config.Path "custom_nodes"
    if (!(Test-Path $cnPath)) { New-Item -ItemType Directory -Path $cnPath -Force | Out-Null }

    $url = Show-InputBox "请输入插件的 Git 仓库地址（如 https://github.com/xxx/yyy.git）：`n将自动拉取到当前实例的 custom_nodes 目录：`n$cnPath" "拉取单个插件" ""
    if (!$url) { return }
    $url = $url.Trim()
    if (!$url) { return }

    $repoName = [System.IO.Path]::GetFileNameWithoutExtension($url.TrimEnd('/'))
    if (!$repoName) {
        [System.Windows.Forms.MessageBox]::Show("无法从地址解析插件名称，请检查链接是否正确")
        return
    }

    $targetPath = Join-Path $cnPath $repoName
    $updateOnly = $false
    if (Test-Path $targetPath) {
        $r = [System.Windows.Forms.MessageBox]::Show("目录 '$repoName' 已存在于：`n$cnPath`n`n是否改为执行 git pull 更新该插件？", "目录已存在", [System.Windows.Forms.MessageBoxButtons]::YesNo)
        if ($r -ne "Yes") { return }
        $updateOnly = $true
    }

    $lines = @()
    $lines += "@echo off"
    $lines += "chcp 936>nul"
    $lines += "echo =========================================="
    $lines += "echo 拉取单个插件并安装依赖"
    $lines += "echo 实例: $configName"
    $lines += "echo 环境: $($config.Env)"
    $lines += "echo custom_nodes: $cnPath"
    $lines += "echo 仓库: $url"
    $lines += "echo =========================================="
    $lines += "echo."
    $lines += (Get-PromptSetCmd $config.Env)
    $lines += "cd /d `"$cnPath`""
    $lines += ""
    $lines += "echo [1/3] 检查插件是否已存在..."
    $lines += "if exist `"$repoName`" ("
    $lines += "  echo 插件 $repoName 已存在，正在更新..."
    $lines += "  cd `"$repoName`""
    $lines += "  git pull"
    $lines += "  cd .."
    $lines += ") else ("
    $lines += "  echo 正在克隆 $repoName ..."
    $lines += "  git clone `"$url`""
    $lines += ")"
    $lines += ""
    $lines += "echo."
    $lines += "echo [2/3] 检查依赖文件..."
    $lines += "if exist `"$repoName\requirements.txt`" ("
    $lines += "  echo [3/3] 正在安装依赖: $repoName"
    $lines += "  `"$($config.PythonExe)`" -m pip install -r `"$repoName\requirements.txt`" -i https://mirrors.aliyun.com/pypi/simple/"
    $lines += ") else ("
    $lines += "  echo 未找到 requirements.txt，跳过依赖安装"
    $lines += ")"
    $lines += ""
    $lines += "echo."
    $lines += "echo =========================================="
    $lines += "echo 插件 $repoName 拉取/更新与依赖安装完成！"
    $lines += "echo custom_nodes: $cnPath"
    $lines += "echo =========================================="
    $lines += "pause"

    $batContent = $lines -join "`r`n"
    Run-BatCommand $batContent
}


function Do-OpenPluginsFolder {
    $configName = $comboConfig.Text
    if (!$configName) { [System.Windows.Forms.MessageBox]::Show("请先选择一个实例"); return }
    $config = $script:Configs[$configName]
    if (!$config -or !$config.Connected) { [System.Windows.Forms.MessageBox]::Show("请先连接环境"); return }

    $cnPath = Join-Path $config.Path "custom_nodes"
    if (!(Test-Path $cnPath)) {
        [System.Windows.Forms.MessageBox]::Show("未找到 custom_nodes 文件夹：`n$cnPath")
        return
    }
    Start-Process explorer.exe $cnPath
}

# ---------- 界面布局 ----------
$form = New-Object Windows.Forms.Form
$form.Text = "ComfyUI 全能管理工具 v3.1 (CUDA 13.0 / 12.8)"
$form.Size = New-Object Drawing.Size(750, 990)
$form.MinimumSize = New-Object Drawing.Size(750, 700)
$form.StartPosition = "CenterScreen"
$form.MaximizeBox = $true
$form.MinimizeBox = $true
$form.FormBorderStyle = "Sizable"
$form.BackColor = [System.Drawing.Color]::FromArgb(245, 246, 248)
$form.Font = New-Object Drawing.Font("Microsoft YaHei UI", 9)

# ---- 顶层 TabControl：管理器 / 创作平台 ----
$tabMain = New-Object Windows.Forms.TabControl
$tabMain.Dock = "Fill"
$tabMain.SizeMode = "Fixed"
$tabMain.ItemSize = New-Object Drawing.Size(160, 40)
$tabMain.Font = New-Object Drawing.Font("Microsoft YaHei UI", 11, [Drawing.FontStyle]::Bold)
$tabMain.Padding = New-Object Drawing.Point(16, 8)
$form.Controls.Add($tabMain)

$tabPageManager = New-Object Windows.Forms.TabPage
$tabPageManager.Text = "管理器"
$tabPageManager.BackColor = [System.Drawing.Color]::FromArgb(245, 246, 248)
$tabMain.Controls.Add($tabPageManager)

$tabPageBrowser = New-Object Windows.Forms.TabPage
$tabPageBrowser.Text = "创作平台"
$tabPageBrowser.BackColor = [System.Drawing.Color]::White
$tabMain.Controls.Add($tabPageBrowser)

$lblTitle = New-Object Windows.Forms.Label
$lblTitle.Text = "ComfyUI 多实例管理器 + CUDA 13.0 / 12.8 完整安装"
$lblTitle.Location = New-Object Drawing.Point(15, 12)
$lblTitle.Size = New-Object Drawing.Size(510, 30)
$lblTitle.Font = New-Object Drawing.Font("Microsoft YaHei", 11, [Drawing.FontStyle]::Bold)
$lblTitle.ForeColor = [System.Drawing.Color]::FromArgb(0, 120, 212)
$lblTitle.BackColor = [System.Drawing.Color]::Transparent
$tabPageManager.Controls.Add($lblTitle)

# ---- 背景图自适应：按"铺满且不变形"处理 ----
# 之前直接用 BackgroundImageLayout = Stretch，图片会被强行拉成窗口的宽高比，所以变形。
# 现在保留原图（读进内存，不再锁住磁盘上的图片文件），每次窗口大小变化时按窗口尺寸
# 重新生成一张背景，图片的宽高比始终不变，所以不会拉伸变形；
# 具体是铺满裁切还是完整显示，见下面 Update-ManagerBackground 的说明。
$script:BgSourceImage = $null

function Load-BackgroundSource([string]$path) {
    $bytes = [System.IO.File]::ReadAllBytes($path)
    $ms = New-Object System.IO.MemoryStream(, $bytes)
    try {
        $img = [System.Drawing.Image]::FromStream($ms)
        try { return (New-Object System.Drawing.Bitmap($img)) } finally { $img.Dispose() }
    } finally { $ms.Dispose() }
}

# 背景绘制策略（始终保持图片宽高比，不拉伸）：
#   · 图片和窗口比例接近（铺满后被裁掉的部分不超过 30%）：铺满并从中间裁掉多余部分；
#   · 比例差得很多（比如竖版人像照片 + 最大化后的超宽窗口）：如果还硬铺满，
#     会只剩中间一小条被放得巨大，主体被裁得面目全非，看起来就像"错位"。
#     这时改成"完整显示整张图（居中）"，两侧空出来的地方用同一张图模糊放大后垫底，不留黑边。
function Update-ManagerBackground {
    try {
        $src = $script:BgSourceImage
        $w = $tabPageManager.ClientSize.Width
        $h = $tabPageManager.ClientSize.Height
        if (-not $src -or $w -le 0 -or $h -le 0) { return }

        $coverScale = [Math]::Max($w / $src.Width, $h / $src.Height)
        $cw = $src.Width * $coverScale
        $ch = $src.Height * $coverScale
        $visibleRatio = ($w * $h) / ($cw * $ch)

        $bmp = New-Object System.Drawing.Bitmap($w, $h)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        try {
            $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
            $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality

            if ($visibleRatio -ge 0.7) {
                # 铺满 + 居中裁切
                $dw = [int][Math]::Ceiling($cw)
                $dh = [int][Math]::Ceiling($ch)
                $dx = [int][Math]::Floor(($w - $dw) / 2)
                $dy = [int][Math]::Floor(($h - $dh) / 2)
                $g.DrawImage($src, $dx, $dy, $dw, $dh)
            } else {
                # 先用同一张图铺满生成一张很小的缩略图，再拉伸回窗口大小——相当于廉价的高斯模糊，当作垫底
                $sw = [Math]::Max(2, [int]($w / 24))
                $sh = [Math]::Max(2, [int]($h / 24))
                $small = New-Object System.Drawing.Bitmap($sw, $sh)
                $gs = [System.Drawing.Graphics]::FromImage($small)
                try {
                    $gs.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBilinear
                    $ss = [Math]::Max($sw / $src.Width, $sh / $src.Height)
                    $sdw = [int][Math]::Ceiling($src.Width * $ss)
                    $sdh = [int][Math]::Ceiling($src.Height * $ss)
                    $gs.DrawImage($src, [int][Math]::Floor(($sw - $sdw) / 2), [int][Math]::Floor(($sh - $sdh) / 2), $sdw, $sdh)
                } finally { $gs.Dispose() }
                $g.DrawImage($small, 0, 0, $w, $h)
                $small.Dispose()
                # 垫底压暗一点，让中间那张清晰的完整图更突出
                $dim = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(70, 0, 0, 0))
                $g.FillRectangle($dim, 0, 0, $w, $h)
                $dim.Dispose()

                # 完整显示整张图（等比缩放到刚好放进窗口，居中）
                $fitScale = [Math]::Min($w / $src.Width, $h / $src.Height)
                $fw = [int][Math]::Round($src.Width * $fitScale)
                $fh = [int][Math]::Round($src.Height * $fitScale)
                $fx = [int][Math]::Floor(($w - $fw) / 2)
                $fy = [int][Math]::Floor(($h - $fh) / 2)
                $g.DrawImage($src, $fx, $fy, $fw, $fh)
            }
        } finally { $g.Dispose() }

        $old = $tabPageManager.BackgroundImage
        $tabPageManager.BackgroundImageLayout = "None"
        $tabPageManager.BackgroundImage = $bmp
        if ($old) { try { $old.Dispose() } catch { } }
    } catch { }
}

# 拖动窗口边缘时 Resize 事件会连续触发很多次，等停下来 150ms 再重绘一次，避免拖动时卡顿
$script:BgResizeTimer = New-Object Windows.Forms.Timer
$script:BgResizeTimer.Interval = 150
$script:BgResizeTimer.Add_Tick({
    $script:BgResizeTimer.Stop()
    Update-ManagerBackground
})
$tabPageManager.Add_Resize({
    if ($script:BgSourceImage) {
        $script:BgResizeTimer.Stop()
        $script:BgResizeTimer.Start()
    }
})

function Do-SetBackgroundImage {
    $d = New-Object Windows.Forms.OpenFileDialog
    $d.Title = "选择背景贴图"
    $d.Filter = "图片文件 (*.jpg;*.jpeg;*.png;*.bmp;*.gif)|*.jpg;*.jpeg;*.png;*.bmp;*.gif|所有文件 (*.*)|*.*"
    if ($d.ShowDialog() -ne "OK") { return }
    try {
        $newSrc = Load-BackgroundSource $d.FileName
        $oldSrc = $script:BgSourceImage
        $script:BgSourceImage = $newSrc
        if ($oldSrc) { try { $oldSrc.Dispose() } catch { } }
        $script:BackgroundImagePath = $d.FileName
        Update-ManagerBackground
        Save-ConfigsToFile
    } catch {
        [System.Windows.Forms.MessageBox]::Show("背景图加载失败：$($_.Exception.Message)")
    }
}

function Do-ClearBackgroundImage {
    $script:BgResizeTimer.Stop()
    $oldSrc = $script:BgSourceImage
    $script:BgSourceImage = $null
    $oldBg = $tabPageManager.BackgroundImage
    $tabPageManager.BackgroundImage = $null
    if ($oldBg) { try { $oldBg.Dispose() } catch { } }
    if ($oldSrc) { try { $oldSrc.Dispose() } catch { } }
    $script:BackgroundImagePath = $null
    Save-ConfigsToFile
}

$btnBgSet = New-Object Windows.Forms.Button
$btnBgSet.Text = "设置背景图"
$btnBgSet.Location = New-Object Drawing.Point(528, 10)
$btnBgSet.Size = New-Object Drawing.Size(88, 26)
$btnBgSet.FlatStyle = "Flat"
$btnBgSet.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(0, 120, 212)
$btnBgSet.BackColor = [System.Drawing.Color]::White
$btnBgSet.Add_Click({ Do-SetBackgroundImage })
$tabPageManager.Controls.Add($btnBgSet)

$btnBgClear = New-Object Windows.Forms.Button
$btnBgClear.Text = "清除背景图"
$btnBgClear.Location = New-Object Drawing.Point(622, 10)
$btnBgClear.Size = New-Object Drawing.Size(88, 26)
$btnBgClear.FlatStyle = "Flat"
$btnBgClear.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(150, 150, 150)
$btnBgClear.BackColor = [System.Drawing.Color]::White
$btnBgClear.Add_Click({ Do-ClearBackgroundImage })
$tabPageManager.Controls.Add($btnBgClear)

$gbConfig = New-Object Windows.Forms.GroupBox
$gbConfig.Text = "实例管理"
$gbConfig.Location = New-Object Drawing.Point(15, 45)
$gbConfig.Size = New-Object Drawing.Size(710, 100)
$gbConfig.BackColor = [System.Drawing.Color]::Transparent
$gbConfig.Font = New-Object Drawing.Font("Microsoft YaHei UI", 9, [Drawing.FontStyle]::Bold)
$gbConfig.ForeColor = [System.Drawing.Color]::FromArgb(45, 80, 115)
$tabPageManager.Controls.Add($gbConfig)

$lblConfig = New-Object Windows.Forms.Label
$lblConfig.Text = "选择实例:"
$lblConfig.Location = New-Object Drawing.Point(15, 28)
$lblConfig.Size = New-Object Drawing.Size(70, 25)
$gbConfig.Controls.Add($lblConfig)

$comboConfig = New-Object Windows.Forms.ComboBox
$comboConfig.Location = New-Object Drawing.Point(85, 26)
$comboConfig.Size = New-Object Drawing.Size(140, 25)
$comboConfig.DropDownStyle = "DropDownList"
$gbConfig.Controls.Add($comboConfig)

$btnNew = New-Object Windows.Forms.Button
$btnNew.Text = "新建实例"
$btnNew.Location = New-Object Drawing.Point(240, 24)
$btnNew.Size = New-Object Drawing.Size(80, 30)
$gbConfig.Controls.Add($btnNew)

$btnDel = New-Object Windows.Forms.Button
$btnDel.Text = "删除实例"
$btnDel.Location = New-Object Drawing.Point(330, 24)
$btnDel.Size = New-Object Drawing.Size(80, 30)
$gbConfig.Controls.Add($btnDel)

$lblPath = New-Object Windows.Forms.Label
$lblPath.Text = "ComfyUI 路径:"
$lblPath.Location = New-Object Drawing.Point(15, 65)
$lblPath.Size = New-Object Drawing.Size(90, 25)
$gbConfig.Controls.Add($lblPath)

$textPath = New-Object Windows.Forms.TextBox
$textPath.Location = New-Object Drawing.Point(105, 63)
$textPath.Size = New-Object Drawing.Size(360, 25)
$gbConfig.Controls.Add($textPath)

$btnBrowse = New-Object Windows.Forms.Button
$btnBrowse.Text = "浏览"
$btnBrowse.Location = New-Object Drawing.Point(475, 61)
$btnBrowse.Size = New-Object Drawing.Size(70, 28)
$gbConfig.Controls.Add($btnBrowse)
$btnBrowse.Add_Click({
    $d = New-Object Windows.Forms.FolderBrowserDialog
    if ($d.ShowDialog() -eq "OK") { $p = $d.SelectedPath; if (Test-Path "$p\ComfyUI") { $p = "$p\ComfyUI" }; $textPath.Text = $p }
})

$lblEnv = New-Object Windows.Forms.Label
$lblEnv.Text = "Conda 环境:"
$lblEnv.Location = New-Object Drawing.Point(460, 65)
$lblEnv.Size = New-Object Drawing.Size(80, 25)
$gbConfig.Controls.Add($lblEnv)

$textEnv = New-Object Windows.Forms.TextBox
$textEnv.Location = New-Object Drawing.Point(540, 63)
$textEnv.Size = New-Object Drawing.Size(140, 25)
$textEnv.Text = ""
$gbConfig.Controls.Add($textEnv)

$btnSave = New-Object Windows.Forms.Button
$btnSave.Text = "保存并连接"
$btnSave.Location = New-Object Drawing.Point(15, 155)
$btnSave.Size = New-Object Drawing.Size(710, 30)
$btnSave.Font = New-Object Drawing.Font("Microsoft YaHei", 9, [Drawing.FontStyle]::Bold)
$btnSave.BackColor = [System.Drawing.Color]::FromArgb(0, 120, 212)
$btnSave.ForeColor = [System.Drawing.Color]::White
$tabPageManager.Controls.Add($btnSave)
$btnSave.Add_Click({ Save-CurrentConfig })

$status = New-Object Windows.Forms.Label
$status.Location = New-Object Drawing.Point(15, 195)
$status.Size = New-Object Drawing.Size(710, 45)
$status.Text = "提示：点击「新建实例」→ 选择路径 → 点击「保存并连接」"
$status.Font = New-Object Drawing.Font("Consolas", 9)
$status.ForeColor = [System.Drawing.Color]::FromArgb(200, 100, 0)
$status.BackColor = [System.Drawing.Color]::FromArgb(230, 255, 255, 255)
$tabPageManager.Controls.Add($status)

$lblBat = New-Object Windows.Forms.Label
$lblBat.Text = "启动文件:"
$lblBat.Location = New-Object Drawing.Point(15, 248)
$lblBat.Size = New-Object Drawing.Size(80, 25)
$tabPageManager.Controls.Add($lblBat)

$comboStartBat = New-Object Windows.Forms.ComboBox
$comboStartBat.Location = New-Object Drawing.Point(95, 246)
$comboStartBat.Size = New-Object Drawing.Size(370, 25)
$comboStartBat.DropDownStyle = "DropDownList"
$tabPageManager.Controls.Add($comboStartBat)

$btnBrowseBat = New-Object Windows.Forms.Button
$btnBrowseBat.Text = "浏览 BAT"
$btnBrowseBat.Location = New-Object Drawing.Point(475, 244)
$btnBrowseBat.Size = New-Object Drawing.Size(80, 30)
$tabPageManager.Controls.Add($btnBrowseBat)
$btnBrowseBat.Add_Click({
    $d = New-Object Windows.Forms.OpenFileDialog
    $d.Filter = "BAT 文件 (*.bat)|*.bat"
    if ($d.ShowDialog() -eq "OK") {
        $p = $d.FileName
        $comboStartBat.Items.Clear()
        [void]$comboStartBat.Items.Add([System.IO.Path]::GetFileName($p))
        $comboStartBat.SelectedIndex = 0
        $comboStartBat.Tag = $p
    }
})

$gbFunc = New-Object Windows.Forms.GroupBox
$gbFunc.Text = "功能按钮"
$gbFunc.Location = New-Object Drawing.Point(15, 288)
$gbFunc.Size = New-Object Drawing.Size(710, 620)
$gbFunc.BackColor = [System.Drawing.Color]::Transparent
$gbFunc.Font = New-Object Drawing.Font("Microsoft YaHei UI", 9, [Drawing.FontStyle]::Bold)
$gbFunc.ForeColor = [System.Drawing.Color]::FromArgb(45, 80, 115)
$tabPageManager.Controls.Add($gbFunc)

# ==========================================================
# ---- 浏览器标签页：内嵌 WebView2，每个端口一个子标签，可多开 ----
# ==========================================================
$panelBrowserBar = New-Object Windows.Forms.Panel
$panelBrowserBar.Dock = "Top"
$panelBrowserBar.Height = 45
$panelBrowserBar.BackColor = [System.Drawing.Color]::FromArgb(238, 242, 247)
$tabPageBrowser.Controls.Add($panelBrowserBar)

# 深灰色分隔线：把上方"管理器/创作平台"标签条与下方地址栏工具条视觉上分开，避免看起来重叠
$lnBrowserSep = New-Object Windows.Forms.Panel
$lnBrowserSep.Dock = "Top"
$lnBrowserSep.Height = 2
$lnBrowserSep.BackColor = [System.Drawing.Color]::FromArgb(90, 90, 90)
$panelBrowserBar.Controls.Add($lnBrowserSep)

# 地址栏：不再加"地:"前缀标签，直接从最左侧显示地址本身。
# 打开/切换、后退、前进这几个按钮本身没有实际作用（地址栏直接回车就能跳转，
# ComfyUI 是单页应用也基本用不上前进后退），已去掉，地址栏加宽顶上空出来的位置
$txtBrowserUrl = New-Object Windows.Forms.TextBox
$txtBrowserUrl.Location = New-Object Drawing.Point(8, 12)
$txtBrowserUrl.Size = New-Object Drawing.Size(520, 25)
$txtBrowserUrl.Text = "http://127.0.0.1:8188"
$panelBrowserBar.Controls.Add($txtBrowserUrl)

$btnBrowserRefresh = New-Object Windows.Forms.Button
$btnBrowserRefresh.Text = "刷新"
$btnBrowserRefresh.Location = New-Object Drawing.Point(536, 10)
$btnBrowserRefresh.Size = New-Object Drawing.Size(55, 28)
$panelBrowserBar.Controls.Add($btnBrowserRefresh)

$btnBrowserClose = New-Object Windows.Forms.Button
$btnBrowserClose.Text = "关闭本标签"
$btnBrowserClose.Location = New-Object Drawing.Point(599, 10)
$btnBrowserClose.Size = New-Object Drawing.Size(95, 28)
$panelBrowserBar.Controls.Add($btnBrowserClose)

# 之前一直没有"停止"功能，导致重复点启动时新进程直接因为端口被占而启动失败，
# 只留下一堆打不开的死 cmd 窗口。这个按钮找到当前标签页端口真正在监听的进程，
# 连它的 cmd 外壳一起杀掉，端口彻底释放，才能干净地重新启动
$btnBrowserStop = New-Object Windows.Forms.Button
$btnBrowserStop.Text = "停止服务"
$btnBrowserStop.Location = New-Object Drawing.Point(702, 10)
$btnBrowserStop.Size = New-Object Drawing.Size(85, 28)
$btnBrowserStop.BackColor = [System.Drawing.Color]::FromArgb(200, 80, 70)
$btnBrowserStop.ForeColor = [System.Drawing.Color]::White
$panelBrowserBar.Controls.Add($btnBrowserStop)

# 内层 TabControl：每个 ComfyUI 端口一个独立子标签，互不覆盖
$browserSubTabs = New-Object Windows.Forms.TabControl
$browserSubTabs.Dock = "Fill"
$browserSubTabs.SizeMode = "Fixed"
$browserSubTabs.ItemSize = New-Object Drawing.Size(150, 38)
$browserSubTabs.Font = New-Object Drawing.Font("Microsoft YaHei UI", 10.5, [Drawing.FontStyle]::Bold)
$browserSubTabs.Padding = New-Object Drawing.Point(14, 6)

# 端口太多时光看文字很难一眼分清当前选中的是哪个，这里自绘标签页，
# 选中的那个填浅蓝色底、深蓝色字，其余保持系统默认样式
$browserSubTabs.DrawMode = "OwnerDrawFixed"
$browserSubTabs.Add_DrawItem({
    param($s6, $e6)
    try {
        $tabRect = $browserSubTabs.GetTabRect($e6.Index)
        $isSelected = ($e6.Index -eq $browserSubTabs.SelectedIndex)
        if ($isSelected) {
            $bgColor = [System.Drawing.Color]::FromArgb(179, 224, 255)
            $textColor = [System.Drawing.Color]::FromArgb(15, 60, 110)
        } else {
            $bgColor = [System.Drawing.SystemColors]::Control
            $textColor = [System.Drawing.Color]::Black
        }
        $brush = New-Object System.Drawing.SolidBrush($bgColor)
        $e6.Graphics.FillRectangle($brush, $tabRect)
        $brush.Dispose()
        $flags = [System.Windows.Forms.TextFormatFlags]::HorizontalCenter -bor [System.Windows.Forms.TextFormatFlags]::VerticalCenter
        [System.Windows.Forms.TextRenderer]::DrawText($e6.Graphics, $browserSubTabs.TabPages[$e6.Index].Text, $browserSubTabs.Font, $tabRect, $textColor, $flags)
    } catch { }
})
$browserSubTabs.Add_SelectedIndexChanged({ try { Start-EmbeddedCmd } catch { }; try { $browserSubTabs.Invalidate() } catch { } })

# ==========================================================
# ---- 创作平台右侧：内置 cmd 命令行面板，与左侧画布用 SplitContainer 左右拖拽分割 ----
# ==========================================================
$splitBrowserCmd = New-Object Windows.Forms.SplitContainer
$splitBrowserCmd.Dock = "Fill"
$splitBrowserCmd.Orientation = "Vertical"
$splitBrowserCmd.SplitterWidth = 6
$splitBrowserCmd.BackColor = [System.Drawing.Color]::FromArgb(90, 90, 90)
$splitBrowserCmd.FixedPanel = "None"
$tabPageBrowser.Controls.Add($splitBrowserCmd)
$splitBrowserCmd.BringToFront()

$browserSubTabs.Dock = "Fill"
$splitBrowserCmd.Panel1.Controls.Add($browserSubTabs)

# ---- 右侧：真实 cmd 控制台窗口（原生嵌入，可拖拽调整大小）----
# 原来这里有个标题栏（命令行/清空/重启/定位实例），但清空、重启、定位实例这几个按钮
# 现在对着的是真实运行中的 ComfyUI 控制台，点了要么没意义要么会误操作，已经去掉；
# 嵌入/切换/找回窗口都是自动的，不需要手动按钮
$panelTerm = $splitBrowserCmd.Panel2
$panelTerm.BackColor = [System.Drawing.Color]::FromArgb(30, 30, 30)

# 真正承载控制台窗口的宿主面板（cmd.exe 的窗口会被 SetParent 嵌入到这里面）
$panelTermHost = New-Object Windows.Forms.Panel
$panelTermHost.Dock = "Fill"
$panelTermHost.BackColor = [System.Drawing.Color]::Black
$panelTerm.Controls.Add($panelTermHost)
$panelTermHost.BringToFront()

# ---- Win32 API：把控制台窗口去掉标题栏/边框后，SetParent 嵌入到上面这个面板里；
# 另外加了 EnumWindows 用于按端口号找到已经在跑的真实 ComfyUI 控制台窗口 ----
if (-not ("Win32Term.NativeMethods" -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;

namespace Win32Term {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    public static class NativeMethods {
        [DllImport("user32.dll", SetLastError=true)]
        public static extern IntPtr SetParent(IntPtr hWndChild, IntPtr hWndNewParent);

        [DllImport("user32.dll")]
        public static extern bool MoveWindow(IntPtr hWnd, int X, int Y, int nWidth, int nHeight, bool bRepaint);

        [DllImport("user32.dll")]
        public static extern int GetWindowLong(IntPtr hWnd, int nIndex);

        [DllImport("user32.dll")]
        public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

        [DllImport("user32.dll")]
        public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        [DllImport("user32.dll")]
        public static extern bool SetForegroundWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern IntPtr SetFocus(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

        [DllImport("user32.dll")]
        public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);

        [DllImport("kernel32.dll")]
        public static extern uint GetCurrentThreadId();

        [DllImport("user32.dll")]
        public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

        [DllImport("user32.dll")]
        public static extern int GetWindowTextLength(IntPtr hWnd);

        [DllImport("user32.dll", CharSet = CharSet.Auto)]
        public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

        [DllImport("user32.dll")]
        public static extern bool IsWindowVisible(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern IntPtr GetParent(IntPtr hWnd);
    }
}
'@
}

$script:TermProcess = $null
$script:TermHwnd = [IntPtr]::Zero
$script:TermIsExternal = $false
$script:TermPrevStyle = $null

# 刚点击启动实例时，控制台窗口可能还没创建 / 标题还没设置好，Start-EmbeddedCmd 里的
# 同步重试只等 1.5 秒就会放弃、先用空白 cmd 顶上。这个后台定时器接着不阻塞界面地
# 继续找，找到就自动换成真正的 ComfyUI 控制台——不用等到实例完全就绪才补一次
$script:TermFindTimer = New-Object Windows.Forms.Timer
$script:TermFindTimer.Interval = 200
$script:TermFindTimerTries = 0
$script:TermFindTimerPort = $null
$script:TermFindTimer.Add_Tick({
    try {
        $script:TermFindTimerTries++
        if ($script:TermIsExternal -or -not $script:TermFindTimerPort -or $script:TermFindTimerTries -gt 100) {
            $script:TermFindTimer.Stop()
            return
        }
        if ((Get-CurrentBrowserPort) -ne $script:TermFindTimerPort) {
            $script:TermFindTimer.Stop()
            return
        }
        $hwnd = Find-ComfyUIConsoleWindow $script:TermFindTimerPort
        if ($hwnd -ne [IntPtr]::Zero) {
            $script:TermFindTimer.Stop()
            Start-EmbeddedCmd
        }
    } catch { try { $script:TermFindTimer.Stop() } catch { } }
})

# 根据端口号，在所有顶层窗口里找标题包含 "ComfyUI" 和这个端口号的那个，
# 就是它自己的启动脚本拉起来的那个真实控制台窗口（比如截图里的
# "[qwen] ComfyUI 服务端口8189"）。找不到就返回 Zero，交给调用方回退到空白 cmd 会话。
#
# 同一个端口可能同时存在多个标题匹配的窗口——比如重复点了启动、又因为端口被占用而
# 启动失败但那个失败的 cmd 窗口没关掉，这时候如果随便抓第一个匹配的，很可能抓到的是
# 已经停止、不再刷新的那个死窗口。这种情况下才用 Get-NetTCPConnection 找出真正监听
# 这个端口的进程 PID 来消歧——注意 Get-NetTCPConnection 有实打实的开销（几十毫秒级），
# 这个函数会被后台定时器和切标签页时频繁调用，只有真的撞上多个候选窗口时才值得付这个
# 代价；只有 0 个或 1 个候选（绝大多数情况）时完全跳过，避免卡顿。
function Find-ComfyUIConsoleWindow([string]$port) {
    if (-not $port) { return [IntPtr]::Zero }

    $script:__ComfyWndCandidates = New-Object System.Collections.ArrayList
    $callback = [Win32Term.EnumWindowsProc]{
        param($hWnd, $lParam)
        try {
            # 注意：这里故意不要求 IsWindowVisible。没被选中的标签页对应的窗口会被
            # 主动隐藏（不占任务栏），但仍然是合法的、可以再次找回来嵌入的候选窗口——
            # 只要求它现在没有父窗口（不是正嵌在别处）即可
            if ([Win32Term.NativeMethods]::GetParent($hWnd) -eq [IntPtr]::Zero) {
                $len = [Win32Term.NativeMethods]::GetWindowTextLength($hWnd)
                if ($len -gt 0) {
                    $sb = New-Object System.Text.StringBuilder ($len + 1)
                    [void][Win32Term.NativeMethods]::GetWindowText($hWnd, $sb, $sb.Capacity)
                    $title = $sb.ToString()
                    if ($title -like "*ComfyUI*" -and $title -like "*$port*") {
                        [void]$script:__ComfyWndCandidates.Add($hWnd)
                    }
                }
            }
        } catch { }
        return $true
    }
    try { [void][Win32Term.NativeMethods]::EnumWindows($callback, [IntPtr]::Zero) } catch { }

    if ($script:__ComfyWndCandidates.Count -eq 0) { return [IntPtr]::Zero }
    if ($script:__ComfyWndCandidates.Count -eq 1) { return $script:__ComfyWndCandidates[0] }

    $listeningPid = $null
    try {
        $conn = Get-NetTCPConnection -LocalPort ([int]$port) -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($conn) { $listeningPid = $conn.OwningProcess }
    } catch { }
    if (-not $listeningPid) { return $script:__ComfyWndCandidates[0] }

    foreach ($hWnd in $script:__ComfyWndCandidates) {
        try {
            [uint32]$ownerPid = 0
            [void][Win32Term.NativeMethods]::GetWindowThreadProcessId($hWnd, [ref]$ownerPid)
            if ($ownerPid -eq $listeningPid) { return $hWnd }
            $descendants = Get-CimInstance Win32_Process -Filter "ParentProcessId=$ownerPid" -ErrorAction SilentlyContinue
            foreach ($d in $descendants) {
                if ($d.ProcessId -eq $listeningPid) { return $hWnd }
            }
        } catch { }
    }
    # 没能确认哪个候选真的在监听（比如实例已经停了、端口没人占用），
    # 退回第一个匹配的，至少不比原来的行为差
    return $script:__ComfyWndCandidates[0]
}

# 当前 "创作平台" 子标签页对应的端口号（从端口->子标签页的现有映射反查）
function Get-CurrentBrowserPort {
    $tp = $browserSubTabs.SelectedTab
    if (-not $tp) { return $null }
    foreach ($k in $script:BrowserTabsByPort.Keys) {
        if ($script:BrowserTabsByPort[$k] -eq $tp) { return $k }
    }
    return $null
}

# 找到真正监听这个端口的进程，顺着父进程往上追到它的 cmd.exe 外壳一起杀掉——
# 只杀 python 会留下一个空壳 cmd 窗口，只关窗口又杀不掉后台的 python，
# 都会导致端口没有真正释放，下次启动继续报"端口已被占用"
function Stop-ComfyUIOnPort([string]$port) {
    if (-not $port) { return $false }
    try {
        $conn = Get-NetTCPConnection -LocalPort ([int]$port) -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $conn) { return $false }
        $targetPid = $conn.OwningProcess
        if (-not (Get-Process -Id $targetPid -ErrorAction SilentlyContinue)) { return $false }

        $toKill = New-Object System.Collections.ArrayList
        [void]$toKill.Add($targetPid)
        try {
            $cur = Get-CimInstance Win32_Process -Filter "ProcessId=$targetPid" -ErrorAction SilentlyContinue
            $depth = 0
            while ($cur -and $cur.ParentProcessId -and $depth -lt 5) {
                $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$($cur.ParentProcessId)" -ErrorAction SilentlyContinue
                if (-not $parent) { break }
                [void]$toKill.Add($parent.ProcessId)
                if ($parent.Name -eq "cmd.exe") { break }
                $cur = $parent
                $depth++
            }
        } catch { }

        foreach ($p in $toKill) {
            try { Stop-Process -Id $p -Force -ErrorAction SilentlyContinue } catch { }
        }
        return $true
    } catch { return $false }
}

function Resize-EmbeddedCmdWindow {
    try {
        if ($script:TermHwnd -eq [IntPtr]::Zero) { return }
        $w = $panelTermHost.ClientSize.Width
        $h = $panelTermHost.ClientSize.Height
        if ($w -gt 0 -and $h -gt 0) {
            [void][Win32Term.NativeMethods]::MoveWindow($script:TermHwnd, 0, 0, $w, $h, $true)
        }
    } catch { }
}
$panelTermHost.Add_Resize({ Resize-EmbeddedCmdWindow })
$splitBrowserCmd.Add_SplitterMoved({ Resize-EmbeddedCmdWindow })

# 优先把当前端口对应的、已经在跑的真实 ComfyUI 控制台窗口找到并嵌进来；
# 找不到才降级为自己另开一个空白 cmd 会话。去掉标题栏和边框后，
# 通过 SetParent 原生嵌入到右侧面板里——不是重定向输入输出的伪终端，
# 而是完整、真实的控制台窗口
#
# -ForceBlank：跳过"找真实窗口"这一步，直接开空白会话。用在"我们刚主动把这个端口的
# 服务停掉了"这种场景——这时候即使还能匹配到标题，那也一定是别的死窗口（比如更早测试
# 时端口冲突失败留下的），Find-ComfyUIConsoleWindow 在找不到真正监听进程时会退回第一个
# 候选，明知故犯地把死窗口当活的用了；显式跳过就不会再把这种残留死窗口捡回来
function Start-EmbeddedCmd {
    param([switch]$ForceBlank)
    try {
        # 如果之前嵌入的是外部真实存在的 ComfyUI 控制台（不是我们自己起的空白会话），
        # 切换/重启前先把它体面地放回桌面顶层窗口，恢复原来的边框样式，然后直接隐藏
        # （不是最小化）——最小化还会占任务栏一个图标，隐藏才是真正"没被选中就不露面"，
        # 进程本身完全不受影响，还在正常跑，只是窗口不显示
        if ($script:TermHwnd -ne [IntPtr]::Zero -and $script:TermIsExternal) {
            try {
                if ($null -ne $script:TermPrevStyle) {
                    [void][Win32Term.NativeMethods]::SetWindowLong($script:TermHwnd, -16, $script:TermPrevStyle)
                }
                [void][Win32Term.NativeMethods]::SetParent($script:TermHwnd, [IntPtr]::Zero)
                [void][Win32Term.NativeMethods]::ShowWindow($script:TermHwnd, 0)
            } catch { }
        }
        if ($script:TermProcess -and -not $script:TermProcess.HasExited) {
            try { $script:TermProcess.Kill() } catch {}
        }
        $script:TermHwnd = [IntPtr]::Zero
        $script:TermIsExternal = $false
        $script:TermPrevStyle = $null
        $script:TermProcess = $null

        $port = Get-CurrentBrowserPort
        $foundHwnd = [IntPtr]::Zero
        if ($port -and -not $ForceBlank) {
            # 实例刚启动的那一瞬间，ComfyUI 自己的控制台窗口可能还没来得及被启动脚本
            # 设置好标题（甚至窗口本身还没创建完），这里短暂重试几次再放弃，
            # 而不是只试一次就直接退回到空白 cmd——这样"一启动就自动嵌入"的成功率会高很多
            $retry = 0
            while ($foundHwnd -eq [IntPtr]::Zero -and $retry -lt 15) {
                $foundHwnd = Find-ComfyUIConsoleWindow $port
                if ($foundHwnd -eq [IntPtr]::Zero) {
                    Start-Sleep -Milliseconds 100
                    [System.Windows.Forms.Application]::DoEvents()
                    $retry++
                }
            }
        }

        if ($foundHwnd -ne [IntPtr]::Zero) {
            $hwnd = $foundHwnd
            $script:TermIsExternal = $true
            try { $script:TermFindTimer.Stop() } catch { }
        } else {
            # 先用空白 cmd 顶上，同时在后台定时器里持续（非阻塞）尝试找真实的 ComfyUI
            # 控制台窗口，找到就自动替换——不用等用户手动切标签页或等到实例完全就绪
            if ($port) {
                $script:TermFindTimerPort = $port
                $script:TermFindTimerTries = 0
                try { $script:TermFindTimer.Stop() } catch { }
                $script:TermFindTimer.Start()
            }

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = "cmd.exe"
            $psi.Arguments = "/K chcp 936>nul"
            $psi.UseShellExecute = $true
            $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Minimized
            $proc = [System.Diagnostics.Process]::Start($psi)
            $script:TermProcess = $proc

            # 新进程创建窗口是异步的，轮询等它的主窗口句柄出现；
            # 这里用 DoEvents 让界面消息泵继续跑，避免等待期间整个管理器卡住无响应
            $tries = 0
            while ($proc.MainWindowHandle -eq [IntPtr]::Zero -and $tries -lt 100 -and -not $proc.HasExited) {
                Start-Sleep -Milliseconds 20
                [System.Windows.Forms.Application]::DoEvents()
                $proc.Refresh()
                $tries++
            }
            if ($proc.HasExited -or $proc.MainWindowHandle -eq [IntPtr]::Zero) {
                return
            }
            $hwnd = $proc.MainWindowHandle
        }

        $GWL_STYLE = -16
        $WS_CAPTION = 0x00C00000
        $WS_THICKFRAME = 0x00040000
        $WS_POPUP = -2147483648
        $WS_CHILD = 0x40000000
        $WS_VISIBLE = 0x10000000
        $style = [Win32Term.NativeMethods]::GetWindowLong($hwnd, $GWL_STYLE)
        if ($script:TermIsExternal) { $script:TermPrevStyle = $style }
        $newStyle = ($style -band (-bnot $WS_CAPTION) -band (-bnot $WS_THICKFRAME) -band (-bnot $WS_POPUP)) -bor $WS_CHILD -bor $WS_VISIBLE
        [void][Win32Term.NativeMethods]::SetWindowLong($hwnd, $GWL_STYLE, $newStyle)
        [void][Win32Term.NativeMethods]::SetParent($hwnd, $panelTermHost.Handle)
        [void][Win32Term.NativeMethods]::ShowWindow($hwnd, 5)
        $script:TermHwnd = $hwnd
        Resize-EmbeddedCmdWindow

        # 顺手把其它端口标签页对应的、还没被访问过所以从没被我们隐藏过的 ComfyUI
        # 控制台也一并隐藏掉——不然新开的实例第一次切过去之前，它的窗口会一直
        # 明晃晃地飘在外面、占着任务栏，跟"只有选中的才露面"这个目标不一致
        try {
            foreach ($k in $script:BrowserTabsByPort.Keys) {
                if ($k -eq $port) { continue }
                $otherHwnd = Find-ComfyUIConsoleWindow $k
                if ($otherHwnd -ne [IntPtr]::Zero -and $otherHwnd -ne $hwnd -and [Win32Term.NativeMethods]::IsWindowVisible($otherHwnd)) {
                    [void][Win32Term.NativeMethods]::ShowWindow($otherHwnd, 0)
                }
            }
        } catch { }
    } catch { }
}

# 只允许访问本机地址（127.0.0.1 / localhost），不作为通用浏览器/搜索使用
function Test-LocalComfyUrl($urlText) {
    try {
        $uri = [Uri]$urlText
        if ($uri.Scheme -ne "http" -and $uri.Scheme -ne "https") { return $false }
        if ($uri.Host -eq "127.0.0.1" -or $uri.Host -eq "localhost" -or $uri.Host -eq "::1") { return $true }
        return $false
    } catch { return $false }
}

# 跟 Test-LocalComfyUrl 类似，但额外放行 file:// （用于显示我们自己生成的本地加载页）
# 和 ws:// / wss:// （ComfyUI 用 WebSocket 推送实时状态），用于导航/子资源级别的白名单判断
function Test-LocalOrFileUri($urlText) {
    try {
        $uri = [Uri]$urlText
        if ($uri.Scheme -eq "file") { return $true }
        if ($uri.Scheme -eq "about") { return $true }
        if ($uri.Scheme -ne "http" -and $uri.Scheme -ne "https" -and $uri.Scheme -ne "ws" -and $uri.Scheme -ne "wss") { return $false }
        if ($uri.Host -eq "127.0.0.1" -or $uri.Host -eq "localhost" -or $uri.Host -eq "::1") { return $true }
        return $false
    } catch { return $false }
}

# 把外部链接交给系统默认浏览器打开（不指定任何具体浏览器，走 Windows 的默认 http/https 关联）。
# 只放行 http/https，且排除本机地址；1 秒内相同链接不重复打开，避免同一次点击触发两个事件时开两个标签。
# 注意：内置浏览器本身仍然不会去访问外网（导航、子资源、下载全部照旧被拦截），
# 这里只是把"用户亲手点的链接"转交给系统浏览器，由系统浏览器去访问。
$script:LastExternalOpen = @{ Url = ""; Time = [DateTime]::MinValue }
function Open-ExternalUrl($urlText) {
    try {
        $uri = [Uri]$urlText
        if ($uri.Scheme -ne "http" -and $uri.Scheme -ne "https") { return }
        if (Test-LocalOrFileUri $urlText) { return }
        $now = [DateTime]::Now
        if ($script:LastExternalOpen.Url -eq $uri.AbsoluteUri -and ($now - $script:LastExternalOpen.Time).TotalMilliseconds -lt 1000) { return }
        $script:LastExternalOpen.Url = $uri.AbsoluteUri
        $script:LastExternalOpen.Time = $now
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $uri.AbsoluteUri
        $psi.UseShellExecute = $true
        [void][System.Diagnostics.Process]::Start($psi)
    } catch { Write-CrashLog "打开外部链接失败" $_ }
}

if ($script:WebView2Available) {
    $script:BrowserTabsByPort = @{}   # port(string) -> TabPage
    $script:BrowserWebViewsByPort = @{}   # port(string) -> WebView2

    function Get-OrCreate-BrowserPortTab($port) {
        $portKey = [string]$port
        if ($script:BrowserTabsByPort.ContainsKey($portKey)) {
            return $script:BrowserTabsByPort[$portKey]
        }
        $tp = New-Object Windows.Forms.TabPage
        $tp.Text = "端口 $portKey"

        $wv = New-Object Microsoft.Web.WebView2.WinForms.WebView2
        $creationProps = New-Object Microsoft.Web.WebView2.WinForms.CoreWebView2CreationProperties
        $creationProps.UserDataFolder = Join-Path $env:TEMP "ComfyUI_Manager_WebView2Data"

        # ---- 网络层加固（在浏览器内核发出任何请求之前就掐断外网）----
        # 把所有非白名单流量硬塞给一个本机不存在的代理端口（127.0.0.1:1），直接连接失败；
        # 只有 127.0.0.1 / localhost 走直连，不经过这个代理。这一层是操作系统 socket 级别的拦截，
        # 补上 WebResourceRequested 事件覆盖不到的浏览器后台流量（组件更新、遥测、同步等）。
        # 注意：这只影响这个内置浏览器控件自己的进程，不涉及 ComfyUI 本体（Python 进程）的网络访问，
        # 不会影响 ComfyUI 及插件通过 git/pip 联网升级。
        try {
            $creationProps.AdditionalBrowserArguments = '--proxy-server="127.0.0.1:1" --proxy-bypass-list="127.0.0.1;localhost;<local>" --disable-background-networking --disable-component-update --disable-domain-reliability --disable-sync --disable-default-apps --disable-features=OptimizationHints,InterestFeedContentSuggestions --no-pings'
        } catch { }
        try { $creationProps.EnableTrackingPrevention = $true } catch { }

        $wv.CreationProperties = $creationProps
        $wv.Dock = "Fill"

        # 地址栏与实际地址保持同步：只在这个 WebView2 所在的子标签是当前选中标签时，
        # 才把地址栏文字更新为它真实加载到的地址；跳过本地加载页的 file:// 地址，
        # 那种情况下地址栏应该继续显示对应端口的 http 地址（在 Show-LoadingPageForPort 里已直接设置）
        $wv.Add_SourceChanged({
            param($s2, $e2)
            try {
                if ($browserSubTabs.SelectedTab -eq $tp -and $s2.Source -and $s2.Source.Scheme -ne "file") {
                    $txtBrowserUrl.Text = $s2.Source.ToString()
                }
            } catch { }
        })

        $wv.Add_CoreWebView2InitializationCompleted({
            param($sender, $e)
            if (!$e.IsSuccess) {
                [System.Windows.Forms.MessageBox]::Show("WebView2 内核初始化失败：`n$($e.InitializationException.Message)`n`n可能是原生 WebView2Loader.dll 缺失，或系统未安装 WebView2 运行时。", "浏览器初始化失败")
                return
            }
            $core = $sender.CoreWebView2

            # ---- 安全加固：内置浏览器只许访问本机、不许联网；用户点击的外部链接转交系统默认浏览器 ----
            try { $core.Settings.AreDefaultContextMenusEnabled = $false } catch { }
            try { $core.Settings.AreDevToolsEnabled = $false } catch { }

            # 第1层：拦截页面跳转（点链接、地址栏输入、meta刷新等一切导航行为）。
            # 内置浏览器里一律不跳到外网；但如果是用户亲手点击的链接，会转交给系统默认浏览器打开，
            # 页面脚本自己触发的跳转（非用户点击）不会被转交，防止被利用来自动弹出浏览器页面
            $core.Add_NavigationStarting({
                param($s2, $e2)
                if (!(Test-LocalOrFileUri $e2.Uri)) {
                    $e2.Cancel = $true
                    $userInit = $false
                    try { $userInit = [bool]$e2.IsUserInitiated } catch { }
                    if ($userInit) { Open-ExternalUrl $e2.Uri }
                }
            })

            # 第2层：拦截新窗口/弹窗请求（target=_blank、window.open等）
            # 目标是本机地址就在当前窗口内直接跳过去；不是本机地址就不在内置浏览器里打开
            # （不会弹出额外的内置窗口），其中用户亲手点击的链接交给系统默认浏览器打开
            # （例如 ComfyUI-Manager 里点插件名称跳转到它的 GitHub 页面），脚本自动触发的弹窗直接拦掉
            $core.Add_NewWindowRequested({
                param($s2, $e2)
                $e2.Handled = $true
                if (Test-LocalOrFileUri $e2.Uri) {
                    $s2.Navigate($e2.Uri)
                } else {
                    $userInit = $false
                    try { $userInit = [bool]$e2.IsUserInitiated } catch { }
                    if ($userInit) { Open-ExternalUrl $e2.Uri }
                }
            })

            # 第3层：拦截所有底层网络请求（图片/脚本/接口/字体等子资源），
            # 不止管点击跳转，是给这个浏览器上白名单防火墙——
            # 目标主机不是 127.0.0.1 / localhost 一律返回 403，直接拒绝
            try {
                $core.AddWebResourceRequestedFilter("*", [Microsoft.Web.WebView2.Core.CoreWebView2WebResourceContext]::All)
                $core.Add_WebResourceRequested({
                    param($s2, $e2)
                    if (!(Test-LocalOrFileUri $e2.Request.Uri)) {
                        try {
                            $e2.Response = $s2.Environment.CreateWebResourceResponse($null, 403, "Blocked by ComfyUI Manager", "")
                        } catch { }
                    }
                })
            } catch { }

            # 第4层：禁止一切下载（避免通过下载通道联网取文件，或把本机文件带出去）
            try {
                $core.Add_DownloadStarting({
                    param($s2, $e2)
                    try { $e2.Cancel = $true } catch { }
                })
            } catch { }

            # 第5层：拒绝一切权限请求（摄像头/麦克风/定位/剪贴板/通知等），
            # 这个浏览器只用来看本机 ComfyUI 界面，不需要这些权限
            try {
                $core.Add_PermissionRequested({
                    param($s2, $e2)
                    try { $e2.State = [Microsoft.Web.WebView2.Core.CoreWebView2PermissionState]::Deny } catch { }
                })
            } catch { }
        })
        $tp.Controls.Add($wv)

        $browserSubTabs.TabPages.Add($tp)
        $script:BrowserTabsByPort[$portKey] = $tp
        $script:BrowserWebViewsByPort[$portKey] = $wv
        return $tp
    }

    # 切换子标签时，把地址栏同步为该标签当前真实加载的地址（而不是停留在上一个标签的地址）；
    # 如果当前显示的是本地加载页（file://），改成显示该标签对应端口的 http 地址，而不是文件路径
    $browserSubTabs.Add_SelectedIndexChanged({
        try {
            $tpSel = $browserSubTabs.SelectedTab
            if ($tpSel -and $tpSel.Controls.Count -gt 0) {
                $wvSel = $tpSel.Controls[0]
                $portFromTab = $null
                if ($tpSel.Text -match '(\d+)$') { $portFromTab = $Matches[1] }
                if ($wvSel.Source -and $wvSel.Source.Scheme -ne "file") {
                    $txtBrowserUrl.Text = $wvSel.Source.ToString()
                } elseif ($portFromTab) {
                    $txtBrowserUrl.Text = "http://127.0.0.1:$portFromTab"
                }
            }
        } catch { }
    })

    function Get-PortFromUrl($urlText) {
        try {
            $uri = [Uri]$urlText
            if ($uri.IsDefaultPort) {
                if ($uri.Scheme -eq "https") { return "443" } else { return "80" }
            }
            return [string]$uri.Port
        } catch { return $null }
    }

    function Go-BrowserUrl($urlText) {
        $urlText = $urlText.Trim()
        if ($urlText -eq "") { return }
        if (!(Test-LocalComfyUrl $urlText)) {
            [System.Windows.Forms.MessageBox]::Show("此浏览器仅用于查看本机 ComfyUI 界面（127.0.0.1 / localhost），不能访问其他网址。")
            return
        }
        $port = Get-PortFromUrl $urlText
        if (!$port) { return }
        $tp = Get-OrCreate-BrowserPortTab $port
        $wv = $script:BrowserWebViewsByPort[$port]
        $wv.Source = [Uri]$urlText
        $browserSubTabs.SelectedTab = $tp
        # 直接同步地址栏为本次真正要打开的地址，不依赖 SourceChanged 事件触发时机
        $txtBrowserUrl.Text = $urlText
    }

    function Show-LoadingPageForPort($port, $htmlPath) {
        $tp = Get-OrCreate-BrowserPortTab $port
        $wv = $script:BrowserWebViewsByPort[$port]
        $fileUri = "file:///" + ($htmlPath -replace '\\', '/')
        $wv.Source = [Uri]$fileUri
        $browserSubTabs.SelectedTab = $tp
        # 加载页展示期间，地址栏直接显示这个端口实际对应的 ComfyUI 地址，而不是本地文件路径，
        # 避免用户看到 file:/// 或者残留的上一个端口号
        $txtBrowserUrl.Text = "http://127.0.0.1:$port"
        # 显式调用一次嵌入——不能只靠 SelectedTab 触发的 SelectedIndexChanged 事件：
        # 给一个空的 TabControl 添加第一个标签页时，WinForms 不一定会把"从没有标签到
        # 选中第0个"算作一次真正的选中变化，导致事件压根不触发。这就是为什么第一个
        # 启动的实例一直等到完全就绪（靠 Ready 信号那道后备）才会被嵌进来，而不是像
        # 后面几个实例那样一开始就自动嵌入——这里直接补一次调用，不依赖事件是否触发
        try { Start-EmbeddedCmd } catch { }
    }

    $txtBrowserUrl.Add_KeyDown({
        if ($_.KeyCode -eq "Enter") {
            $tabMain.SelectedTab = $tabPageBrowser
            Go-BrowserUrl $txtBrowserUrl.Text
            $_.SuppressKeyPress = $true
        }
    })
    $btnBrowserRefresh.Add_Click({
        $tp = $browserSubTabs.SelectedTab
        if ($tp) {
            $wv = $tp.Controls[0]
            if ($wv.CoreWebView2) { $wv.Reload() }
        }
    })
    $btnBrowserClose.Add_Click({
        $tp = $browserSubTabs.SelectedTab
        if ($tp) {
            $portToRemove = $null
            foreach ($k in $script:BrowserTabsByPort.Keys) {
                if ($script:BrowserTabsByPort[$k] -eq $tp) { $portToRemove = $k; break }
            }
            if ($portToRemove) {
                $script:BrowserTabsByPort.Remove($portToRemove) | Out-Null
                $wvToRemove = $script:BrowserWebViewsByPort[$portToRemove]
                $script:BrowserWebViewsByPort.Remove($portToRemove) | Out-Null
                $browserSubTabs.TabPages.Remove($tp)
                if ($wvToRemove) { $wvToRemove.Dispose() }
            }
        }
    })

    $btnBrowserStop.Add_Click({
        $port = Get-CurrentBrowserPort
        if (-not $port) {
            [System.Windows.Forms.MessageBox]::Show("当前标签页没有对应的端口，无法定位要停止的服务", "停止服务") | Out-Null
            return
        }
        $confirm = [System.Windows.Forms.MessageBox]::Show(
            "确定要停止端口 $port 上正在运行的 ComfyUI 吗？`n这会直接结束对应的进程和命令行窗口，未保存的操作会丢失。",
            "停止服务", "YesNo", "Warning")
        if ($confirm -ne "Yes") { return }
        $ok = Stop-ComfyUIOnPort $port
        # 不管有没有找到真正在监听的进程都要刷新面板：如果当前嵌入的这个窗口本身就是
        # 个已经跑完/失败了的死窗口（比如端口冲突留下的那种），Stop-ComfyUIOnPort 根本
        # 无从下手（Get-NetTCPConnection 上压根查不到它，因为它早就不在监听了），但用户
        # 点"停止服务"的意图很明确——把眼前这个清掉——所以不管 $ok 是不是 true 都要处理
        if (-not $ok -and $port -eq (Get-CurrentBrowserPort) -and $script:TermHwnd -ne [IntPtr]::Zero -and $script:TermIsExternal) {
            # 当前嵌入的很可能就是那个死窗口本身，顺手把它自己的进程也结束掉，
            # 不然它会一直杵在这里，光刷新面板只是把它藏起来，不会真正消失
            try {
                [uint32]$deadPid = 0
                [void][Win32Term.NativeMethods]::GetWindowThreadProcessId($script:TermHwnd, [ref]$deadPid)
                if ($deadPid -ne 0) { Stop-Process -Id $deadPid -Force -ErrorAction SilentlyContinue }
            } catch { }
        }
        if ($port -eq (Get-CurrentBrowserPort)) {
            # -ForceBlank 跳过按标题找窗口这一步，直接开一个新的空白会话——
            # 既然不搜索了，也就没必要像以前那样先等端口彻底释放再刷新，等待纯属多余的
            # 开销。上一版这里有个轮询等待，关闭多个实例时那个轮询会连续卡好几次，
            # 是"关闭多个实例卡顿"最主要的原因，直接去掉
            $script:TermHwnd = [IntPtr]::Zero
            $script:TermIsExternal = $false
            try { Start-EmbeddedCmd -ForceBlank } catch { }
        }
        if ($ok) {
            [System.Windows.Forms.MessageBox]::Show("已停止端口 $port 上的服务，端口应该已经释放，可以重新启动了。", "停止服务") | Out-Null
        } else {
            [System.Windows.Forms.MessageBox]::Show("没有在端口 $port 上找到正在监听的进程（可能已经停止了），已清理当前显示的窗口。", "停止服务") | Out-Null
        }
    })

    # ---- 自动检测：启动脚本(wait_and_open.ps1 / generate_loading_page.ps1)
    #      通过 %TEMP% 下按端口命名的信号文件通知“加载页已生成”“服务已就绪”，
    #      这里轮询这些信号文件，每个端口自动开/切到对应子标签并在 WebView2 内加载，
    #      多个实例互不覆盖。全程不会触发系统默认浏览器。信号文件用完即删。
    # 本次进程刚启动时，先清掉 %TEMP% 下所有遗留的信号文件——这些文件由“加载页/就绪”
    # 通知机制生成，如果上一次管理器是被强制关闭/崩溃的，可能会有没删干净的旧文件残留，
    # 导致这次一启动就被旧信号“骗”着自动跳到创作平台标签、加载早已失效的加载页或地址。
    # 本次会话中真正用到的信号文件，会在实例真正启动时由启动脚本重新生成，不受影响。
    try {
        Get-ChildItem -Path $env:TEMP -Filter "ComfyUI_Manager_LoadingPage_*.flag" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
        Get-ChildItem -Path $env:TEMP -Filter "ComfyUI_Manager_Ready_*.flag" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    } catch { }

    $script:BrowserPollTimer = New-Object Windows.Forms.Timer
    $script:BrowserPollTimer.Interval = 1000
    $script:BrowserPollTimer.Add_Tick({
        try {
            $loadingFlags = Get-ChildItem -Path $env:TEMP -Filter "ComfyUI_Manager_LoadingPage_*.flag" -ErrorAction SilentlyContinue
            foreach ($f in $loadingFlags) {
                try {
                    $port = $null
                    if ($f.BaseName -match '_(\d+)$') { $port = $Matches[1] }
                    $htmlPath = (Get-Content -Path $f.FullName -Raw -ErrorAction Stop).Trim()
                    Remove-Item -Path $f.FullName -Force -ErrorAction SilentlyContinue
                    if ($port -and $htmlPath -and (Test-Path $htmlPath)) {
                        $tabMain.SelectedTab = $tabPageBrowser
                        Show-LoadingPageForPort $port $htmlPath
                    }
                } catch { }
            }
            $readyFlags = Get-ChildItem -Path $env:TEMP -Filter "ComfyUI_Manager_Ready_*.flag" -ErrorAction SilentlyContinue
            foreach ($f in $readyFlags) {
                try {
                    $readyUrl = (Get-Content -Path $f.FullName -Raw -ErrorAction Stop).Trim()
                    Remove-Item -Path $f.FullName -Force -ErrorAction SilentlyContinue
                    if ($readyUrl -and (Test-LocalComfyUrl $readyUrl)) {
                        # 二次校验：真的发一次请求确认该地址有服务响应 200，
                        # 防止有其他本机程序伪造信号文件把浏览器带去别的本机端口
                        $verified = $false
                        try {
                            $req = [System.Net.WebRequest]::Create($readyUrl)
                            $req.Method = "GET"
                            $req.Timeout = 2000
                            $resp = $req.GetResponse()
                            if ([int]$resp.StatusCode -eq 200) { $verified = $true }
                            $resp.Close(); $resp.Dispose()
                        } catch { $verified = $false }
                        if ($verified) {
                            $tabMain.SelectedTab = $tabPageBrowser
                            Go-BrowserUrl $readyUrl
                            # 实例真正就绪的这一刻，它自己的控制台窗口标题基本上已经稳定设置好了，
                            # 如果当前嵌入的还是加载阶段没找到时退回的空白 cmd，这里再补一次尝试，
                            # 争取把它换成真正的 ComfyUI 控制台
                            try {
                                $readyPort = Get-PortFromUrl $readyUrl
                                if ($readyPort -and $readyPort -eq (Get-CurrentBrowserPort) -and -not $script:TermIsExternal) {
                                    Start-EmbeddedCmd
                                }
                            } catch { }
                        }
                    }
                } catch { }
            }
        } catch { }
    })
    $script:BrowserPollTimer.Start()
} else {
    $lblNoWebView2 = New-Object Windows.Forms.Label
    $errDetail = if ($script:WebView2Error) { "`n`n具体报错：`n$($script:WebView2Error)" } else { "" }
    $lblNoWebView2.Text = "未检测到 WebView2 组件。`n请下载 Microsoft.Web.WebView2 NuGet 包，`n把 Microsoft.Web.WebView2.Core.dll 和`nMicrosoft.Web.WebView2.WinForms.dll`n放到 manager.ps1 同目录的 webview2 文件夹下，`n然后重新打开本工具。`n`n下载地址：`nhttps://www.nuget.org/packages/Microsoft.Web.WebView2$errDetail"
    $lblNoWebView2.Location = New-Object Drawing.Point(20, 60)
    $lblNoWebView2.Size = New-Object Drawing.Size(650, 420)
    $lblNoWebView2.AutoSize = $false
    $lblNoWebView2.Font = New-Object Drawing.Font("Microsoft YaHei UI", 10)
    $lblNoWebView2.ForeColor = [System.Drawing.Color]::FromArgb(180, 60, 40)
    $tabPageBrowser.Controls.Add($lblNoWebView2)
    $lblNoWebView2.BringToFront()
    foreach ($b in @($btnBrowserRefresh,$btnBrowserClose,$btnBrowserStop)) { $b.Enabled = $false }
}

# ---- 定义所有按钮（先创建，后分组） ----
$bw = 320
$bh = 34
$g = 8

$btnColors = @(
    [System.Drawing.Color]::FromArgb(74, 144, 226),
    [System.Drawing.Color]::FromArgb(62, 126, 204),
    [System.Drawing.Color]::FromArgb(48, 108, 184),
    [System.Drawing.Color]::FromArgb(37, 88, 158),
    [System.Drawing.Color]::FromArgb(25, 68, 132)
)

# 第一组按钮
$btnCreateEnv = New-Object Windows.Forms.Button
$btnCreateEnv.Text = "建立虚拟环境"
$btnCreateEnv.BackColor = $btnColors[0]
$btnCreateEnv.ForeColor = [System.Drawing.Color]::White
$btnCreateEnv.Add_Click({ Do-CreateEnv })

$btnActivate = New-Object Windows.Forms.Button
$btnActivate.Text = "激活虚拟环境"
$btnActivate.BackColor = $btnColors[0]
$btnActivate.ForeColor = [System.Drawing.Color]::White
$btnActivate.Add_Click({ Do-ActivateEnv })

$btnDeleteEnv = New-Object Windows.Forms.Button
$btnDeleteEnv.Text = "删除虚拟环境"
$btnDeleteEnv.BackColor = $btnColors[0]
$btnDeleteEnv.ForeColor = [System.Drawing.Color]::White
$btnDeleteEnv.Add_Click({ Do-DeleteEnv })

$btnInstallWheel = New-Object Windows.Forms.Button
$btnInstallWheel.Text = "安装轮子文件 (.whl)"
$btnInstallWheel.BackColor = $btnColors[0]
$btnInstallWheel.ForeColor = [System.Drawing.Color]::White
$btnInstallWheel.Add_Click({ Do-InstallWheel })

# 第二组按钮（CUDA组）
$btnCUDA = New-Object Windows.Forms.Button
$btnCUDA.Text = "CUDA 13.0 完整安装（最新）"
$btnCUDA.BackColor = $btnColors[1]
$btnCUDA.ForeColor = [System.Drawing.Color]::White
$btnCUDA.Add_Click({ Do-CUDA13Install })

$btnCUDA128 = New-Object Windows.Forms.Button
$btnCUDA128.Text = "CUDA 12.8 完整安装（驱动兼容性更好）"
$btnCUDA128.BackColor = $btnColors[1]
$btnCUDA128.ForeColor = [System.Drawing.Color]::White
$btnCUDA128.Add_Click({ Do-CUDA128Install })

$btnUninstall = New-Object Windows.Forms.Button
$btnUninstall.Text = "卸载依赖包"
$btnUninstall.BackColor = $btnColors[1]
$btnUninstall.ForeColor = [System.Drawing.Color]::White
$btnUninstall.Add_Click({ Do-UninstallPackage })

$btnFixShadow = New-Object Windows.Forms.Button
$btnFixShadow.Text = "依赖冲突检测"
$btnFixShadow.BackColor = $btnColors[1]
$btnFixShadow.ForeColor = [System.Drawing.Color]::White
$btnFixShadow.Add_Click({ Do-CheckPackageConflicts })

# 第三组按钮
$btnPull = New-Object Windows.Forms.Button
$btnPull.Text = "拉取 ComfyUI"
$btnPull.BackColor = $btnColors[2]
$btnPull.ForeColor = [System.Drawing.Color]::White
$btnPull.Add_Click({ Do-PullComfyUI })

$btnReq = New-Object Windows.Forms.Button
$btnReq.Text = "安装 ComfyUI 核心依赖"
$btnReq.BackColor = $btnColors[2]
$btnReq.ForeColor = [System.Drawing.Color]::White
$btnReq.Add_Click({
    $cn = $comboConfig.Text
    if ($cn) { Run-Python $cn "-m pip install -r requirements.txt -i https://mirrors.aliyun.com/pypi/simple/" }
})

$btnUpdate = New-Object Windows.Forms.Button
$btnUpdate.Text = "更新 ComfyUI"
$btnUpdate.BackColor = $btnColors[2]
$btnUpdate.ForeColor = [System.Drawing.Color]::White
$btnUpdate.Add_Click({ $n = $comboConfig.Text; if ($n) { Run-Git $n "git pull" } })

$btnFixDetached = New-Object Windows.Forms.Button
$btnFixDetached.Text = "修复 Git 游离状态"
$btnFixDetached.BackColor = $btnColors[2]
$btnFixDetached.ForeColor = [System.Drawing.Color]::White
$btnFixDetached.Add_Click({ Do-FixDetachedHead })

# 第四组按钮
$btnStart = New-Object Windows.Forms.Button
$btnStart.Text = "启动 ComfyUI"
$btnStart.BackColor = $btnColors[3]
$btnStart.ForeColor = [System.Drawing.Color]::White
$btnStart.Add_Click({ $n = $comboConfig.Text; if ($n) { Start-ComfyUI $n } })

$btnInfo = New-Object Windows.Forms.Button
$btnInfo.Text = "查看 Python / Torch / CUDA"
$btnInfo.BackColor = $btnColors[3]
$btnInfo.ForeColor = [System.Drawing.Color]::White
$btnInfo.Add_Click({
    $cn = $comboConfig.Text
    if ($cn) { Run-Python $cn "-c `"import sys;print(sys.version);import torch;print('Torch:',torch.__version__);print('CUDA可用:',torch.cuda.is_available())`"" }
})

# 第五组按钮
$btnOpenPlugins = New-Object Windows.Forms.Button
$btnOpenPlugins.Text = "打开插件文件夹"
$btnOpenPlugins.BackColor = $btnColors[4]
$btnOpenPlugins.ForeColor = [System.Drawing.Color]::White
$btnOpenPlugins.Add_Click({ Do-OpenPluginsFolder })

$btnClone = New-Object Windows.Forms.Button
$btnClone.Text = "批量克隆插件"
$btnClone.BackColor = $btnColors[4]
$btnClone.ForeColor = [System.Drawing.Color]::White
$btnClone.Add_Click({ Do-ClonePlugins })

$btnCloneSingle = New-Object Windows.Forms.Button
$btnCloneSingle.Text = "拉取单个插件并装依赖"
$btnCloneSingle.BackColor = $btnColors[4]
$btnCloneSingle.ForeColor = [System.Drawing.Color]::White
$btnCloneSingle.Add_Click({ Do-CloneSinglePlugin })

$btnUpPlug = New-Object Windows.Forms.Button
$btnUpPlug.Text = "一键更新所有插件"
$btnUpPlug.BackColor = $btnColors[4]
$btnUpPlug.ForeColor = [System.Drawing.Color]::White
$btnUpPlug.Add_Click({ Do-UpdatePlugins })

# ---- 分组布局 ----
$colors = @(
    [System.Drawing.Color]::FromArgb(74, 144, 226),
    [System.Drawing.Color]::FromArgb(62, 126, 204),
    [System.Drawing.Color]::FromArgb(48, 108, 184),
    [System.Drawing.Color]::FromArgb(37, 88, 158),
    [System.Drawing.Color]::FromArgb(25, 68, 132)
)

function New-ButtonGroup($title, $y, $height, $colorIndex) {
    $gbox = New-Object Windows.Forms.GroupBox
    $gbox.Text = $title
    $gbox.Location = New-Object Drawing.Point(20, $y)
    $gbox.Size = New-Object Drawing.Size(670, $height)
    $gbox.BackColor = [System.Drawing.Color]::FromArgb(250, 252, 255)
    $gbox.Font = New-Object Drawing.Font("Microsoft YaHei UI", 9, [Drawing.FontStyle]::Bold)
    $gbox.ForeColor = $colors[$colorIndex]
    $gbFunc.Controls.Add($gbox)
    return $gbox
}

function Set-GroupButton($btn, $group, $x, $y, $width = 310, $height = 34) {
    if ($btn.Parent -and $btn.Parent -ne $group) {
        $btn.Parent.Controls.Remove($btn)
    }
    $btn.Location = New-Object Drawing.Point($x, $y)
    $btn.Size = New-Object Drawing.Size($width, $height)
    $btn.FlatStyle = "Flat"
    $btn.FlatAppearance.BorderSize = 0
    $btn.Cursor = [System.Windows.Forms.Cursors]::Hand
    if ($btn.Parent -ne $group) { $group.Controls.Add($btn) }
}

# 第一组：虚拟环境与轮子
$g1 = New-ButtonGroup "第一组｜虚拟环境与轮子" 10 108 0
Set-GroupButton $btnCreateEnv   $g1 15 25
Set-GroupButton $btnActivate    $g1 335 25
Set-GroupButton $btnDeleteEnv   $g1 15 65
Set-GroupButton $btnInstallWheel $g1 335 65

# 第二组：CUDA 环境安装 / 依赖修复 / 卸载工具
$g2 = New-ButtonGroup "第二组｜CUDA 环境安装 / 依赖冲突检测 / 卸载工具" 124 130 1
Set-GroupButton $btnCUDA        $g2 15 25  310 34
Set-GroupButton $btnCUDA128     $g2 335 25 320 34
Set-GroupButton $btnUninstall   $g2 15 73  310 34
Set-GroupButton $btnFixShadow   $g2 335 73 320 34

# 第三组：ComfyUI 本体
$g3 = New-ButtonGroup "第三组｜ComfyUI 本体" 260 106 2
Set-GroupButton $btnPull        $g3 15 25
Set-GroupButton $btnReq         $g3 335 25
Set-GroupButton $btnUpdate      $g3 15 65
Set-GroupButton $btnFixDetached $g3 335 65

# 第四组：运行与信息
$g4 = New-ButtonGroup "第四组｜运行与信息" 372 68 3
Set-GroupButton $btnStart       $g4 15 25
Set-GroupButton $btnInfo        $g4 335 25

# 第五组：插件管理
$g5 = New-ButtonGroup "第五组｜插件管理" 446 106 4
Set-GroupButton $btnOpenPlugins $g5 15 25
Set-GroupButton $btnClone       $g5 335 25
Set-GroupButton $btnCloneSingle $g5 15 65
Set-GroupButton $btnUpPlug      $g5 335 65

# ---- 美化顶部按钮 ----
$topButtons = @($btnBgSet, $btnBgClear, $btnNew, $btnDel, $btnBrowse, $btnSave, $btnBrowseBat)
$topButtonBg = [System.Drawing.Color]::FromArgb(191, 224, 247)
$topButtonFg = [System.Drawing.Color]::FromArgb(25, 78, 115)
foreach ($b in $topButtons) {
    $b.BackColor = $topButtonBg
    $b.ForeColor = $topButtonFg
    $b.FlatStyle = "Flat"
    $b.FlatAppearance.BorderSize = 0
    $b.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(170, 211, 240)
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
}
$btnSave.Font = New-Object Drawing.Font("Microsoft YaHei", 9, [Drawing.FontStyle]::Bold)

# ---- 通用按钮样式 ----
function Set-ModernButtonStyle($ctrl) {
    foreach ($c in $ctrl.Controls) {
        if ($c -is [Windows.Forms.Button]) {
            $c.FlatStyle = "Flat"
            $c.FlatAppearance.BorderSize = 0
            $c.Cursor = [System.Windows.Forms.Cursors]::Hand
        } elseif ($c -is [Windows.Forms.GroupBox]) {
            Set-ModernButtonStyle $c
        }
    }
}
Set-ModernButtonStyle $gbFunc
Set-ModernButtonStyle $gbConfig

# ---- 事件绑定 ----
$btnNew.Add_Click({
    $n = Show-InputBox "请输入实例名称（如：my_comfyui）：" "新建实例" ""
    if ($n) {
        if ($script:Configs.ContainsKey($n)) { [System.Windows.Forms.MessageBox]::Show("实例 '$n' 已存在"); return }
        $script:Configs[$n] = @{ Name = $n; Path = ""; Env = ""; PythonExe = ""; StartBat = ""; Connected = $false; CustomNodes = "" }
        [void]$comboConfig.Items.Add($n); $comboConfig.SelectedItem = $n; Load-Config $n; Save-ConfigsToFile
    }
})

$btnDel.Add_Click({
    $n = $comboConfig.Text
    if ($n) {
        $r = [System.Windows.Forms.MessageBox]::Show("确定要删除实例 '$n' 吗？", "确认删除", [System.Windows.Forms.MessageBoxButtons]::YesNo)
        if ($r -eq "Yes") {
            $script:Configs.Remove($n); $comboConfig.Items.Remove($n); $comboConfig.SelectedIndex = -1
            $textPath.Text = ""; $textEnv.Text = ""; $comboStartBat.Items.Clear(); $comboStartBat.Tag = $null; $status.Text = "未连接"; Save-ConfigsToFile
        }
    }
})

$comboConfig.Add_SelectedIndexChanged({
    $n = $comboConfig.Text
    if ($n) { Load-Config $n; Save-ConfigsToFile }
})

function Init {
    $loaded = Load-ConfigsFromFile
    if ($loaded -and $script:Configs.Count -gt 0) {
        $comboConfig.Items.Clear()
        foreach ($n in $script:Configs.Keys) { [void]$comboConfig.Items.Add($n) }
        if ($script:CurrentConfig -and $script:Configs.ContainsKey($script:CurrentConfig)) {
            $comboConfig.SelectedItem = $script:CurrentConfig; Load-Config $script:CurrentConfig
        } elseif ($comboConfig.Items.Count -gt 0) {
            $comboConfig.SelectedIndex = 0; Load-Config $comboConfig.Items[0]
        }
        $status.Text = "已加载 $($script:Configs.Count) 个配置"
        $status.ForeColor = [System.Drawing.Color]::Green
    }
    if ($loaded -and $script:BackgroundImagePath -and (Test-Path $script:BackgroundImagePath)) {
        try {
            $script:BgSourceImage = Load-BackgroundSource $script:BackgroundImagePath
            Update-ManagerBackground
        } catch { $script:BackgroundImagePath = $null; $script:BgSourceImage = $null }
    }
}

$form.Add_FormClosing({
    try { $script:TermFindTimer.Stop() } catch {}
    try {
        if ($script:TermHwnd -ne [IntPtr]::Zero -and $script:TermIsExternal) {
            if ($null -ne $script:TermPrevStyle) {
                [void][Win32Term.NativeMethods]::SetWindowLong($script:TermHwnd, -16, $script:TermPrevStyle)
            }
            [void][Win32Term.NativeMethods]::SetParent($script:TermHwnd, [IntPtr]::Zero)
            [void][Win32Term.NativeMethods]::ShowWindow($script:TermHwnd, 5)
        }
    } catch {}
    # 其它端口的控制台窗口只是被隐藏（没被 SetParent 嵌入过、样式也没改过），
    # 管理器关闭时得把它们都显示回来，不然它们的进程还在跑，窗口却再也看不见了
    try {
        foreach ($k in $script:BrowserTabsByPort.Keys) {
            $otherHwnd = Find-ComfyUIConsoleWindow $k
            if ($otherHwnd -ne [IntPtr]::Zero -and $otherHwnd -ne $script:TermHwnd -and -not [Win32Term.NativeMethods]::IsWindowVisible($otherHwnd)) {
                [void][Win32Term.NativeMethods]::ShowWindow($otherHwnd, 5)
            }
        }
    } catch {}
    try { if ($script:TermProcess -and -not $script:TermProcess.HasExited) { $script:TermProcess.Kill() } } catch {}
})

# ---- Shown 里每一步单独 try/catch + 写日志，出问题也不会整个崩掉 ----
$form.Add_Shown({
    try {
        $form.Activate()
    } catch { Write-CrashLog "Activate异常" $_ }

    try {
        Init
    } catch {
        Write-CrashLog "Init异常" $_
        try { [System.Windows.Forms.MessageBox]::Show("初始化出错，已记录到日志：`n$($script:CrashLogPath)`n`n$($_.Exception.Message)", "Init 出错") } catch { }
    }

    try {
        $splitBrowserCmd.Panel1MinSize = 320
        $splitBrowserCmd.Panel2MinSize = 240
        if ($splitBrowserCmd.Width -gt 700) {
            $splitBrowserCmd.SplitterDistance = $splitBrowserCmd.Width - 380
        }
    } catch { Write-CrashLog "分割条设置异常" $_ }

    # 稳定性已确认，恢复窗体一显示就自动嵌入命令行终端，不用再手动点"重启"
    try { Start-EmbeddedCmd } catch { Write-CrashLog "Start-EmbeddedCmd异常" $_ }
})
[System.Windows.Forms.Application]::Run($form)