# Exercise the real generator and submit queue with local fixtures only.
$ErrorActionPreference = 'Stop'
$temporary = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$root = Join-Path $temporary ('winget-ci-' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $root | Out-Null

function Assert-True([bool]$condition, [string]$message) {
  if (-not $condition) { throw $message }
}

$base = 'a' * 40
$knownPrs = '[]'
$comparisonStatus = 'behind'
$comparisonAhead = 0
$comparisonBase = $base
$seen = [System.Collections.Generic.List[string]]::new()
# The script runs in a child scope; these mocks prevent touching GitHub.
function Start-Sleep { param($Seconds) }
function gh {
  $call = $args -join ' '
  $seen.Add($call)
  $global:LASTEXITCODE = 0
  switch -Regex ($call) {
    '^api repos/fixture/upstream/compare/master\.\.\.fixture:master$' { return (@{ahead_by=$comparisonAhead;status=$comparisonStatus;merge_base_commit=@{sha=$comparisonBase}} | ConvertTo-Json -Depth 3 -Compress) }
    '^api --method POST repos/fixture/fork/merge-upstream ' { throw 'Must not attempt master synchronization' }
    '^api repos/fixture/fork/git/ref/heads/master ' { return $base }
    '^pr list ' { return $knownPrs }
    '^api repos/fixture/upstream/contents/' { return '[{"type":"dir","name":"1.0.0"}]' }
    '^api --method POST repos/fixture/fork/git/refs .*ref=refs/heads/fixture\.Broken-' {
      $global:LASTEXITCODE = 1
      return 'gh: Not Found (HTTP 404)'
    }
    '^api repos/fixture/fork/git/commits/' { return $base }
    '^api --method POST repos/fixture/fork/git/refs .*ref=refs/heads/fixture\.Working-' { return '{}' }
    '^api repos/fixture/fork/contents/' { return '[]' }
    '^api --method PUT repos/fixture/fork/contents/' { return '{}' }
    '^api --method POST repos/fixture/upstream/pulls ' { return '{"html_url":"https://example.invalid/pr/1"}' }
    default { throw "Unexpected GitHub call: $call" }
  }
}

$oldTokens = @{}
foreach ($name in 'WINGET_TOKEN', 'GH_TOKEN', 'GITHUB_TOKEN') {
  $oldTokens[$name] = [Environment]::GetEnvironmentVariable($name)
}
try {
  $cfg = Get-Content -LiteralPath "$PSScriptRoot/../apps.json" -Raw -Encoding UTF8 | ConvertFrom-Json
  $rows = @($cfg.packages | Where-Object id -in @('rockbenben.RcloneDeck','rockbenben.SubtitleTranslator','rockbenben.ImgPrompt'))
  Assert-True ($rows.Count -eq 3) 'Missing package fixtures in apps.json'
  @{packages=$rows} | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath "$root/apps.json" -Encoding utf8
  & "$PSScriptRoot/generate-manifests.ps1" -ConfigPath "$root/apps.json" -OutRoot "$root/output"
  foreach ($p in $rows) {
    $prefix = "$root/output/$($p.folder)/$($p.version)/$($p.id)"
    $installer = Get-Content -LiteralPath "$prefix.installer.yaml" -Raw -Encoding UTF8
    $locale = Get-Content -LiteralPath "$prefix.locale.en-US.yaml" -Raw -Encoding UTF8
    $url = "https://github.com/$($p.repo)/releases/tag/$($p.tag)"
    Assert-True ($locale -match "(?m)^ReleaseNotesUrl: $([regex]::Escape($url))\r?$") "Release notes are not the configured tag: $($p.id)"
    if ($p.id -eq 'rockbenben.RcloneDeck') {
      Assert-True ($installer -match '(?m)^Dependencies:\r?\n  PackageDependencies:\r?\n  - PackageIdentifier: Rclone\.Rclone\r?$') 'RcloneDeck dependency was lost'
    } else {
      Assert-True ($installer -notmatch '(?m)^Dependencies:') "Unexpected dependency block for $($p.id)"
    }
    if ($p.id -eq 'rockbenben.SubtitleTranslator') {
      Assert-True ($locale -match '(?m)^PrivacyUrl: https://github\.com/rockbenben/subtitle-translator/blob/main/PRIVACY\.md\r?$') 'Subtitle Translator privacy link was lost'
    } else {
      Assert-True ($locale -notmatch '(?m)^PrivacyUrl:') "Unexpected privacy URL for $($p.id)"
    }
  }

  $env:WINGET_TOKEN = 'fixture-token-not-used-for-network'
  $packages = foreach ($folder in 'Broken', 'Working') {
    $dir = Join-Path $root "manifests/$folder/2.0.0"
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    'fixture' | Set-Content -LiteralPath "$dir/rockbenben.$folder.yaml"
    @{id="rockbenben.$folder"; version='2.0.0'; folder=$folder; repo='fixture/tool'; tag='tool-2.0.0'}
  }
  ConvertTo-Json -InputObject @($packages) | Set-Content -LiteralPath "$root/pending.json" -Encoding utf8
  $failure = $null
  try {
    & "$PSScriptRoot/submit-manifest-pr.ps1" -PendingFile "$root/pending.json" -ManifestRoot "$root/manifests" -Fork 'fixture/fork' -Upstream 'fixture/upstream'
  } catch { $failure = $_.Exception.Message }
  Assert-True ($failure -eq 'WinGet submission failed for: rockbenben.Broken 2.0.0') "Partial submission result: '$failure'; calls: $($seen -join '; ')"
  Assert-True (($seen -match '^api repos/fixture/fork/git/commits/').Count -eq 1) 'Ref failure did not probe fork visibility'
  Assert-True (($seen -match '^api --method POST repos/fixture/fork/merge-upstream ').Count -eq 0) 'Fork master was mutated'
  Assert-True (($seen -match '^api repos/fixture/upstream/compare/').Count -eq 1) 'Fork ancestry was not checked once'
  Assert-True (($seen -match '^api --method POST repos/fixture/upstream/pulls .*head=fixture:fixture\.Working-').Count -eq 1) 'Broken package blocked the later package'

  $seen.Clear()
  $packages = @($packages | Where-Object folder -eq 'Working')
  ConvertTo-Json -InputObject $packages | Set-Content -LiteralPath "$root/pending.json" -Encoding utf8
  & "$PSScriptRoot/submit-manifest-pr.ps1" -PendingFile "$root/pending.json" -ManifestRoot "$root/manifests" -Fork 'fixture/fork' -Upstream 'fixture/upstream'
  Assert-True ($LASTEXITCODE -eq 0) 'An entirely successful submission failed'
  Assert-True (($seen -match '^api --method POST repos/fixture/upstream/pulls ').Count -eq 1) 'Successful submission did not open a PR'
  # A divergent fork or changed ref must never create a submission branch.
  foreach ($case in @('diverged', 'changed-ref')) {
    $seen.Clear()
    $comparisonStatus = if ($case -eq 'diverged') { 'diverged' } else { 'behind' }
    $comparisonAhead = if ($case -eq 'diverged') { 1 } else { 0 }
    $comparisonBase = if ($case -eq 'changed-ref') { 'b' * 40 } else { $base }
    $failure = $null
    try {
      & "$PSScriptRoot/submit-manifest-pr.ps1" -PendingFile "$root/pending.json" -ManifestRoot "$root/manifests" -Fork 'fixture/fork' -Upstream 'fixture/upstream'
    } catch { $failure = $_.Exception.Message }
    Assert-True ($failure -eq 'WinGet submission failed for: rockbenben.Working 2.0.0') "Unsafe fork $case accepted"
    Assert-True (($seen -match '^api --method (POST|PUT) ').Count -eq 0) 'Unsafe fork was mutated'
  }
  $comparisonStatus = 'behind'
  $comparisonAhead = 0
  $comparisonBase = $base
  # Next run must not duplicate the successful PR from the partial run.
  $seen.Clear()
  $knownPrs = '[{"number":1,"state":"OPEN","headRefName":"fixture.Working-2.0.0-existing"}]'
  & "$PSScriptRoot/submit-manifest-pr.ps1" -PendingFile "$root/pending.json" -ManifestRoot "$root/manifests" -Fork 'fixture/fork' -Upstream 'fixture/upstream'
  Assert-True ($LASTEXITCODE -eq 0) 'An existing open PR was not skipped cleanly'
  Assert-True (($seen -match '^api --method (POST|PUT) ').Count -eq 0) 'The open PR was submitted again'

  $seen.Clear()
  '[]' | Set-Content -LiteralPath "$root/pending.json" -Encoding utf8
  & "$PSScriptRoot/submit-manifest-pr.ps1" -PendingFile "$root/pending.json" -ManifestRoot "$root/manifests" -Fork 'fixture/fork' -Upstream 'fixture/upstream'
  Assert-True ($seen.Count -eq 0) 'Empty queue called GitHub'
  Write-Host 'Manifest fields and submit queue checks passed.'
} finally {
  foreach ($name in $oldTokens.Keys) {
    [Environment]::SetEnvironmentVariable($name, $oldTokens[$name])
  }
  $resolved = [IO.Path]::GetFullPath($root)
  if ([IO.Path]::GetDirectoryName($resolved).TrimEnd('\') -ne $temporary.TrimEnd('\')) { throw 'Unexpected fixture cleanup path' }
  Remove-Item -LiteralPath $resolved -Recurse -Force
}

