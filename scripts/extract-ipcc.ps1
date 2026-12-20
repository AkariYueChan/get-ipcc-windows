#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

[Console]::InputEncoding  = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding           = [System.Text.Encoding]::UTF8

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13
} catch {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}

function Fail([string]$Message) {
    [Console]::Error.WriteLine("[错误] $Message")
    exit 1
}

function Write-Info([string]$Message) {
    [Console]::WriteLine($Message)
}

function Initialize-ProxyEnvironment {
    foreach ($varName in @('HTTPS_PROXY', 'https_proxy', 'HTTP_PROXY', 'http_proxy', 'ALL_PROXY', 'all_proxy')) {
        $val = [Environment]::GetEnvironmentVariable($varName)
        if (-not [string]::IsNullOrWhiteSpace($val)) {
            Write-Info "检测到终端代理环境变量 ($varName)：$val"
            return
        }
    }
    try {
        $probeUri = [Uri]'https://github.com'
        $sysProxy = [System.Net.WebRequest]::GetSystemWebProxy()
        if ($null -ne $sysProxy) {
            $proxyUri = $sysProxy.GetProxy($probeUri)
            if ($null -ne $proxyUri -and $proxyUri.AbsoluteUri.TrimEnd('/') -ne $probeUri.AbsoluteUri.TrimEnd('/')) {
                $env:HTTP_PROXY  = $proxyUri.AbsoluteUri
                $env:HTTPS_PROXY = $proxyUri.AbsoluteUri
                Write-Info "已自动继承 Windows 系统代理：$($proxyUri.AbsoluteUri)"
            }
        }
    } catch {
        # 忽略系统代理探测异常
    }
}

function Get-ActiveProxy {
    foreach ($varName in @('HTTPS_PROXY', 'https_proxy', 'HTTP_PROXY', 'http_proxy', 'ALL_PROXY', 'all_proxy')) {
        $val = [Environment]::GetEnvironmentVariable($varName)
        if (-not [string]::IsNullOrWhiteSpace($val)) {
            return $val.Trim()
        }
    }
    return ''
}

function Get-WindowsArch {
    $arch = $env:PROCESSOR_ARCHITECTURE
    if ($env:PROCESSOR_ARCHITEW6432) {
        $arch = $env:PROCESSOR_ARCHITEW6432
    }
    if ($arch -match 'ARM64') {
        return 'arm64'
    }
    return 'amd64'
}

function Find-Executable([string]$Name, [string[]]$ExtraCandidates = @()) {
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and $cmd.Path -and (Test-Path -LiteralPath $cmd.Path -PathType Leaf)) {
        return $cmd.Path
    }
    foreach ($candidate in $ExtraCandidates) {
        if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            return $candidate
        }
    }
    return $null
}

function Invoke-DownloadFile([string]$Url, [string]$Destination) {
    $curlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
    $proxy = Get-ActiveProxy
    if (Test-Path -LiteralPath $curlExe -PathType Leaf) {
        $curlArgs = @('--fail', '--location', '--show-error', '--retry', '2', '--output', $Destination)
        if ($proxy) {
            $curlArgs += @('--proxy', $proxy)
        }
        $curlArgs += $Url
        & $curlExe @curlArgs
        if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $Destination -PathType Leaf)) {
            return
        }
    }
    $iwrParams = @{
        Uri         = $Url
        OutFile     = $Destination
        UseBasicParsing = $true
    }
    if ($proxy) {
        $iwrParams['Proxy'] = $proxy
    }
    Invoke-WebRequest @iwrParams
}

function Invoke-RestJson([string]$Url) {
    $proxy = Get-ActiveProxy
    $irmParams = @{
        Uri             = $Url
        UseBasicParsing = $true
        Headers         = @{ 'User-Agent' = 'get-ipcc-windows/1.0' }
    }
    if ($proxy) {
        $irmParams['Proxy'] = $proxy
    }
    return Invoke-RestMethod @irmParams
}

function Find-UsableGit {
    $candidates = @(
        (Join-Path $env:ProgramFiles 'Git\cmd\git.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Git\cmd\git.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Git\cmd\git.exe'),
        (Join-Path $env:USERPROFILE 'scoop\shims\git.exe')
    )
    $gitExe = Find-Executable 'git.exe' $candidates
    if (-not $gitExe) {
        return $null
    }
    & $gitExe --version *> $null
    if ($LASTEXITCODE -ne 0) {
        return $null
    }
    return $gitExe
}

function Prepare-IpswRepo([string]$Repo, [string]$Scratch) {
    $remote = 'https://github.com/blacktop/ipsw'
    $marker = '.ipsw-source-url'
    $staged = Join-Path $Scratch 'ipsw-source'
    $gitDir = Join-Path $Repo '.git'
    $markerFile = Join-Path $Repo $marker

    $gitExe = Find-UsableGit

    if (Test-Path -LiteralPath $gitDir) {
        $origin = ''
        if ($gitExe) {
            $origin = (& $gitExe -C $Repo remote get-url origin 2>$null | Out-String).Trim()
        } else {
            $gitConfig = Join-Path $gitDir 'config'
            if (-not (Test-Path -LiteralPath $gitConfig -PathType Leaf)) {
                Fail "无法读取现有仓库的 .git\config：$Repo"
            }
            $inOrigin = $false
            foreach ($line in (Get-Content -LiteralPath $gitConfig -Encoding UTF8)) {
                if ($line -match '^\s*\[(.+)\]\s*$') {
                    $inOrigin = ($Matches[1] -eq 'remote "origin"')
                } elseif ($inOrigin -and $line -match '^\s*url\s*=\s*(.+?)\s*$') {
                    $origin = $Matches[1]
                    break
                }
            }
        }
        $normalized = $origin -replace '\.git$', '' -replace '/+$', ''
        $allowed = @(
            'https://github.com/blacktop/ipsw',
            'git@github.com:blacktop/ipsw',
            'ssh://git@github.com/blacktop/ipsw'
        )
        if ($allowed -notcontains $normalized) {
            Fail "桌面 ipsw 目录指向其他仓库：$origin"
        }
        Write-Info "复用已克隆的 blacktop/ipsw 仓库：$Repo"
    } elseif ((Test-Path -LiteralPath $markerFile -PathType Leaf) -and ((Get-Content -LiteralPath $markerFile -Raw).Trim() -eq $remote)) {
        Write-Info "复用已下载的 blacktop/ipsw 源码：$Repo"
    } else {
        if (Test-Path -LiteralPath $Repo) {
            $item = Get-Item -LiteralPath $Repo -Force
            if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                Fail "桌面的 ipsw 路径已被非普通目录占用：$Repo"
            }
            $existing = @(Get-ChildItem -LiteralPath $Repo -Force)
            if ($existing.Count -gt 0) {
                Fail "桌面的 ipsw 目录已被其他内容占用：$Repo"
            }
        }

        if (-not $gitExe) {
            $wingetExe = Find-Executable 'winget.exe'
            if ($wingetExe) {
                Write-Info "未检测到 Git，尝试通过 winget 安装 Git.Git..."
                & $wingetExe install --id Git.Git -e --source winget --accept-package-agreements --accept-source-agreements
                $gitExe = Find-UsableGit
            }
        }

        if ($gitExe) {
            Write-Info "正在 git clone blacktop/ipsw 到本地：$Repo"
            & $gitExe clone --depth 1 "$remote.git" $staged
            if ($LASTEXITCODE -ne 0) {
                Fail "git clone blacktop/ipsw 失败，请检查网络连接或代理设置。"
            }
        } else {
            Write-Info "未找到可用的 Git，使用 Windows 自带的 curl 与 tar 获取 blacktop/ipsw 源码..."
            $tarball = Join-Path $Scratch 'ipsw.tar.gz'
            Invoke-DownloadFile 'https://codeload.github.com/blacktop/ipsw/tar.gz/HEAD' $tarball
            New-Item -ItemType Directory -Path $staged -Force | Out-Null
            $tarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
            if (-not (Test-Path -LiteralPath $tarExe -PathType Leaf)) {
                Fail "系统中既无 Git 也无内置 tar.exe，请先安装 Git for Windows（https://git-scm.com/download/win）。"
            }
            & $tarExe -xzf $tarball --strip-components=1 -C $staged
            if ($LASTEXITCODE -ne 0) {
                Fail "解压 blacktop/ipsw 源码归档失败。"
            }
            Set-Content -LiteralPath (Join-Path $staged $marker) -Value $remote -Encoding ASCII -NoNewline
        }

        if (-not (Test-Path -LiteralPath (Join-Path $staged 'go.mod') -PathType Leaf) -or
            -not (Test-Path -LiteralPath (Join-Path $staged 'cmd\ipsw') -PathType Container)) {
            Fail "获取的 blacktop/ipsw 源码不完整（缺少 go.mod 或 cmd\ipsw）。"
        }

        if (Test-Path -LiteralPath $Repo) {
            Remove-Item -LiteralPath $Repo -Force
        }
        Move-Item -LiteralPath $staged -Destination $Repo
    }

    $downloads = Join-Path $Repo 'Downloads'
    New-Item -ItemType Directory -Path $downloads -Force | Out-Null
}

function Get-SevenZipMajorVersion([string]$SevenZipExe) {
    try {
        $out = (& $SevenZipExe i 2>$null | Out-String)
        if ($out -match '7-Zip\s+(?:\([a-zA-Z0-9]+\)\s+)?(\d+)\.(\d+)') {
            return [int]$Matches[1]
        }
    } catch {
        return 0
    }
    return 0
}

function Ensure-SevenZip([string]$Repo, [string]$Scratch) {
    $toolchainDir = Join-Path $Repo '.toolchain\7zip'
    $candidates = @(
        (Join-Path $toolchainDir '7z.exe'),
        (Join-Path $env:ProgramFiles '7-Zip\7z.exe'),
        (Join-Path ${env:ProgramFiles(x86)} '7-Zip\7z.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\7-Zip\7z.exe'),
        (Join-Path $env:USERPROFILE 'scoop\apps\7zip\current\7z.exe')
    )

    $cmd = Get-Command '7z.exe' -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Path) {
        $candidates = @($cmd.Path) + $candidates
    }

    foreach ($candidate in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            $major = Get-SevenZipMajorVersion $candidate
            if ($major -ge 22) {
                return $candidate
            }
        }
    }

    Write-Info "未检测到支持 APFS 的 7-Zip（需 22.00+），正在下载官方便携版 7-Zip..."
    $release = Invoke-RestJson 'https://api.github.com/repos/ip7z/7zip/releases/latest'
    $arch = Get-WindowsArch
    $suffix = if ($arch -eq 'arm64') { '-arm64\.exe$' } else { '-x64\.exe$' }

    $sevenZrAsset = $release.assets | Where-Object { $_.name -eq '7zr.exe' } | Select-Object -First 1
    $mainExeAsset = $release.assets | Where-Object { $_.name -match "^7z\d+$suffix" } | Select-Object -First 1
    if (-not $sevenZrAsset -or -not $mainExeAsset) {
        Fail "无法从 ip7z/7zip 官方仓库找到匹配的 Windows 安装包，请手动安装最新版 7-Zip（https://www.7-zip.org/）。"
    }

    $sevenZrPath = Join-Path $Scratch '7zr.exe'
    $installerPath = Join-Path $Scratch $mainExeAsset.name
    Invoke-DownloadFile $sevenZrAsset.browser_download_url $sevenZrPath
    Invoke-DownloadFile $mainExeAsset.browser_download_url $installerPath

    $stage7z = Join-Path $Scratch '7zip-stage'
    New-Item -ItemType Directory -Path $stage7z -Force | Out-Null
    & $sevenZrPath x -y $installerPath "-o$stage7z" *> $null
    $stagedExe = Join-Path $stage7z '7z.exe'
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $stagedExe -PathType Leaf)) {
        Fail "解压便携版 7-Zip 失败，请手动安装最新版 7-Zip（https://www.7-zip.org/）。"
    }
    if ((Get-SevenZipMajorVersion $stagedExe) -lt 22) {
        Fail "下载的 7-Zip 版本低于 22.00，不支持 APFS 解析。"
    }

    New-Item -ItemType Directory -Path (Split-Path -Parent $toolchainDir) -Force | Out-Null
    if (Test-Path -LiteralPath $toolchainDir) {
        Remove-Item -LiteralPath $toolchainDir -Recurse -Force
    }
    Move-Item -LiteralPath $stage7z -Destination $toolchainDir
    return (Join-Path $toolchainDir '7z.exe')
}

function Extract-ZipSafely([string]$Archive, [string]$Downloads, [string]$Staging, [string]$SevenZipExe) {
    if (Test-Path -LiteralPath $Staging) {
        Remove-Item -LiteralPath $Staging -Recurse -Force
    }
    New-Item -ItemType Directory -Path $Staging -Force | Out-Null
    Write-Info "正在解压：$(Split-Path -Leaf $Archive)"

    & $SevenZipExe x -y $Archive "-o$Staging"
    if ($LASTEXITCODE -ne 0) {
        Fail "解压固件失败：$Archive"
    }

    $stagingRoot = (Resolve-Path -LiteralPath $Staging).Path.TrimEnd('\')
    $items = @(Get-ChildItem -LiteralPath $stagingRoot -Recurse -Force)

    # 先校验所有解压条目，避免中途覆盖冲突文件
    foreach ($item in $items) {
        $rel = $item.FullName.Substring($stagingRoot.Length).TrimStart('\')
        $dest = Join-Path $Downloads $rel
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            Fail "固件压缩包中包含不受支持的符号链接：$rel"
        }
        if (Test-Path -LiteralPath $dest) {
            $destItem = Get-Item -LiteralPath $dest -Force
            if ($destItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                Fail "目标路径存在符号链接冲突：$dest"
            }
            if ($item.PSIsContainer) {
                if (-not $destItem.PSIsContainer) {
                    Fail "目录与已有文件重名：$dest"
                }
            } else {
                if ($destItem.PSIsContainer) {
                    Fail "文件与已有目录重名：$dest"
                }
                if ($item.Length -ne $destItem.Length) {
                    Fail "同名文件大小不同：$dest"
                }
                $h1 = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash
                $h2 = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
                if ($h1 -ne $h2) {
                    Fail "同名文件内容不同：$dest"
                }
            }
        }
    }

    foreach ($item in $items) {
        $rel = $item.FullName.Substring($stagingRoot.Length).TrimStart('\')
        $dest = Join-Path $Downloads $rel
        if ($item.PSIsContainer) {
            New-Item -ItemType Directory -Path $dest -Force | Out-Null
        } elseif (-not (Test-Path -LiteralPath $dest)) {
            $parent = Split-Path -Parent $dest
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
            Move-Item -LiteralPath $item.FullName -Destination $dest
        }
    }

    Remove-Item -LiteralPath $Staging -Recurse -Force
}

function Get-LargeAeaImages([string]$Downloads) {
    if (-not (Test-Path -LiteralPath $Downloads -PathType Container)) {
        return @()
    }
    return @(
        Get-ChildItem -LiteralPath $Downloads -Filter '*.dmg.aea' -File -Recurse -Force |
            Where-Object { $_.Length -gt 7000000000L -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
            Sort-Object FullName
    )
}

function Prepare-Firmware([string]$Downloads, [string]$Pending, [string]$Scratch, [string]$SevenZipExe) {
    $sources = @()
    $markers = @()

    while ($true) {
        Write-Info "请将 .ipsw 文件放入 $Downloads ，准备好后输入 y 并按回车。"
        $answer = Read-Host
        if ($null -eq $answer) {
            Fail "输入已结束。"
        }
        if ($answer.Trim().ToLowerInvariant() -notin @('y', 'yes')) {
            continue
        }

        $sources = @(
            Get-ChildItem -LiteralPath $Downloads -File -Force |
                Where-Object { $_.Extension -ieq '.ipsw' -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) }
        )
        if (Test-Path -LiteralPath $Pending -PathType Container) {
            $markers = @(Get-ChildItem -LiteralPath $Pending -Filter '*.zip' -File -Force)
        } else {
            $markers = @()
        }

        if ($sources.Count -gt 0 -or $markers.Count -gt 0) {
            break
        }

        $existingImages = Get-LargeAeaImages $Downloads
        if ($existingImages.Count -gt 0) {
            Write-Info "已发现之前解压的大于 7 GB 的 .dmg.aea 固件镜像，继续使用当前目录。"
            return
        }
        Write-Info "尚未在 $Downloads 中找到 .ipsw 文件。"
    }

    New-Item -ItemType Directory -Path $Pending -Force | Out-Null
    foreach ($src in $sources) {
        $baseName = [IO.Path]::GetFileNameWithoutExtension($src.Name)
        $archiveName = "$baseName.zip"
        $archivePath = Join-Path $Downloads $archiveName
        if (Test-Path -LiteralPath $archivePath) {
            Fail "同名 ZIP 已存在：$archivePath"
        }
        New-Item -ItemType File -Path (Join-Path $Pending $archiveName) -Force | Out-Null
        Move-Item -LiteralPath $src.FullName -Destination $archivePath
    }

    $pendingMarkers = @(Get-ChildItem -LiteralPath $Pending -Filter '*.zip' -File -Force)
    foreach ($m in $pendingMarkers) {
        $archivePath = Join-Path $Downloads $m.Name
        if (-not (Test-Path -LiteralPath $archivePath -PathType Leaf)) {
            Fail "找不到等待解压的文件：$archivePath"
        }
        Extract-ZipSafely $archivePath $Downloads (Join-Path $Scratch 'extracted') $SevenZipExe
        Remove-Item -LiteralPath $m.FullName -Force
    }
    if ((@(Get-ChildItem -LiteralPath $Pending -Force)).Count -eq 0) {
        Remove-Item -LiteralPath $Pending -Force
    }
}

function Select-AeaImage([string]$Downloads) {
    $matches = Get-LargeAeaImages $Downloads
    if ($matches.Count -eq 0) {
        Fail "在 $Downloads 中未找到严格大于 7,000,000,000 字节的 .dmg.aea 文件。"
    }
    if ($matches.Count -eq 1) {
        return $matches[0].FullName
    }

    for ($i = 0; $i -lt $matches.Count; $i++) {
        $gb = [Math]::Round($matches[$i].Length / 1e9, 2)
        Write-Info "$($i + 1)) $($matches[$i].FullName) ($gb GB)"
    }
    while ($true) {
        $choice = Read-Host "找到多个匹配镜像，请输入要处理的编号 (1-$($matches.Count))"
        $num = 0
        if ([int]::TryParse($choice, [ref]$num) -and $num -ge 1 -and $num -le $matches.Count) {
            return $matches[$num - 1].FullName
        }
    }
}

function Ensure-GoToolchain([string]$Repo, [string]$Scratch, [string]$SevenZipExe) {
    $localGo = Join-Path $Repo '.toolchain\go\bin\go.exe'
    $candidates = @(
        $localGo,
        (Join-Path $env:ProgramFiles 'Go\bin\go.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Go\bin\go.exe'),
        (Join-Path $env:USERPROFILE 'scoop\shims\go.exe')
    )
    $goExe = Find-Executable 'go.exe' $candidates
    if ($goExe) {
        $verOut = (& $goExe version 2>$null | Out-String)
        if ($verOut -match 'go(\d+)\.(\d+)') {
            $maj = [int]$Matches[1]
            $min = [int]$Matches[2]
            if ($maj -gt 1 -or ($maj -eq 1 -and $min -ge 21)) {
                return $goExe
            }
        }
    }

    Write-Info "PATH 中未检测到可用的 Go 1.21+，正在下载官方便携版 Go 工具链..."
    $arch = Get-WindowsArch
    $releases = Invoke-RestJson 'https://go.dev/dl/?mode=json'
    $stable = $releases | Where-Object { $_.stable -eq $true } | Select-Object -First 1
    if (-not $stable) {
        Fail "无法从 go.dev 获取最新稳定版 Go 列表，请手动安装 Go（https://go.dev/dl/）。"
    }
    $fileInfo = $stable.files | Where-Object { $_.os -eq 'windows' -and $_.arch -eq $arch -and $_.kind -eq 'archive' } | Select-Object -First 1
    if (-not $fileInfo) {
        Fail "未找到适用于 windows/$arch 的 Go 便携包。"
    }

    $zipPath = Join-Path $Scratch $fileInfo.filename
    Invoke-DownloadFile "https://go.dev/dl/$($fileInfo.filename)" $zipPath
    $actualHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $fileInfo.sha256.ToLowerInvariant()) {
        Fail "Go 安装包 SHA-256 校验失败（期望 $($fileInfo.sha256)，实际 $actualHash）。"
    }

    $stageGo = Join-Path $Scratch 'go-stage'
    New-Item -ItemType Directory -Path $stageGo -Force | Out-Null
    & $SevenZipExe x -y $zipPath "-o$stageGo" *> $null
    $unpackedGoDir = Join-Path $stageGo 'go'
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath (Join-Path $unpackedGoDir 'bin\go.exe') -PathType Leaf)) {
        Fail "解压 Go 便携版失败。"
    }

    $targetGoDir = Join-Path $Repo '.toolchain\go'
    New-Item -ItemType Directory -Path (Split-Path -Parent $targetGoDir) -Force | Out-Null
    if (Test-Path -LiteralPath $targetGoDir) {
        Remove-Item -LiteralPath $targetGoDir -Recurse -Force
    }
    Move-Item -LiteralPath $unpackedGoDir -Destination $targetGoDir
    return (Join-Path $targetGoDir 'bin\go.exe')
}

function Ensure-CgoCompiler([string]$Repo, [string]$Scratch, [string]$SevenZipExe) {
    $arch = Get-WindowsArch
    $zigTarget = if ($arch -eq 'arm64') { 'aarch64-windows-gnu' } else { 'x86_64-windows-gnu' }

    # 优先检测现有 zig 或本地便携版 zig（与 blacktop/ipsw 官方 Windows 构建一致）
    $localZigRoot = Join-Path $Repo '.toolchain\zig'
    $localZig = $null
    if (Test-Path -LiteralPath $localZigRoot -PathType Container) {
        $found = Get-ChildItem -LiteralPath $localZigRoot -Filter 'zig.exe' -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { $localZig = $found.FullName }
    }
    $zigExe = Find-Executable 'zig.exe' @(
        $localZig,
        (Join-Path $env:USERPROFILE 'scoop\shims\zig.exe'),
        'C:\ProgramData\chocolatey\bin\zig.exe'
    )
    if ($zigExe) {
        return @{ Kind = 'zig'; Path = $zigExe; Target = $zigTarget }
    }

    # 其次检测本机 64 位 MinGW gcc
    $gccExe = Find-Executable 'gcc.exe'
    if ($gccExe) {
        $machine = (& $gccExe -dumpmachine 2>$null | Out-String).Trim()
        if (($arch -eq 'amd64' -and $machine -match 'x86_64.*mingw') -or
            ($arch -eq 'arm64' -and $machine -match 'aarch64.*mingw')) {
            return @{ Kind = 'gcc'; Path = $gccExe; Target = $machine }
        }
    }

    Write-Info "编译 blacktop/ipsw 的 LZFSE (CGO) 模块需要 C 编译器，正在下载便携版 Zig..."
    $zigIndex = Invoke-RestJson 'https://ziglang.org/download/index.json'
    $zigArchKey = if ($arch -eq 'arm64') { 'aarch64-windows' } else { 'x86_64-windows' }

    $selectedEntry = $null
    $stableVersions = @(
        $zigIndex.PSObject.Properties |
            Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' } |
            Sort-Object { [Version]$_.Name } -Descending
    )
    foreach ($prop in $stableVersions) {
        $platProp = $prop.Value.PSObject.Properties[$zigArchKey]
        if ($null -ne $platProp -and $null -ne $platProp.Value -and $platProp.Value.PSObject.Properties['tarball']) {
            $selectedEntry = $platProp.Value
            break
        }
    }
    if (-not $selectedEntry -and $zigIndex.PSObject.Properties['master']) {
        $masterPlat = $zigIndex.master.PSObject.Properties[$zigArchKey]
        if ($null -ne $masterPlat -and $null -ne $masterPlat.Value) {
            $selectedEntry = $masterPlat.Value
        }
    }
    if (-not $selectedEntry) {
        Fail "无法从 ziglang.org 获取适用于 $zigArchKey 的便携版编译器。"
    }

    $zigZip = Join-Path $Scratch 'zig-windows.zip'
    Invoke-DownloadFile $selectedEntry.tarball $zigZip
    $shasumProp = $selectedEntry.PSObject.Properties['shasum']
    if ($null -ne $shasumProp -and -not [string]::IsNullOrWhiteSpace([string]$shasumProp.Value)) {
        $expectedSha = ([string]$shasumProp.Value).ToLowerInvariant()
        $actualHash = (Get-FileHash -LiteralPath $zigZip -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualHash -ne $expectedSha) {
            Fail "Zig 便携包 SHA-256 校验失败（期望 $expectedSha，实际 $actualHash）。"
        }
    }

    $stageZig = Join-Path $Scratch 'zig-stage'
    New-Item -ItemType Directory -Path $stageZig -Force | Out-Null
    & $SevenZipExe x -y $zigZip "-o$stageZig" *> $null
    $foundZig = Get-ChildItem -LiteralPath $stageZig -Filter 'zig.exe' -File -Recurse | Select-Object -First 1
    if ($LASTEXITCODE -ne 0 -or -not $foundZig) {
        Fail "解压 Zig 便携包失败。"
    }

    New-Item -ItemType Directory -Path (Split-Path -Parent $localZigRoot) -Force | Out-Null
    if (Test-Path -LiteralPath $localZigRoot) {
        Remove-Item -LiteralPath $localZigRoot -Recurse -Force
    }
    Move-Item -LiteralPath $foundZig.DirectoryName -Destination $localZigRoot
    return @{ Kind = 'zig'; Path = (Join-Path $localZigRoot 'zig.exe'); Target = $zigTarget }
}

function Get-RepoStamp([string]$Repo) {
    $gitExe = Find-UsableGit
    if ($gitExe -and (Test-Path -LiteralPath (Join-Path $Repo '.git'))) {
        $head = (& $gitExe -C $Repo rev-parse HEAD 2>$null | Out-String).Trim()
        if ($head) { return $head }
    }
    $goModHash = (Get-FileHash -LiteralPath (Join-Path $Repo 'go.mod') -Algorithm SHA256).Hash
    return "gomod:$goModHash"
}

function Ensure-IpswBinary([string]$Repo, [string]$Scratch, [string]$SevenZipExe) {
    $buildDir = Join-Path $Repo 'build'
    $ipswExe = Join-Path $buildDir 'ipsw.exe'
    $stampFile = Join-Path $buildDir 'ipsw.stamp'
    $currentStamp = Get-RepoStamp $Repo

    if ((Test-Path -LiteralPath $ipswExe -PathType Leaf) -and (Test-Path -LiteralPath $stampFile -PathType Leaf)) {
        $savedStamp = (Get-Content -LiteralPath $stampFile -Raw).Trim()
        if ($savedStamp -eq $currentStamp) {
            & $ipswExe fw aea --help *> $null
            if ($LASTEXITCODE -eq 0) {
                Write-Info "复用本地已编译的 ipsw.exe：$ipswExe"
                return $ipswExe
            }
        }
    }

    $goExe = Ensure-GoToolchain $Repo $Scratch $SevenZipExe
    $ccInfo = Ensure-CgoCompiler $Repo $Scratch $SevenZipExe

    New-Item -ItemType Directory -Path $buildDir -Force | Out-Null
    $goBinDir = Split-Path -Parent $goExe
    $ccBinDir = Split-Path -Parent $ccInfo.Path

    $prevPath = $env:PATH
    $prevCgo  = $env:CGO_ENABLED
    $prevCC   = $env:CC
    $prevCXX  = $env:CXX
    $prevTC   = $env:GOTOOLCHAIN

    try {
        $env:PATH = "$goBinDir;$ccBinDir;$prevPath"
        $env:CGO_ENABLED = '1'
        $env:GOTOOLCHAIN = 'auto'
        if ($ccInfo.Kind -eq 'zig') {
            $env:CC  = "zig cc -target $($ccInfo.Target)"
            $env:CXX = "zig c++ -target $($ccInfo.Target)"
        }

        Push-Location -LiteralPath $Repo
        try {
            Write-Info "正在拉取 blacktop/ipsw Go 模块依赖（首次运行可能需要数分钟）..."
            & $goExe mod download
            if ($LASTEXITCODE -ne 0) {
                Fail "go mod download 失败。请确认网络/代理可访问 Go 模块源，或配置 GOPROXY 后重试。"
            }

            Write-Info "正在从本地源码编译 blacktop/ipsw (.\cmd\ipsw -> build\ipsw.exe)..."
            & $goExe build -trimpath -ldflags "-s -w" -o $ipswExe .\cmd\ipsw
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $ipswExe -PathType Leaf)) {
                Fail "编译 ipsw.exe 失败。"
            }
        } finally {
            Pop-Location
        }
    } finally {
        $env:PATH        = $prevPath
        $env:CGO_ENABLED = $prevCgo
        $env:CC          = $prevCC
        $env:CXX         = $prevCXX
        $env:GOTOOLCHAIN = $prevTC
    }

    & $ipswExe fw aea --help *> $null
    if ($LASTEXITCODE -ne 0) {
        Fail "编译出的 ipsw.exe 无法正常执行 fw aea 子命令。"
    }
    Set-Content -LiteralPath $stampFile -Value $currentStamp -Encoding ASCII -NoNewline
    Write-Info "ipsw.exe 编译完成：$ipswExe"
    return $ipswExe
}

function Invoke-ProcessWithTimeout([string]$FilePath, [string[]]$ArgumentList, [int]$TimeoutMs) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $escaped = foreach ($arg in $ArgumentList) {
        if ($arg -match '[\s"]') {
            '"' + ($arg -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
        } else {
            $arg
        }
    }
    $psi.Arguments = ($escaped -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8
    $psi.EnvironmentVariables['NO_COLOR'] = '1'

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()

    if (-not $proc.WaitForExit($TimeoutMs)) {
        try { $proc.Kill() } catch {}
        return @{
            TimedOut = $true
            ExitCode = -1
            StdOut   = ''
            StdErr   = '30 秒内未收到结果，已中止本次请求。'
        }
    }
    $proc.WaitForExit()
    return @{
        TimedOut = $false
        ExitCode = $proc.ExitCode
        StdOut   = $stdoutTask.GetAwaiter().GetResult()
        StdErr   = $stderrTask.GetAwaiter().GetResult()
    }
}

function Get-AeaImageKey([string]$Repo, [string]$IpswExe) {
    $recordFile = Join-Path $Repo 'image-path.txt'
    if (-not (Test-Path -LiteralPath $recordFile -PathType Leaf)) {
        Fail "无法读取镜像路径记录：$recordFile"
    }
    $image = (Get-Content -LiteralPath $recordFile -Encoding UTF8 -Raw).Trim()
    if (-not $image.EndsWith('.dmg.aea', [System.StringComparison]::OrdinalIgnoreCase) -or
        -not (Test-Path -LiteralPath $image -PathType Leaf)) {
        Fail "记录中的 .dmg.aea 镜像不存在：$image"
    }

    while ($true) {
        Write-Info "正在通过 ipsw 获取 AEA 镜像解密密钥（最多等待 30 秒）：$image"
        $argsList = @('fw', 'aea', '--key')
        $proxy = Get-ActiveProxy
        if ($proxy) {
            $argsList += @('--proxy', $proxy)
        }
        $argsList += $image

        $res = Invoke-ProcessWithTimeout $IpswExe $argsList 30000
        if (-not $res.TimedOut -and $res.ExitCode -eq 0) {
            $combined = ($res.StdOut + "`n" + $res.StdErr)
            if ($combined -match '(?m)base64:([A-Za-z0-9+/=]+)') {
                $b64 = $Matches[1].Trim()
                try {
                    $bytes = [Convert]::FromBase64String($b64)
                    if ($bytes.Length -gt 0) {
                        return $b64
                    }
                } catch {}
            }
            Fail "ipsw fw aea --key 返回的数据不是有效的 Base64 密钥：$($res.StdOut.Trim())"
        }

        $errText = ($res.StdErr + ' ' + $res.StdOut).Trim()
        $isNetworkErr = $res.TimedOut -or ($errText -match '(?i)(timeout|connect|proxy|fcs-key URL|EOF|reset|refused|TLS|handshake)')
        if (-not $isNetworkErr) {
            Fail "ipsw 获取密钥失败（退出码 $($res.ExitCode)）：$errText"
        }

        Write-Info "请求密钥超时或网络连接失败：$errText"
        while ($true) {
            $inputAns = Read-Host "请检查代理网络后输入 y 重试，或直接输入代理地址（如 http://127.0.0.1:7890）并按回车"
            if ($null -eq $inputAns) {
                Fail "输入已结束，已取消重试。"
            }
            $trimmed = $inputAns.Trim()
            if ($trimmed -ieq 'y') {
                break
            }
            if ($trimmed -match '^https?://|^socks5h?://') {
                $env:HTTP_PROXY  = $trimmed
                $env:HTTPS_PROXY = $trimmed
                Write-Info "已更新当前会话代理为：$trimmed"
                break
            }
        }
    }
}

function Invoke-DecryptAeaImage([string]$IpswExe, [string]$SevenZipExe, [string]$Image, [string]$Key, [string]$Scratch) {
    if (-not $Image.EndsWith('.dmg.aea', [System.StringComparison]::OrdinalIgnoreCase)) {
        Fail "无效的 AEA 镜像路径：$Image"
    }
    $outputDmg = $Image.Substring(0, $Image.Length - 4)
    $keyRecord = "$Image.key"

    if (Test-Path -LiteralPath $keyRecord) {
        $existingKey = (Get-Content -LiteralPath $keyRecord -Raw).Trim()
        if ($existingKey -ne $Key) {
            Fail "已有的密钥记录与本次获取的密钥不一致：$keyRecord"
        }
    } else {
        Set-Content -LiteralPath $keyRecord -Value $Key -Encoding ASCII -NoNewline
    }
    Write-Info "密钥已记录：$keyRecord"

    if (Test-Path -LiteralPath $outputDmg) {
        $item = Get-Item -LiteralPath $outputDmg -Force
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Fail "DMG 输出路径已被目录或链接占用：$outputDmg"
        }
        Write-Info "检测到已有同名 DMG，正在用 7-Zip 校验镜像容器可读性：$outputDmg"
        & $SevenZipExe l -slt -sccUTF-8 $outputDmg *> $null
        if ($LASTEXITCODE -eq 0 -and $item.Length -gt 0) {
            Write-Info "现有 DMG 校验通过，直接复用：$outputDmg"
            return $outputDmg
        }
        Fail "已有同名 DMG 无法打开或未通过校验，请检查或移走后重试：$outputDmg"
    }

    $stageOutDir = Join-Path $Scratch 'aea-decrypt'
    New-Item -ItemType Directory -Path $stageOutDir -Force | Out-Null
    $expectedStageDmg = Join-Path $stageOutDir ([IO.Path]::GetFileName($outputDmg))

    $srcBytes = (Get-Item -LiteralPath $Image).Length
    $srcGb = [Math]::Round($srcBytes / 1e9, 2)
    Write-Info "正在使用本地编译的 ipsw.exe 解锁并解密 AEA 镜像 -> $outputDmg"

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $IpswExe
    $argItems = @('fw', 'aea', '--key-val', "base64:$Key", '--output', $stageOutDir, $Image)
    $escaped = foreach ($a in $argItems) {
        if ($a -match '[\s"]') {
            '"' + ($a -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
        } else {
            $a
        }
    }
    $psi.Arguments = ($escaped -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8
    $psi.EnvironmentVariables['NO_COLOR'] = '1'

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $spinChars = @('|', '/', '-', '\')
    $spinIdx = 0
    while (-not $proc.WaitForExit(400)) {
        $writtenGb = 0.0
        if (Test-Path -LiteralPath $expectedStageDmg -PathType Leaf) {
            try {
                $writtenGb = ((Get-Item -LiteralPath $expectedStageDmg).Length) / 1e9
            } catch {}
        }
        $ch = $spinChars[$spinIdx % $spinChars.Count]
        $spinIdx++
        $elapsed = [int]$sw.Elapsed.TotalSeconds
        [Console]::Write(("`r[$ch] 解密中 · 已写入 {0:F2} GB（加密源 {1:F2} GB，已用时 {2}s）   " -f $writtenGb, $srcGb, $elapsed))
    }
    $proc.WaitForExit()
    [Console]::WriteLine()

    $stdOut = $outTask.GetAwaiter().GetResult()
    $stdErr = $errTask.GetAwaiter().GetResult()
    if ($proc.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $expectedStageDmg -PathType Leaf)) {
        Fail "ipsw 解密 AEA 失败（退出码 $($proc.ExitCode)）：`n$stdOut`n$stdErr"
    }

    $finalSize = (Get-Item -LiteralPath $expectedStageDmg).Length
    if ($finalSize -le 0) {
        Fail "解密生成的 DMG 大小为 0：$expectedStageDmg"
    }

    Move-Item -LiteralPath $expectedStageDmg -Destination $outputDmg
    Write-Info ("AEA 解密完成：{0}（{1:F2} GB）" -f $outputDmg, ($finalSize / 1e9))
    return $outputDmg
}

function Get-SevenZipEntries([string]$SevenZipExe, [string]$ArchivePath) {
    $rawLines = & $SevenZipExe l -slt -sccUTF-8 $ArchivePath 2>&1
    if ($LASTEXITCODE -gt 1) {
        $joined = ($rawLines | Out-String).Trim()
        Fail "7-Zip 无法读取镜像结构：$ArchivePath`n$joined"
    }

    $entries = New-Object System.Collections.Generic.List[PSObject]
    $inBody = $false
    $current = @{}

    foreach ($lineObj in $rawLines) {
        $line = [string]$lineObj
        if (-not $inBody) {
            if ($line -eq '----------') {
                $inBody = $true
            }
            continue
        }
        if ([string]::IsNullOrWhiteSpace($line)) {
            if ($current.ContainsKey('Path') -and $current['Path'] -ne '') {
                $sizeVal = 0L
                if ($current.ContainsKey('Size')) {
                    [void][long]::TryParse($current['Size'], [ref]$sizeVal)
                }
                $isFolder = ($current['Folder'] -eq '+') -or ($current['Attributes'] -match '^d')
                $symTarget = if ($current.ContainsKey('Symbolic Link')) { $current['Symbolic Link'] } else { '' }
                $entries.Add([PSCustomObject]@{
                    Path         = ($current['Path'] -replace '/', '\').TrimStart('\')
                    IsFolder     = $isFolder
                    Size         = $sizeVal
                    SymbolicLink = $symTarget
                })
            }
            $current = @{}
            continue
        }
        $eqIdx = $line.IndexOf(' = ')
        if ($eqIdx -gt 0) {
            $k = $line.Substring(0, $eqIdx).Trim()
            $v = $line.Substring($eqIdx + 3)
            $current[$k] = $v
        }
    }
    if ($current.ContainsKey('Path') -and $current['Path'] -ne '') {
        $sizeVal = 0L
        if ($current.ContainsKey('Size')) {
            [void][long]::TryParse($current['Size'], [ref]$sizeVal)
        }
        $isFolder = ($current['Folder'] -eq '+') -or ($current['Attributes'] -match '^d')
        $symTarget = if ($current.ContainsKey('Symbolic Link')) { $current['Symbolic Link'] } else { '' }
        $entries.Add([PSCustomObject]@{
            Path         = ($current['Path'] -replace '/', '\').TrimStart('\')
            IsFolder     = $isFolder
            Size         = $sizeVal
            SymbolicLink = $symTarget
        })
    }
    return ,$entries
}

function Find-CarrierBundlePrefixes($Entries) {
    $found = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $regex = '^(?:[^\\]+\\)?System\\Librar(?:y|ies)\\Carrier Bundles\\iPhone(?=\\|$)'
    foreach ($e in $Entries) {
        if ($e.Path -match $regex) {
            [void]$found.Add($Matches[0])
        }
    }
    return @($found)
}

function Repair-ExtractedSymlinks([string]$ExtractedRoot, [string]$ArchivePrefix, $Entries) {
    $prefixWithSlash = $ArchivePrefix.TrimEnd('\') + '\'
    $rootFull = [IO.Path]::GetFullPath($ExtractedRoot).TrimEnd('\') + '\'

    $linkEntries = @(
        $Entries | Where-Object {
            -not [string]::IsNullOrEmpty($_.SymbolicLink) -and
            $_.Path.StartsWith($prefixWithSlash, [System.StringComparison]::OrdinalIgnoreCase)
        }
    )

    foreach ($le in $linkEntries) {
        $rel = $le.Path.Substring($prefixWithSlash.Length)
        if ([string]::IsNullOrWhiteSpace($rel)) { continue }

        $linkLocalPath = Join-Path $ExtractedRoot $rel
        if (Test-Path -LiteralPath $linkLocalPath) {
            $existing = Get-Item -LiteralPath $linkLocalPath -Force
            if ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                continue
            }
            # 7-Zip 在无符号链接特权时可能落地为包含目标路径文本的小文件，需先清理
            if (-not $existing.PSIsContainer) {
                Remove-Item -LiteralPath $linkLocalPath -Force
            } else {
                continue
            }
        }

        $targetRel = ($le.SymbolicLink -replace '/', '\')
        if ([IO.Path]::IsPathRooted($targetRel)) {
            continue
        }
        $parentDir = Split-Path -Parent $linkLocalPath
        $resolvedTarget = [IO.Path]::GetFullPath((Join-Path $parentDir $targetRel))
        if (-not $resolvedTarget.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            continue
        }
        if (-not (Test-Path -LiteralPath $resolvedTarget)) {
            continue
        }

        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
        $targetItem = Get-Item -LiteralPath $resolvedTarget -Force
        if ($targetItem.PSIsContainer) {
            # 目录联接（Junction）在 Windows 上无需管理员权限即可创建
            & cmd.exe /c mklink /J "`"$linkLocalPath`"" "`"$resolvedTarget`"" *> $null
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $linkLocalPath)) {
                Copy-Item -LiteralPath $resolvedTarget -Destination $linkLocalPath -Recurse -Force
            }
        } else {
            Copy-Item -LiteralPath $resolvedTarget -Destination $linkLocalPath -Force
        }
    }
}

function Export-CarrierBundlesFromDmg([string]$Repo, [string]$SevenZipExe, [string]$DmgPath, [string]$Scratch) {
    if (-not (Test-Path -LiteralPath $DmgPath -PathType Leaf)) {
        Fail "找不到解密后的 DMG：$DmgPath"
    }

    Write-Info "正在用 7-Zip 分析 DMG 分区与文件系统结构：$DmgPath"
    $entries = Get-SevenZipEntries $SevenZipExe $DmgPath
    $archiveToExtract = $DmgPath
    $prefixes = Find-CarrierBundlePrefixes $entries
    $partStage = Join-Path $Scratch 'apfs-partition'

    if ($prefixes.Count -eq 0) {
        # DMG 外层为分区表（如 0.apfs / 2.apfs / Apple_APFS），先提取内部 APFS 分区镜像
        $apfsCandidates = @(
            $entries |
                Where-Object { -not $_.IsFolder -and ($_.Path -match '(?i)(\.apfs$|apfs)') } |
                Sort-Object Size -Descending
        )
        if ($apfsCandidates.Count -eq 0) {
            $apfsCandidates = @(
                $entries |
                    Where-Object { -not $_.IsFolder -and $_.Size -gt 500000000L } |
                    Sort-Object Size -Descending
            )
        }
        if ($apfsCandidates.Count -eq 0) {
            Fail "在 DMG 中既未直接找到 Carrier Bundles/iPhone，也未找到可解析的 APFS 分区。"
        }

        $chosenPart = $apfsCandidates[0]
        Write-Info ("正在从 DMG 提取内部 APFS 分区：{0}（{1:F2} GB）..." -f $chosenPart.Path, ($chosenPart.Size / 1e9))
        New-Item -ItemType Directory -Path $partStage -Force | Out-Null
        & $SevenZipExe e -y -spd -sccUTF-8 $DmgPath $chosenPart.Path "-o$partStage"
        if ($LASTEXITCODE -gt 1) {
            Fail "从 DMG 提取 APFS 分区失败：$($chosenPart.Path)"
        }
        $extractedPart = Join-Path $partStage ([IO.Path]::GetFileName($chosenPart.Path))
        if (-not (Test-Path -LiteralPath $extractedPart -PathType Leaf)) {
            Fail "未找到提取出的 APFS 分区文件：$extractedPart"
        }

        $archiveToExtract = $extractedPart
        $entries = Get-SevenZipEntries $SevenZipExe $archiveToExtract
        $prefixes = Find-CarrierBundlePrefixes $entries
    }

    if ($prefixes.Count -eq 0) {
        Fail "镜像卷中找不到 System\Library 或 System\Libraries 下的 Carrier Bundles\iPhone。"
    }
    if ($prefixes.Count -gt 1) {
        Fail ("镜像中有多个 iPhone 运营商目录，无法确定唯一来源：" + ($prefixes -join '、'))
    }

    $matchedPrefix = $prefixes[0].TrimEnd('\')
    $extractStage = Join-Path $Scratch 'carrier-extract'
    New-Item -ItemType Directory -Path $extractStage -Force | Out-Null

    Write-Info "正在从镜像定向提取：$matchedPrefix"
    # 注意：普通非管理员 Windows 账户遇到 POSIX 符号链接时 7z 可能返回 2，后续由脚本按清单校验实文件并修补符号链接
    & $SevenZipExe x -y -spd -sccUTF-8 $archiveToExtract $matchedPrefix "-o$extractStage" *> $null

    if (Test-Path -LiteralPath $partStage) {
        Remove-Item -LiteralPath $partStage -Recurse -Force -ErrorAction SilentlyContinue
    }

    $extractedIphoneDir = Join-Path $extractStage $matchedPrefix
    if (-not (Test-Path -LiteralPath $extractedIphoneDir -PathType Container)) {
        Fail "7-Zip 未能提取出运营商目录：$matchedPrefix"
    }

    # 校验所有非符号链接的普通文件均已完整落地
    $prefixWithSlash = "$matchedPrefix\"
    $realFiles = @(
        $entries | Where-Object {
            -not $_.IsFolder -and
            [string]::IsNullOrEmpty($_.SymbolicLink) -and
            $_.Path.StartsWith($prefixWithSlash, [System.StringComparison]::OrdinalIgnoreCase)
        }
    )
    if ($realFiles.Count -eq 0) {
        Fail "提取清单中未发现任何运营商配置文件：$matchedPrefix"
    }
    foreach ($rf in $realFiles) {
        $rel = $rf.Path.Substring($prefixWithSlash.Length)
        $localFile = Join-Path $extractedIphoneDir $rel
        if (-not (Test-Path -LiteralPath $localFile -PathType Leaf)) {
            Fail "文件提取缺失：$rel"
        }
        $diskLen = (Get-Item -LiteralPath $localFile -Force).Length
        if ($diskLen -ne $rf.Size) {
            Fail "文件大小不匹配（$rel）：期望 $($rf.Size) 字节，实际 $diskLen 字节。"
        }
    }

    Repair-ExtractedSymlinks $extractedIphoneDir $matchedPrefix $entries

    $outputRoot = Join-Path $Repo 'Output'
    New-Item -ItemType Directory -Path $outputRoot -Force | Out-Null

    $day = (Get-Date).ToString('yyyy-MM-dd')
    $prefix = "$day-"
    $nextNum = 1
    foreach ($entry in (Get-ChildItem -LiteralPath $outputRoot -Force -ErrorAction SilentlyContinue)) {
        if ($entry.Name.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $suffix = $entry.Name.Substring($prefix.Length)
            $parsed = 0
            if ($suffix -match '^\d+$' -and [int]::TryParse($suffix, [ref]$parsed)) {
                if ($parsed + 1 -gt $nextNum) {
                    $nextNum = $parsed + 1
                }
            }
        }
    }

    $destination = Join-Path $outputRoot ('{0}{1:D3}' -f $prefix, $nextNum)
    if (Test-Path -LiteralPath $destination) {
        Fail "导出目录已被占用，请重试：$destination"
    }
    Move-Item -LiteralPath $extractedIphoneDir -Destination $destination
    Write-Info "已导出运营商配置：$destination"

    try {
        Start-Process explorer.exe -ArgumentList "`"$destination`"" | Out-Null
        Write-Info "已在资源管理器打开：$destination"
    } catch {}

    return $destination
}

function Convert-BundleFolders([string]$ExportedDir) {
    $bundles = @(
        Get-ChildItem -LiteralPath $ExportedDir -Directory -Recurse -Force |
            Where-Object {
                $_.Name.EndsWith('.bundle', [System.StringComparison]::OrdinalIgnoreCase) -and
                -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
            } |
            Sort-Object { $_.FullName.Length } -Descending
    )
    if ($bundles.Count -eq 0) {
        Write-Info "未找到需要转换的 .bundle 目录。"
        return
    }

    # 先检查重名冲突
    $renameMap = @{}
    foreach ($b in $bundles) {
        $newName = $b.Name.Substring(0, $b.Name.Length - 7)
        if ([string]::IsNullOrWhiteSpace($newName)) {
            Fail "去掉 .bundle 后目录名为空：$($b.FullName)"
        }
        $targetPath = Join-Path $b.Parent.FullName $newName
        if (Test-Path -LiteralPath $targetPath) {
            Fail "去掉 .bundle 后与已有项目重名：$targetPath"
        }
        $renameMap[$b.FullName] = $targetPath
    }

    # 记录现有目录联接（Junction / Symlink），以便在目标改名后同步重建
    $reparseDirs = @(
        Get-ChildItem -LiteralPath $ExportedDir -Force -Recurse |
            Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }
    )
    $reparseTargets = @()
    foreach ($rp in $reparseDirs) {
        $targetProp = $rp.PSObject.Properties['Target']
        $t = if ($null -ne $targetProp) { $targetProp.Value } else { $null }
        if ($t -is [Array]) { $t = $t[0] }
        if (-not [string]::IsNullOrWhiteSpace([string]$t)) {
            $tStr = [string]$t
            $absT = if ([IO.Path]::IsPathRooted($tStr)) { [IO.Path]::GetFullPath($tStr) } else { [IO.Path]::GetFullPath((Join-Path $rp.Parent.FullName $tStr)) }
            $reparseTargets += [PSCustomObject]@{
                LinkPath   = $rp.FullName
                TargetPath = $absT
            }
        }
    }

    foreach ($b in $bundles) {
        $newName = $b.Name.Substring(0, $b.Name.Length - 7)
        Rename-Item -LiteralPath $b.FullName -NewName $newName
    }

    $updatedLinks = 0
    foreach ($rt in $reparseTargets) {
        $newTarget = $rt.TargetPath
        if ($renameMap.ContainsKey($newTarget)) {
            $newTarget = $renameMap[$newTarget]
            if ((Test-Path -LiteralPath $rt.LinkPath) -and (Test-Path -LiteralPath $newTarget -PathType Container)) {
                & cmd.exe /c rmdir "`"$($rt.LinkPath)`"" *> $null
                & cmd.exe /c mklink /J "`"$($rt.LinkPath)`"" "`"$newTarget`"" *> $null
                $updatedLinks++
            }
        }
    }

    Write-Info "已去掉 $($bundles.Count) 个目录的 .bundle 后缀，同步更新 $updatedLinks 个目录联接。"
}

function Finish-Export([string]$ExportedDir) {
    while ($true) {
        $ans = Read-Host "Windows 资源管理器可直接双击打开 .bundle 文件夹。是否仍要去掉 .bundle 后缀？输入 y 去掉后缀，输入 n 保留原名（推荐 n）"
        if ($null -eq $ans) {
            Write-Info "输入已结束，保留原样导出的目录。"
            break
        }
        $low = $ans.Trim().ToLowerInvariant()
        if ($low -eq 'y') {
            Convert-BundleFolders $ExportedDir
            break
        } elseif ($low -eq 'n' -or $low -eq '') {
            break
        }
    }
    Write-Info ".plist 和 .pri 文件可在 VS Code 中打开（二进制 .plist 也可执行 ipsw.exe plist <文件路径> 查看）。"
    Write-Info "程序结束。"
}

function Main {
    Initialize-ProxyEnvironment

    $desktop = [Environment]::GetFolderPath('Desktop')
    if ([string]::IsNullOrWhiteSpace($desktop) -or -not (Test-Path -LiteralPath $desktop -PathType Container)) {
        $desktop = Join-Path $HOME 'Desktop'
    }

    $repo      = Join-Path $desktop 'ipsw'
    $downloads = Join-Path $repo 'Downloads'
    $pending   = Join-Path $repo '.ipsw-pending'
    $lockPath  = Join-Path $desktop '.ipsw-run.lock'
    $scratch   = Join-Path $desktop ('.ipsw-work.' + [Guid]::NewGuid().ToString('N').Substring(0, 8))

    $lockStream = $null
    try {
        try {
            $lockStream = [System.IO.File]::Open(
                $lockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None
            )
        } catch {
            Fail "另一个提取程序正在运行并占用 $repo ，或无法创建锁文件：$lockPath"
        }

        New-Item -ItemType Directory -Path $scratch -Force | Out-Null

        Prepare-IpswRepo $repo $scratch
        $sevenZipExe = Ensure-SevenZip $repo $scratch
        Write-Info "已就绪 7-Zip：$sevenZipExe"

        Prepare-Firmware $downloads $pending $scratch $sevenZipExe
        $selectedImage = Select-AeaImage $downloads

        $tmpImageRecord = Join-Path $scratch 'image-path.txt'
        Set-Content -LiteralPath $tmpImageRecord -Value $selectedImage -Encoding UTF8 -NoNewline
        Move-Item -LiteralPath $tmpImageRecord -Destination (Join-Path $repo 'image-path.txt') -Force
        Write-Info "镜像路径已记录：$selectedImage"

        $ipswExe = Ensure-IpswBinary $repo $scratch $sevenZipExe
        $imageKey = Get-AeaImageKey $repo $ipswExe
        Write-Info "获取到 Base64 密钥：$imageKey"

        $dmgPath = Invoke-DecryptAeaImage $ipswExe $sevenZipExe $selectedImage $imageKey $scratch
        $exportedDir = Export-CarrierBundlesFromDmg $repo $sevenZipExe $dmgPath $scratch
        Finish-Export $exportedDir
    } finally {
        if (Test-Path -LiteralPath $scratch) {
            Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
        }
        if ($null -ne $lockStream) {
            $lockStream.Dispose()
            Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
        }
    }
}

Main
