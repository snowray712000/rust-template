# rust-template 安裝程式（Windows）：
#   irm https://github.com/snowray712000/rust-template/releases/latest/download/install.ps1 | iex
#
# 偵測 CPU → 對映 target → 從 GitHub Release 下載 → 用 .sha256 驗證 → 解壓 →
# 放到 $env:LOCALAPPDATA\rust-template，並加進使用者 PATH（不需要系統管理員）。
# 環境變數：
#   VERSION=v1.2.3                 指定版本（預設 latest）
#   INSTALL_DIR=...                安裝位置
#   RUST_TEMPLATE_UPDATE_API=...    API 基底網址（測試用，預設 https://api.github.com）
# 檔名契約與 .github/workflows/release.yml、Cargo.toml binstall、src/update.rs 一致。

& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest 的進度條會讓下載慢很多
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $Name = 'rust-template'
    $Repo = 'snowray712000/rust-template'
    $ReleasesPage = "https://github.com/$Repo/releases"
    $Api = if ($env:RUST_TEMPLATE_UPDATE_API) { $env:RUST_TEMPLATE_UPDATE_API.TrimEnd('/') } else { 'https://api.github.com' }
    $InstallDir = if ($env:INSTALL_DIR) { $env:INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA $Name }

    function Fail($msg) {
        # 用 throw 而不是 exit：irm | iex 時 exit 會關掉使用者的 PowerShell 視窗
        throw "錯誤: $msg`nRelease 頁面: $ReleasesPage"
    }

    $arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
    $target = switch ($arch) {
        'X64'   { 'x86_64-pc-windows-msvc' }
        'Arm64' { 'aarch64-pc-windows-msvc' }
        default { Fail "不支援的 CPU 架構: $arch" }
    }

    if ($env:VERSION) {
        $ver = if ($env:VERSION.StartsWith('v')) { $env:VERSION } else { "v$($env:VERSION)" }
        $query = "$Api/repos/$Repo/releases/tags/$ver"
    } else {
        $query = "$Api/repos/$Repo/releases/latest"
    }

    Write-Host "查詢 $query"
    try {
        $rel = Invoke-RestMethod -Uri $query -Headers @{ 'Accept' = 'application/vnd.github+json'; 'User-Agent' = "$Name-installer" }
    } catch {
        Fail "查不到 Release（版本不存在、還沒發佈，或 GitHub API 被限流，請稍後再試）：$($_.Exception.Message)"
    }
    $tag = $rel.tag_name
    $assetName = "$Name-$tag-$target.zip"
    $asset = $rel.assets | Where-Object { $_.name -eq $assetName } | Select-Object -First 1
    $sha = $rel.assets | Where-Object { $_.name -eq "$assetName.sha256" } | Select-Object -First 1
    if (-not $asset) { Fail "$tag 沒有這個平台的檔案: $assetName" }
    if (-not $sha) { Fail "$tag 沒有 $assetName.sha256，無法驗證" }

    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("$Name-install-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        $zip = Join-Path $tmp $assetName
        Write-Host "下載 $assetName"
        Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zip -UseBasicParsing
        $shaText = (Invoke-WebRequest -Uri $sha.browser_download_url -UseBasicParsing).Content
        if ($shaText -is [byte[]]) { $shaText = [Text.Encoding]::ASCII.GetString($shaText) }
        $want = ($shaText.Trim() -split '\s+')[0].ToLower()
        $got = (Get-FileHash -Algorithm SHA256 -Path $zip).Hash.ToLower()
        if ($want -ne $got) { Fail "sha256 不符（預期 $want，實際 $got）" }
        Write-Host 'sha256 驗證通過'

        Expand-Archive -Path $zip -DestinationPath $tmp -Force
        $exe = Join-Path $tmp "$Name-$tag-$target\$Name.exe"
        if (-not (Test-Path $exe)) { Fail "壓縮檔裡找不到 $Name-$tag-$target\$Name.exe" }

        New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
        $dest = Join-Path $InstallDir "$Name.exe"
        if (Test-Path $dest) {
            # 執行中的 exe 不能覆蓋，但可以改名
            $old = "$dest.old"
            Remove-Item $old -Force -ErrorAction SilentlyContinue
            Move-Item $dest $old -Force
        }
        Copy-Item $exe $dest -Force
        Write-Host "已安裝 $Name $tag 到 $dest"
        & $dest --version

        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        $parts = @()
        if ($userPath) { $parts = $userPath -split ';' | Where-Object { $_ } }
        if ($parts -notcontains $InstallDir) {
            [Environment]::SetEnvironmentVariable('Path', (($parts + $InstallDir) -join ';'), 'User')
            $env:Path = "$env:Path;$InstallDir"
            Write-Host "已把 $InstallDir 加進使用者 PATH（新開的終端機才會生效）"
        }
    } finally {
        Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    }
}
