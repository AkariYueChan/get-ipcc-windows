#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

[Console]::InputEncoding  = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding           = [System.Text.Encoding]::UTF8

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Fail([string]$Message) {
    [Console]::Error.WriteLine("[错误] $Message")
    exit 1
}

function Write-Info([string]$Message) {
    [Console]::WriteLine($Message)
}

function Test-ExcludedName([string]$Name) {
    if ($Name -ieq '.DS_Store' -or $Name -ieq '__MACOSX' -or $Name -ieq 'Thumbs.db' -or $Name -ieq 'desktop.ini') {
        return $true
    }
    if ($Name.StartsWith('._', [System.StringComparison]::Ordinal)) {
        return $true
    }
    return $false
}

function Add-ZipDirectoryEntry([System.IO.Compression.ZipArchive]$Archive, [string]$EntryPath) {
    $normalized = ($EntryPath -replace '\\', '/').TrimEnd('/') + '/'
    $entry = $Archive.CreateEntry($normalized)
    # Unix drwxr-xr-x (040755)
    $entry.ExternalAttributes = (0x41ED -shl 16)
}

function Add-FolderToZip([System.IO.Compression.ZipArchive]$Archive, [string]$SourceFolder, [string]$ZipPrefix) {
    Add-ZipDirectoryEntry $Archive $ZipPrefix
    $rootFull = (Resolve-Path -LiteralPath $SourceFolder).Path.TrimEnd('\')

    $children = @(Get-ChildItem -LiteralPath $rootFull -Recurse -Force)
    foreach ($child in $children) {
        $rel = $child.FullName.Substring($rootFull.Length).TrimStart('\')
        $segments = $rel -split '\\'
        $skip = $false
        foreach ($seg in $segments) {
            if (Test-ExcludedName $seg) {
                $skip = $true
                break
            }
        }
        if ($skip) { continue }

        $zipEntryName = ($ZipPrefix.TrimEnd('/') + '/' + ($segments -join '/'))
        if ($child.PSIsContainer) {
            Add-ZipDirectoryEntry $Archive $zipEntryName
        } else {
            $entry = $Archive.CreateEntry($zipEntryName, [System.IO.Compression.CompressionLevel]::Optimal)
            $entry.LastWriteTime = $child.LastWriteTime
            # Unix -rw-r--r-- (0100644)
            $entry.ExternalAttributes = (0x81A4 -shl 16)
            $inStream = [System.IO.File]::OpenRead($child.FullName)
            try {
                $outStream = $entry.Open()
                try {
                    $inStream.CopyTo($outStream)
                } finally {
                    $outStream.Dispose()
                }
            } finally {
                $inStream.Dispose()
            }
        }
    }
}

function Test-ZipIntegrity([string]$ZipPath) {
    $fs = [System.IO.File]::OpenRead($ZipPath)
    try {
        $za = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Read, $false, [System.Text.Encoding]::UTF8)
        try {
            if ($za.Entries.Count -eq 0) {
                Fail "生成的压缩包为空。"
            }
            $buf = New-Object byte[] 65536
            $fileCount = 0
            foreach ($entry in $za.Entries) {
                if ($entry.FullName.Contains('\')) {
                    Fail "压缩包包含非标准反斜杠路径：$($entry.FullName)"
                }
                if (-not $entry.FullName.EndsWith('/')) {
                    $fileCount++
                    $s = $entry.Open()
                    try {
                        while ($s.Read($buf, 0, $buf.Length) -gt 0) {}
                    } finally {
                        $s.Dispose()
                    }
                }
            }
            if ($fileCount -eq 0) {
                Fail "运营商目录内没有任何有效配置文件。"
            }
        } finally {
            $za.Dispose()
        }
    } finally {
        $fs.Dispose()
    }
}

function Main {
    $desktop = [Environment]::GetFolderPath('Desktop')
    if ([string]::IsNullOrWhiteSpace($desktop) -or -not (Test-Path -LiteralPath $desktop -PathType Container)) {
        $desktop = Join-Path $HOME 'Desktop'
    }

    $payload = Join-Path $desktop 'Payload'
    $output  = Join-Path $desktop 'Output.ipcc'

    if (Test-Path -LiteralPath $payload) {
        $pItem = Get-Item -LiteralPath $payload -Force
        if (-not $pItem.PSIsContainer -or ($pItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Fail "无法创建文件夹，同名路径已被文件或链接占用：$payload"
        }
    } else {
        New-Item -ItemType Directory -Path $payload -Force | Out-Null
    }

    try {
        Start-Process explorer.exe -ArgumentList "`"$payload`"" | Out-Null
    } catch {}

    Write-Info "请将本次要打包的运营商 .bundle 文件夹或对应的普通文件夹拖入：$payload"
    $entries = @()
    while ($true) {
        $answer = Read-Host "等文件复制完成后，输入 y 并按回车开始打包"
        if ($null -eq $answer) {
            Fail "输入已结束，已取消打包。"
        }
        if ($answer.Trim().ToLowerInvariant() -ne 'y') {
            continue
        }
        $entries = @(
            Get-ChildItem -LiteralPath $payload -Force |
                Where-Object { -not (Test-ExcludedName $_.Name) }
        )
        if ($entries.Count -gt 0) {
            break
        }
        Write-Info "Payload 里还没有运营商文件夹。"
    }

    if (Test-Path -LiteralPath $output) {
        Fail "桌面已有 Output.ipcc，请先移走或重命名，再运行脚本。"
    }

    # 先校验全部目录名称与冲突，再修改桌面输入文件夹
    $seenBundleNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $entries) {
        if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Fail "请放入实际的运营商文件夹（不要放入快捷方式、数字目录联接或单文件）：$($item.FullName)"
        }
        $baseName = $item.Name
        if ($baseName.EndsWith('.bundle', [System.StringComparison]::OrdinalIgnoreCase)) {
            $baseName = $baseName.Substring(0, $baseName.Length - 7)
            $plainDest = Join-Path $payload $baseName
            if ([string]::IsNullOrWhiteSpace($baseName) -or (Test-Path -LiteralPath $plainDest)) {
                Fail "去掉 .bundle 后名称为空或与 Payload 中已有项目重名：$($item.FullName)"
            }
        }
        if (-not $seenBundleNames.Add($baseName)) {
            Fail "包内的运营商目录重名：$baseName"
        }
    }

    $scratch = Join-Path $desktop ('.ipcc-pack.' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $scratch -Force | Out-Null
    try {
        $normalizedFolders = @()
        foreach ($item in $entries) {
            $baseName = $item.Name
            $folderPath = $item.FullName
            if ($baseName.EndsWith('.bundle', [System.StringComparison]::OrdinalIgnoreCase)) {
                $baseName = $baseName.Substring(0, $baseName.Length - 7)
                $newFolderPath = Join-Path $payload $baseName
                Rename-Item -LiteralPath $folderPath -NewName $baseName
                $folderPath = $newFolderPath
            }
            $normalizedFolders += [PSCustomObject]@{
                BaseName   = $baseName
                FolderPath = $folderPath
            }
        }

        $tempZip = Join-Path $scratch 'Output.zip'
        $zipStream = [System.IO.File]::Open($tempZip, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            $archive = New-Object System.IO.Compression.ZipArchive($zipStream, [System.IO.Compression.ZipArchiveMode]::Create, $false, [System.Text.Encoding]::UTF8)
            try {
                Add-ZipDirectoryEntry $archive 'Payload/'
                foreach ($nf in $normalizedFolders) {
                    # 桌面保留普通文件夹，IPCC 压缩包内使用 Payload/<名称>.bundle/
                    Add-FolderToZip $archive $nf.FolderPath ("Payload/$($nf.BaseName).bundle")
                }
            } finally {
                $archive.Dispose()
            }
        } finally {
            $zipStream.Dispose()
        }

        Test-ZipIntegrity $tempZip
        Move-Item -LiteralPath $tempZip -Destination $output

        if (-not (Test-Path -LiteralPath $output -PathType Leaf)) {
            Fail "无法保存 Output.ipcc，请检查桌面同名文件。"
        }

        Write-Info "打包完成：$output"
        Write-Info "连接 iPhone，在 Windows 爱思助手中打开“工具箱 → 更新 IPCC 文件”，选择桌面上的 Output.ipcc。"
        Write-Info "（也可在开启 carrier-testing 的 iTunes 中按住 Shift 点击“检查更新”，选择 .ipcc 文件刷入。）"
        Write-Info "请选择与手机型号、运营商和 iOS 大版本相同，小版本相近的配置。不匹配的包可能被拒绝或不生效。"
        Write-Info "IPCC 更新的是运营商设置。若未生效，请在“设置 → 通用 → 关于本机”核对运营商版本。"
    } finally {
        if (Test-Path -LiteralPath $scratch) {
            Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Main
