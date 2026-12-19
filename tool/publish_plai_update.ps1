[CmdletBinding(DefaultParameterSetName = 'Publish')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Publish')]
    [Parameter(Mandatory, ParameterSetName = 'Prepare')]
    [ValidatePattern('^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$')]
    [string]$Version,
    [Parameter(Mandatory, ParameterSetName = 'Publish')]
    [Parameter(Mandatory, ParameterSetName = 'CheckResources')]
    [Parameter(Mandatory, ParameterSetName = 'Prepare')]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$AndroidApk,
    # 本机私钥文件路径。私钥由所有权人**线下拷贝**给执行发布的人，
    # 绝不入库、绝不上传 GitHub（本仓库是公开仓库；.gitignore 只兜底 *.pem）。
    # 发布前**需提示开发者提供本机私钥地址**；脚本只把路径交给 ssh -i，
    # 不读取、不输出、不写入私钥内容。
    [Parameter(Mandatory, ParameterSetName = 'Publish')]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$IdentityFile,
    [Parameter(Mandatory, ParameterSetName = 'Publish')]
    [Parameter(ParameterSetName = 'Prepare')]
    [string]$Notes,
    [Parameter(ParameterSetName = 'Publish')]
    [Parameter(ParameterSetName = 'Prepare')]
    [string]$Announcement = '',
    [Parameter(ParameterSetName = 'Publish')]
    [ValidatePattern('^https://apps\.apple\.com/.+')][string]$IosStoreUrl,
    # 服务器地址：新机 **IP 直连**（域名通道与旧服务器已于 2.3.1 下线）。
    [Parameter(ParameterSetName = 'Publish')]
    [Parameter(ParameterSetName = 'Prepare')]
    [string]$HostName = '43.142.93.106',
    [Parameter(ParameterSetName = 'Publish')]
    [string]$SshUser = 'ubuntu',
    [Parameter(ParameterSetName = 'Publish')]
    [ValidateRange(1, 65535)][int]$SshPort = 22,
    [Parameter(ParameterSetName = 'Publish')]
    [string]$RemoteDirectory = '/www/wwwroot/resource/data/plai-updates',
    # 服务器上保留的最新版本目录数量；超出的旧版本在发布成功后清理。
    [Parameter(ParameterSetName = 'Publish')]
    [Parameter(ParameterSetName = 'Prepare')]
    [ValidateRange(1, 100)][int]$KeepReleases = 5,
    # 正式发布须提供上一正式版实际 APK，以生成在线更新所需的相邻补丁。
    [Parameter(ParameterSetName = 'Publish')]
    [Parameter(ParameterSetName = 'Prepare')]
    [string]$BaseApk,
    [Parameter(ParameterSetName = 'Publish')]
    [Parameter(ParameterSetName = 'Prepare')]
    [string]$BaseVersion,
    [Parameter(ParameterSetName = 'Publish')]
    [Parameter(ParameterSetName = 'Prepare')]
    [string]$PythonExe = '',
    # 离线预览允许传入已保存的上一版完整清单；真正发布始终重读线上清单。
    [Parameter(ParameterSetName = 'Prepare')]
    [string]$BaseManifest,
    [Parameter(Mandatory, ParameterSetName = 'Prepare')]
    [string]$ManifestOutput,
    [Parameter(Mandatory, ParameterSetName = 'Prepare')]
    [switch]$PrepareOnly,
    # 只跑「必需资源」这道闸门后立即退出：不生成清单、不连服务器、无任何副作用。
    # 用法：-AndroidApk <apk> -CheckResourcesOnly
    [Parameter(Mandatory, ParameterSetName = 'CheckResources')]
    [switch]$CheckResourcesOnly
)

$ErrorActionPreference = 'Stop'

# 只在 Dart 侧以【字符串】引用、因此易被 release 资源压缩误删的 Android 资源。
#
# 为什么这类资源要单独校验：Flutter 的 Gradle 插件对 release 应用构建默认开启资源压缩
# （FlutterPlugin.kt: releaseBuildType.isShrinkResources = FlutterUtils.isBuiltAsApp(...)）。
# 压缩器按「Android 资源图里是否存在引用」判定去留，而这类资源是在 Dart 侧以字符串引用的：
#     AndroidInitializationSettings('ic_notification')
# 这个引用对压缩器完全不可见，于是 drawable/ic_notification 被当作无用资源删除。
# debug 包不做压缩，所以本地调试与全部单元测试都发现不了 —— 2026-09-12 的 2.2.2 就是这样
# 漏出去的：每次提醒投递都让 App 闪退且通知不弹。
#
# 新增同类资源（如自定义通知音 raw 资源）时，必须【同时】登记到
# android/app/src/main/res/raw/keep.xml 的 tools:keep 与本数组。
$RequiredResources = @('drawable/ic_notification')

# 定位 aapt2：依次尝试 ANDROID_HOME、ANDROID_SDK_ROOT、%LOCALAPPDATA%\Android\sdk，
# 在各自的 build-tools\* 下取版本号最新的一个（用 [version] 排序，避免 "36.0.0" 被
# 词法排序判成比 "9.0.0" 更小）。
function Get-Aapt2Path {
    $sdkRoots = [System.Collections.Generic.List[string]]::new()
    if ($env:ANDROID_HOME) { $sdkRoots.Add($env:ANDROID_HOME) }
    if ($env:ANDROID_SDK_ROOT) { $sdkRoots.Add($env:ANDROID_SDK_ROOT) }
    if ($env:LOCALAPPDATA) { $sdkRoots.Add((Join-Path $env:LOCALAPPDATA 'Android\sdk')) }

    foreach ($root in $sdkRoots) {
        $buildTools = Join-Path $root 'build-tools'
        if (-not (Test-Path -LiteralPath $buildTools -PathType Container)) { continue }
        $candidates = Get-ChildItem -LiteralPath $buildTools -Directory -ErrorAction SilentlyContinue |
            Sort-Object -Property @{ Expression = { try { [version]$_.Name } catch { [version]'0.0.0' } } } -Descending
        foreach ($dir in $candidates) {
            foreach ($name in @('aapt2.exe', 'aapt2')) {
                $exe = Join-Path $dir.FullName $name
                if (Test-Path -LiteralPath $exe -PathType Leaf) { return $exe }
            }
        }
    }
    return $null
}

# 资源闸门：确认待发布 APK 的资源表里每一项必需资源都存在，缺任意一项即抛错终止发布。
function Assert-RequiredResourcesPresent([string]$ApkPath, [string[]]$RequiredResources) {
    $apk = Get-Item -LiteralPath $ApkPath

    $aapt2 = Get-Aapt2Path
    if (-not $aapt2) {
        throw @'
未找到 aapt2，无法校验 release 包里的资源完整性 —— 按 fail-closed 原则拒绝发布。
请安装 Android SDK build-tools（内含 aapt2），或设置 ANDROID_HOME / ANDROID_SDK_ROOT
指向 Android SDK 根目录（aapt2 位于 <sdk>/build-tools/<版本>/aapt2.exe）。
理由：能构建出待发布 APK 的机器必然装着 build-tools，找不到通常意味着环境异常；
与其放行一个资源可能已被压缩删掉的包，不如先停在这里。
'@
    }

    $dump = (& $aapt2 dump resources $apk.FullName) -join "`n"
    if ($LASTEXITCODE -ne 0) {
        throw "aapt2 dump resources 失败（退出码 $LASTEXITCODE）：$($apk.FullName)"
    }

    $missing = @()
    foreach ($resource in $RequiredResources) {
        $pattern = '(?m)^\s*resource\s+0x[0-9A-Fa-f]+\s+' + [regex]::Escape($resource) + '\s*$'
        if ($dump -notmatch $pattern) { $missing += $resource }
    }
    if ($missing.Count -gt 0) {
        throw @"
发布前的资源闸门未通过：待发布 APK 里缺少以下只在 Dart 侧以字符串引用的资源。
  $($missing -join "`n  ")
APK：$($apk.FullName)

这些资源在 release 包中缺失会导致：
  插件按资源名取 id 时拿到 0 → 通知构建时 setSmallIcon(0) 抛
  IllegalArgumentException: Invalid notification (no valid small icon)
  → 异常在通知接收器内无人接住 → 提醒触发时 App 进程直接崩溃、且通知不弹。
（debug 包不做资源压缩，本地调试与单元测试都发现不了这类问题。）

修复：把这些资源登记到 android/app/src/main/res/raw/keep.xml 的 tools:keep，
      再 flutter build apk --release 重新出包后发布。
"@
    }
    Write-Host "资源闸门通过：$($apk.Name) 包含全部 $($RequiredResources.Count) 项必需资源（$($RequiredResources -join ', ')）。"
}

# 只做校验的模式：跑完资源闸门即退出，不产生任何线上副作用（供发布前单独验证用）。
if ($PSCmdlet.ParameterSetName -eq 'CheckResources') {
    Assert-RequiredResourcesPresent -ApkPath $AndroidApk -RequiredResources $RequiredResources
    return
}

function Assert-ArtifactName([string]$Name, [string]$Extension) {
    if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,254}$' -or -not $Name.EndsWith($Extension, [StringComparison]::OrdinalIgnoreCase)) {
        throw "产物文件名不安全或不是 $Extension：$Name"
    }
}

function Get-Asset([string]$InputPath) {
    $item = Get-Item -LiteralPath $InputPath
    $hash = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    return @{ name = $item.Name; size = [int64]$item.Length; sha256 = $hash }
}

function Get-PreviousReleaseManifest([string]$Server, [string]$OfflinePath) {
    if ($OfflinePath) { return Get-Content -LiteralPath $OfflinePath -Raw | ConvertFrom-Json }
    $json = & curl.exe --fail --silent --show-error --max-time 30 "https://$Server/downloads/plai/latest.json"
    if ($LASTEXITCODE -ne 0) { throw '读取上一正式版清单失败。' }
    return ($json -join "`n") | ConvertFrom-Json
}

function Get-ApkIdentity([string]$ApkPath) {
    $aapt2 = Get-Aapt2Path
    if (-not $aapt2) { throw '找不到 Android build-tools，无法验证增量基线身份。' }
    $signer = Join-Path (Split-Path -Parent $aapt2) 'apksigner.bat'
    if (-not (Test-Path -LiteralPath $signer)) { $signer = Join-Path (Split-Path -Parent $aapt2) 'apksigner' }
    $certs = (& $signer verify --verbose --print-certs $ApkPath 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0 -or
        $certs -notmatch '(?im)certificate SHA-256 digest:\s*bf7b408b1aad0bd5d7e76fe3558bf8edf95b9a93348bd2755f6e46ec745a1b9e\s*$' -or
        $certs -notmatch 'v2 scheme \(APK Signature Scheme v2\): true') {
        throw [System.Security.SecurityException]::new('APK 签名或 v2 验证失败，停止发布。')
    }
    $badging = (& $aapt2 dump badging $ApkPath 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0 -or $badging -notmatch "package: name='com\.plai\.plai' versionCode='(\d+)' versionName='([^']+)'") {
        throw [System.Security.SecurityException]::new('APK 包名不是 com.plai.plai，或无法读取真实版本，停止发布。')
    }
    return @{ versionCode = [long]$Matches[1]; version = $Matches[2] }
}

function Get-VerifiedBaselineCode($PreviousManifest, [string]$CandidateApk, [string]$Server) {
    $asset = $PreviousManifest.assets.android
    if ($PreviousManifest.schemaVersion -ne 1 -or $PreviousManifest.version -notmatch '^\d+\.\d+\.\d+$' -or
        $asset.sha256 -cnotmatch '^[0-9a-f]{64}$' -or $asset.size -le 0) { throw '无法核实线上完整 APK 基线，停止发布。' }
    $recordedCode = $null
    if ($null -ne $PreviousManifest.versionCode) {
        if ([string]$PreviousManifest.versionCode -notmatch '^[1-9]\d*$') { throw '线上 versionCode 记录无效，停止发布。' }
        $recordedCode = [long]$PreviousManifest.versionCode
    }
    $candidateMatches = $false
    if ($CandidateApk -and (Test-Path -LiteralPath $CandidateApk -PathType Leaf)) {
        $candidate = Get-Asset $CandidateApk
        $candidateMatches = $candidate.sha256 -ceq $asset.sha256 -and $candidate.size -eq $asset.size
    }
    if ($candidateMatches) {
        $identity = Get-ApkIdentity $CandidateApk
        if ($identity.version -ne $PreviousManifest.version -or
            ($null -ne $recordedCode -and $identity.versionCode -ne $recordedCode)) {
            throw '线上匹配基线的实际版本与清单冲突，停止发布。'
        }
        return $identity.versionCode
    }
    # 误传其他基线不参与强制身份比较；优先使用正式清单记录，否则下载实际线上APK。
    if ($null -ne $recordedCode) { return $recordedCode }
    Assert-ArtifactName $asset.name '.apk'
    if ($asset.path -cne "releases/$($PreviousManifest.version)/$($asset.name)") { throw '线上基线路径不安全，停止发布。' }
    $buildRoot = [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $PSScriptRoot) 'build'))
    $directory = Join-Path $buildRoot ('delta-baseline-check-' + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    try {
        $download = Join-Path $directory 'base.apk'
        & curl.exe --fail --silent --show-error --max-time 600 --output $download "https://$Server/downloads/plai/$($asset.path)" | Out-Host
        if ($LASTEXITCODE -ne 0) { throw '无法下载旧版核实 versionCode，停止发布。' }
        $actual = Get-Asset $download
        if ($actual.sha256 -cne $asset.sha256 -or $actual.size -ne $asset.size) { throw '线上旧 APK 字节与清单不一致，停止发布。' }
        $identity = Get-ApkIdentity $download
        if ($identity.version -ne $PreviousManifest.version) { throw '线上旧 APK 实际版本不符，停止发布。' }
        return $identity.versionCode
    } finally {
        $resolved = [IO.Path]::GetFullPath($directory)
        if (-not $resolved.StartsWith($buildRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { throw 'Unexpected baseline cleanup path' }
        Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function New-OptionalDelta([string]$OldApk, [string]$OldVersion, [string]$NewApk,
    [string]$NewVersion, [hashtable]$NewAsset, $PreviousManifest, [string]$PythonCommand) {
    if (-not $OldApk -and -not $OldVersion) {
        Write-Host '增量：未指定基线，本地仅准备完整 APK。'
        return $null
    }
    $patchPath = $null
    $cleanupAllowed = $false
    try {
        if (-not $OldApk -or -not (Test-Path -LiteralPath $OldApk -PathType Leaf) -or
            $OldVersion -notmatch '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$' -or
            $NewVersion -notmatch '^\d+\.\d+\.\d+$' -or [version]$OldVersion -ge [version]$NewVersion) {
            throw '必须提供有效的上一正式版 BaseApk/BaseVersion，且目标版本更高。'
        }
        $old = Get-Asset $OldApk
        $baseline = $PreviousManifest.assets.android
        if ($PreviousManifest.schemaVersion -ne 1 -or $PreviousManifest.version -ne $OldVersion -or
            $baseline.sha256 -cne $old.sha256 -or $baseline.size -ne $old.size) {
            throw '基线 APK 的实际大小/哈希或版本与上一正式清单不一致。'
        }
        $oldIdentity = Get-ApkIdentity $OldApk
        $newIdentity = Get-ApkIdentity $NewApk
        if ($oldIdentity.version -ne $OldVersion -or $newIdentity.version -ne $NewVersion -or
            $oldIdentity.versionCode -ge $newIdentity.versionCode) {
            throw [System.Security.SecurityException]::new('已验证基线与目标的真实版本或 versionCode 不满足升级条件，停止发布。')
        }
        if (-not $PythonCommand) {
            $localPython = Join-Path (Split-Path -Parent $PSScriptRoot) 'build/delta-venv/Scripts/python.exe'
            if (Test-Path -LiteralPath $localPython) { $PythonCommand = $localPython } else { $PythonCommand = 'python' }
        }
        $patchName = "Plai-android-$OldVersion-to-$NewVersion.patch"
        Assert-ArtifactName $patchName '.patch'
        $patchPath = Join-Path (Split-Path -Parent (Get-Item -LiteralPath $NewApk).FullName) $patchName
        $buildPrefix = [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $PSScriptRoot) 'build')) + [IO.Path]::DirectorySeparatorChar
        if (-not ([IO.Path]::GetFullPath($patchPath)).StartsWith($buildPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw '仅允许在仓库 build 目录内生成和清理补丁，请把目标 APK 放到 build 后重试。'
        }
        $cleanupAllowed = $true
        # 不沿用上次预览遗留的补丁；只能接受本次 --verify 成功产出的实际字节。
        $sidecarPath = $patchPath + '.json'
        if (Test-Path -LiteralPath $sidecarPath) {
            Remove-Item -LiteralPath $sidecarPath -Force
        }
        Remove-Item -LiteralPath $patchPath -Force -ErrorAction SilentlyContinue
        & $PythonCommand (Join-Path $PSScriptRoot 'create_apk_delta.py') --old $OldApk --new $NewApk --output $patchPath --verify | Out-Host
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $patchPath -PathType Leaf)) {
            throw '补丁生成或完整还原验证失败，请检查 Python 与 requirements-delta.txt 依赖。'
        }
        if ((Get-Asset $OldApk).sha256 -ne $old.sha256 -or (Get-Asset $NewApk).sha256 -ne $NewAsset.sha256) {
            throw '补丁生成期间新旧 APK 发生变化。'
        }
        $patch = Get-Asset $patchPath
        if ($patch.size -le 0 -or $patch.size -ge $NewAsset.size * 0.8 -or ($NewAsset.size - $patch.size) -lt 1MB) {
            throw '补丁未达到小于全量 80% 且至少节省 1MiB 的门槛。'
        }
        Write-Host "增量已验证：$($patch.name)，$($patch.size) 字节（完整 APK $($NewAsset.size) 字节）。"
        return @{ file = $patchPath; manifest = [ordered]@{
            format = 'plai-bsdiff-gzip-v1'; fromVersion = $OldVersion; fromSha256 = $old.sha256; fromSize = $old.size
            name = $patch.name; path = "releases/$NewVersion/$($patch.name)"; size = $patch.size; sha256 = $patch.sha256
        } }
    } catch [System.Security.SecurityException] {
        throw
    } catch {
        Write-Warning "增量不可用：$($_.Exception.Message)"
        if ($cleanupAllowed) {
            Remove-Item -LiteralPath $patchPath -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath ($patchPath + '.json') -Force -ErrorAction SilentlyContinue
        }
        return $null
    }
}

function ConvertTo-DeltaChainStep($DeltaManifest, [string]$TargetVersion,
    $TargetAsset, [string]$StepNotes, [string]$StepAnnouncement) {
    return [ordered]@{
        format = $DeltaManifest.format
        fromVersion = $DeltaManifest.fromVersion
        fromSha256 = $DeltaManifest.fromSha256
        fromSize = $DeltaManifest.fromSize
        toVersion = $TargetVersion
        targetAsset = [ordered]@{
            name = $TargetAsset.name
            path = $TargetAsset.path
            size = $TargetAsset.size
            sha256 = $TargetAsset.sha256
        }
        notes = $StepNotes
        announcement = $StepAnnouncement
        name = $DeltaManifest.name
        path = $DeltaManifest.path
        size = $DeltaManifest.size
        sha256 = $DeltaManifest.sha256
    }
}

function New-DeltaChain($PreviousManifest, $DeltaManifest, [string]$TargetVersion,
    $TargetAsset, [string]$StepNotes, [string]$StepAnnouncement, [int]$KeepVersions) {
    if (-not $PreviousManifest -or -not $DeltaManifest) { return @() }
    $previousAndroid = $PreviousManifest.assets.android
    $chain = [System.Collections.Generic.List[object]]::new()
    foreach ($step in @($previousAndroid.deltaChain)) {
        if ($null -ne $step) { $chain.Add($step) }
    }
    if ($chain.Count -gt 0) {
        $lastStep = $chain[$chain.Count - 1]
        if ($lastStep.toVersion -ne $PreviousManifest.version -or
            $lastStep.targetAsset.sha256 -cne $previousAndroid.sha256 -or
            $lastStep.targetAsset.size -ne $previousAndroid.size) {
            $chain.Clear()
        }
    }
    if ($chain.Count -eq 0 -and $previousAndroid.delta) {
        $chain.Add((ConvertTo-DeltaChainStep $previousAndroid.delta $PreviousManifest.version `
            $previousAndroid $PreviousManifest.notes $PreviousManifest.announcement))
    }
    if ($DeltaManifest.fromVersion -ne $PreviousManifest.version -or
        $DeltaManifest.fromSha256 -cne $previousAndroid.sha256 -or
        $DeltaManifest.fromSize -ne $previousAndroid.size) {
        return @()
    }
    $chain.Add((ConvertTo-DeltaChainStep $DeltaManifest $TargetVersion `
        $TargetAsset $StepNotes $StepAnnouncement))
    $maximumSteps = [Math]::Max(0, $KeepVersions - 1)
    while ($chain.Count -gt $maximumSteps) { $chain.RemoveAt(0) }
    return $chain.ToArray()
}

if ($Notes.Length -gt 12000 -or $Announcement.Length -gt 12000) { throw '更新说明或公告超过 12000 字符。' }
if ($PSCmdlet.ParameterSetName -eq 'Publish' -and -not (Test-Path -LiteralPath $IdentityFile -PathType Leaf)) { throw 'SSH 私钥文件不存在。' }
if ($PSCmdlet.ParameterSetName -eq 'Publish' -and (-not $BaseApk -or -not $BaseVersion)) {
    throw '在线更新仅发布增量，必须提供上一正式版 BaseApk 和 BaseVersion。'
}

$android = Get-Asset $AndroidApk
Assert-ArtifactName $android.name '.apk'

# 资源闸门（fail-closed）：进到这一步说明已即将发布，先确认 release 资源压缩
# 没有把「只在 Dart 侧以字符串引用」的资源删掉，缺一个就终止，不做任何上传。
Assert-RequiredResourcesPresent -ApkPath $AndroidApk -RequiredResources $RequiredResources
$targetIdentity = Get-ApkIdentity $AndroidApk
if ($targetIdentity.version -ne $Version) { throw '目标 APK 实际 versionName 与发布版本不一致，停止发布。' }

$releasePath = "releases/$Version"
$assets = [ordered]@{
    'android' = [ordered]@{ name = $android.name; path = "$releasePath/$($android.name)"; size = $android.size; sha256 = $android.sha256 }
}
if ($IosStoreUrl) { $assets['ios'] = [ordered]@{ storeUrl = $IosStoreUrl } }
$manifest = [ordered]@{ schemaVersion = 1; version = $Version; versionCode = $targetIdentity.versionCode; notes = $Notes; announcement = $Announcement; assets = $assets }
$delta = $null
$previous = $null
if ($PSCmdlet.ParameterSetName -eq 'Publish') {
    # 正式发布身份闸门失败必须终止，不能作为可选补丁错误吞成全量。
    $previous = Get-PreviousReleaseManifest $HostName ''
    $previousCode = Get-VerifiedBaselineCode $previous $BaseApk $HostName
    if ($targetIdentity.versionCode -le $previousCode) { throw '目标 versionCode 未大于上一正式版，停止发布。' }
}
if ($BaseApk -or $BaseVersion) {
    if ($PSCmdlet.ParameterSetName -ne 'Publish') {
        try { $previous = Get-PreviousReleaseManifest $HostName $BaseManifest }
        catch { Write-Warning "无法核对上一正式版，增量回退全量：$($_.Exception.Message)" }
    }
    $delta = New-OptionalDelta $BaseApk $BaseVersion $AndroidApk $Version $android $previous $PythonExe
    if ($delta) { $assets.android['delta'] = $delta.manifest }
}
if ($delta -and $previous) {
    $chain = @(New-DeltaChain $previous $delta.manifest $Version $assets.android $Notes $Announcement $KeepReleases)
    if ($chain.Count -gt 0) { $assets.android['deltaChain'] = $chain }
}
if ($PSCmdlet.ParameterSetName -eq 'Publish' -and -not $delta) {
    throw '相邻版本补丁不可用，停止在线更新发布。请修复基线或补丁生成后重试。'
}
if ($PrepareOnly) {
    [IO.File]::WriteAllText([IO.Path]::GetFullPath($ManifestOutput), ($manifest | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
    Write-Host "本地清单已准备：$ManifestOutput（未连接 SSH、未上传）。"
    return
}

# 保留策略：只保留按语义版本排序后的最新 N 个版本目录，更旧的整体删除。
# 用占位符注入本地变量，避免 PowerShell 提前展开脚本里的 shell 变量。
# 只匹配「数字点分（可带 -预发布 / +构建）」的目录名，因此 .staging-* 等不会被误删。
$pruneTemplate = @'
set -e
cd 'REMOTE_DIR/releases'
versions=$(find . -maxdepth 1 -mindepth 1 -type d -printf '%f\n' | grep -E '^[0-9]+(\.[0-9]+)*([-+][0-9A-Za-z.-]+)?$' | sort -V)
if [ -z "$versions" ]; then echo 'prune: no release dirs'; exit 0; fi
total=$(printf '%s\n' "$versions" | wc -l)
kept=$(printf '%s\n' "$versions" | tail -n KEEP_N | tr '\n' ' ')
if [ "$total" -le KEEP_N ]; then echo "prune: kept $kept"; exit 0; fi
printf '%s\n' "$versions" | head -n -KEEP_N | while read -r v; do
  if [ "$v" = "CURRENT_VERSION" ]; then continue; fi
  rm -rf -- "./$v"
  echo "prune: removed $v"
done
echo "prune: kept $kept"
'@
$pruneCommand = $pruneTemplate.
    Replace('REMOTE_DIR', $RemoteDirectory).
    Replace('KEEP_N', "$KeepReleases").
    Replace('CURRENT_VERSION', $Version).
    # here-string 原样保留源文件的换行符。本文件在 Windows 上存为 CRLF，
    # 直接发给 Linux shell 会让每行末尾多出一个 \r，报
    # "set: -: invalid option" / "cd: $'...\r': No such file or directory"。
    # 发送前统一归一化为 LF。
    Replace("`r`n", "`n").
    Replace("`r", "")

$temporaryDirectory = Join-Path ([IO.Path]::GetTempPath()) ("plai-update-$Version-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $temporaryDirectory | Out-Null
try {
    $manifestPath = Join-Path $temporaryDirectory 'latest.json'
    [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
    $stage = ".staging-$Version-" + [guid]::NewGuid().ToString('N')
    $target = "$SshUser@$HostName"
    $sshBase = @('-i', $IdentityFile, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes', '-p', $SshPort, $target)

    & ssh @sshBase "set -eu; test ! -e '$RemoteDirectory/releases/$Version'; mkdir -p '$RemoteDirectory/$stage' '$RemoteDirectory/releases'"
    if ($LASTEXITCODE -ne 0) { throw '无法创建 ECS staging 目录。' }
    $uploadFiles = @($AndroidApk, $manifestPath)
    if ($delta) { $uploadFiles += $delta.file }
    & scp -i $IdentityFile -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -P $SshPort -- @uploadFiles "${target}:$RemoteDirectory/$stage/"
    if ($LASTEXITCODE -ne 0) { throw '上传 ECS staging 目录失败。' }

    $manifestHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $manifestPath).Hash.ToLowerInvariant()
    $hashLines = "'$($android.sha256)  $($android.name)' '$manifestHash  latest.json'"
    $sizeChecks = "test `"`$(stat -c%s '$($android.name)')`" -eq $($android.size);"
    if ($delta) {
        $hashLines += " '$($delta.manifest.sha256)  $($delta.manifest.name)'"
        $sizeChecks += " test `"`$(stat -c%s '$($delta.manifest.name)')`" -eq $($delta.manifest.size);"
    }
    $remoteCommand = "set -eu; cd '$RemoteDirectory/$stage'; printf '%s\n' $hashLines | sha256sum -c -; $sizeChecks cd '$RemoteDirectory'; test ! -e 'releases/$Version'; mv '$stage' 'releases/$Version'; mv 'releases/$Version/latest.json' 'latest.json'"
    & ssh @sshBase $remoteCommand
    if ($LASTEXITCODE -ne 0) { throw 'ECS 原子发布失败；latest.json 未被替换。' }
    Write-Host "发布成功：https://$HostName/downloads/plai/latest.json"

    # 用户 2026-11-03 的要求：每次发布都要同步 README 的版本记录（见 编码约定.md §11）。
    # 这里只做检查与提醒，不自动改文件——版本记录要写给人看，得人写。
    $readmePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'README.md'
    $readmeOk = (Test-Path -LiteralPath $readmePath) -and
        ([IO.File]::ReadAllText($readmePath).Contains("### $Version（"))
    if ($readmeOk) {
        Write-Host "README 版本记录：已包含 $Version 小节。"
    } else {
        Write-Warning "README.md 还没有「### $Version（」这一节：请在「🏷 版本记录」顶部补上本次发布说明后再提交（编码约定 §11）。"
    }

    # 清理旧版本放在发布成功之后：即使清理失败，本次发布也已经生效，不回滚、不报错中断。
    & ssh @sshBase $pruneCommand
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "旧版本清理失败（本次发布已成功生效）。请手动检查 $RemoteDirectory/releases。"
    }
} finally {
    Remove-Item -LiteralPath $temporaryDirectory -Recurse -Force -ErrorAction SilentlyContinue
}
