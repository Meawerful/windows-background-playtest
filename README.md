# Windows Background Playtest

在使用电脑的同时运行 Windows 图形或命令行测试。启动器先验证测试令牌在测试窗口站和交互窗口站上都无法获得 `WINSTA_WRITEATTRIBUTES`，再把程序启动到非交互桌面。Windows Job Object 管理整棵进程树，主程序退出或超时后会结束仍在运行的子进程。

支持 Windows 10/11、Windows PowerShell 5.1 和 PowerShell 7。通用入口使用系统 .NET 运行时编译随仓库提供的 C# 启动器。Godot 适配器另外需要 Godot 4 的编辑器可执行文件。

已在 Windows 11 上使用 Windows PowerShell 5.1、PowerShell 7.6 和 Godot 4.7.2 验证无头运行和 OpenGL 兼容渲染。

## 运行 Windows 测试程序

克隆仓库后，在仓库根目录执行下面的 PowerShell 示例。

```powershell
$run = & .\Invoke-BackgroundProcess.ps1 -FilePath powershell.exe -ArgumentList @(
    '-NoProfile', '-NonInteractive', '-Command', '[Console]::WriteLine("test passed")'
) -TimeoutSeconds 30 -KeepArtifacts

$run | Select-Object Status, ExitCode, RunDirectory
Get-Content -LiteralPath (Join-Path $run.RunDirectory 'stdout.log')
```

`-FilePath` 接受可执行文件路径或 PATH 中的程序名。`-ArgumentList` 中每个元素是一个原始参数，含空格的路径也作为单个元素传递。运行 Python、Node 或 PowerShell 测试时，将解释器作为可执行文件，脚本路径作为参数。

默认工作目录是本轮的 `work/`。需要既有工程目录的测试可以传 `-WorkingDirectory`，程序的相对文件写入将落在该目录。测试程序可以把截图或自定义报告写入环境变量 `BACKGROUND_PLAYTEST_ARTIFACTS` 指向的目录。

脚本返回一个 PowerShell 对象，同时把退出码写入 `$LASTEXITCODE`。子程序正常结束时保留其退出码，超过时限返回 `124` 并设置 `Process.TimedOut`，隔离或启动失败返回错误。使用 `powershell.exe -File` 或 `pwsh -File` 调用时也会向外层进程传回退出码。失败结果包含标准输出和标准错误的末尾若干行。

## 运行 Godot 4 项目

设置 `GODOT_PATH`、传入 `-GodotPath`，或将 `godot.exe` / `godot4.exe` 加入 PATH。下面的命令使用仓库附带的最小场景。

```powershell
# 验证主场景可以启动
.\Invoke-GodotPlaytest.ps1 -Project .\examples\godot

# 在真实渲染器中截取主视口
.\Invoke-GodotPlaytest.ps1 -Project .\examples\godot -Render -Resolution 640x360 -KeepArtifacts

# 在视口中注入悬停、点击和移出事件，校验日志断言
.\Invoke-GodotPlaytest.ps1 -Project .\examples\godot -Script res://pointer_test.gd -Render -Expect 'POINTER_CHECK passed' -KeepArtifacts
```

适配器在本轮副本中导入工程，为 `user://` 指定独立目录，使用 Dummy 音频。默认采用 headless。`-Frames` 从场景载入后开始计数。默认启动允许游戏从启动页跳转，报告记录采样时的活动场景。显式指定 `-Scene` 时，活动场景必须与所选场景一致。`-Script` 接受可由 Godot `--script` 启动并自行退出的用例，`-GameArgs` 将参数放在引擎的 `--` 之后。脚本可以从 `GODOT_PLAYTEST_ARTIFACTS` 获取证据目录。较大的工程可用 `-Exclude` 传入要跳过的项目相对路径。

保留结果时打开终端打印的 `summary.md`。其中有引擎日志、截图和复跑命令，`summary.json` 还包含源码指纹、子进程 PID 和隔离检查结果。启动探针会核对实际场景，自定义测试可用 `-Expect` 指定完成条件。

## 输出目录

两个入口都支持 `-OutputRoot` 和环境变量 `BACKGROUND_PLAYTEST_ROOT`。默认使用系统临时目录下的 `background-playtest/`。每次运行创建独立的时间戳和 GUID 批次，启动时把目标、场景、时间和运行器 PID 写入 `run-info.json`。

默认在完成或失败后清理本轮目录。`-KeepArtifacts` 保留结果以供查看。通用入口分别记录 `stdout.log`、`stderr.log` 和 `summary.json`。子进程的临时目录及 AppData 环境变量指向本轮目录。对使用绝对路径、系统已知目录或在线账号的程序，使用程序自身的测试配置指定数据位置。该工具用于本机受信任的测试程序，隔离范围是桌面输入与进程生命周期。

## 复跑隔离检查

```powershell
.\tests\test.ps1
.\tests\test.ps1 -GodotPath $env:GODOT_PATH
```

第一条命令读取测试进程和子进程的实际窗口站、桌面及光标写权限，检查参数、输出和退出码，也验证同一 PowerShell 进程内并行运行时的目录隔离，以及正常退出和超时后的子进程清理。指定引擎时还会验证独立存档、场景启动、视口点击、640×360 截图和失败断言。验证过程中只向 Godot 视口发送鼠标事件。

## 许可证

[MIT License](LICENSE)
