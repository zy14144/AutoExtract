#requires -Version 3.0
<#
.SYNOPSIS
    智能解压脚本：输入密码后自动解压压缩包；如果目标文件不是压缩包，会尝试改成常见压缩包格式再解压。

.DESCRIPTION
    引擎优先级：
      1. 7-Zip (7z.exe)   —— 按文件内容识别真实格式，扩展名写错也能解；支持 zip/7z/rar/tar/gz/bz2/xz 等 + 密码
      2. WinRAR / UnRAR   —— 支持 rar/zip 等 + 密码
      3. .NET ZipFile     —— 仅 zip 内容（无密码支持，PowerShell 5.1 限制）

    密码策略：
      - 提供 -Password 参数：直接使用该密码尝试
      - 未提供：先尝试空密码（未加密的包直接成功，不打扰你）
      - 遇到加密包时才提示输入密码；密码正确后会被记住，后续文件自动复用

    解压位置：原文件同目录下，以"原文件名(去扩展名)"命名的文件夹。目录已存在则自动加序号。

    多层嵌套压缩包：解压成功后会自动扫描产物，发现压缩包继续递归解压（默认最深 5 层，
    可用 -MaxDepth 调整；设为 0 则禁用嵌套解压）。嵌套包复用已记住的密码。
    嵌套产物中的任何文件都会被尝试——伪装扩展名（如 .mp4 实为 zip）也能逐层解开。
    嵌套解压完成后：中间层压缩包自动删除，最终文件全部提升到【原始压缩包所在目录】，
    与原始压缩包保持同一层（不再层层嵌套子目录）。

    批量解压：目标为文件夹时，自动扫描其中所有压缩包逐个处理（配合 -Recurse 递归子文件夹）。
    默认只按压缩扩展名识别；加 -All 会用 7-Zip 按内容探测所有文件（能认出伪装扩展名的压缩包）。

    改名重试说明：仅当系统只有 .NET 内置引擎（无 7-Zip/WinRAR）时才会执行改扩展名重试；
    有 7-Zip/WinRAR 时它们按文件内容识别真实格式，扩展名写错也能直接解，无需改名。

    用法（支持拖放，可同时给多个文件/文件夹）：
      .\AutoExtract.ps1 "D:\下载\神秘文件.bin"
      .\AutoExtract.ps1 "D:\下载\a.zip" "D:\下载\b.7z" -Password 123456
      .\AutoExtract.ps1 "D:\下载\某个文件夹" -Recurse -All
      .\AutoExtract.ps1 "D:\下载\套娃.7z" -MaxDepth 10
#>
param(
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
    [string[]]$Paths,

    [string]$Password,

    [switch]$Recurse,

    [int]$MaxDepth = 5,

    [switch]$All,

    [string]$EnginePath,

    [int]$StallTimeoutSec = 60,

    [int]$ProbeTimeoutSec = 30
)

# 外部命令(7z/rar)输出 stderr 时不触发终止错误；错误统一由退出码判断
$ErrorActionPreference = 'Continue'

# 控制台输出编码：保证中文正常显示（配合 chcp 65001）
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch {}

# ---------- 异步无死锁子进程运行器 ----------
if (-not ('AutoExtractProc' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Text;
using System.Threading;

public class AutoExtractProc {
    public Process Proc;
    private StringBuilder _out = new StringBuilder();
    private StringBuilder _err = new StringBuilder();
    private object _lock = new object();
    private long _activityCount = 0;

    public long ActivityCount { get { return Interlocked.Read(ref _activityCount); } }

    public void Start(string fileName, string args) {
        var psi = new ProcessStartInfo();
        psi.FileName = fileName;
        psi.Arguments = args;
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.RedirectStandardInput = true;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;

        Proc = new Process();
        Proc.StartInfo = psi;
        Proc.OutputDataReceived += (s, e) => {
            Interlocked.Increment(ref _activityCount);
            if (e.Data != null) {
                lock (_lock) {
                    if (_out.Length < 8388608) _out.AppendLine(e.Data);
                }
            }
        };
        Proc.ErrorDataReceived += (s, e) => {
            Interlocked.Increment(ref _activityCount);
            if (e.Data != null) {
                lock (_lock) {
                    if (_err.Length < 1048576) _err.AppendLine(e.Data);
                }
            }
        };
        Proc.Start();
        try { Proc.StandardInput.Close(); } catch {}
        Proc.BeginOutputReadLine();
        Proc.BeginErrorReadLine();
    }

    public string GetOutput() {
        lock (_lock) { return _out.ToString() + "\n" + _err.ToString(); }
    }

    public void KillNow() {
        try {
            if (Proc != null && !Proc.HasExited) Proc.Kill();
        } catch {}
    }
}
'@
}

# ---------- 全局状态 ----------
$script:SevenZip = $null        # 7z.exe 路径
$script:RarTool   = $null        # WinRAR/UnRAR 路径
$script:PrimaryEngine = 'winrar' # 默认主引擎优先级: winrar > 7z
$script:AutoPass  = ''           # 当前使用的密码（参数或用户输入的）
$script:PassFromParam = -not [string]::IsNullOrEmpty($Password)
$script:StopRequested = $false
$script:CurrentArchiveTimedOut = $false
$script:ArchiveExts = @('.zip','.7z','.rar','.tar','.gz','.tgz','.bz2','.tbz2','.xz','.txz','.lzma','.zst','.zstd','.001','.cab','.iso','.wim','.exe')

# ---------- 配置文件与工具查找 ----------
function Get-AppDir {
    $dir = $null
    if ($PSScriptRoot) {
        $dir = $PSScriptRoot
    } elseif ($PSCommandPath) {
        $dir = Split-Path -Parent $PSCommandPath
    } else {
        try { $dir = Split-Path -Parent ([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) } catch {}
    }
    return $dir
}

function Get-ConfigFile {
    $dir = Get-AppDir
    if ($dir -and (Test-Path -LiteralPath $dir)) {
        $candidate = Join-Path $dir 'AutoExtract.cfg'
        if (Test-Path -LiteralPath $candidate) { return $candidate }
        try {
            $probe = Join-Path $dir ('.ae_wtest_' + [guid]::NewGuid().ToString('N'))
            [System.IO.File]::WriteAllText($probe, '1')
            Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
            return $candidate
        } catch {}
    }
    $appData = Join-Path $env:APPDATA 'AutoExtract'
    if (-not (Test-Path -LiteralPath $appData)) {
        New-Item -ItemType Directory -Path $appData -Force | Out-Null
    }
    return (Join-Path $appData 'AutoExtract.cfg')
}

function Save-EngineConfig {
    param([string]$Path)
    try {
        $cfg = Get-ConfigFile
        Set-Content -Path $cfg -Value "EnginePath=$Path" -Encoding UTF8 -Force -ErrorAction Stop
    } catch {
        try {
            $appData = Join-Path $env:APPDATA 'AutoExtract'
            if (-not (Test-Path -LiteralPath $appData)) { New-Item -ItemType Directory -Path $appData -Force | Out-Null }
            Set-Content -Path (Join-Path $appData 'AutoExtract.cfg') -Value "EnginePath=$Path" -Encoding UTF8 -Force
        } catch {}
    }
}

function Load-EngineConfig {
    $candidates = @()
    $dir = Get-AppDir
    if ($dir -and (Test-Path -LiteralPath $dir)) { $candidates += (Join-Path $dir 'AutoExtract.cfg') }
    if ($env:APPDATA) { $candidates += (Join-Path (Join-Path $env:APPDATA 'AutoExtract') 'AutoExtract.cfg') }
    foreach ($cfg in $candidates) {
        try {
            if (Test-Path -LiteralPath $cfg) {
                foreach ($line in (Get-Content -LiteralPath $cfg -Encoding UTF8 -ErrorAction SilentlyContinue)) {
                    if ($line -match '^\s*EnginePath\s*=\s*(.+)$') {
                        $p = $matches[1].Trim()
                        if ($p -and (Test-Path -LiteralPath $p)) { return $p }
                    }
                }
            }
        } catch {}
    }
    return $null
}

function Find-Tool {
    param([string[]]$Names, [string[]]$KnownPaths)
    foreach ($n in $Names) {
        $c = Get-Command $n -ErrorAction SilentlyContinue
        if ($c -and (Test-Path -LiteralPath $c.Source)) { return $c.Source }
    }
    foreach ($p in $KnownPaths) {
        if ($p -and (Test-Path -LiteralPath $p)) { return $p }
    }
    return $null
}

function Resolve-ExeFromRegCommand {
    param([string]$CmdText)
    if ([string]::IsNullOrWhiteSpace($CmdText)) { return $null }
    if ($CmdText -match '^\s*"([^"]+\.exe)"') { return $matches[1] }
    if ($CmdText -match '^\s*([^\s"]+\.exe)\b') { return $matches[1] }
    return $null
}

function Init-Engines {
    param([string]$CustomEnginePath = '')

    $script:SevenZip = $null
    $script:RarTool   = $null
    $script:PrimaryEngine = 'winrar'

    # 1. 优先使用用户明确指定或持久化配置的路径
    $specified = if ($env:AUTOEXTRACT_ISOLATE_TEST -eq '1') { $null } elseif ($CustomEnginePath) { $CustomEnginePath } else { Load-EngineConfig }
    if ($specified -and (Test-Path -LiteralPath $specified)) {
        $leaf = [System.IO.Path]::GetFileName($specified).ToLowerInvariant()
        if ($leaf -match '7z|7za') {
            $script:SevenZip = $specified
            $script:PrimaryEngine = '7z'
        } elseif ($leaf -match 'rar|unrar|winrar') {
            $script:RarTool = $specified
            $script:PrimaryEngine = 'winrar'
        } else {
            $script:SevenZip = $specified
            $script:PrimaryEngine = '7z'
        }
    }

    $isolate = ($env:AUTOEXTRACT_ISOLATE_TEST -eq '1')
    $appDir = Get-AppDir

    # 2. 检索 WinRAR / UnRAR 候选路径（优先完整版 WinRAR.exe，其次 UnRAR.exe / Rar.exe）
    $pathsWinRar = @()
    $pathsUnRar  = @()
    if ($appDir -and (Test-Path -LiteralPath $appDir)) {
        $pathsWinRar += (Join-Path $appDir 'WinRAR.exe')
        $pathsWinRar += (Join-Path $appDir 'WinRAR\WinRAR.exe')
        $pathsUnRar  += (Join-Path $appDir 'WinRAR\UnRAR.exe')
        $pathsUnRar  += (Join-Path $appDir 'WinRAR\Rar.exe')
        $pathsUnRar  += (Join-Path $appDir 'UnRAR.exe')
    }

    if (-not $isolate) {
        foreach ($rk in 'Registry::HKEY_CLASSES_ROOT\WinRAR\shell\open\command',
                        'Registry::HKEY_CLASSES_ROOT\WinRAR.ZIP\shell\open\command',
                        'Registry::HKEY_CLASSES_ROOT\Applications\WinRAR.exe\shell\open\command') {
            try {
                $cmdVal = (Get-ItemProperty -Path $rk -ErrorAction Stop).'(default)'
                $exe = Resolve-ExeFromRegCommand -CmdText $cmdVal
                if ($exe) {
                    $pathsWinRar += $exe
                    $dirR = Split-Path -Parent $exe
                    if ($dirR) {
                        $pathsUnRar += (Join-Path $dirR 'UnRAR.exe')
                        $pathsUnRar += (Join-Path $dirR 'Rar.exe')
                    }
                }
            } catch {}
        }
        foreach ($uk in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\WinRAR archiver',
                        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\WinRAR archiver',
                        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\WinRAR archiver') {
            try {
                $obj = Get-ItemProperty -Path $uk -ErrorAction Stop
                if ($obj.InstallLocation) {
                    $pathsWinRar += (Join-Path $obj.InstallLocation 'WinRAR.exe')
                    $pathsUnRar  += (Join-Path $obj.InstallLocation 'UnRAR.exe')
                    $pathsUnRar  += (Join-Path $obj.InstallLocation 'Rar.exe')
                }
                if ($obj.DisplayIcon -and $obj.DisplayIcon -match '\.exe') {
                    $pathsWinRar += ($obj.DisplayIcon -replace ',\d+$','').Trim('"')
                }
            } catch {}
        }
        foreach ($reg in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\WinRAR.exe',
                         'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths\WinRAR.exe',
                         'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\WinRAR.exe') {
            try {
                $v = (Get-ItemProperty -Path $reg -ErrorAction Stop).'(default)'
                if ($v) {
                    $pathsWinRar += $v
                    $dirR = Split-Path -Parent $v
                    if ($dirR) {
                        $pathsUnRar += (Join-Path $dirR 'UnRAR.exe')
                        $pathsUnRar += (Join-Path $dirR 'Rar.exe')
                    }
                }
            } catch {}
        }

        $drives = @('C','D','E','F')
        try {
            $actual = [System.IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' } | ForEach-Object { $_.Name.TrimEnd(':\') }
            if ($actual) { $drives = $actual }
        } catch {}

        foreach ($d in $drives) {
            $pathsWinRar += "$d`:\Software\winrar\WinRAR.exe"
            $pathsWinRar += "$d`:\Program Files\WinRAR\WinRAR.exe"
            $pathsWinRar += "$d`:\Program Files (x86)\WinRAR\WinRAR.exe"
            $pathsWinRar += "$d`:\WinRAR\WinRAR.exe"
            $pathsWinRar += "$d`:\Tools\WinRAR\WinRAR.exe"
            $pathsWinRar += "$d`:\Green\WinRAR\WinRAR.exe"

            $pathsUnRar += "$d`:\Software\winrar\UnRAR.exe"
            $pathsUnRar += "$d`:\Software\winrar\Rar.exe"
            $pathsUnRar += "$d`:\Program Files\WinRAR\UnRAR.exe"
            $pathsUnRar += "$d`:\Program Files\WinRAR\Rar.exe"
            $pathsUnRar += "$d`:\Program Files (x86)\WinRAR\UnRAR.exe"
            $pathsUnRar += "$d`:\Program Files (x86)\WinRAR\Rar.exe"
            $pathsUnRar += "$d`:\WinRAR\UnRAR.exe"
        }

        if (-not $script:RarTool) {
            $script:RarTool = Find-Tool -Names @('WinRAR.exe') -KnownPaths $pathsWinRar
        }
        if (-not $script:RarTool) {
            $script:RarTool = Find-Tool -Names @('UnRAR.exe','Rar.exe') -KnownPaths $pathsUnRar
        }
    } else {
        if (-not $script:RarTool) {
            foreach ($p in $pathsWinRar) { if ($p -and (Test-Path -LiteralPath $p)) { $script:RarTool = $p; break } }
        }
        if (-not $script:RarTool) {
            foreach ($p in $pathsUnRar) { if ($p -and (Test-Path -LiteralPath $p)) { $script:RarTool = $p; break } }
        }
    }

    # 3. 收集 7-Zip 候选路径（当前程序目录、注册表、文件关联、各盘常见路径及 GUI 释放的内置目录）
    $paths7z = @()
    if ($appDir -and (Test-Path -LiteralPath $appDir)) {
        $paths7z += (Join-Path $appDir '7z.exe')
        $paths7z += (Join-Path $appDir '7-Zip\7z.exe')
        $paths7z += (Join-Path $appDir 'bin\7z.exe')
        $paths7z += (Join-Path $appDir 'tools\7z.exe')
    }
    if (-not $isolate) {
        foreach ($rk in 'Registry::HKEY_CLASSES_ROOT\7-Zip.7z\shell\open\command',
                        'Registry::HKEY_CLASSES_ROOT\Applications\7zFM.exe\shell\open\command') {
            try {
                $cmdVal = (Get-ItemProperty -Path $rk -ErrorAction Stop).'(default)'
                $exe = Resolve-ExeFromRegCommand -CmdText $cmdVal
                if ($exe) {
                    $dir7 = Split-Path -Parent $exe
                    if ($dir7) { $paths7z += (Join-Path $dir7 '7z.exe') }
                }
            } catch {}
        }
        foreach ($reg in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\7z.exe',
                         'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\7zFM.exe',
                         'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths\7zFM.exe',
                         'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\7zFM.exe') {
            try {
                $v = (Get-ItemProperty -Path $reg -ErrorAction Stop).'(default)'
                if ($v) {
                    $dir7 = Split-Path -Parent $v
                    if ($dir7) { $paths7z += (Join-Path $dir7 '7z.exe') }
                }
            } catch {}
        }
        foreach ($root in 'HKLM:\SOFTWARE\7-Zip','HKLM:\SOFTWARE\WOW6432Node\7-Zip','HKCU:\SOFTWARE\7-Zip') {
            try {
                $v = (Get-ItemProperty -Path $root -Name 'Path' -ErrorAction Stop).Path
                if ($v) { $paths7z += (Join-Path $v '7z.exe') }
            } catch {}
        }
        foreach ($d in $drives) {
            $paths7z += "$d`:\Software\7-Zip\7z.exe"
            $paths7z += "$d`:\Program Files\7-Zip\7z.exe"
            $paths7z += "$d`:\Program Files (x86)\7-Zip\7z.exe"
            $paths7z += "$d`:\7-Zip\7z.exe"
            $paths7z += "$d`:\Tools\7-Zip\7z.exe"
            $paths7z += "$d`:\Tools\7-Zip\7za.exe"
        }
        if ($env:LOCALAPPDATA) {
            $paths7z += "$env:LOCALAPPDATA\Programs\7-Zip\7z.exe"
            $paths7z += "$env:LOCALAPPDATA\AutoExtract\engine\24.09\7z.exe"
        }
        if (-not $script:SevenZip) {
            $script:SevenZip = Find-Tool -Names @('7z.exe','7za.exe') -KnownPaths $paths7z
        }
    } else {
        if (-not $script:SevenZip) {
            foreach ($p in $paths7z) { if ($p -and (Test-Path -LiteralPath $p)) { $script:SevenZip = $p; break } }
        }
    }

    if ($script:PrimaryEngine -eq '7z' -and -not $script:SevenZip -and $script:RarTool) {
        $script:PrimaryEngine = 'winrar'
    } elseif ($script:PrimaryEngine -eq 'winrar' -and -not $script:RarTool -and $script:SevenZip) {
        $script:PrimaryEngine = '7z'
    }
}

# ---------- 安全清理目录（子进程刚终止时句柄释放可能有短暂延迟） ----------
function Remove-DirSafely {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) { return }
    for ($attempt = 0; $attempt -lt 4; $attempt++) {
        try {
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
        } catch {}
        if (-not (Test-Path -LiteralPath $Path)) { return }
        Start-Sleep -Milliseconds 150
    }
}

# ---------- 统计目录已写字节与项目数 ----------
function Get-DirStats {
    param([string]$Dir)
    $bytes = 0L
    $count = 0
    try {
        if ($Dir -and (Test-Path -LiteralPath $Dir)) {
            $di = New-Object System.IO.DirectoryInfo($Dir)
            if ($di.Exists) {
                foreach ($f in $di.GetFiles('*', [System.IO.SearchOption]::AllDirectories)) {
                    $count++
                    try { $bytes += $f.Length } catch {}
                }
            }
        }
    } catch {}
    return @{ Bytes = $bytes; Count = $count }
}

# ---------- 命令行转义（遵循 CommandLineToArgvW 规则，处理空格与尾部反斜杠） ----------
function Format-CliArgs {
    param([string[]]$ArgList)
    $escaped = @()
    foreach ($a in $ArgList) {
        if ($null -eq $a) { continue }
        if ($a -eq '' -or $a -match '[\s"]') {
            $esc = ($a -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1'
            $escaped += ('"{0}"' -f $esc)
        } else {
            $escaped += $a
        }
    }
    return ($escaped -join ' ')
}

# ---------- 统一防死锁 & 卡死监控子进程执行器 ----------
# 返回: @{ Status='exited'|'timeout'; ExitCode=$int; Output=$str }
function Invoke-ProcessWatched {
    param(
        [string]$FileName,
        [string[]]$ArgList,
        [string]$OutDir = '',
        [int]$TimeoutSec = 60,
        [long]$TotalBytes = 0,
        [switch]$ShowProgress
    )
    $runner = New-Object AutoExtractProc
    $argStr = Format-CliArgs -ArgList $ArgList
    $runner.Start($FileName, $argStr)

    $lastActivity = $runner.ActivityCount
    $lastBytes = -1L
    $lastCount = -1
    if ($OutDir) {
        $st0 = Get-DirStats -Dir $OutDir
        $lastBytes = $st0.Bytes
        $lastCount = $st0.Count
    }
    $stallSw = [System.Diagnostics.Stopwatch]::StartNew()
    $totalSw = [System.Diagnostics.Stopwatch]::StartNew()
    $diskCheckSw = [System.Diagnostics.Stopwatch]::StartNew()
    $progressShown = $false

    try {
        while (-not $runner.Proc.HasExited) {
            $null = $runner.Proc.WaitForExit(150)
            if ($runner.Proc.HasExited) { break }

            $curAct = $runner.ActivityCount
            $madeProgress = $false
            if ($curAct -ne $lastActivity) {
                $lastActivity = $curAct
                $madeProgress = $true
            }

            if ($OutDir -and $diskCheckSw.ElapsedMilliseconds -ge 1000) {
                $diskCheckSw.Restart()
                $st = Get-DirStats -Dir $OutDir
                if ($st.Bytes -ne $lastBytes -or $st.Count -ne $lastCount) {
                    $lastBytes = $st.Bytes
                    $lastCount = $st.Count
                    $madeProgress = $true
                }
                if ($ShowProgress) {
                    $el = $totalSw.Elapsed.TotalSeconds
                    $speed = if ($el -gt 2) { [Math]::Round($st.Bytes / $el / 1024 / 1024) } else { 0 }
                    if ($TotalBytes -gt 0) {
                        $pct = [Math]::Min(100.0, [Math]::Round($st.Bytes * 100.0 / $TotalBytes, 1))
                        [System.Console]::Write(("`r  解压中: {0}%  ({1:0.00} GB / {2:0.00} GB, {3} MB/s)    " -f $pct, ($st.Bytes/1GB), ($TotalBytes/1GB), $speed))
                        $progressShown = $true
                    } elseif ($st.Bytes -gt 50MB) {
                        [System.Console]::Write(("`r  解压中: 已写出 {0:0.00} GB ({1} MB/s)    " -f ($st.Bytes/1GB), $speed))
                        $progressShown = $true
                    }
                }
            }

            if ($madeProgress) {
                $stallSw.Restart()
            } elseif ($TimeoutSec -gt 0 -and $stallSw.Elapsed.TotalSeconds -ge $TimeoutSec) {
                $runner.KillNow()
                $runner.Proc.WaitForExit(3000) | Out-Null
                try { $runner.Proc.WaitForExit() } catch {}
                return @{ Status = 'timeout'; ExitCode = -1; Output = $runner.GetOutput() }
            }
        }

        try { $runner.Proc.WaitForExit() } catch {}
        return @{ Status = 'exited'; ExitCode = $runner.Proc.ExitCode; Output = $runner.GetOutput() }
    } finally {
        if ($progressShown) {
            try { [System.Console]::Write("`r" + (' ' * 80) + "`r") } catch {}
        }
        try {
            if ($runner.Proc -and -not $runner.Proc.HasExited) { $runner.KillNow() }
            if ($runner.Proc) { $runner.Proc.Dispose() }
        } catch {}
    }
}

# ---------- 安全读取密码（隐藏输入） ----------
function Read-Secret {
    param([string]$Prompt)
    $ss = Read-Host -Prompt $Prompt -AsSecureString
    if ($null -eq $ss) { return '' }
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($ss)
    try { return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

# ---------- 输出目录是否有实际文件（非空目录壳） ----------
function Test-DirHasContent {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    # 必须存在"文件"才算有内容：7z 解压失败时可能只创建空目录结构，不能算成功
    return @(Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction SilentlyContinue).Count -gt 0
}

# ---------- 预估解压总量（7z l -slt 的 Size 键和），供进度条使用 ----------
function Get-EstimateSize {
    param([string]$File, [string]$Pass)
    if (-not $script:SevenZip) { return 0 }
    $argList = @('l','-slt')
    if ([string]::IsNullOrEmpty($Pass)) { $argList += '-p' } else { $argList += "-p$Pass" }
    $argList += $File
    $res = Invoke-ProcessWatched -FileName $script:SevenZip -ArgList $argList -TimeoutSec $ProbeTimeoutSec
    if ($res.Status -ne 'exited' -or $res.ExitCode -ne 0) { return 0 }
    # -slt 格式每项含 "Size = N" 行，求和所有 Size（排除目录 0 值）
    $total = 0L
    foreach ($line in ($res.Output -split [char]10)) {
        if ($line -match '^\s*Size\s*=\s*(\d+)\s*$') { $total += [long]$matches[1] }
    }
    return $total
}

# ---------- 引擎：7-Zip ----------
# 返回: ok | wrongpass | notarchive | timeout | error
function Test-ArchiveWith7z {
    param([string]$File, [string]$OutDir, [string]$Pass, [long]$TotalBytes = 0, [switch]$ShowProgress)
    $argList = @('x','-y','-bsp1',"-o$OutDir")
    if ([string]::IsNullOrEmpty($Pass)) { $argList += '-p' } else { $argList += "-p$Pass" }
    $argList += $File
    $res = Invoke-ProcessWatched -FileName $script:SevenZip -ArgList $argList -OutDir $OutDir -TimeoutSec $StallTimeoutSec -TotalBytes $TotalBytes -ShowProgress:$ShowProgress
    if ($res.Status -eq 'timeout') {
        Write-Host ("  解压超时卡死（连续 {0} 秒无进展），已强制终止" -f $StallTimeoutSec) -ForegroundColor Red
        return 'timeout'
    }
    $code = $res.ExitCode
    $text = $res.Output
    if ($code -eq 0 -or $code -eq 1) {
        if (Test-DirHasContent -Path $OutDir) { return 'ok' }
        return 'error'
    }
    # 先判"不是压缩包"（Cannot open 优先于 password 提示，避免误判）
    if ($text -match 'Cannot open the file as archive|Can not open|unsupported archive|not supported archive|No archives to extract|not recognized as archive|Unexpected end of archive') { return 'notarchive' }
    # 再判密码错误：精确匹配 7z 的密码错误特征（"Wrong password?" / 加密数据错误）
    if ($text -match 'Wrong password|Can not open encrypted archive|data error in encrypted|Cannot open encrypted') { return 'wrongpass' }
    return 'error'
}

# ---------- 头部快速判断是否加密 ZIP（WinRAR 无 7z 兜底时辅助识别 wrongpass） ----------
function Test-IsZipEncrypted {
    param([string]$File)
    try {
        if (-not (Test-Path -LiteralPath $File)) { return $false }
        $fs = [System.IO.File]::OpenRead($File)
        try {
            $h = New-Object byte[] 10
            if ($fs.Read($h, 0, 10) -lt 10) { return $false }
            if ($h[0] -eq 0x50 -and $h[1] -eq 0x4B -and $h[2] -eq 0x03 -and $h[3] -eq 0x04) {
                return (($h[6] -band 0x01) -ne 0)
            }
        } finally { $fs.Close() }
    } catch {}
    return $false
}

function Test-Is7zHeader {
    param([string]$File)
    try {
        if (-not (Test-Path -LiteralPath $File)) { return $false }
        $fs = [System.IO.File]::OpenRead($File)
        try {
            $h = New-Object byte[] 6
            if ($fs.Read($h, 0, 6) -lt 6) { return $false }
            return ($h[0] -eq 0x37 -and $h[1] -eq 0x7A -and $h[2] -eq 0xBC -and $h[3] -eq 0xAF -and $h[4] -eq 0x27 -and $h[5] -eq 0x1C)
        } finally { $fs.Close() }
    } catch {}
    return $false
}

# ---------- 引擎：WinRAR / UnRAR ----------
# 返回: ok | wrongpass | timeout | error
function Test-ArchiveWithRar {
    param([string]$File, [string]$OutDir, [string]$Pass, [long]$TotalBytes = 0, [switch]$ShowProgress)
    $leaf = [System.IO.Path]::GetFileName($script:RarTool).ToLowerInvariant()
    $argList = @('x','-y','-o+')
    if ($leaf -eq 'winrar.exe') { $argList += '-ibck'; $argList += '-inul' }
    if ([string]::IsNullOrEmpty($Pass)) { $argList += '-p-' } else { $argList += "-p$Pass" }
    $argList += $File
    $argList += ($OutDir.TrimEnd('\') + '\')
    $res = Invoke-ProcessWatched -FileName $script:RarTool -ArgList $argList -OutDir $OutDir -TimeoutSec $StallTimeoutSec -TotalBytes $TotalBytes -ShowProgress:$ShowProgress
    if ($res.Status -eq 'timeout') {
        Write-Host ("  WinRAR/UnRAR 解压超时卡死（连续 {0} 秒无进展），已强制终止" -f $StallTimeoutSec) -ForegroundColor Red
        return 'timeout'
    }
    $code = $res.ExitCode
    $text = $res.Output
    if ($code -eq 0) {
        if (Test-DirHasContent -Path $OutDir) { return 'ok' }
        # WinRAR 对头部加密(-mhe=on)的 7z 传 -p- 时返回 EXIT=0 但 0 文件；无 7z 时直接判 wrongpass
        if (-not $script:SevenZip -and [string]::IsNullOrEmpty($Pass) -and (Test-Is7zHeader -File $File)) { return 'wrongpass' }
        return 'error'
    }
    if ($code -eq 11 -or $text -match 'Incorrect password|Bad password|CRC failed in encrypted|密码不正确|错误的密码') { return 'wrongpass' }
    if ($code -eq 10 -and (Test-IsZipEncrypted -File $File)) { return 'wrongpass' }
    if (-not $script:SevenZip -and $code -eq 3 -and (Test-Is7zHeader -File $File)) { return 'wrongpass' }
    return 'error'
}

# ---------- 引擎：.NET ZipFile（仅 zip 内容，无密码） ----------
# 返回: ok | unsupported | notarchive
function Test-ArchiveWithDotNet {
    param([string]$File, [string]$OutDir, [string]$Pass)
    if (-not [string]::IsNullOrEmpty($Pass)) { return 'unsupported' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
    try {
        [System.IO.Compression.ZipFile]::ExtractToDirectory($File, $OutDir)
        return 'ok'
    } catch {
        if (Test-Path -LiteralPath $OutDir) {
            Remove-DirSafely -Path $OutDir
        }
        return 'notarchive'
    }
}

# ---------- 解压尝试链：按引擎优先级依次尝试 ----------
function Invoke-Extract {
    param([string]$File, [string]$OutDir, [string]$Pass)
    # 大文件解压显示进度：先预估总量
    $est = 0L
    $showProg = $false
    if ([System.IO.Path]::GetExtension($File).ToLowerInvariant() -in @('.zip','.7z','.rar','.tar','.gz','.bz2','.xz','.001','.z01')) {
        $est = Get-EstimateSize -File $File -Pass $Pass
        if ($est -gt 100MB -or ((Get-Item -LiteralPath $File -ErrorAction SilentlyContinue).Length -gt 100MB)) { $showProg = $true }
    }
    $all = @()
    $order = if ($script:PrimaryEngine -eq '7z') { @('7z', 'rar') } else { @('rar', '7z') }
    foreach ($eng in $order) {
        if ($eng -eq 'rar' -and $script:RarTool) {
            $r = Test-ArchiveWithRar -File $File -OutDir $OutDir -Pass $Pass -TotalBytes $est -ShowProgress:$showProg
            if ($r -eq 'timeout') { return 'timeout' }
            $all += $r
            if ($r -eq 'ok') { return 'ok' }
        }
        if ($eng -eq '7z' -and $script:SevenZip) {
            $r = Test-ArchiveWith7z -File $File -OutDir $OutDir -Pass $Pass -TotalBytes $est -ShowProgress:$showProg
            if ($r -eq 'timeout') { return 'timeout' }
            $all += $r
            if ($r -eq 'ok') { return 'ok' }
        }
    }
    $r = Test-ArchiveWithDotNet -File $File -OutDir $OutDir -Pass $Pass
    $all += $r
    if ($r -eq 'ok') { return 'ok' }
    # wrongpass 只在真实引擎（7z/rar）明确报密码错误时才算
    if ($all -contains 'wrongpass') { return 'wrongpass' }
    if ($all -contains 'notarchive') { return 'notarchive' }
    return 'error'
}

# ---------- 工作目录：与源文件同盘（源不可写时回退系统 TEMP） ----------
function Get-WorkDir {
    param([string]$File)
    $base = Split-Path -Parent $File
    $dir = Join-Path $base ("AutoExtract_work_{0}" -f ([guid]::NewGuid().ToString('N')))
    try {
        New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
        return $dir
    } catch {
        $fallback = Join-Path ([System.IO.Path]::GetTempPath()) ("AutoExtract_work_{0}" -f ([guid]::NewGuid().ToString('N')))
        New-Item -ItemType Directory -Path $fallback -Force | Out-Null
        return $fallback
    }
}

# ---------- 改名重试：依次改成常见压缩包扩展名再解压 ----------
# 仅在没有真实引擎（7-Zip/WinRAR）时使用 —— 真实引擎按内容识别，扩展名写错也能直接解，
# 改名重试纯属多余；只有 .NET 内置引擎（部分依赖扩展名）才需要它兜底。
function Invoke-RenameRetry {
    param([string]$File, [string]$OutDir, [string]$Pass)
    $exts = @('.zip','.7z','.rar','.tar','.gz','.bz2','.xz')
    $passFail = $false
    foreach ($ext in $exts) {
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("AutoExtract_{0}{1}" -f ([guid]::NewGuid().ToString('N')), $ext)
        try {
            Copy-Item -LiteralPath $File -Destination $tmp -Force
            $r = Invoke-Extract -File $tmp -OutDir $OutDir -Pass $Pass
        } finally {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
        if ($r -eq 'ok') { return @{ Result = 'ok'; Ext = $ext } }
        if ($r -eq 'timeout') { return @{ Result = 'timeout'; Ext = $ext } }
        if ($r -eq 'wrongpass') { $passFail = $true }
    }
    return @{ Result = if ($passFail) { 'wrongpass' } else { 'notarchive' }; Ext = '' }
}

# ---------- 内容探测：用 7z 判断文件是否真的是压缩包（不依赖扩展名） ----------
# 返回: $true = 可被 7z 识别为压缩包；$false = 不是（或没有 7z）
function Test-IsArchiveByContent {
    param([string]$File)
    if (-not $script:SevenZip -and -not $script:RarTool) { return $false }
    try {
        $fi = Get-Item -LiteralPath $File -ErrorAction Stop
        if ($fi.Length -lt 20) { return $false }
        $ext = $fi.Extension.ToLowerInvariant()
        if ($ext -in @('.txt','.md','.log','.json','.xml','.ini','.cfg','.csv','.nfo','.url','.srt','.ass','.ssa','.lrc','.vtt','.html','.htm','.css','.js','.py')) {
            $fs = [System.IO.File]::OpenRead($File)
            try {
                $h = New-Object byte[] 4
                $n = $fs.Read($h, 0, 4)
            } finally { $fs.Close() }
            $hasMagic = ($n -ge 2 -and (
                ($h[0] -eq 0x50 -and $h[1] -eq 0x4B) -or
                ($h[0] -eq 0x37 -and $h[1] -eq 0x7A) -or
                ($h[0] -eq 0x52 -and $h[1] -eq 0x61) -or
                ($h[0] -eq 0x1F -and $h[1] -eq 0x8B) -or
                ($h[0] -eq 0x42 -and $h[1] -eq 0x5A) -or
                ($h[0] -eq 0xFD -and $h[1] -eq 0x37)
            ))
            if (-not $hasMagic) { return $false }
        }
    } catch {}
    if ($script:SevenZip) {
        $argList = @('l', $File)
        if ([string]::IsNullOrEmpty($script:AutoPass)) { $argList += '-p' } else { $argList += "-p$($script:AutoPass)" }
        $res = Invoke-ProcessWatched -FileName $script:SevenZip -ArgList $argList -TimeoutSec $ProbeTimeoutSec
        if ($res.Status -eq 'timeout') {
            Write-Host ("  内容探测超时（{0} 秒无响应），跳过: {1}" -f $ProbeTimeoutSec, (Split-Path -Leaf $File)) -ForegroundColor Yellow
            return $false
        }
        return ($res.ExitCode -eq 0)
    }
    if ($script:RarTool) {
        $leaf = [System.IO.Path]::GetFileName($script:RarTool).ToLowerInvariant()
        $argList = @('t', '-y')
        if ($leaf -eq 'winrar.exe') { $argList += '-ibck'; $argList += '-inul' }
        if ([string]::IsNullOrEmpty($script:AutoPass)) { $argList += '-p-' } else { $argList += "-p$($script:AutoPass)" }
        $argList += $File
        $res = Invoke-ProcessWatched -FileName $script:RarTool -ArgList $argList -TimeoutSec $ProbeTimeoutSec
        if ($res.Status -eq 'timeout') {
            Write-Host ("  内容探测超时（{0} 秒无响应），跳过: {1}" -f $ProbeTimeoutSec, (Split-Path -Leaf $File)) -ForegroundColor Yellow
            return $false
        }
        return ($res.ExitCode -eq 0)
    }
    return $false
}

# ---------- 嵌入式 zip 检测与截取解压 ----------
# 场景：文件头是媒体格式（mp4/jpg 等），但尾部嵌入了 zip 数据（资源站拼接包）。
# 7z 按文件头识别失败（Cannot open the file as archive），但 zip 以 EOCD (PK\x05\x06)
# 结尾——找到 EOCD 与 Zip64 Locator (PK\x06\x07)，精确定位真实 zip 起点与物理结束点，
# 截取纯净 zip 数据生成副本，再用 7z / WinRAR 解压副本。
# 返回: @{Result=ok;Ext=...} | @{Result=wrongpass} | 'none'(未命中嵌入式场景)
function Try-EmbeddedZip {
    param([string]$File, [string]$OutDir, [string]$Pass)
    if (-not (Test-Path -LiteralPath $File)) { return 'none' }   # 文件已不存在（快照失效），不尝试
    $len = (Get-Item -LiteralPath $File).Length
    if ($len -lt 64) { return 'none' }  # 太小不可能包含 zip

    # 1) 读文件尾部 1MB 找 EOCD（PK\x05\x06）
    $tailLen = [int][Math]::Min([long]1048576, [long]$len)
    $fs = [System.IO.File]::OpenRead($File)
    try {
        $fs.Seek($len - $tailLen, [System.IO.SeekOrigin]::Begin) | Out-Null
        $tail = New-Object byte[] $tailLen
        $fs.Read($tail, 0, $tailLen) | Out-Null
    } finally { $fs.Close() }

    $eocdRel = -1
    for ($i = $tailLen - 22; $i -ge 0; $i--) {
        if ($tail[$i] -eq 0x50 -and $tail[$i+1] -eq 0x4B -and $tail[$i+2] -eq 0x05 -and $tail[$i+3] -eq 0x06) {
            $eocdRel = $i
            break
        }
    }
    if ($eocdRel -lt 0) { return 'none' }

    $eocdAbs = $len - $tailLen + $eocdRel
    $commentLen = [System.BitConverter]::ToUInt16($tail, $eocdRel + 20)
    $eocdEnd = $eocdAbs + 22 + $commentLen

    # 2) 判定是否为 Zip64 并计算 Zip 起点
    $pkAbs = -1
    $approx = [long]-1

    # 检查 Zip64 Locator (PK\x06\x07)
    $locRel = -1
    $locScanStart = [Math]::Max(0, $eocdRel - 128)
    for ($i = $eocdRel - 20; $i -ge $locScanStart; $i--) {
        if ($tail[$i] -eq 0x50 -and $tail[$i+1] -eq 0x4B -and $tail[$i+2] -eq 0x06 -and $tail[$i+3] -eq 0x07) {
            $locRel = $i
            break
        }
    }

    if ($locRel -ge 0) {
        $zip64EocdRelOffset = [System.BitConverter]::ToUInt64($tail, $locRel + 8)
        $z64Rel = -1
        for ($i = $locRel - 56; $i -ge 0; $i--) {
            if ($tail[$i] -eq 0x50 -and $tail[$i+1] -eq 0x4B -and $tail[$i+2] -eq 0x06 -and $tail[$i+3] -eq 0x06) {
                $z64Rel = $i
                break
            }
        }
        if ($z64Rel -ge 0) {
            $z64Abs = $len - $tailLen + $z64Rel
            $approx = [long]($z64Abs - $zip64EocdRelOffset)
        }
    }

    if ($approx -lt 0) {
        # 标准 32 位 ZIP
        $cdSize = [System.BitConverter]::ToUInt32($tail, $eocdRel + 12)
        $cdOffset32 = [System.BitConverter]::ToUInt32($tail, $eocdRel + 16)
        if ($cdOffset32 -ne [UInt32]::MaxValue) {
            $approx = [long]($eocdAbs - $cdSize - $cdOffset32)
        }
    }

    # 验证起点处的 PK\x03\x04
    if ($approx -ge 0 -and $approx -lt ($len - 4)) {
        $fs = [System.IO.File]::OpenRead($File)
        try {
            $fs.Seek($approx, [System.IO.SeekOrigin]::Begin) | Out-Null
            $chk = New-Object byte[] 4
            $fs.Read($chk, 0, 4) | Out-Null
            if ($chk[0] -eq 0x50 -and $chk[1] -eq 0x4B -and $chk[2] -eq 0x03 -and $chk[3] -eq 0x04) {
                $pkAbs = $approx
            }
        } finally { $fs.Close() }
    }

    # 如果数学推导未直接命中，在附近 ±128KB 窗口内精搜
    if ($pkAbs -lt 0 -and $approx -ge 0) {
        $winStart = [Math]::Max([long]0, $approx - 131072)
        $winEnd   = [Math]::Min([long]$len, $approx + 131072 + 4)
        $winLen   = [int]($winEnd - $winStart)
        if ($winLen -gt 4) {
            $fs = [System.IO.File]::OpenRead($File)
            try {
                $fs.Seek($winStart, [System.IO.SeekOrigin]::Begin) | Out-Null
                $win = New-Object byte[] $winLen
                $fs.Read($win, 0, $winLen) | Out-Null
                for ($i = 0; $i -le $winLen - 4; $i++) {
                    if ($win[$i] -eq 0x50 -and $win[$i+1] -eq 0x4B -and $win[$i+2] -eq 0x03 -and $win[$i+3] -eq 0x04) {
                        $pkAbs = $winStart + $i
                        break
                    }
                }
            } finally { $fs.Close() }
        }
    }
    if ($pkAbs -lt 0) { return 'none' }

    # 3) 截取从 $pkAbs 到 $eocdEnd 生成副本，再用解压引擎解压
    $tmpPath = Join-Path ([IO.Path]::GetTempPath()) ('AutoExtract_{0}_embedded.zip' -f [guid]::NewGuid().ToString('N'))
    $created = $false
    try {
        $fs = [System.IO.File]::OpenRead($File)
        try {
            $out = [IO.File]::Open($tmpPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            $created = $true
        } catch { $fs.Dispose(); throw }
        try {
            $fs.Seek($pkAbs, [System.IO.SeekOrigin]::Begin) | Out-Null
            $copyLen = if ($eocdEnd -gt $pkAbs -and $eocdEnd -le $len) { $eocdEnd - $pkAbs } else { $len - $pkAbs }
            $buf = New-Object byte[] (8MB)
            $rem = $copyLen
            while ($rem -gt 0) {
                $toRead = [int][Math]::Min([long]$rem, [long]$buf.Length)
                $read = $fs.Read($buf, 0, $toRead)
                if ($read -le 0) { break }
                $out.Write($buf, 0, $read)
                $rem -= $read
            }
            $out.Flush()
        } finally { $out.Close(); $fs.Close() }

        $r = Invoke-Extract -File $tmpPath -OutDir $OutDir -Pass $Pass

        if ($r -eq 'ok') { return @{ Result = 'ok'; Ext = '.zip' } }
        if ($r -eq 'wrongpass') { return @{ Result = 'wrongpass'; Ext = '.zip' } }
        if ($r -eq 'timeout') { return @{ Result = 'timeout'; Ext = '.zip' } }
        return 'none'
    } finally {
        if ($created) { Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue }
    }
}

# ---------- 分卷改名重试 ----------
# 场景：分卷压缩包的卷1 被资源站改坏名字（如 "xxx.7z(删掉" 丢了 .001 后缀，
# 或 "xxx.7z(删掉.001" 前缀与兄弟卷 "xxx.7z.002" 不一致），7z 无法识别为同一分卷。
# 检测到同目录存在后续卷（.002/.003/.z02/.part2 等）时，以兄弟卷名为标准前缀，
# 把卷1 复制成"标准前缀 + .001"再解压（7z 自动找同目录的后续卷组成完整分卷）。
# 返回: @{Result=ok;Ext=...} | @{Result=wrongpass} | 'none'(未命中分卷场景)
function Get-VolumeParts {
    param([string]$Name)
    if ($Name -notmatch '^(?<base>.+?)\.(?:(?<n>\d{3})(?!\d)|z(?<z>\d{2})|part(?<r>\d+)\.rar)(?<tail>.*)$') { return }
    $kind = if ($matches.n) { 'n' } elseif ($matches.z) { 'z' } else { 'r' }
    $num = [int]$matches[$kind]
    $stem = $matches.base
    $tail = $matches.tail
    $clean = $Name.Substring(0, $Name.Length - $tail.Length)
    [pscustomobject]@{ Stem=$stem; Kind=$kind; Number=$num; Tail=$tail; Clean=$clean }
}

function Get-VolumeSet {
    param([string]$File, [string]$Directory, [switch]$Exact)
    $name = Split-Path -Leaf $File
    $first = Get-VolumeParts $name
    if ($first -and $first.Number -ne 1) { return }
    $stem = if ($first) { $first.Stem } else { $name }
    $key = $stem -replace '\.(zip|7z|rar)(?:[（(].*)?$',''
    $groups = @{}
    foreach ($item in Get-ChildItem -LiteralPath $Directory -File -Force -ErrorAction SilentlyContinue) {
        if ($item.FullName -eq $File) { continue }
        $part = Get-VolumeParts $item.Name
        if (!$part -or ($first -and $part.Kind -ne $first.Kind)) { continue }
        if ($part.Stem -ne $stem -and ($Exact -or ($part.Stem -replace '\.(zip|7z|rar)$','') -ne $key)) { continue }
        if ($first -and $part.Tail -and $part.Tail -ne $first.Tail) { continue }
        $id = $part.Kind + ':' + $part.Stem
        if (!$groups.ContainsKey($id)) { $groups[$id] = @{} }
        $set = $groups[$id]
        if ($set.ContainsKey($part.Number)) { $set[0] = $true }
        $set[$part.Number] = $item
    }
    if ($first -and $groups.ContainsKey($first.Kind + ':' + $stem)) {
        $set = $groups[$first.Kind + ':' + $stem]
    } elseif ($groups.Count -eq 1) { $set = @($groups.Values)[0] }
    else { return }
    if ($set.ContainsKey(0) -or $set.ContainsKey(1)) { return }
    for ($n=2; $set.ContainsKey($n); $n++) { $set[$n] }
}

function Try-VolumeRename {
    param([string]$File, [string]$OutDir, [string]$Pass)
    $baseDir = Split-Path -Parent $File
    $name = Split-Path -Leaf $File
    $first = Get-VolumeParts $name
    if (!$first -and $name -match '\.(rar|zip|7z|tar|gz|bz2|xz)$') { return 'none' }
    $siblings = @(Get-VolumeSet -File $File -Directory $baseDir)
    if (!$siblings.Count) { return 'none' }
    $second = Get-VolumeParts $siblings[0].Name
    if ($second.Kind -eq 'r' -and $second.Clean -notmatch '\.part2\.rar$') { return 'none' }
    $copyName = $second.Clean -replace '\.002$','.001' -replace '\.z02$','.z01' -replace '\.part2\.rar$','.part1.rar'
    if ($copyName -eq $name -and !@($siblings | Where-Object { (Get-VolumeParts $_.Name).Tail }).Count) { return 'none' }
    # 临时组卷只写入独立目录，绝不替换原始分卷。
    $stage = Get-WorkDir -File $File
    try {
        $copyPath = Join-Path $stage $copyName
        [IO.File]::Copy($File, $copyPath, $false)
        foreach ($sv in $siblings) {
            
            $part = Get-VolumeParts $sv.Name
            [IO.File]::Copy($sv.FullName, (Join-Path $stage $part.Clean), $false)
        }
        $r = Invoke-Extract -File $copyPath -OutDir $OutDir -Pass $Pass
    } finally {
        Remove-DirSafely -Path $stage
    }
    if ($r -in @('ok','wrongpass','timeout','canceled')) { return @{ Result=$r; Ext=[IO.Path]::GetExtension($copyName) } }
    return 'none'
}

# ---------- 批量：判断文件是否值得尝试解压 ----------
# 返回: $true = 尝试；$false = 跳过
function Should-TryFile {
    param([string]$Name, [bool]$ForceAll)
    if ($Name -match '\.part(\d+)\.rar$' -and [int]$matches[1] -gt 1) { return $false }
    $ext = [System.IO.Path]::GetExtension($Name).ToLowerInvariant()
    if ($ext -in $script:ArchiveExts -or $ext -eq '') { return $true }   # 已知压缩格式 / 无扩展名
    # 文件名含分卷特征（.001/.z01/.part1 等，允许带伪装后缀如 .001.pdf 或 .001删除）→ 强制尝试：
    # 资源站常给分卷追加媒体扩展名或汉字伪装后缀，不能因伪装而跳过
    # 但分卷"后续卷"（.002+）跳过——卷1 处理时会同目录组卷，无需单独处理（避免误报失败）
    if ($Name -match '(\.0\d{2}|\.z\d{2}|\.part\d+\.rar).*$') {
        $volNum = 0
        if ($Name -match '\.0(\d{2})(.*)$') { $volNum = [int]$matches[1] }
        elseif ($Name -match '\.z(\d{2})(.*)$') { $volNum = [int]$matches[1] }
        elseif ($Name -match '\.part(\d+)\.rar(.*)$') { $volNum = [int]$matches[1] }
        if ($volNum -gt 1) { return $false }   # 后续卷，交给卷1 组卷处理
        return $true
    }
    if ($ForceAll) {
        # -All：对"可疑"扩展名做内容探测（能认出伪装扩展名的压缩包），
        # 但明确非压缩的媒体/文本/图片/代码/字体等类型不浪费探测
        $definitelyNot = @(
            '.txt','.md','.log','.json','.xml','.ini','.cfg','.csv','.pdf','.doc','.docx','.xls','.xlsx','.ppt','.pptx',
            '.jpg','.jpeg','.png','.gif','.webp','.bmp','.ico','.svg','.heic',
            '.mp3','.wav','.flac','.m4a','.aac','.ogg',
            '.mp4','.mkv','.avi','.mov','.flv','.webm','.wmv','.ts','.m4v',
            '.exe','.dll','.msi','.sys',
            '.py','.js','.ts','.html','.css','.java','.c','.cpp','.go','.rs','.sh','.bat','.ps1',
            '.ttf','.otf','.woff','.woff2'
        )
        if ($ext -in $definitelyNot) { return $false }
        return $true
    }
    return $false
}

# ---------- 提升目录内容到目标目录（合并，含子目录） ----------
# 用 robocopy 的 /MOVE 合并移动，避免 Move-Item 目录合并问题；robocopy 退出码 0-7 均视为成功
function Move-DirContents {
    param([string]$Source, [string]$Dest)
    if (-not (Test-Path -LiteralPath $Source -PathType Container)) { throw "工作目录不存在: $Source" }
    New-Item -ItemType Directory -Path $Dest -Force -ErrorAction Stop | Out-Null
    $robocopyExe = Join-Path $env:SystemRoot 'System32\robocopy.exe'
    if (-not (Test-Path -LiteralPath $robocopyExe)) { $robocopyExe = 'robocopy.exe' }
    $res = Invoke-ProcessWatched -FileName $robocopyExe -ArgList @($Source, $Dest, '/E', '/MOVE', '/R:2', '/W:1', '/NFL', '/NDL', '/NJH', '/NJS', '/NC', '/NS', '/NP') -OutDir $Dest -TimeoutSec $StallTimeoutSec
    if ($res.Status -eq 'timeout') {
        Write-Host ("警告: robocopy 移动内容超时（连续 {0} 秒无进展），已终止" -f $StallTimeoutSec) -ForegroundColor Red
        $script:CurrentArchiveTimedOut = $true
        return
    }
    # robocopy: 0-7 正常（0无文件,1成功复制,2多余,3,4不匹配,5,6,7），8+ 才是错误
    $rc = $res.ExitCode
    if ($res.Status -ne 'exited' -or $null -eq $rc -or $rc -lt 0 -or $rc -ge 8) {
        throw "robocopy 移动失败 (代码 $rc)，未转移文件保留在 $Source，目标目录 $Dest"
    }
    Remove-EmptyDirs -Path $Source
    Remove-EmptyDirs -Path $Dest
}

# ---------- 递归删除空目录（不删根） ----------
function Remove-EmptyDirs {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    # 自底向上删除空目录
    $dirs = @(Get-ChildItem -LiteralPath $Path -Directory -Recurse -Force -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending)
    foreach ($d in $dirs) {
        if (@(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue).Count -eq 0) {
            Remove-Item -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue
        }
    }
}

# ---------- 获取解压目标独立子文件夹（同名，已存在时递增序号） ----------
function Get-TargetExtractDir {
    param([string]$FilePath)
    $dir = Split-Path -Parent $FilePath
    $name = Split-Path -Leaf $FilePath
    # 剥离伪装尾缀、分卷号及已知压缩后缀
    $baseName = $name -replace '\.(0\d{2}|z\d{2}|part\d+\.rar).*$', '' `
                      -replace '(\.zip|\.7z|\.rar|\.tar|\.gz|\.bz2|\.xz).*$', ''
    # 若本身有媒体等普通扩展名（如 fake.mp4 伪装包），也应去掉主扩展名
    $ext = [System.IO.Path]::GetExtension($baseName)
    if ($baseName -eq $name -and $ext -and $baseName.Length -gt $ext.Length) {
        $baseName = [System.IO.Path]::GetFileNameWithoutExtension($baseName)
    }
    if ([string]::IsNullOrWhiteSpace($baseName)) { $baseName = [System.IO.Path]::GetFileNameWithoutExtension($name) }

    $targetDir = Join-Path $dir $baseName
    # 必须检查是否与【现有目录】冲突，或者与【同名文件】冲突
    if (-not (Test-Path -LiteralPath $targetDir)) {
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        return $targetDir
    }
    # 若同名目录已存在但内部为空（如之前解压中断或失败遗留的空文件夹），直接复用
    if ((Test-Path -LiteralPath $targetDir -PathType Container) -and
        @(Get-ChildItem -LiteralPath $targetDir -Force -ErrorAction SilentlyContinue).Count -eq 0) {
        return $targetDir
    }
    # 若存在且已有内容，新建递增序号文件夹
    $i = 1
    while (Test-Path -LiteralPath ("{0}_{1}" -f $targetDir, $i)) {
        $next = "{0}_{1}" -f $targetDir, $i
        if ((Test-Path -LiteralPath $next -PathType Container) -and
            @(Get-ChildItem -LiteralPath $next -Force -ErrorAction SilentlyContinue).Count -eq 0) {
            return $next
        }
        $i++
    }
    $targetDir = ("{0}_{1}" -f $targetDir, $i)
    New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
    return $targetDir
}

# ---------- 复制分卷兄弟卷到目标目录 ----------
# 分卷压缩包的所有卷必须在同一目录，7z 才能组成完整分卷解压。
# 嵌套场景：卷1 在临时 workDir，兄弟卷（.002/.003/.z02/part2）可能在原始目录（RootDir），
# 需要把兄弟卷复制到卷1 所在目录，否则 7z 把卷1 当独立包只解出残缺数据。
# 返回: 复制的兄弟卷数量
function Copy-SiblingVolumes {
    param([string]$File, [string]$RootDir)
    $dir = Split-Path -Parent $File
    if (!$RootDir -or $RootDir -eq $dir -or (Get-VolumeParts (Split-Path -Leaf $File)).Number -ne 1) { return 0 }
    $count = 0
    foreach ($sv in @(Get-VolumeSet -File $File -Directory $RootDir -Exact)) {
        $dest = Join-Path $dir $sv.Name
        if (!(Test-Path -LiteralPath $dest)) {
            [IO.File]::Copy($sv.FullName, $dest, $false)
            $count++
        }
    }
    return $count
}

# ---------- 嵌套解压：扫描目录中解压产物里的压缩包并递归解压 ----------
# 产物中的中间压缩包解压后自动删除；最终内容由调用方提升到 RootDir
# 返回: 成功处理的压缩包数量
function Expand-Nested {
    param([string]$Dir, [int]$Depth, [string]$RootDir)
    $found = 0
    # 扫描根 $Dir 本身可能是 AutoExtract_work_xxx（上层工作目录），必须扫描它的文件；
    # 但 $Dir 内部的嵌套层临时目录（子目录名为 AutoExtract_work_*）会被排除——
    # 它们在处理过程中被创建/删除，扫描到会对已删除路径报错刷屏，且把临时产物当嵌套包误处理。
    $subDirs = @(Get-ChildItem -LiteralPath $Dir -Directory -Recurse -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notmatch '^AutoExtract_work_' })
    $items = @(Get-ChildItem -LiteralPath $Dir -File -Force -ErrorAction SilentlyContinue)
    foreach ($sd in $subDirs) {
        $items += @(Get-ChildItem -LiteralPath $sd.FullName -File -Force -ErrorAction SilentlyContinue)
    }
    foreach ($it in $items) {
        if ($script:StopRequested) { break }
        # 快照里的文件可能已被前一次嵌套处理删除（临时目录随处理完成清理），跳过即可
        if (-not (Test-Path -LiteralPath $it.FullName)) { continue }
        $ext = [System.IO.Path]::GetExtension($it.Name).ToLowerInvariant()

        # 分卷卷1：先把兄弟卷复制到同一目录（workDir 缺卷时从 RootDir 复制），
        # 保证 7z 能组成完整分卷。注意：只复制到 workDir，绝不删除原始文件。
        # $null = 捕获返回值，避免泄漏进函数输出流（否则 $found 变数组）
        $null = Copy-SiblingVolumes -File $it.FullName -RootDir $RootDir
        # 分卷卷1（.001 等）即使 Test-IsArchiveByContent 失败也要尝试：
        # 前缀被改坏时 7z 探测会失败，但 Try-VolumeRename 能通过改名组卷
        $extL = [System.IO.Path]::GetExtension($it.Name).ToLowerInvariant()
        $isVolFirst = ($extL -in @('.001','.z01','.part1.rar')) -or ($it.Name -match '\.(001|z01|part1\.rar)')
        if ($isVolFirst -or (Test-IsArchiveByContent -File $it.FullName)) {
            # 超大嵌套包提示（>2GB），避免无感知长时间等待
            if ($it.Length -gt 2GB) {
                Write-Host ("  嵌套包较大 ({0} GB)，解压可能较慢，请耐心等待…" -f [math]::Round($it.Length/1GB,1)) -ForegroundColor Yellow
            }
            $removed = @($it.FullName)
            if ($isVolFirst) {
                $removed += @(Get-VolumeSet -File $it.FullName -Directory $it.DirectoryName | ForEach-Object { $_.FullName })
            }
            $subOk = Expand-OneFile -File $it.FullName -Depth ($Depth + 1) -RootDir $RootDir
            if ($script:CurrentArchiveTimedOut) { break }
            if ($subOk) {
                $found++
                foreach ($rf in $removed) {
                    Remove-Item -LiteralPath $rf -Force -ErrorAction SilentlyContinue
                    Write-Host ("  已删除中间压缩包: {0}" -f (Split-Path -Leaf $rf)) -ForegroundColor DarkGray
                }
            }
        }
    }
    return $found
}

# ---------- 处理单个文件 ----------
function Expand-OneFile {
    param([string]$File, [int]$Depth = 1, [string]$RootDir = '')
    # 嵌套失败向最外层传播，保留工作目录并继续批量队列。
    try {
    if ($script:StopRequested) { return $false }
    if ($Depth -eq 1) { $script:CurrentArchiveTimedOut = $false }
    $indent = '  ' * ([Math]::Max(0, $Depth - 1))
    $fileName = Split-Path -Leaf $File
    $baseDir  = Split-Path -Parent $File

    # RootDir = 最终输出目录。顶层（Depth 1）未指定时，创建与最外层压缩包同名的专属子文件夹（已存在则递增编号）
    $rootOwned = $false
    if ([string]::IsNullOrEmpty($RootDir)) {
        if ($Depth -eq 1) {
            $RootDir = Get-TargetExtractDir -FilePath $File
            $rootOwned = $true
        } else {
            $RootDir = $baseDir
        }
    }

    # 解压到工作目录（与源文件同盘），成功后内容提升到 RootDir（保证中间失败不污染目标目录）
    $workDir = Get-WorkDir -File $File

    # 统一失败收尾：删临时工作目录；顶层超时则整包清理未完成输出目录，普通失败若目录为空也清理
    $cleanupFailed = {
        param([bool]$TimedOut)
        Remove-DirSafely -Path $workDir
        if ($Depth -eq 1 -and $rootOwned -and $RootDir) {
            if ($TimedOut -or -not (Test-DirHasContent -Path $RootDir)) {
                Remove-DirSafely -Path $RootDir
            }
        }
    }

    Write-Host ("{0}处理: {1}" -f $indent, $fileName) -ForegroundColor Cyan

    # 1) 分卷卷1 特殊处理：直接解压会被 7z 当独立包（只解出残缺数据）而误判成功。
    #    必须先 Try-VolumeRename（重命名使前缀与兄弟卷一致），7z 才能组成完整分卷。
    $ext0 = [System.IO.Path]::GetExtension($fileName).ToLowerInvariant()
    $isVolFirst = ($ext0 -in @('.001','.z01','.part1.rar')) -or ($fileName -match '\.(001|z01|part1\.rar)')
    $r = $null
    $volHandled = $false
    if ($isVolFirst) {
        $sibChk = Get-ChildItem -LiteralPath $baseDir -File -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ne $fileName -and $_.Name -match '(\.0\d{2}|\.z\d{2}|\.part\d+\.rar)' } |
            Select-Object -First 1
        if ($sibChk) {
            Write-Host ("{0}  分卷卷1，尝试组卷解压…" -f $indent) -ForegroundColor DarkGray
            $vr = Try-VolumeRename -File $File -OutDir $workDir -Pass $script:AutoPass
            if ($vr -is [hashtable] -and $vr.Result -eq 'ok') {
                $nested = 0
                if ($Depth -lt $MaxDepth) {
                    $nested = Expand-Nested -Dir $workDir -Depth $Depth -RootDir $RootDir
                }
                if ($script:CurrentArchiveTimedOut) {
                    & $cleanupFailed $true
                    Write-Host ("{0}  解压超时卡死，已清理半成品并跳过" -f $indent) -ForegroundColor Red
                    return $false
                }
                Move-DirContents -Source $workDir -Dest $RootDir
                if ($script:CurrentArchiveTimedOut) {
                    & $cleanupFailed $true
                    return $false
                }
                Remove-DirSafely -Path $workDir
                if ($Depth -eq 1) {
                    Write-Host ("{0}  OK 解压完成 → {1}" -f $indent, $RootDir) -ForegroundColor Green
                } else {
                    Write-Host ("{0}  OK 解压完成（已并入 {1}）" -f $indent, $RootDir) -ForegroundColor Green
                }
                if ($nested -gt 0) {
                    Write-Host ("{0}  嵌套: 继续解压了 {1} 个压缩包" -f $indent, $nested) -ForegroundColor DarkGray
                }
                return $true
            }
            if ($vr -is [hashtable] -and $vr.Result -eq 'timeout') {
                $script:CurrentArchiveTimedOut = $true
                & $cleanupFailed $true
                return $false
            }
            if ($vr -is [hashtable] -and $vr.Result -eq 'wrongpass') {
                $r = 'wrongpass'
                $volHandled = $true
            }
        }
        if (-not $volHandled) {
            $r = Invoke-Extract -File $File -OutDir $workDir -Pass $script:AutoPass
        }
    } else {
        $r = Invoke-Extract -File $File -OutDir $workDir -Pass $script:AutoPass
    }

    if ($r -eq 'timeout') {
        $script:CurrentArchiveTimedOut = $true
        & $cleanupFailed $true
        return $false
    }

    # 2) 常规解压成功
    if ($r -eq 'ok') {
        $nested = 0
        if ($Depth -lt $MaxDepth) {
            $nested = Expand-Nested -Dir $workDir -Depth $Depth -RootDir $RootDir
        }
        if ($script:CurrentArchiveTimedOut) {
            & $cleanupFailed $true
            Write-Host ("{0}  解压超时卡死，已清理半成品并跳过" -f $indent) -ForegroundColor Red
            return $false
        }
        # 3) 剩余内容（含普通文件）提升到 RootDir（原始压缩包所在层）
        Move-DirContents -Source $workDir -Dest $RootDir
        if ($script:CurrentArchiveTimedOut) {
            & $cleanupFailed $true
            return $false
        }
        Remove-DirSafely -Path $workDir

        if ($Depth -eq 1) {
            Write-Host ("{0}  OK 解压完成 → {1}" -f $indent, $RootDir) -ForegroundColor Green
        } else {
            Write-Host ("{0}  OK 解压完成（已并入 {1}）" -f $indent, $RootDir) -ForegroundColor Green
        }
        if ($nested -gt 0) {
            Write-Host ("{0}  嵌套: 继续解压了 {1} 个压缩包" -f $indent, $nested) -ForegroundColor DarkGray
        }
        return $true
    }

    # 3) 密码问题 → 提示输入
    if ($r -eq 'wrongpass') {
        # 顶层且给了死密码参数 → 直接跳过；嵌套层（Depth>1）密码可能不同，始终给重输机会
        if ($script:PassFromParam -and $Depth -eq 1) {
            Write-Host ("{0}  密码错误（参数密码无效），跳过" -f $indent) -ForegroundColor Red
            & $cleanupFailed $false
            return $false
        }
        if ($Depth -gt 1) {
            Write-Host ("{0}  该层密码与之前不同，请重新输入" -f $indent) -ForegroundColor Yellow
        }
        $script:AutoPass = Read-Secret -Prompt "  该文件需要密码"
        $r = Invoke-Extract -File $File -OutDir $workDir -Pass $script:AutoPass
        if ($r -eq 'timeout') {
            $script:CurrentArchiveTimedOut = $true
            & $cleanupFailed $true
            return $false
        }
        if ($r -eq 'ok') {
            $nested = 0
            if ($Depth -lt $MaxDepth) {
                $nested = Expand-Nested -Dir $workDir -Depth $Depth -RootDir $RootDir
            }
            if ($script:CurrentArchiveTimedOut) {
                & $cleanupFailed $true
                return $false
            }
            Move-DirContents -Source $workDir -Dest $RootDir
            if ($script:CurrentArchiveTimedOut) {
                & $cleanupFailed $true
                return $false
            }
            Remove-DirSafely -Path $workDir
            if ($Depth -eq 1) {
                Write-Host ("{0}  OK 解压完成 → {1}" -f $indent, $RootDir) -ForegroundColor Green
            } else {
                Write-Host ("{0}  OK 解压完成（已并入 {1}）" -f $indent, $RootDir) -ForegroundColor Green
            }
            if ($nested -gt 0) {
                Write-Host ("{0}  嵌套: 继续解压了 {1} 个压缩包" -f $indent, $nested) -ForegroundColor DarkGray
            }
            return $true
        }
    }

    # 4) 不是标准压缩包 / 无法识别
    if ($r -eq 'notarchive' -or $r -eq 'error') {
        # 4a) 分卷改名重试：卷1 缺 .001 后缀的分卷包（同目录有 .002 等）
        $volR = Try-VolumeRename -File $File -OutDir $workDir -Pass $script:AutoPass
        if ($volR -is [hashtable] -and $volR.Result -eq 'timeout') {
            $script:CurrentArchiveTimedOut = $true
            & $cleanupFailed $true
            return $false
        }
        if ($volR -eq 'ok' -or ($volR -is [hashtable] -and $volR.Result -eq 'ok')) {
            $volExt = if ($volR -is [hashtable]) { $volR.Ext } else { '.001' }
            $nested = 0
            if ($Depth -lt $MaxDepth) {
                $nested = Expand-Nested -Dir $workDir -Depth $Depth -RootDir $RootDir
            }
            if ($script:CurrentArchiveTimedOut) { & $cleanupFailed $true; return $false }
            Move-DirContents -Source $workDir -Dest $RootDir
            if ($script:CurrentArchiveTimedOut) { & $cleanupFailed $true; return $false }
            Remove-DirSafely -Path $workDir
            Write-Host ("{0}  OK 识别为分卷压缩包（{1}），解压完成 → {2}" -f $indent, $volExt, $RootDir) -ForegroundColor Green
            if ($nested -gt 0) {
                Write-Host ("{0}  嵌套: 继续解压了 {1} 个压缩包" -f $indent, $nested) -ForegroundColor DarkGray
            }
            return $true
        }
        if ($volR -is [hashtable] -and $volR.Result -eq 'wrongpass' -and (-not $script:PassFromParam -or $Depth -gt 1)) {
            if ($Depth -gt 1) {
                Write-Host ("{0}  该层密码与之前不同，请重新输入" -f $indent) -ForegroundColor Yellow
            }
            $script:AutoPass = Read-Secret -Prompt "  该文件需要密码"
            $volR2 = Try-VolumeRename -File $File -OutDir $workDir -Pass $script:AutoPass
            if ($volR2 -is [hashtable] -and $volR2.Result -eq 'timeout') { $script:CurrentArchiveTimedOut = $true; & $cleanupFailed $true; return $false }
            if ($volR2 -is [hashtable] -and $volR2.Result -eq 'ok') {
                $nested = 0
                if ($Depth -lt $MaxDepth) {
                    $nested = Expand-Nested -Dir $workDir -Depth $Depth -RootDir $RootDir
                }
                if ($script:CurrentArchiveTimedOut) { & $cleanupFailed $true; return $false }
                Move-DirContents -Source $workDir -Dest $RootDir
                if ($script:CurrentArchiveTimedOut) { & $cleanupFailed $true; return $false }
                Remove-DirSafely -Path $workDir
                Write-Host ("{0}  OK 识别为分卷压缩包（{1}），解压完成 → {2}" -f $indent, $volR2.Ext, $RootDir) -ForegroundColor Green
                return $true
            }
        }

        $needRenameRetry = (-not $script:SevenZip -and -not $script:RarTool)

        # 4b) 嵌入式 zip 检测：文件头是媒体格式但尾部嵌入了 zip 数据（资源站拼接包）
        $embR = Try-EmbeddedZip -File $File -OutDir $workDir -Pass $script:AutoPass
        if ($embR -is [hashtable] -and $embR.Result -eq 'timeout') {
            $script:CurrentArchiveTimedOut = $true
            & $cleanupFailed $true
            return $false
        }
        if ($embR -is [hashtable] -and $embR.Result -eq 'ok') {
            Write-Host ("{0}  检测到文件尾部嵌入压缩数据，已截取解压…" -f $indent) -ForegroundColor DarkGray
            $nested = 0
            if ($Depth -lt $MaxDepth) {
                $nested = Expand-Nested -Dir $workDir -Depth $Depth -RootDir $RootDir
            }
            if ($script:CurrentArchiveTimedOut) { & $cleanupFailed $true; return $false }
            Move-DirContents -Source $workDir -Dest $RootDir
            if ($script:CurrentArchiveTimedOut) { & $cleanupFailed $true; return $false }
            Remove-DirSafely -Path $workDir
            Write-Host ("{0}  OK 识别为嵌入式压缩包，解压完成 → {1}" -f $indent, $RootDir) -ForegroundColor Green
            if ($nested -gt 0) {
                Write-Host ("{0}  嵌套: 继续解压了 {1} 个压缩包" -f $indent, $nested) -ForegroundColor DarkGray
            }
            return $true
        }
        if ($embR -is [hashtable] -and $embR.Result -eq 'wrongpass') {
            if ($script:PassFromParam -and $Depth -eq 1) {
                Write-Host ("{0}  密码错误（参数密码无效），跳过" -f $indent) -ForegroundColor Red
                & $cleanupFailed $false
                return $false
            }
            if ($Depth -gt 1) {
                Write-Host ("{0}  该层密码与之前不同，请重新输入" -f $indent) -ForegroundColor Yellow
            }
            $script:AutoPass = Read-Secret -Prompt "  该文件需要密码"
            $embR2 = Try-EmbeddedZip -File $File -OutDir $workDir -Pass $script:AutoPass
            if ($embR2 -is [hashtable] -and $embR2.Result -eq 'timeout') { $script:CurrentArchiveTimedOut = $true; & $cleanupFailed $true; return $false }
            if ($embR2 -is [hashtable] -and $embR2.Result -eq 'ok') {
                Write-Host ("{0}  检测到文件尾部嵌入压缩数据，已截取解压…" -f $indent) -ForegroundColor DarkGray
                $nested = 0
                if ($Depth -lt $MaxDepth) {
                    $nested = Expand-Nested -Dir $workDir -Depth $Depth -RootDir $RootDir
                }
                if ($script:CurrentArchiveTimedOut) { & $cleanupFailed $true; return $false }
                Move-DirContents -Source $workDir -Dest $RootDir
                if ($script:CurrentArchiveTimedOut) { & $cleanupFailed $true; return $false }
                Remove-DirSafely -Path $workDir
                Write-Host ("{0}  OK 识别为嵌入式压缩包，解压完成 → {1}" -f $indent, $RootDir) -ForegroundColor Green
                if ($nested -gt 0) {
                    Write-Host ("{0}  嵌套: 继续解压了 {1} 个压缩包" -f $indent, $nested) -ForegroundColor DarkGray
                }
                return $true
            }
        }

        # 若分卷识别出是加密包但密码不对（且不给重输），明确提示密码错误而非"非压缩包"
        $volWasWrongPass = ($volR -is [hashtable] -and $volR.Result -eq 'wrongpass')
        if ($volWasWrongPass -and $script:PassFromParam) {
            Write-Host ("{0}  密码错误（参数密码无效），跳过" -f $indent) -ForegroundColor Red
            & $cleanupFailed $false
            return $false
        }
        if ($needRenameRetry) {
            Write-Host ("{0}  不是标准压缩包，尝试改扩展名重试…" -f $indent) -ForegroundColor DarkGray
            $rr = Invoke-RenameRetry -File $File -OutDir $workDir -Pass $script:AutoPass
            if ($rr.Result -eq 'timeout') { $script:CurrentArchiveTimedOut = $true; & $cleanupFailed $true; return $false }
            if ($rr.Result -eq 'ok') {
                $nested = 0
                if ($Depth -lt $MaxDepth) {
                    $nested = Expand-Nested -Dir $workDir -Depth $Depth -RootDir $RootDir
                }
                if ($script:CurrentArchiveTimedOut) { & $cleanupFailed $true; return $false }
                Move-DirContents -Source $workDir -Dest $RootDir
                if ($script:CurrentArchiveTimedOut) { & $cleanupFailed $true; return $false }
                Remove-DirSafely -Path $workDir
                Write-Host ("{0}  OK 识别为 {1} 格式，解压完成 → {2}" -f $indent, $rr.Ext, $RootDir) -ForegroundColor Green
                if ($nested -gt 0) {
                    Write-Host ("{0}  嵌套: 继续解压了 {1} 个压缩包" -f $indent, $nested) -ForegroundColor DarkGray
                }
                return $true
            }
            if ($rr.Result -eq 'wrongpass' -and (-not $script:PassFromParam -or $Depth -gt 1)) {
                if ($Depth -gt 1) {
                    Write-Host ("{0}  该层密码与之前不同，请重新输入" -f $indent) -ForegroundColor Yellow
                }
                $script:AutoPass = Read-Secret -Prompt "  该文件需要密码"
                $rr2 = Invoke-RenameRetry -File $File -OutDir $workDir -Pass $script:AutoPass
                if ($rr2.Result -eq 'timeout') { $script:CurrentArchiveTimedOut = $true; & $cleanupFailed $true; return $false }
                if ($rr2.Result -eq 'ok') {
                    $nested = 0
                    if ($Depth -lt $MaxDepth) {
                        $nested = Expand-Nested -Dir $workDir -Depth $Depth -RootDir $RootDir
                    }
                    if ($script:CurrentArchiveTimedOut) { & $cleanupFailed $true; return $false }
                    Move-DirContents -Source $workDir -Dest $RootDir
                    if ($script:CurrentArchiveTimedOut) { & $cleanupFailed $true; return $false }
                    Remove-DirSafely -Path $workDir
                    Write-Host ("{0}  OK 识别为 {1} 格式，解压完成 → {2}" -f $indent, $rr2.Ext, $RootDir) -ForegroundColor Green
                    return $true
                }
            }
        } else {
            Write-Host ("{0}  非压缩包文件（已按内容识别确认）" -f $indent) -ForegroundColor DarkGray
        }
        Write-Host ("{0}  无法解压：不是可识别的压缩包，或密码错误" -f $indent) -ForegroundColor Red
        & $cleanupFailed $false
        return $false
    }

    # 其他错误（含密码仍然错误）
    Write-Host ("{0}  解压失败：{1}" -f $indent, $r) -ForegroundColor Red
    & $cleanupFailed $false
    return $false
    } catch {
        if ($Depth -gt 1) { throw }
        $detail = "处理失败: $File - $($_.Exception.Message)"
        if ($workDir) { $detail += "；工作目录: $workDir" }
        Write-Host $detail -ForegroundColor Red
        return $false
    }
}

# ---------- 主流程 ----------
Init-Engines -CustomEnginePath $EnginePath

if ($script:PrimaryEngine -eq 'winrar' -and $script:RarTool) {
    $fb = if ($script:SevenZip) { "（兜底: 7-Zip）" } else { "" }
    Write-Host "解压引擎: WinRAR ($script:RarTool)$fb" -ForegroundColor DarkGray
} elseif ($script:SevenZip) {
    $fb = if ($script:RarTool) { "（兜底: WinRAR）" } else { "" }
    Write-Host "解压引擎: 7-Zip ($script:SevenZip)$fb" -ForegroundColor DarkGray
} elseif ($script:RarTool) {
    Write-Host "解压引擎: WinRAR ($script:RarTool)" -ForegroundColor DarkGray
} else {
    Write-Host "============================================================" -ForegroundColor Yellow
    Write-Host "【重要提示】未检测到 7-Zip 或 WinRAR 解压引擎！" -ForegroundColor Red
    Write-Host "当前环境仅能解压无密码的标准 .zip 文件。" -ForegroundColor Yellow
    Write-Host "对于 .7z、.rar、分卷、加密包及伪装媒体包，必须依赖 7-Zip 或 WinRAR。" -ForegroundColor Yellow
    Write-Host "建议：" -ForegroundColor Yellow
    Write-Host "  1. 安装 7-Zip (推荐，https://www.7-zip.org/)" -ForegroundColor Yellow
    Write-Host "  2. 或使用 -EnginePath 参数手动指定 7z.exe / WinRAR.exe 路径" -ForegroundColor Yellow
    Write-Host "============================================================" -ForegroundColor Yellow
}

$script:AutoPass = $Password

if (-not $Paths -or $Paths.Count -eq 0) {
    $input2 = Read-Host "请把文件/文件夹拖入此窗口，或输入路径"
    if ([string]::IsNullOrWhiteSpace($input2)) {
        Write-Host "未提供任何目标，退出。" -ForegroundColor Yellow
        exit 1
    }
    $Paths = @($input2)
}

$okCount = 0; $failCount = 0
foreach ($p in $Paths) {
    $p = $p.Trim('"')
    if (-not (Test-Path -LiteralPath $p)) {
        Write-Host "路径不存在: $p" -ForegroundColor Red
        $failCount++
        continue
    }
    $item = Get-Item -LiteralPath $p
    if ($item.PSIsContainer) {
        # 批量模式：扫描文件夹中的压缩包（排除临时 AutoExtract_work_* 目录）
        if ($Recurse) {
            $files = @(Get-ChildItem -LiteralPath $p -File -Recurse -ErrorAction SilentlyContinue |
                Where-Object { $_.FullName -notmatch '\\AutoExtract_work_' })
        } else {
            $files = @(Get-ChildItem -LiteralPath $p -File -ErrorAction SilentlyContinue)
        }
        foreach ($f in $files) {
            if ($script:StopRequested) { break }
            # 默认按压缩扩展名/无扩展名筛选；-All 时对所有文件内容探测
            if (Should-TryFile -Name $f.Name -ForceAll $All) {
                if (Expand-OneFile -File $f.FullName) { $okCount++ } else { $failCount++ }
            }
        }
    } else {
        if (Expand-OneFile -File $item.FullName) { $okCount++ } else { $failCount++ }
    }
}

Write-Host ""
Write-Host ("完成：成功 {0} 个，失败 {1} 个" -f $okCount, $failCount) -ForegroundColor Green

# 完成提示音：成功播放上行双音，全部失败播放低音
try {
    if ($okCount -gt 0 -and $failCount -eq 0) {
        [Console]::Beep(880, 150); Start-Sleep -Milliseconds 80; [Console]::Beep(1320, 300)   # 成功上行双音
    } elseif ($okCount -gt 0) {
        [Console]::Beep(660, 150); Start-Sleep -Milliseconds 80; [Console]::Beep(990, 250)     # 部分成功
    } else {
        [Console]::Beep(220, 400)                                                              # 全部失败低音
    }
} catch {}
if ($failCount -gt 0) { exit 1 }
