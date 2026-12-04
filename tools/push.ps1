param(
    [string]$Repo = "milsonshen/CarMode-DLNA",
    [string]$Root = "D:\workspace\CarMode-Patch",
    [string]$Branch = "main",
    [string]$Message = "feat: CarMode DLNA patch (dylib inject + TS muxer + SSDP/SOAP)"
)
$ErrorActionPreference = 'Stop'
$tok = (Get-Content "D:\workspace\.ghtok" -Raw).Trim()
$h = @{ Authorization = "token $tok"; "User-Agent" = "carmode-patch-push"; "Accept" = "application/vnd.github+json" }

function Api($path, $method = "GET", $payload = $null) {
    $uri = "https://api.github.com$path"
    if ($null -eq $payload) {
        return Invoke-RestMethod -Uri $uri -Method $method -Headers $h -TimeoutSec 90
    }
    $json = $payload | ConvertTo-Json -Depth 12 -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
    return Invoke-RestMethod -Uri $uri -Method $method -Headers $h -Body $bytes -ContentType "application/json; charset=utf-8" -TimeoutSec 120
}

# ensure repo exists
$exists = $true
try { Api "/repos/$Repo" | Out-Null } catch { $exists = $false }
if (-not $exists) {
    Api "/user/repos" "POST" @{ name = ($Repo -split '/')[1]; private = $false; auto_init = $false } | Out-Null
    Write-Host "repo created: $Repo"
    Start-Sleep -Seconds 2
}

$parent = $null
try { $parent = (Api "/repos/$Repo/git/ref/heads/$Branch").object.sha } catch { $parent = $null }

if (-not $parent) {
    # A brand-new repo has no HEAD, and the blob API refuses empty repositories.
    # Seed it with one file through the contents API first.
    Write-Host "seeding empty repo"
    $seed = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("# CarMode DLNA`n"))
    Api "/repos/$Repo/contents/README.md" "PUT" @{
        message = "chore: seed repo"; content = $seed; branch = $Branch
    } | Out-Null
    Start-Sleep -Seconds 2
    $parent = (Api "/repos/$Repo/git/ref/heads/$Branch").object.sha
}
Write-Host "remote head: $parent"

$skipDirs = @('.git', '__pycache__', 'build', 'dist', 'DerivedData', 'payload')
$skipExt = @('.pyc', '.ipa', '.zip', '.exe', '.bin', '.dylib')
$skipNames = @('README.md')

$files = Get-ChildItem -Path $Root -Recurse -File | Where-Object {
    $rel = $_.FullName.Substring($Root.Length + 1)
    $parts = $rel -split '\\'
    $okDir = $true
    if ($parts.Count -gt 1) {
        foreach ($p in $parts[0..($parts.Count - 2)]) { if ($skipDirs -contains $p) { $okDir = $false } }
    }
    $okDir -and ($skipExt -notcontains $_.Extension.ToLower())
}

$entries = @()
foreach ($f in $files) {
    $rel = $f.FullName.Substring($Root.Length + 1).Replace('\', '/')
    $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($f.FullName))
    $res = Api "/repos/$Repo/git/blobs" "POST" @{ content = $b64; encoding = "base64" }
    $mode = if ($f.Extension -eq '.sh') { "100755" } else { "100644" }
    $entries += @{ path = $rel; mode = $mode; type = "blob"; sha = $res.sha }
    Write-Host ("  blob {0} {1}" -f $rel, $res.sha.Substring(0, 8))
}

$tree = Api "/repos/$Repo/git/trees" "POST" @{ tree = $entries }
Write-Host "tree: $($tree.sha)"

$commitBody = @{ message = $Message; tree = $tree.sha }
if ($parent) { $commitBody.parents = @($parent) }
$commit = Api "/repos/$Repo/git/commits" "POST" $commitBody
Write-Host "commit: $($commit.sha)"

if ($parent) {
    Api "/repos/$Repo/git/refs/heads/$Branch" "PATCH" @{ sha = $commit.sha; force = $true } | Out-Null
} else {
    Api "/repos/$Repo/git/refs" "POST" @{ ref = "refs/heads/$Branch"; sha = $commit.sha } | Out-Null
}
Write-Host "PUSHED $($commit.sha)"
