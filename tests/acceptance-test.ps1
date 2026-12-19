#requires -Version 3.0
<#
.SYNOPSIS
    AutoExtract 验收测试套件：从头到尾跑一遍，验证是否达到预期效果。

.DESCRIPTION
    自动构造各种压缩包场景 → 调用 AutoExtract.ps1 处理 → 验证最终产物：
      - 解压出的文件存在且大小精确匹配
      - 原始输入文件必须保留（源文件保护）
      - 无 AutoExtract_work_* 残留、无中间包残留
    全部通过才算验收成功。以后改代码后跑一遍，防止回归。

.USAGE
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\acceptance-test.ps1
    可选参数：
      -ScriptPath  指定 AutoExtract.ps1 路径（默认 scripts\AutoExtract.ps1）
      -Verbose     显示每个场景的详细日志
#>
param(
    [string]$ScriptPath = (Join-Path $PSScriptRoot '..\scripts\AutoExtract.ps1'),
    [string]$SevenZip,
    [switch]$Verbose
)

$ErrorActionPreference = 'Continue'
$passCount = 0
$failCount = 0
$results = @()

if (!$SevenZip) { $SevenZip = (Get-Command 7z.exe -ErrorAction SilentlyContinue).Source }
if (!$SevenZip) { $SevenZip = Join-Path $env:ProgramFiles '7-Zip\7z.exe' }
if (!(Test-Path -LiteralPath $SevenZip -PathType Leaf)) { throw '请通过 -SevenZip 指定 7z.exe 路径' }
# 测试根目录（临时）
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("AutoExtract_Accept_{0}" -f ([guid]::NewGuid().ToString('N')))
New-Item -ItemType Directory -Path $testRoot -Force | Out-Null

function Write-Result {
    param([string]$Name, [bool]$Ok, [string]$Detail = '')
    $script:results += [pscustomobject]@{ Name = $Name; Ok = $Ok; Detail = $Detail }
    if ($Ok) { $script:passCount++ } else { $script:failCount++ }
    if ($Ok) {
        Write-Host ("  [PASS] {0}" -f $Name) -ForegroundColor Green
    } else {
        Write-Host ("  [FAIL] {0}  ← {1}" -f $Name, $Detail) -ForegroundColor Red
    }
}

function Invoke-AutoExtract {
    param([string]$Target, [string]$Password = '', [int]$MaxDepth = 5)
    if ($Verbose) {
        Write-Host ("    >>> AutoExtract: {0} (pw='{1}', depth={2})" -f (Split-Path $Target -Leaf), $Password, $MaxDepth) -ForegroundColor DarkGray
    }
    $args = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath)
    $ps = @('-Paths', "`"$Target`"")
    if ($Password) { $ps += '-Password'; $ps += "`"$Password`"" }
    $ps += '-MaxDepth'; $ps += "$MaxDepth"
    $output = & powershell @args @ps 2>&1 | Out-String
    if ($Verbose) { Write-Host ($output -replace "`n", "`n    ") -ForegroundColor DarkGray }
    return $output
}

# 断言辅助
function Test-FileExists {
    param([string]$Path, [long]$ExpectedSize = -1)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    if ($ExpectedSize -ge 0) {
        return ((Get-Item -LiteralPath $Path).Length -eq $ExpectedSize)
    }
    return $true
}

function Test-NoWorkDirs {
    param([string]$Dir)
    return @(Get-ChildItem -LiteralPath $Dir -Directory -Filter 'AutoExtract_work_*' -ErrorAction SilentlyContinue).Count -eq 0
}

# ---------- 场景准备辅助 ----------
function New-RandomFile {
    param([string]$Path, [int]$SizeMB)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    python -c "import os,random; random.seed(42); open(r'$Path','wb').write(bytes(random.getrandbits(8) for _ in range($SizeMB*1024*1024)))"
}

function New-SimpleZip {
    param([string]$ZipPath, [string]$FileContent, [string]$InnerName = 'content.txt', [string]$Password = '')
    $tmp = Join-Path (Split-Path -Parent $ZipPath) ('_z_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    Set-Content -Path (Join-Path $tmp $InnerName) -Value $FileContent -Encoding UTF8
    if ($Password) {
        & $SevenZip a -y -tzip ("-p{0}" -f $Password) $ZipPath (Join-Path $tmp $InnerName) | Out-Null
    } else {
        & $SevenZip a -y -tzip $ZipPath (Join-Path $tmp $InnerName) | Out-Null
    }
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# =========================================================
# 场景 1：普通 zip
# =========================================================
Write-Host "`n=== 场景 1: 普通 zip ===" -ForegroundColor Cyan
$s1 = Join-Path $testRoot 's1'; New-Item -ItemType Directory -Path $s1 -Force | Out-Null
New-SimpleZip -ZipPath (Join-Path $s1 'plain.zip') -FileContent 'PLAIN CONTENT'
$out1 = Invoke-AutoExtract -Target (Join-Path $s1 'plain.zip') -Password 'x'
Write-Result '解压到同名文件夹 plain\content.txt' (Test-FileExists (Join-Path $s1 'plain\content.txt'))
Write-Result '源文件保留' (Test-FileExists (Join-Path $s1 'plain.zip'))
Write-Result '无 work 残留' (Test-NoWorkDirs $s1)

# =========================================================
# 场景 2：加密 zip，正确密码
# =========================================================
Write-Host "`n=== 场景 2: 加密 zip（正确密码）===" -ForegroundColor Cyan
$s2 = Join-Path $testRoot 's2'; New-Item -ItemType Directory -Path $s2 -Force | Out-Null
New-SimpleZip -ZipPath (Join-Path $s2 'enc.zip') -FileContent 'SECRET DATA 12345' -Password 'pw123'
$out2 = Invoke-AutoExtract -Target (Join-Path $s2 'enc.zip') -Password 'pw123'
Write-Result '解压到同名文件夹 enc\content.txt' (Test-FileExists (Join-Path $s2 'enc\content.txt'))
Write-Result '源文件保留' (Test-FileExists (Join-Path $s2 'enc.zip'))

# =========================================================
# 场景 3：加密 zip，错误密码 → 必须明确失败
# =========================================================
Write-Host "`n=== 场景 3: 加密 zip（错误密码 → 应失败）===" -ForegroundColor Cyan
$s3 = Join-Path $testRoot 's3'; New-Item -ItemType Directory -Path $s3 -Force | Out-Null
New-SimpleZip -ZipPath (Join-Path $s3 'enc2.zip') -FileContent 'SHOULD NOT EXTRACT' -Password 'realpw'
$out3 = Invoke-AutoExtract -Target (Join-Path $s3 'enc2.zip') -Password 'wrongpw'
# 错误密码的判定：不依赖中文输出匹配（编码可能乱码），直接检查产物不存在 + 源保留
Write-Result '错误密码未解出文件' (-not (Test-FileExists (Join-Path $s3 'enc2\content.txt')))
Write-Result '源文件保留' (Test-FileExists (Join-Path $s3 'enc2.zip'))
# 无 work 残留（失败路径也会清理临时目录）
Write-Result '无 work 残留' (Test-NoWorkDirs $s3)

# =========================================================
# 场景 4：标准分卷（.001/.002 命名）
# =========================================================
Write-Host "`n=== 场景 4: 标准分卷 ===" -ForegroundColor Cyan
$s4 = Join-Path $testRoot 's4'; New-Item -ItemType Directory -Path $s4 -Force | Out-Null
New-RandomFile -Path (Join-Path $s4 'src\data.bin') -SizeMB 5
& $SevenZip a -v3m -tzip (Join-Path $s4 'vol.zip') (Join-Path $s4 'src\data.bin') | Out-Null
$out4 = Invoke-AutoExtract -Target (Join-Path $s4 'vol.zip.001') -Password 'x'
Write-Result '解出 vol\data.bin (5MB)' (Test-FileExists (Join-Path $s4 'vol\data.bin') 5242880)
Write-Result '分卷保留' ((Test-FileExists (Join-Path $s4 'vol.zip.001')) -and (Test-FileExists (Join-Path $s4 'vol.zip.002')))

# =========================================================
# 场景 5：分卷卷1 被改名破坏（去掉 .001 后缀）
# =========================================================
Write-Host "`n=== 场景 5: 分卷卷1 缺 .001 后缀 ===" -ForegroundColor Cyan
$s5 = Join-Path $testRoot 's5'; New-Item -ItemType Directory -Path $s5 -Force | Out-Null
New-RandomFile -Path (Join-Path $s5 'src\data.bin') -SizeMB 5
& $SevenZip a -v3m -tzip (Join-Path $s5 'vol.zip') (Join-Path $s5 'src\data.bin') | Out-Null
Rename-Item (Join-Path $s5 'vol.zip.001') -NewName 'vol.zip(删掉'
$out5 = Invoke-AutoExtract -Target (Join-Path $s5 'vol.zip(删掉') -Password 'x'
Write-Result '解出 vol\data.bin (5MB)' (Test-FileExists (Join-Path $s5 'vol\data.bin') 5242880)
Write-Result '卷1源文件保留' (Test-FileExists (Join-Path $s5 'vol.zip(删掉'))

# =========================================================
# 场景 6：分卷卷1 前缀不一致（code.zip(删掉.001 vs code.zip.002）
# =========================================================
Write-Host "`n=== 场景 6: 分卷卷1 前缀不一致 ===" -ForegroundColor Cyan
$s6 = Join-Path $testRoot 's6'; New-Item -ItemType Directory -Path $s6 -Force | Out-Null
New-RandomFile -Path (Join-Path $s6 'src\data.bin') -SizeMB 5
& $SevenZip a -v3m -tzip (Join-Path $s6 'code.zip') (Join-Path $s6 'src\data.bin') | Out-Null
Rename-Item (Join-Path $s6 'code.zip.001') -NewName 'code.zip(删掉.001'
$out6 = Invoke-AutoExtract -Target (Join-Path $s6 'code.zip(删掉.001') -Password 'x'
Write-Result '解出 code\data.bin (5MB)' (Test-FileExists (Join-Path $s6 'code\data.bin') 5242880)

# =========================================================
# 场景 7：多层嵌套（3 层套娃）
# 注意：素材放在独立子目录 _mat，不在 s7 根目录留多余输入文件
# =========================================================
Write-Host "`n=== 场景 7: 三层嵌套套娃 ===" -ForegroundColor Cyan
$s7 = Join-Path $testRoot 's7'; New-Item -ItemType Directory -Path $s7 -Force | Out-Null
$s7mat = Join-Path $s7 '_mat'; New-Item -ItemType Directory -Path $s7mat -Force | Out-Null
New-SimpleZip -ZipPath (Join-Path $s7mat 'inner.zip') -FileContent 'NESTED LEVEL 3' -InnerName 'deep.txt'
New-SimpleZip -ZipPath (Join-Path $s7mat 'mid.zip') -FileContent 'PLACEHOLDER' -InnerName 'inner.zip'
# 用真实 inner.zip 替换 mid 里的占位
$tmp7 = Join-Path $s7mat '_m'; New-Item -ItemType Directory -Path $tmp7 -Force | Out-Null
Copy-Item (Join-Path $s7mat 'inner.zip') (Join-Path $tmp7 'inner.zip')
Remove-Item (Join-Path $s7mat 'mid.zip') -Force
& $SevenZip a -y -tzip (Join-Path $s7mat 'mid.zip') (Join-Path $tmp7 'inner.zip') | Out-Null
Remove-Item $tmp7 -Recurse -Force
New-SimpleZip -ZipPath (Join-Path $s7mat 'outer.zip') -FileContent 'PLACEHOLDER' -InnerName 'mid.zip'
$tmp7b = Join-Path $s7mat '_o'; New-Item -ItemType Directory -Path $tmp7b -Force | Out-Null
Copy-Item (Join-Path $s7mat 'mid.zip') (Join-Path $tmp7b 'mid.zip')
Remove-Item (Join-Path $s7mat 'outer.zip') -Force
& $SevenZip a -y -tzip (Join-Path $s7mat 'outer.zip') (Join-Path $tmp7b 'mid.zip') | Out-Null
Remove-Item $tmp7b -Recurse -Force
# 只把 outer.zip 复制到 s7 根目录作为唯一输入
Copy-Item (Join-Path $s7mat 'outer.zip') (Join-Path $s7 'outer.zip') -Force
$out7 = Invoke-AutoExtract -Target (Join-Path $s7 'outer.zip') -Password 'x'
Write-Result '解出 outer\deep.txt' (Test-FileExists (Join-Path $s7 'outer\deep.txt'))
# 中间包检查：s7 根目录应只有 outer.zip（源）和 outer 目录
$s7left = @(Get-ChildItem -LiteralPath $s7 -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -notin @('outer.zip') })
Write-Result '中间包删除' ($s7left.Count -eq 0)
Write-Result '外层源文件保留' (Test-FileExists (Join-Path $s7 'outer.zip'))

# =========================================================
# 场景 8：伪装扩展名（.mp4 实为 zip）
# =========================================================
Write-Host "`n=== 场景 8: 伪装扩展名 (.mp4 实为 zip) ===" -ForegroundColor Cyan
$s8 = Join-Path $testRoot 's8'; New-Item -ItemType Directory -Path $s8 -Force | Out-Null
New-SimpleZip -ZipPath (Join-Path $s8 'fake.mp4') -FileContent 'DISGUISED ZIP CONTENT'
$out8 = Invoke-AutoExtract -Target (Join-Path $s8 'fake.mp4') -Password 'x'
Write-Result '解出 fake\content.txt' (Test-FileExists (Join-Path $s8 'fake\content.txt'))
Write-Result '伪装源文件保留' (Test-FileExists (Join-Path $s8 'fake.mp4'))

# =========================================================
# 场景 9：嵌套分卷（外层含分卷，处理后中间卷清理）
# =========================================================
Write-Host "`n=== 场景 9: 外层含分卷（嵌套）===" -ForegroundColor Cyan
$s9 = Join-Path $testRoot 's9'; New-Item -ItemType Directory -Path $s9 -Force | Out-Null
New-RandomFile -Path (Join-Path $s9 'src\vid.mp4') -SizeMB 4
& $SevenZip a -v3m -tzip -psamepass (Join-Path $s9 'code.zip') (Join-Path $s9 'src\vid.mp4') | Out-Null
Rename-Item (Join-Path $s9 'code.zip.001') -NewName 'code.zip(删掉.001'
# 动态收集实际分卷文件（避免 .003 硬编码）
$s9vols = @(Get-ChildItem -LiteralPath $s9 -File -Filter 'code.zip*' | ForEach-Object { $_.FullName })
& $SevenZip a -y -t7z -psamepass (Join-Path $s9 'outer.7z') $s9vols | Out-Null
Remove-Item $s9vols -Force -ErrorAction SilentlyContinue
$out9 = Invoke-AutoExtract -Target (Join-Path $s9 'outer.7z') -Password 'samepass'
Write-Result '解出 outer\vid.mp4 (4MB)' (Test-FileExists (Join-Path $s9 'outer\vid.mp4') 4194304)
Write-Result '分卷中间包清理' (@(Get-ChildItem $s9 -Filter 'code.zip*' -ErrorAction SilentlyContinue).Count -eq 0)
Write-Result '外层源文件保留' (Test-FileExists (Join-Path $s9 'outer.7z'))
Write-Result '无 work 残留' (Test-NoWorkDirs $s9)

# =========================================================
# 场景 9.5：嵌入式 zip（mp4 头 + 尾部 zip 数据 + 内层 7z，模拟用户真实案例）
# =========================================================
Write-Host "`n=== 场景 9.5: 嵌入式 zip（mp4 头+zip 尾）===" -ForegroundColor Cyan
$s95 = Join-Path $testRoot 's95'; New-Item -ItemType Directory -Path $s95 -Force | Out-Null
# 1) 造一个真实 7z 文件（语文818.7z）内含视频（模拟外层 zip 解出的嵌套包）
New-RandomFile -Path (Join-Path $s95 'inner\1.mp4') -SizeMB 2
& $SevenZip a -y -t7z -p112233 (Join-Path $s95 '语文818.7z') (Join-Path $s95 'inner\1.mp4') | Out-Null
# 2) 把 7z 打包进一个加密 zip（外层 zip，密码 112233）
$tmpZip = Join-Path $s95 'outer_tmp.zip'
& $SevenZip a -y -tzip -p112233 $tmpZip (Join-Path $s95 '语文818.7z') | Out-Null
# 3) 造一个 mp4 头（3MB 随机数据 + mp4 魔数）
$mp4Head = Join-Path $s95 'head.bin'
$fs = [System.IO.File]::Create($mp4Head)
$fs.Write([byte[]]@(0x00,0x00,0x00,0x20,0x66,0x74,0x79,0x70,0x69,0x73,0x6F,0x6D),0,12)
$rnd = New-Object Random 42
$buf = New-Object byte[] (3MB)
$rnd.NextBytes($buf)
$fs.Write($buf, 0, $buf.Length)
$fs.Close()
# 4) 拼接：mp4 头 + zip 数据
$fakeFile = Join-Path $s95 '视频.mp4'
Copy-Item $mp4Head $fakeFile
$fs = [System.IO.File]::OpenWrite($fakeFile)
$fs.Seek(0, [System.IO.SeekOrigin]::End) | Out-Null
$zipBytes = [System.IO.File]::ReadAllBytes($tmpZip)
$fs.Write($zipBytes, 0, $zipBytes.Length)
$fs.Close()
Remove-Item $mp4Head, $tmpZip, (Join-Path $s95 '语文818.7z') -Force -ErrorAction SilentlyContinue
Remove-Item (Join-Path $s95 'inner') -Recurse -Force -ErrorAction SilentlyContinue
$sentinel = Join-Path $s95 '视频_embedded.zip'
[IO.File]::WriteAllText($sentinel, 'preserve')
$out95 = Invoke-AutoExtract -Target $fakeFile -Password '112233'
Write-Result '同名 ZIP 保留' ((Test-Path -LiteralPath $sentinel) -and [IO.File]::ReadAllText($sentinel) -eq 'preserve')
Write-Result '嵌入式 zip 解出内层视频' (Test-FileExists (Join-Path $s95 '视频\1.mp4') 2097152)
Write-Result '源文件保留' (Test-FileExists $fakeFile)
Write-Result '中间包清理' (@(Get-ChildItem $s95 -Filter '*.7z' -ErrorAction SilentlyContinue).Count -eq 0 -and @(Get-ChildItem $s95 -Filter '*embedded*' -ErrorAction SilentlyContinue).Count -eq 1)
Write-Result '无 work 残留' (Test-NoWorkDirs $s95)

# =========================================================
# 场景 9.6：伪装分卷（分卷文件加 .pdf 伪装后缀，资源站常见）
# =========================================================
Write-Host "`n=== 场景 9.6: 伪装分卷（.001.pdf/.002.pdf）===" -ForegroundColor Cyan
$s96 = Join-Path $testRoot 's96'; New-Item -ItemType Directory -Path $s96 -Force | Out-Null
New-RandomFile -Path (Join-Path $s96 'big.bin') -SizeMB 3
& $SevenZip a -v2m -tzip -psamepass (Join-Path $s96 'Fayrrara.7z') (Join-Path $s96 'big.bin') | Out-Null
Get-ChildItem $s96 -Filter 'Fayrrara.7z.*' | Where-Object { $_.Name -match '\.0\d{2}$' } | ForEach-Object {
    $newname = $_.Name + '.pdf'
    Rename-Item -LiteralPath $_.FullName -NewName $newname
}
$out96 = Invoke-AutoExtract -Target $s96 -Password 'samepass'
Write-Result '伪装分卷解出 big.bin (3MB)' (Test-FileExists (Join-Path $s96 'Fayrrara\big.bin') 3145728)
Write-Result '源分卷文件保留' (@(Get-ChildItem $s96 -Filter 'Fayrrara.7z.*.pdf').Count -eq 2)
# 不依赖中文计数文本（GBK 管道会破坏中文，中文匹配不可靠），用产物 + 残留断言覆盖核心
Write-Result '无 work 残留' (Test-NoWorkDirs $s96)

# =========================================================
# 场景 9.7：加密分卷 + 卷1 伪装 .pdf + 前缀不一致（公式泳.pdf 场景）
# =========================================================
Write-Host "`n=== 场景 9.7: 加密分卷+伪装.pdf+前缀不一致 ===" -ForegroundColor Cyan
$s97 = Join-Path $testRoot 's97'; New-Item -ItemType Directory -Path $s97 -Force | Out-Null
New-RandomFile -Path (Join-Path $s97 'big.mp4') -SizeMB 6
& $SevenZip a -v4m -t7z -p@u@52 (Join-Path $s97 'p') (Join-Path $s97 'big.mp4') | Out-Null
Get-ChildItem $s97 -Filter 'p.7z.*' | Where-Object { $_.Name -match '\.0\d{2}$' -and $_.Name -match '\.001$' } | ForEach-Object {
    Rename-Item -LiteralPath $_.FullName -NewName 'p.001.pdf'
}
$out97 = Invoke-AutoExtract -Target $s97 -Password '@u@52'
Write-Result '加密伪装分卷解出 big.mp4 (6MB)' (Test-FileExists (Join-Path $s97 'p\big.mp4') 6291456)
# 目录批量模式下分卷文件是输入文件，设计上保留（绝不删除原始输入）；验证工作产物正确 + 无残留
Write-Result '卷1源文件保留（输入保护）' (@(Get-ChildItem $s97 -Filter 'p.001.pdf').Count -eq 1)
Write-Result '卷2源文件保留（输入保护）' (@(Get-ChildItem $s97 -Filter '*p.7z.002*').Count -eq 1)
Write-Result '无 work 残留' (Test-NoWorkDirs $s97)

# =========================================================
# 场景 9.8：无点号汉字伪装分卷（ru911.7z.001删除 场景）
# =========================================================
Write-Host "`n=== 场景 9.8: 无点号汉字伪装分卷(.001删除) ===" -ForegroundColor Cyan
$s98 = Join-Path $testRoot 's98'; New-Item -ItemType Directory -Path $s98 -Force | Out-Null
New-RandomFile -Path (Join-Path $s98 'sample.dat') -SizeMB 5
& $SevenZip a -v3m -t7z -p@pass98 (Join-Path $s98 'pkg') (Join-Path $s98 'sample.dat') | Out-Null
Get-ChildItem $s98 -Filter 'pkg.7z.*' | ForEach-Object {
    Rename-Item -LiteralPath $_.FullName -NewName ($_.Name + '删除')
}
$out98 = Invoke-AutoExtract -Target $s98 -Password '@pass98'
Write-Result '汉字伪装分卷解出 sample.dat (5MB)' (Test-FileExists (Join-Path $s98 'pkg\sample.dat') 5242880)
Write-Result '卷1源文件保留（输入保护）' (@(Get-ChildItem $s98 -Filter '*001*').Count -eq 1)
Write-Result '无 work 残留' (Test-NoWorkDirs $s98)

# =========================================================
# 场景 10.5：GUI 版验证（语法、启动、exe 打包时效）
# =========================================================
Write-Host "`n=== 场景 10.5: GUI 版验证 ===" -ForegroundColor Cyan
$guiSrc = Join-Path $PSScriptRoot '..\scripts\AutoExtractGUI.ps1'
$guiExe = Join-Path $PSScriptRoot '..\AutoExtractGUI.exe'

# 10.5a: GUI 脚本语法检查
if (Test-Path $guiSrc) {
    $gTokens = $null; $gErrors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($guiSrc, [ref]$gTokens, [ref]$gErrors) | Out-Null
    Write-Result 'GUI 脚本语法正确' ($gErrors.Count -eq 0)
} else {
    Write-Result 'GUI 脚本语法正确' $false "找不到 $guiSrc"
}

# 10.5b: exe 存在
Write-Result 'GUI exe 存在' (Test-FileExists $guiExe)

# 10.5c: exe 打包时效（exe 时间戳必须晚于 GUI 源码）
if ((Test-Path $guiSrc) -and (Test-Path $guiExe)) {
    $srcT = (Get-Item $guiSrc).LastWriteTime
    $exeT = (Get-Item $guiExe).LastWriteTime
    Write-Result 'exe 比源码新（已重新打包）' ($exeT -gt $srcT) "exe=$exeT src=$srcT"
}

# 10.5d: GUI 启动不崩溃（启动 exe，等 5 秒，进程应存活；再关闭）
if (Test-Path $guiExe) {
    $gProc = $null
    try {
        $gProc = Start-Process $guiExe -PassThru -ErrorAction Stop
        Start-Sleep -Seconds 6
        $alive = -not $gProc.HasExited
        Write-Result 'GUI 启动不崩溃' $alive
        if ($alive) { Stop-Process -Id $gProc.Id -Force -ErrorAction SilentlyContinue }
    } catch {
        Write-Result 'GUI 启动不崩溃' $false $_.Exception.Message
        if ($gProc) { Stop-Process -Id $gProc.Id -Force -ErrorAction SilentlyContinue }
    }
}

# =========================================================
# 场景 10.6：引擎检测与配置持久化验证
# =========================================================
Write-Host "`n=== 场景 10.6: 引擎检测与配置持久化 ===" -ForegroundColor Cyan
$cliSrc = Join-Path $PSScriptRoot '..\scripts\AutoExtract.ps1'
$cfgTest = Join-Path $testRoot 'AutoExtract.cfg'
# 验证脚本包含 Init-Engines、Get-ConfigFile、Save-EngineConfig、Load-EngineConfig
$cliContent = Get-Content -LiteralPath $cliSrc -Raw -Encoding UTF8
Write-Result 'CLI 包含引擎持久化与检索函数' ($cliContent -match 'Get-ConfigFile' -and $cliContent -match 'Save-EngineConfig' -and $cliContent -match 'Load-EngineConfig')
$guiContent = Get-Content -LiteralPath $guiSrc -Raw -Encoding UTF8
Write-Result 'GUI 包含引擎选择与状态指示控件' ($guiContent -match 'LblEngine' -and $guiContent -match 'BtnEngine' -and $guiContent -match 'Update-EngineUi')
Write-Result '包含 Zip64 嵌入式压缩包识别逻辑' ($cliContent -match 'zip64EocdRelOffset' -and $guiContent -match 'zip64EocdRelOffset')

# =========================================================
# 场景 10.7：大量输出防管道死锁验证（1500+ 文件产生 >200KB stdout）
# =========================================================
Write-Host "`n=== 场景 10.7: 管道大量输出防死锁 ===" -ForegroundColor Cyan
$s107 = Join-Path $testRoot 's107'; New-Item -ItemType Directory -Path $s107 -Force | Out-Null
$s107src = Join-Path $s107 'src'; New-Item -ItemType Directory -Path $s107src -Force | Out-Null
python -c "import os; d=r'$s107src'; [open(os.path.join(d,f'f_{i:04d}.txt'),'w').write('x'*32) for i in range(1500)]"
$manyZip = Join-Path $s107 'many.zip'
& $SevenZip a -y -tzip $manyZip "$s107src\*" | Out-Null
Remove-Item $s107src -Recurse -Force
$sw107 = [System.Diagnostics.Stopwatch]::StartNew()
$out107 = Invoke-AutoExtract -Target $manyZip -Password ''
$sw107.Stop()
$manyCount = @(Get-ChildItem -LiteralPath (Join-Path $s107 'many') -File -ErrorAction SilentlyContinue).Count
Write-Result '1500文件压缩包无死锁完成' ($manyCount -eq 1500 -and $sw107.Elapsed.TotalSeconds -lt 30) "count=$manyCount sec=$([math]::Round($sw107.Elapsed.TotalSeconds,1))"
Write-Result '无 work 残留' (Test-NoWorkDirs $s107)

# =========================================================
# 场景 10.8：卡死超时强杀、清理半成品并跳过继续下一包
# =========================================================
Write-Host "`n=== 场景 10.8: 卡死超时强杀与批量容错 ===" -ForegroundColor Cyan
$s108 = Join-Path $testRoot 's108'; New-Item -ItemType Directory -Path $s108 -Force | Out-Null
$mockExe = Join-Path $s108 'mock_7z.exe'
$mockCs = @'
using System;
using System.IO;
using System.Threading;
class Program {
    static int Main(string[] args) {
        string cmd = args.Length > 0 ? args[0] : "";
        string outDir = "";
        string file = args.Length > 0 ? args[args.Length - 1] : "";
        foreach (var a in args) {
            if (a.StartsWith("-o")) outDir = a.Substring(2);
        }
        if (cmd == "l") {
            if (file.EndsWith("good_next.zip")) {
                Console.WriteLine("Path = good.txt");
                Console.WriteLine("Size = 10");
                return 0;
            }
            if (file.EndsWith("bad_hang.zip")) return 0;
            return 2;
        }
        if (cmd == "x") {
            if (file.EndsWith("bad_hang.zip")) {
                if (!string.IsNullOrEmpty(outDir)) {
                    Directory.CreateDirectory(outDir);
                    File.WriteAllText(Path.Combine(outDir, "partial_junk.tmp"), "incomplete");
                }
                Thread.Sleep(60000); // 模拟彻底卡死无输出无写入
                return 0;
            }
            if (file.EndsWith("good_next.zip")) {
                if (!string.IsNullOrEmpty(outDir)) {
                    Directory.CreateDirectory(outDir);
                    File.WriteAllText(Path.Combine(outDir, "good.txt"), "OK");
                }
                Console.WriteLine("Everything is Ok");
                return 0;
            }
        }
        return 1;
    }
}
'@
Add-Type -TypeDefinition $mockCs -OutputAssembly $mockExe -OutputType ConsoleApplication
Set-Content -Path (Join-Path $s108 'bad_hang.zip') -Value 'fake1'
Set-Content -Path (Join-Path $s108 'good_next.zip') -Value 'fake2'

$sw108 = [System.Diagnostics.Stopwatch]::StartNew()
$out108 = & powershell -NoProfile -ExecutionPolicy Bypass -File $ScriptPath -Paths $s108 -EnginePath $mockExe -StallTimeoutSec 3 -ProbeTimeoutSec 3 2>&1 | Out-String
$sw108.Stop()
$orphanMock = @(Get-Process -Name 'mock_7z' -ErrorAction SilentlyContinue)
Write-Result '卡死包在超时后自动强杀未挂起' ($sw108.Elapsed.TotalSeconds -lt 15 -and $orphanMock.Count -eq 0) "sec=$([math]::Round($sw108.Elapsed.TotalSeconds,1))"
Write-Result '卡死包未完成目录与半成品已彻底清理' (-not (Test-Path -LiteralPath (Join-Path $s108 'bad_hang')))
Write-Result '卡死跳过后后续包正常解出' (Test-FileExists (Join-Path $s108 'good_next\good.txt'))
Write-Result '卡死与正常源文件均保留' ((Test-FileExists (Join-Path $s108 'bad_hang.zip')) -and (Test-FileExists (Join-Path $s108 'good_next.zip')))
Write-Result '无 work 残留' (Test-NoWorkDirs $s108)

# =========================================================
# 场景 10.9：GUI 编译版 Runspace 端到端真实解压 + UI 响应验证
# =========================================================
Write-Host "`n=== 场景 10.9: GUI Runspace 端到端解压与响应性 ===" -ForegroundColor Cyan
$s109 = Join-Path $testRoot 's109'; New-Item -ItemType Directory -Path $s109 -Force | Out-Null
$guiZip = Join-Path $s109 'gui_ok.zip'
New-SimpleZip -ZipPath $guiZip -FileContent 'GUI RUNSPACE EXTRACT OK' -InnerName 'gui_ok.txt'
if (Test-Path $guiExe) {
    $gProc2 = Start-Process $guiExe -ArgumentList "`"$guiZip`"" -PassThru -ErrorAction Stop
    $extractedOk = $false
    $uiResponsive = $true
    $sw109 = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw109.Elapsed.TotalSeconds -lt 15) {
        if (-not $gProc2.HasExited -and -not $gProc2.Responding) { $uiResponsive = $false }
        if (Test-FileExists (Join-Path $s109 'gui_ok\gui_ok.txt')) {
            $extractedOk = $true
            break
        }
        Start-Sleep -Milliseconds 250
    }
    Start-Sleep -Milliseconds 500
    if (-not $gProc2.HasExited) { Stop-Process -Id $gProc2.Id -Force -ErrorAction SilentlyContinue }
    Write-Result 'GUI EXE Runspace 端到端成功解压' $extractedOk
    Write-Result 'GUI EXE 解压全程保持响应' $uiResponsive
    Write-Result 'GUI EXE 无 work 残留' (Test-NoWorkDirs $s109)
}

# =========================================================
# 场景 10.10：取消任务与防挂起核心机制检查
# =========================================================
Write-Host "`n=== 场景 10.10: 取消任务与防挂起机制检查 ===" -ForegroundColor Cyan
Write-Result 'GUI 包含取消任务按钮与后台 Runspace' ($guiContent -match '取消任务' -and $guiContent -match 'Start-WorkerProcessing' -and $guiContent -match 'ManualResetEventSlim')
Write-Result 'GUI 密码弹窗绑定父窗体且关闭有确认强杀' ($guiContent -match 'ShowDialog\(\$script:Form\)' -and $guiContent -match 'Add_FormClosing' -and $guiContent -match 'KillNow\(\)')
Write-Result 'WinRAR/UnRAR 禁用交互密码提示 (-p-) 且支持退出码 11' ($cliContent -match "'-p-'" -and $guiContent -match "'-p-'" -and $cliContent -match 'code -eq 11' -and $guiContent -match 'code -eq 11')

# =========================================================
# 场景 10.11：WinRAR 默认引擎优先级验证
# =========================================================
Write-Host "`n=== 场景 10.11: WinRAR 默认引擎优先级 ===" -ForegroundColor Cyan
Write-Result 'CLI 优先选取 WinRAR.exe 且默认主引擎为 winrar' ($out1 -match 'WinRAR\.exe' -and $cliContent -match "\`$script:PrimaryEngine = 'winrar'")
Write-Result 'GUI 优先选取 WinRAR.exe 且默认主引擎为 winrar' ($guiContent -match "Find-Tool -Names @\('WinRAR\.exe'\)" -and $guiContent -match "\`$script:PrimaryEngine = 'winrar'")
Write-Result '已内嵌内置便携 7-Zip 兜底引擎' ($guiContent -match 'Ensure-BuiltinSevenZip' -and $guiContent -notmatch '__BUILTIN_7Z_B64_DATA__')

# =========================================================
# 场景 10.12：模拟“零依赖新电脑”单文件开箱实测（仅拷贝单个 EXE）
# =========================================================
Write-Host "`n=== 场景 10.12: 模拟零依赖新电脑单文件开箱实测 ===" -ForegroundColor Cyan
$s112 = Join-Path $testRoot 's112'; New-Item -ItemType Directory -Path $s112 -Force | Out-Null
$isoDir = Join-Path $s112 'isolated_pc'; New-Item -ItemType Directory -Path $isoDir -Force | Out-Null
$isoExe = Join-Path $isoDir 'AutoExtractGUI.exe'
Copy-Item -LiteralPath $guiExe -Destination $isoExe -Force

# 构造嵌套伪装包 outer.mp4(7z) -> inner.zip -> bare_ok.txt（7z格式+伪装扩展名，纯.NET绝对解不开，必须靠内置释放的7z引擎！）
$s112tmp = Join-Path $s112 'mat'; New-Item -ItemType Directory -Path $s112tmp -Force | Out-Null
New-SimpleZip -ZipPath (Join-Path $s112tmp 'inner.zip') -FileContent 'BARE PC OK' -InnerName 'bare_ok.txt'
$outerFake = Join-Path $isoDir 'outer.mp4'
& $SevenZip a -y -t7z $outerFake (Join-Path $s112tmp 'inner.zip') | Out-Null
Remove-Item $s112tmp -Recurse -Force

$oldLocal = $env:LOCALAPPDATA
$env:LOCALAPPDATA = Join-Path $s112 'profile'
$builtinDir = Join-Path $env:LOCALAPPDATA 'AutoExtract\engine\24.09'


$prevIso = $env:AUTOEXTRACT_ISOLATE_TEST
$env:AUTOEXTRACT_ISOLATE_TEST = '1'
$gIsoProc = $null
try {
    $gIsoProc = Start-Process $isoExe -ArgumentList "`"$outerFake`"" -PassThru -ErrorAction Stop
    $isoOk = $false
    $sw112 = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw112.Elapsed.TotalSeconds -lt 20) {
        if (Test-FileExists (Join-Path $isoDir 'outer\bare_ok.txt')) {
            $isoOk = $true
            break
        }
        Start-Sleep -Milliseconds 250
    }
    Start-Sleep -Milliseconds 400
    if ($gIsoProc -and -not $gIsoProc.HasExited) { Stop-Process -Id $gIsoProc.Id -Force -ErrorAction SilentlyContinue }
    $builtinOk = (Test-FileExists (Join-Path $builtinDir '7z.exe')) -and (Test-FileExists (Join-Path $builtinDir '7z.dll'))
    Write-Result '零依赖隔离电脑单EXE自动释放内置7z引擎' $builtinOk
    Write-Result '零依赖隔离电脑单EXE成功解出7z嵌套伪装包' $isoOk
    Write-Result '零依赖隔离电脑无 work 残留' (Test-NoWorkDirs $isoDir)
} finally {
    $env:LOCALAPPDATA = $oldLocal
    if ($null -eq $prevIso) { Remove-Item Env:AUTOEXTRACT_ISOLATE_TEST -ErrorAction SilentlyContinue } else { $env:AUTOEXTRACT_ISOLATE_TEST = $prevIso }
    if ($gIsoProc -and -not $gIsoProc.HasExited) { Stop-Process -Id $gIsoProc.Id -Force -ErrorAction SilentlyContinue }
}

# =========================================================
$multi = Join-Path $testRoot 'Game.v1.2.zip'
$mat = Join-Path $testRoot 'mixed'
New-Item -ItemType Directory -Path $mat | Out-Null
New-SimpleZip -ZipPath (Join-Path $mat 'a.zip') -FileContent 'nested' -InnerName 'ok.txt'
[IO.File]::WriteAllText((Join-Path $mat 'notes.001.txt'), 'keep')
foreach ($group in 'b','c') {
    $data = Join-Path $testRoot "$group.bin"
    New-RandomFile -Path $data -SizeMB 2
    & $SevenZip a -v1m -tzip (Join-Path $mat "$group.zip") $data | Out-Null
}
& $SevenZip a -tzip $multi "$mat\*" | Out-Null
$null = Invoke-AutoExtract -Target $multi -Password 'x'
$dest = Join-Path $testRoot 'Game.v1.2'
Write-Result '保留多点目录名' (Test-FileExists (Join-Path $dest 'ok.txt'))
Write-Result '普通文件不被分卷清理误删' (Test-FileExists (Join-Path $dest 'notes.001.txt') 4)
foreach ($group in 'b','c') {
    Write-Result "独立嵌套分卷 $group" (Test-FileExists (Join-Path $dest "$group.bin") 2097152)
}
# 场景 10：无残留验证（全部场景的 work 目录）
# =========================================================
Write-Host "`n=== 场景 10: 全局无残留 ===" -ForegroundColor Cyan
$allWork = @(Get-ChildItem -Path $testRoot -Directory -Recurse -Filter 'AutoExtract_work_*' -ErrorAction SilentlyContinue)
Write-Result '所有场景无 work 残留' ($allWork.Count -eq 0)

# =========================================================
# 汇总
# =========================================================
Write-Host ""
Write-Host ("=" * 60) -ForegroundColor Cyan
Write-Host ("验收结果: 通过 {0} | 失败 {1}" -f $passCount, $failCount) -ForegroundColor $(if ($failCount -eq 0) { 'Green' } else { 'Red' })
Write-Host ("=" * 60) -ForegroundColor Cyan
if ($failCount -gt 0) {
    Write-Host "`n失败的检查项:" -ForegroundColor Red
    $results | Where-Object { -not $_.Ok } | ForEach-Object { Write-Host ("  - {0}: {1}" -f $_.Name, $_.Detail) -ForegroundColor Red }
    Write-Host "`n验收未通过！脚本需要修复。" -ForegroundColor Red
} else {
    Write-Host "`n✅ 验收全部通过！脚本可以交付。" -ForegroundColor Green
}

# 清理测试数据（保留失败现场便于排查）
if ($failCount -eq 0) {
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
} else {
    Write-Host ("测试数据保留在: {0}" -f $testRoot) -ForegroundColor Yellow
}


if ($failCount -gt 0) { exit 1 }
exit 0
