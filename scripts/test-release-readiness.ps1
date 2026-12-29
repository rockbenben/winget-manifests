$ErrorActionPreference = 'Stop'
$temporary = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$root = Join-Path $temporary ('winget-readiness-' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $root | Out-Null
$hash = 'a' * 64

# All requests are answered by local fixtures, including upstream publication state.
function Invoke-RestMethod {
    param($Uri, $Headers, $TimeoutSec)
    if ($Uri -like '*/releases?per_page=100') { return $global:WingetReadinessReleases }
    return @([pscustomobject]@{type='dir'; name='0.1.0'})
}

function Write-Config($package) {
    @{packages=@($package)} | ConvertTo-Json -Depth 12 | Set-Content (Join-Path $root 'apps.json') -Encoding utf8
}

function New-Package {
    return [pscustomobject]@{
        id='rockbenben.TestTool'; repo='fixture/tool'; folder='TestTool'; version='0.1.0'; tag='v0.1.0'; releaseDate='2026-11-01'
        tagPattern='v{version}'; assetNamePattern='Tool-{version}-x64.zip'; requiredAssets=@('SHA256SUMS.txt')
        architecturePatterns=[pscustomobject]@{arm64='Tool-{version}-arm64.zip'}
        installer=[pscustomobject]@{type='zip'; assetName='old.zip'; url='https://example.com/old.zip'; sha256=$hash}
        arp=$null
    }
}

function New-Release([bool]$complete, [bool]$arm64) {
    $names = @('Tool-0.2.0-x64.zip')
    if ($complete) { $names += 'SHA256SUMS.txt' }
    if ($arm64) { $names += 'Tool-0.2.0-arm64.zip' }
    return [pscustomobject]@{
        tag_name='v0.2.0'; draft=$false; prerelease=$false; published_at='2026-11-11T00:00:00Z'
        assets=@($names | ForEach-Object { [pscustomobject]@{name=$_; digest="sha256:$hash"; browser_download_url="https://example.com/$_"} })
    }
}

try {
    foreach ($scenario in 'incomplete', 'ready', 'missing-required-zip', 'missing-supported-arm64', 'paused') {
        $package = New-Package
        if ($scenario -eq 'paused') { $package | Add-Member paused $true }
        if ($scenario -eq 'missing-required-zip') { $package.requiredAssets += 'Tool-{version}-arm64.zip' }
        if ($scenario -eq 'missing-supported-arm64') {
            $package | Add-Member installerVariants @([pscustomobject]@{architectures=@('arm64')})
        }
        Write-Config $package
        $global:WingetReadinessReleases = @(New-Release ($scenario -ne 'incomplete') ($scenario -eq 'ready'))
        & "$PSScriptRoot/update-apps-json.ps1" -ConfigPath "$root/apps.json" -PendingFile "$root/pending.json"
        $updated = (Get-Content "$root/apps.json" -Raw | ConvertFrom-Json).packages[0]
        $pending = @(Get-Content "$root/pending.json" -Raw | ConvertFrom-Json)
        if ($scenario -eq 'ready') {
            if ($updated.version -ne '0.2.0' -or $updated.installerVariants[0].architectures[0] -ne 'arm64' -or $pending.Count -ne 1) { throw 'Complete release was not selected with ARM64' }
        } elseif ($updated.version -ne '0.1.0' -or $pending.Count -ne 0) {
            throw "Incomplete release was selected: $scenario"
        }
    }
    # A same-version archive replacement must survive pending-version retries without changing future asset names.
    foreach ($scenario in 'overridden', 'future-standard', 'missing-setup') {
        $package = New-Package
        $overrideVersion = if ($scenario -eq 'overridden') { '0.2.0' } else { '0.1.0' }
        $package | Add-Member assetOverrides ([pscustomobject]@{$overrideVersion=[pscustomobject]@{'Tool-0.2.0-x64.zip'='Tool-0.2.0-x64-fixed.zip';'Tool-0.2.0-arm64.zip'='Tool-0.2.0-arm64-fixed.zip'}})
        $package | Add-Member additionalInstallers @([pscustomobject]@{type='inno';architectures=@('x64');assetNamePattern='Tool-{version}-setup.exe';assetName='old.exe';url='https://example.com/old.exe';sha256=$hash})
        $release = New-Release $true $true
        if ($scenario -eq 'overridden') {
            foreach ($asset in $release.assets) {
                if ($asset.name -like '*.zip') {
                    $asset.name = $asset.name -replace '\.zip$', '-fixed.zip'
                    $asset.browser_download_url = "https://example.com/$($asset.name)"
                }
            }
        }
        if ($scenario -ne 'missing-setup') {
            $release.assets += [pscustomobject]@{name='Tool-0.2.0-setup.exe';digest="sha256:$hash";browser_download_url='https://example.com/Tool-0.2.0-setup.exe'}
        }
        $global:WingetReadinessReleases = @($release)
        Write-Config $package
        & "$PSScriptRoot/update-apps-json.ps1" -ConfigPath "$root/apps.json" -PendingFile "$root/pending.json"
        $updated = (Get-Content "$root/apps.json" -Raw | ConvertFrom-Json).packages[0]
        if ($scenario -eq 'missing-setup') {
            if ($updated.version -ne '0.1.0') { throw 'Incomplete mixed installer release was selected' }
            continue
        }
        $suffix = if ($scenario -eq 'overridden') { '-fixed.zip' } else { '.zip' }
        if ($updated.version -ne '0.2.0' -or $updated.installer.assetName -ne "Tool-0.2.0-x64$suffix" -or $updated.installerVariants[0].assetName -ne "Tool-0.2.0-arm64$suffix" -or $updated.additionalInstallers[0].assetName -ne 'Tool-0.2.0-setup.exe') { throw "Mixed installer asset selection failed: $scenario" }
        & "$PSScriptRoot/update-apps-json.ps1" -ConfigPath "$root/apps.json" -PendingFile "$root/pending.json"
        $retried = (Get-Content "$root/apps.json" -Raw | ConvertFrom-Json).packages[0]
        if ($retried.installer.assetName -ne $updated.installer.assetName -or $retried.installerVariants[0].assetName -ne $updated.installerVariants[0].assetName) { throw 'Pending retried with wrong assets' }
    }
    $live = Get-Content "$PSScriptRoot/../apps.json" -Raw | ConvertFrom-Json
    $selected = @($live.packages | Where-Object id -in @('rockbenben.QuickText','rockbenben.StashBay','rockbenben.LifeGuide'))
    $lifePackage = $selected | Where-Object id -eq 'rockbenben.LifeGuide'
    ($selected | Where-Object id -eq 'rockbenben.StashBay').version = ''
    @{packages=$selected} | ConvertTo-Json -Depth 12 | Set-Content "$root/generation.json" -Encoding utf8
    & "$PSScriptRoot/generate-manifests.ps1" -ConfigPath "$root/generation.json" -OutRoot "$root/output"
    if (Test-Path "$root/output/StashBay") { throw 'An unpublished package generated a manifest' }
    $quick = Get-Content "$root/output/QuickText/$((($selected | Where-Object id -eq 'rockbenben.QuickText').version))/rockbenben.QuickText.installer.yaml" -Raw
    if ($quick -notmatch 'InstallerType: inno' -or ([regex]::Matches($quick, '  InstallerType: zip')).Count -ne 2 -or ([regex]::Matches($quick, 'NestedInstallerType: portable')).Count -ne 2 -or $quick -notmatch 'Architecture: arm64' -or ([regex]::Matches($quick, '  Scope: user')).Count -ne 1) { throw 'Mixed installer types were not isolated per architecture' }
    $manifest = Get-Content "$root/output/LifeGuide/$($lifePackage.version)/rockbenben.LifeGuide.installer.yaml" -Raw
    if ($manifest -notmatch 'Architecture: arm64' -or $manifest -notmatch 'InstallerType: nullsoft') { throw 'Universal installer architectures were lost' }
    $pendingPackage = $selected | Where-Object id -eq 'rockbenben.StashBay'
    $pendingPackage.version='0.1.0'; $pendingPackage.installer.url='https://example.com/setup.exe'; $pendingPackage.installer.sha256=$hash
    @{packages=@($pendingPackage)} | ConvertTo-Json -Depth 12 | Set-Content "$root/inno.json" -Encoding utf8
    & "$PSScriptRoot/generate-manifests.ps1" -ConfigPath "$root/inno.json" -OutRoot "$root/inno"
    $inno = Get-Content "$root/inno/StashBay/0.1.0/rockbenben.StashBay.installer.yaml" -Raw
    if ($inno -notmatch 'InstallerType: inno') { throw 'Inno was generated as another installer type' }
    if ($inno -notmatch 'ProductCode: "\{[0-9A-Fa-f-]+\}_is1"') { throw 'Inno ProductCode must be quoted YAML' }
    Write-Host 'Release readiness, supported architectures, pending registration and installer-type checks passed.'
} finally {
    $resolved = [IO.Path]::GetFullPath($root)
    if ([IO.Path]::GetDirectoryName($resolved).TrimEnd('\') -ne $temporary.TrimEnd('\')) { throw 'Unexpected fixture cleanup path' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
