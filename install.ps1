# agentkit installer for Windows (Windows PowerShell 5.1 and PowerShell 7).
#
#   irm <update url>/install.ps1 | iex
#
# Rendered by `cargo xtask assemble` from release/install.ps1.in; Install-Agentkit holds the values of
# one distribution and release. Behaviour: openspec/reference/contracts/self-update.md section 9.
# Input comes only from the environment (and git's credential helpers for a download that needs a
# sign-in): AGENTKIT_INSTALL_VERSION, AGENTKIT_INSTALL_URL,
# AGENTKIT_INSTALL_VERSION_URL, AGENTKIT_TOKEN_<HOST>, AGENTKIT_USER_<HOST>, AGENTKIT_NO_SETUP,
# AGENTKIT_HOME, AGENTKIT_GIT, CI. Everything else in the environment (for example
# AGENTKIT_NO_SERVICE) reaches `agentkit setup` unchanged.
# The whole script is functions; the last line calls Install-Agentkit, so a truncated download
# runs nothing.

# --- output (stderr, ASCII markers, ux.md 8.1) ---------------------------------------------------

function Write-AkText {
    param([string] $Text)
    [Console]::Error.WriteLine($Text)
}

function Write-AkLine {
    param([string] $Marker, [string] $Text, [bool] $Colour)
    if ($Colour) {
        $code = switch ($Marker) { '+' { 32 } '~' { 32 } '!' { 33 } 'x' { 31 } default { 2 } }
        $esc = [char] 27
        [Console]::Error.WriteLine("$esc[${code}m$Marker$esc[0m $Text")
    } else {
        [Console]::Error.WriteLine("$Marker $Text")
    }
}

# Ends the run with an exit status. In an interactive `irm | iex` exit would close the user's
# PowerShell window, so the script stops there with $LASTEXITCODE set instead. Only property reads
# here: this also runs under Constrained Language Mode.
function Exit-AkInstall {
    param([int] $Code)
    if ($PSCommandPath -or [Console]::IsInputRedirected) {
        exit $Code
    }
    $global:LASTEXITCODE = $Code
    if ($Code -ne 0) {
        break
    }
}

# --- small helpers -----------------------------------------------------------------------------

function Get-AkRandom {
    [Guid]::NewGuid().ToString('N').Substring(0, 16)
}

function Test-AkVersion {
    param([string] $Version)
    $Version -cmatch '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\z'
}

function ConvertTo-AkJsonText {
    param([string] $Text)
    $Text.Replace('\', '\\').Replace('"', '\"')
}

# The version URL with {version} replaced (9.2); a URL without it is the version's base as is.
function Get-AkVersionBase {
    param([string] $Template, [string] $Version)
    $Template.Replace('{version}', $Version).TrimEnd('/')
}

# <HOST> of AGENTKIT_TOKEN_<HOST>: host, :port when not 443, upper-cased, other characters _ (cli.md 6).
function Get-AkHostEnvName {
    param([Uri] $Uri)
    $name = $Uri.Host
    if ($Uri.Port -ne 443) {
        $name = "${name}:$($Uri.Port)"
    }
    $name.ToUpperInvariant() -replace '[^A-Z0-9]', '_'
}

# The Authorization value for the host, or $null: basic with AGENTKIT_USER_<HOST>, else bearer.
function Get-AkAuthorization {
    param([string] $EnvName)
    $secret = [Environment]::GetEnvironmentVariable("AGENTKIT_TOKEN_$EnvName")
    if (-not $secret) {
        return $null
    }
    $user = [Environment]::GetEnvironmentVariable("AGENTKIT_USER_$EnvName")
    if ($user) {
        return 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${user}:$secret"))
    }
    "Bearer $secret"
}

# The password `git credential fill` gives for $GitHost, or $null (9.10 step 2). No
# GIT_TERMINAL_PROMPT=0: the user's helper may show its sign-in.
function Get-AkGitPassword {
    param([string] $GitHost)
    $git = (Find-AkGit).Path
    if (-not $git) {
        return $null
    }
    # Local scope: a caller's 'Stop' would turn git's stderr into a terminating error on 5.1.
    $ErrorActionPreference = 'Continue'
    $answer = "protocol=https`nhost=$GitHost`n" | & $git credential fill 2>$null
    foreach ($line in @($answer)) {
        if ("$line".StartsWith('password=')) {
            return "$line".Substring(9)
        }
    }
    $null
}

# First file named $Name in the absolute PATH entries (relative and empty ones skipped).
function Find-AkOnPath {
    param([string] $Name)
    foreach ($dir in ($env:Path -split ';')) {
        if (-not $dir -or -not [IO.Path]::IsPathRooted($dir)) {
            continue
        }
        $candidate = Join-Path $dir $Name
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return $candidate
        }
    }
    $null
}

# --- downloads (3.6, 9.10) -----------------------------------------------------------------------

# One HTTP exchange without following redirects: @{ Status; Location; Body }.
function Invoke-AkHop {
    param([Uri] $Uri, [hashtable] $Headers, [int] $TimeoutSec, [string] $UserAgent)
    $request = @{
        Uri                = $Uri
        Headers            = $Headers
        UserAgent          = $UserAgent
        TimeoutSec         = $TimeoutSec
        UseBasicParsing    = $true
        MaximumRedirection = 0
        ErrorAction        = 'SilentlyContinue'
    }
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        $request.SkipHttpErrorCheck = $true
    }
    try {
        $response = Invoke-WebRequest @request
    } catch {
        if ($null -ne $_.Exception.Response) {
            return @{ Status = [int] $_.Exception.Response.StatusCode; Location = $null; Body = $null }
        }
        throw "Could not download $($Uri.AbsoluteUri): $($_.Exception.Message)"
    }
    if ($null -eq $response) {
        throw "Could not download $($Uri.AbsoluteUri)"
    }
    $location = $response.Headers['Location']
    if ($location -is [array]) {
        $location = $location[0]
    }
    @{ Status = [int] $response.StatusCode; Location = $location; Body = $response.RawContentStream }
}

# GET with at most 5 redirects, every hop https://; the Authorization header only while the
# host is unchanged (9.10 step 5). Writes the body to $OutFile on 2xx; returns the status.
function Invoke-AkRequest {
    param([Uri] $Uri, [string] $OutFile, [bool] $Manifest, [string] $Authorization, [string] $UserAgent)
    $ProgressPreference = 'SilentlyContinue'
    $timeout = 600
    if ($Manifest) {
        $timeout = 10
    }
    $current = $Uri
    $sameHost = $true
    for ($hop = 0; $hop -le 5; $hop++) {
        if ($current.Scheme -ne 'https') {
            throw "Refusing to download over $($current.Scheme): $($current.AbsoluteUri)"
        }
        $sameHost = $sameHost -and ($current.Authority -eq $Uri.Authority)
        $headers = @{}
        if ($Manifest) {
            $headers.Accept = 'application/json'
        }
        if ($Authorization -and $sameHost) {
            $headers.Authorization = $Authorization
        }
        $reply = Invoke-AkHop -Uri $current -Headers $headers -TimeoutSec $timeout -UserAgent $UserAgent
        if ($reply.Status -ge 300 -and $reply.Status -lt 400 -and $reply.Location) {
            $current = New-Object Uri -ArgumentList $current, $reply.Location
            continue
        }
        if ($reply.Status -ge 200 -and $reply.Status -lt 300) {
            [IO.File]::WriteAllBytes($OutFile, $reply.Body.ToArray())
        }
        return $reply.Status
    }
    throw "Too many redirects for $($Uri.AbsoluteUri)"
}

# Anonymous first; on 401 or 404 one retry with the host's credential (9.10).
function Invoke-AkDownload {
    param([string] $Url, [string] $OutFile, [bool] $Manifest, [hashtable] $S)
    $uri = [Uri] $Url
    $status = Invoke-AkRequest -Uri $uri -OutFile $OutFile -Manifest $Manifest -UserAgent $S.UserAgent
    if ($status -ge 200 -and $status -lt 300) {
        return
    }
    $envName = Get-AkHostEnvName $uri
    # raw.githubusercontent.com serves private files to the github.com sign-in.
    $gitHost = $uri.Authority
    if ($uri.Host -eq 'raw.githubusercontent.com') {
        $gitHost = 'github.com'
    }
    if ($status -eq 401 -or $status -eq 404) {
        $authorization = Get-AkAuthorization $envName
        if (-not $authorization) {
            # Asked once per host and run.
            if (-not $S.ContainsKey("git:$gitHost")) {
                $S["git:$gitHost"] = Get-AkGitPassword $gitHost
            }
            if ($S["git:$gitHost"]) {
                $authorization = "Bearer $($S["git:$gitHost"])"
            }
        }
        if ($authorization) {
            $status = Invoke-AkRequest -Uri $uri -OutFile $OutFile -Manifest $Manifest -Authorization $authorization -UserAgent $S.UserAgent
            if ($status -ge 200 -and $status -lt 300) {
                return
            }
        }
    }
    if ($status -eq 401 -or $status -eq 403) {
        throw "$($uri.Host) refused the download (HTTP $status). Sign in to $gitHost with git once (for example git clone a private repository you can read there), or set AGENTKIT_TOKEN_$envName (and AGENTKIT_USER_$envName for a user name), then rerun."
    }
    if ($status -eq 404) {
        throw "$Url not found; if $($uri.Host) needs credentials, sign in to $gitHost with git once (for example git clone a private repository you can read there) or set AGENTKIT_TOKEN_$envName"
    }
    throw "Could not download $Url (HTTP $status)"
}

# --- steps 1 and 2: platform, inputs, manifest -------------------------------------------------

function Get-AkTarget {
    $cpu = $env:PROCESSOR_ARCHITEW6432
    if (-not $cpu) {
        $cpu = $env:PROCESSOR_ARCHITECTURE
    }
    $osArch = ''
    try {
        $osArch = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
    } catch {
        $osArch = ''
    }
    if ($osArch -eq 'Arm64') {
        $cpu = 'ARM64'
    }
    if ($cpu -ne 'AMD64') {
        throw "agentkit v1 has no build for Windows $cpu"
    }
    @{ Target = 'x86_64-pc-windows-msvc'; Cpu = $cpu }
}

function Read-AkInput {
    param([hashtable] $S)
    $S.Url = $S.UpdateUrl
    if ($env:AGENTKIT_INSTALL_URL) {
        $S.Url = $env:AGENTKIT_INSTALL_URL
    }
    $S.VersionUrlTemplate = $S.VersionUrl
    if ($env:AGENTKIT_INSTALL_VERSION_URL) {
        $S.VersionUrlTemplate = $env:AGENTKIT_INSTALL_VERSION_URL
    }
    if ($S.Url -notmatch '^https://.') {
        throw "AGENTKIT_INSTALL_URL must be an https:// URL: $($S.Url)"
    }
    if ($S.VersionUrlTemplate -notmatch '^https://.') {
        throw "AGENTKIT_INSTALL_VERSION_URL must be an https:// URL: $($S.VersionUrlTemplate)"
    }
    $S.Url = $S.Url.TrimEnd('/')
    $S.Want = $env:AGENTKIT_INSTALL_VERSION
    if ($S.Want -and -not (Test-AkVersion $S.Want)) {
        throw "AGENTKIT_INSTALL_VERSION must be a version X.Y.Z: $($S.Want)"
    }
    if ($env:AGENTKIT_HOME -and -not [IO.Path]::IsPathRooted($env:AGENTKIT_HOME)) {
        throw "AGENTKIT_HOME must be an absolute path: $env:AGENTKIT_HOME"
    }
    if (-not $env:LOCALAPPDATA) {
        throw 'LOCALAPPDATA is not set.'
    }
    $S.Bin = Join-Path $env:LOCALAPPDATA 'agentkit\bin\agentkit.exe'
}

function Read-AkManifest {
    param([hashtable] $S)
    $file = Join-Path $S.Temp 'manifest.json'
    if ($S.Want) {
        $base = Get-AkVersionBase $S.VersionUrlTemplate $S.Want
        Invoke-AkDownload -Url "$base/release.json" -OutFile $file -Manifest $true -S $S
    } else {
        Invoke-AkDownload -Url "$($S.Url)/latest.json" -OutFile $file -Manifest $true -S $S
    }
    try {
        $manifest = [IO.File]::ReadAllText($file) | ConvertFrom-Json
    } catch {
        throw 'The release manifest is not valid JSON.'
    }
    $version = [string] $manifest.version
    if (-not (Test-AkVersion $version)) {
        throw 'The release manifest has no valid version.'
    }
    if ($S.Want -and $version -ne $S.Want) {
        throw "release.json for $($S.Want) names version $version."
    }
    $entry = $null
    if ($manifest.artifacts) {
        $entry = $manifest.artifacts.($S.Target)
    }
    if (-not $entry) {
        throw "agentkit $($S.Distribution) has no build for Windows $($S.Cpu)"
    }
    $url = [string] $entry.url
    $S.V = $version
    $S.File = $url.Substring($url.LastIndexOf('/') + 1)
    $S.Sha = [string] $entry.sha256
    $size = $entry.size
    if ($S.File -cne "agentkit-$version-$($S.Target).tar.gz") {
        throw "The release manifest names an unexpected file for $($S.Target): $url"
    }
    if ($S.Sha -cnotmatch '^[0-9a-f]{64}\z') {
        throw "The release manifest has no valid sha256 for $($S.Target)."
    }
    if (-not ($size -is [int] -or $size -is [long]) -or $size -lt 1 -or $size -gt 67108864) {
        throw "The release manifest has no valid size for $($S.Target)."
    }
    $S.Size = [long] $size
}

# --- steps 3 to 6: already installed, download, verify, place ------------------------------------

function Test-AkCurrent {
    param([hashtable] $S)
    if (-not (Test-Path -LiteralPath $S.Bin)) {
        return $false
    }
    $item = Get-Item -LiteralPath $S.Bin -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "$($S.Bin) is a symlink to $($item.Target); remove it or update agentkit with the tool that installed it"
    }
    if ($item.PSIsContainer) {
        throw "$($S.Bin) is a folder; remove it, then rerun."
    }
    $line = ''
    try {
        $line = (& $S.Bin --version 2>$null | Select-Object -First 1)
    } catch {
        $line = ''
    }
    if ($line -ceq "agentkit $($S.V) ($($S.Target); $($S.Distribution))") {
        Write-AkLine '=' "agentkit $($S.V) is already installed at $($S.Bin)" -Colour $S.Colour
        return $true
    }
    $false
}

function Save-AkArchive {
    param([hashtable] $S)
    $base = Get-AkVersionBase $S.VersionUrlTemplate $S.V
    $archive = Join-Path $S.Temp $S.File
    Invoke-AkDownload -Url "$base/$($S.File)" -OutFile $archive -Manifest $false -S $S
    $size = (Get-Item -LiteralPath $archive -ErrorAction Stop).Length
    if ($size -ne $S.Size) {
        throw "The download has $size bytes; the release manifest says $($S.Size). Nothing was installed."
    }
    # .NET rather than Get-FileHash, whose module fails to load in a 5.1 started from PowerShell 7.
    $stream = [IO.File]::OpenRead($archive)
    try {
        $digest = [Security.Cryptography.SHA256]::Create().ComputeHash($stream)
    } finally {
        $stream.Dispose()
    }
    $sum = -join ($digest | ForEach-Object { $_.ToString('x2') })
    if ($sum -cne $S.Sha) {
        throw 'The download does not match its checksum. Nothing was installed.'
    }
    $human = '{0:0.0} KiB' -f ($S.Size / 1KB)
    if ($S.Size -ge 1MB) {
        $human = '{0:0.0} MiB' -f ($S.Size / 1MB)
    }
    $human = $human.Replace(',', '.')
    Write-AkLine '+' "Downloaded agentkit $($S.V) ($($S.Target), $human, checksum ok)" -Colour $S.Colour
}

function Install-AkBinary {
    param([hashtable] $S)
    $tar = Join-Path $env:SystemRoot 'System32\tar.exe'
    if (-not (Test-Path -LiteralPath $tar -PathType Leaf)) {
        throw 'tar.exe is missing from this Windows; install agentkit with the MSI or ask your IT team'
    }
    $entry = "agentkit-$($S.V)-$($S.Target)/agentkit.exe"
    $archive = Join-Path $S.Temp $S.File
    & $tar -xzf $archive -C $S.Temp $entry 2>$null
    $extracted = Join-Path $S.Temp $entry.Replace('/', '\')
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $extracted -PathType Leaf)) {
        throw "Could not extract $entry from $($S.File). Nothing was installed."
    }
    $dir = Split-Path -Parent $S.Bin
    $random = Get-AkRandom
    $new = Join-Path $dir ".agentkit-tmp-$random.exe"
    $old = Join-Path $dir ".agentkit-tmp-$random.old.exe"
    $moved = $false
    try {
        $null = New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop
        Copy-Item -LiteralPath $extracted -Destination $new -Force -ErrorAction Stop
        # A running agentkit.exe can be renamed, not overwritten.
        if (Test-Path -LiteralPath $S.Bin) {
            Move-Item -LiteralPath $S.Bin -Destination $old -ErrorAction Stop
            $moved = $true
        }
        Move-Item -LiteralPath $new -Destination $S.Bin -ErrorAction Stop
    } catch {
        if ($moved) {
            Move-Item -LiteralPath $old -Destination $S.Bin -ErrorAction SilentlyContinue
        }
        Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue
        throw "Could not write $($S.Bin): $($_.Exception.Message)"
    }
    if ($moved) {
        # Left for a later sweep while it is in use.
        Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue
    }
    Write-AkLine '+' "Installed $($S.Bin)" -Colour $S.Colour
}

# --- steps 7 and 8: PATH (9.4) -------------------------------------------------------------------

function Send-AkSettingChange {
    if (-not ('AgentkitInstaller.NativeMethods' -as [type])) {
        Add-Type -Namespace AgentkitInstaller -Name NativeMethods -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
'@
    }
    $result = [UIntPtr]::Zero
    # HWND_BROADCAST, WM_SETTINGCHANGE, SMTO_ABORTIFHUNG, 5 s.
    $null = [AgentkitInstaller.NativeMethods]::SendMessageTimeout([IntPtr] 0xffff, 0x1A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref] $result)
}

# Appends $Dir to the user Path unless an entry names it; keeps the value unexpanded and its kind.
function Add-AkUserPath {
    param([string] $Dir)
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
    try {
        $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
        $raw = ''
        if ($key.GetValueNames() -contains 'Path') {
            $raw = [string] $key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            if ($key.GetValueKind('Path') -eq [Microsoft.Win32.RegistryValueKind]::String) {
                $kind = [Microsoft.Win32.RegistryValueKind]::String
            }
        }
        $want = $Dir.TrimEnd('\')
        foreach ($entry in ($raw -split ';')) {
            if ($entry -and [Environment]::ExpandEnvironmentVariables($entry).TrimEnd('\') -eq $want) {
                return $false
            }
        }
        $value = $Dir
        if ($raw.TrimEnd(';')) {
            $value = $raw.TrimEnd(';') + ';' + $Dir
        }
        $key.SetValue('Path', $value, $kind)
    } finally {
        $key.Close()
    }
    Send-AkSettingChange
    $true
}

function Add-AkPath {
    param([hashtable] $S)
    $dir = Split-Path -Parent $S.Bin
    $S.PathAdded = Add-AkUserPath $dir
    $inSession = $false
    foreach ($entry in ($env:Path -split ';')) {
        if ($entry -and $entry.TrimEnd('\') -eq $dir) {
            $inSession = $true
        }
    }
    if (-not $inSession) {
        $env:Path = $env:Path.TrimEnd(';') + ';' + $dir
    }
    if ($S.PathAdded) {
        Write-AkLine '~' "Added $dir to your user PATH. Open a new terminal to use agentkit." -Colour $S.Colour
    }
}

# Another agentkit.exe on PATH before BIN's folder runs instead (SU-37). BIN's folder is appended
# to the user PATH, so without it every other copy on PATH comes first.
function Find-AkOtherCopy {
    param([hashtable] $S)
    $dir = Split-Path -Parent $S.Bin
    foreach ($entry in ($S.OriginalPath -split ';')) {
        if (-not $entry -or -not [IO.Path]::IsPathRooted($entry)) {
            continue
        }
        if ($entry.TrimEnd('\') -eq $dir) {
            return
        }
        $candidate = Join-Path $entry 'agentkit.exe'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            Write-AkLine '!' "Another agentkit is on your PATH at $candidate; the one that comes first runs" -Colour $S.Colour
            return
        }
    }
}

# --- step 9: receipt -----------------------------------------------------------------------------

function Save-AkReceipt {
    param([hashtable] $S)
    if ($env:AGENTKIT_HOME) {
        $data = Join-Path $env:AGENTKIT_HOME 'data'
    } else {
        $data = Join-Path $env:LOCALAPPDATA 'agentkit\data'
    }
    $file = Join-Path $data 'install.json'
    $now = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    $binJson = ConvertTo-AkJsonText $S.Bin
    $installedAt = $now
    $updatedAt = 'null'
    $added = [bool] $S.PathAdded
    if (Test-Path -LiteralPath $file -PathType Leaf) {
        $old = [IO.File]::ReadAllText($file)
        $oldBin = [regex]::Match($old, '"bin_path"\s*:\s*"([^"]*)"').Groups[1].Value
        if ($oldBin -and $oldBin -eq $binJson) {
            $value = [regex]::Match($old, '"installed_at"\s*:\s*"([^"]*)"').Groups[1].Value
            if ($value) {
                $installedAt = $value
            }
            $oldVersion = [regex]::Match($old, '"installed_version"\s*:\s*"([^"]*)"').Groups[1].Value
            if ($oldVersion -ne $S.V) {
                $updatedAt = "`"$now`""
            } else {
                $value = [regex]::Match($old, '"updated_at"\s*:\s*"([^"]*)"').Groups[1].Value
                if ($value) {
                    $updatedAt = "`"$value`""
                }
            }
            if ($old -match '"path_entry_added"\s*:\s*true') {
                $added = $true
            }
        }
    }
    $addedJson = 'false'
    if ($added) {
        $addedJson = 'true'
    }
    $json = "{`n  `"schema`": 1,`n  `"method`": `"script`",`n  `"bin_path`": `"$binJson`",`n  `"installed_version`": `"$($S.V)`",`n  `"installed_at`": `"$installedAt`",`n  `"updated_at`": $updatedAt,`n  `"path_entry_added`": $addedJson`n}`n"
    $tmp = Join-Path $data ".agentkit-tmp-$(Get-AkRandom)"
    try {
        $null = New-Item -ItemType Directory -Force -Path $data -ErrorAction Stop
        [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding -ArgumentList $false))
        if (Test-Path -LiteralPath $file) {
            [IO.File]::Replace($tmp, $file, [NullString]::Value)
        } else {
            [IO.File]::Move($tmp, $file)
        }
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw "Could not write ${file}: $($_.Exception.Message)"
    }
}

# --- step 10: git (8.1, 8.3) ---------------------------------------------------------------------

# @{ State = found | missing | too_old; Version; Path }
function Find-AkGit {
    $missing = @{ State = 'missing'; Version = ''; Path = '' }
    $candidate = $null
    if ($env:AGENTKIT_GIT) {
        if ([IO.Path]::IsPathRooted($env:AGENTKIT_GIT)) {
            $candidate = $env:AGENTKIT_GIT
        } else {
            $candidate = Find-AkOnPath $env:AGENTKIT_GIT
        }
    } else {
        $candidate = Find-AkOnPath 'git.exe'
    }
    # Only .exe files are candidates, so no .cmd or .bat shim runs (SU-19).
    if (-not $candidate -or -not $candidate.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase) -or
        -not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        return $missing
    }
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $candidate
    $start.Arguments = '--version'
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.EnvironmentVariables['LC_ALL'] = 'C'
    try {
        $process = [Diagnostics.Process]::Start($start)
    } catch {
        return $missing
    }
    $process.StandardInput.Close()
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $null = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit(5000)) {
        try {
            $process.Kill()
        } catch {
            $null = $_
        }
        return $missing
    }
    if ($process.ExitCode -ne 0) {
        return $missing
    }
    $first = ($stdout.Result -split "`r?`n")[0]
    $match = [regex]::Match($first, '^git version (([0-9]+)\.([0-9]+)(\.[0-9]+)?)')
    if (-not $match.Success) {
        return $missing
    }
    $major = [int] $match.Groups[2].Value
    $minor = [int] $match.Groups[3].Value
    $state = 'found'
    if ($major -lt 2 -or ($major -eq 2 -and $minor -lt 31)) {
        $state = 'too_old'
    }
    @{ State = $state; Version = $match.Groups[1].Value; Path = $candidate }
}

function Write-AkGit {
    param([hashtable] $S)
    $git = Find-AkGit
    $hint = '  Install git for agentkit init, release and publish: winget install --id Git.Git -e'
    switch ($git.State) {
        'found' {
            Write-AkLine '=' "git: system git $($git.Version)" -Colour $S.Colour
        }
        'missing' {
            Write-AkLine '!' 'git: no git >= 2.31 found. agentkit uses its built-in git: public repositories need nothing; for private HTTPS ones sign in with agentkit auth login <host>.' -Colour $S.Colour
            Write-AkText $hint
        }
        'too_old' {
            Write-AkLine '!' "git: git $($git.Version) at $($git.Path) is older than 2.31. agentkit uses its built-in git." -Colour $S.Colour
            Write-AkText '  Public repositories need nothing; for private HTTPS ones sign in with agentkit auth login <host>.'
            Write-AkText $hint
        }
    }
}

# --- step 11: setup (9.5) ------------------------------------------------------------------------

function Invoke-AkSetup {
    param([hashtable] $S)
    if ($env:AGENTKIT_NO_SETUP -eq '1') {
        Write-AkLine '=' 'Skipped agentkit setup (AGENTKIT_NO_SETUP=1). Run it later: agentkit setup' -Colour $S.Colour
        return
    }
    $arguments = @('setup', '--yes')
    if (-not [Console]::IsInputRedirected -and -not [Console]::IsErrorRedirected -and -not $env:CI) {
        $arguments = @('setup')
    }
    Write-AkText "Running agentkit $($arguments -join ' ')"
    # Start-Process shares this console, so setup sees the terminal. Not -Wait: that also waits for
    # the first tick setup starts detached (flows.md 6.1 step 10, FL-13).
    try {
        $process = Start-Process -FilePath $S.Bin -ArgumentList $arguments -NoNewWindow -PassThru -ErrorAction Stop
        # Reading Handle keeps ExitCode available after the exit (Windows PowerShell 5.1).
        $null = $process.Handle
        $process.WaitForExit()
        $code = $process.ExitCode
    } catch {
        Write-AkLine '!' "agentkit setup did not start ($($_.Exception.Message)). Run it again: agentkit setup" -Colour $S.Colour
        return
    }
    if ($code -ne 0 -and $code -ne 130) {
        Write-AkLine '!' "agentkit setup did not finish (exit $code). Run it again: agentkit setup" -Colour $S.Colour
    }
}

# --- main ----------------------------------------------------------------------------------------

# Constrained Language Mode refuses .NET method calls, so this message goes through the host.
function Write-AkRestricted {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Constrained Language Mode allows no other plain output')]
    param()
    Write-Host 'x PowerShell is restricted on this computer; install agentkit with the MSI or ask your IT team'
}

function Install-Agentkit {
    if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
        Write-AkRestricted
        Exit-AkInstall 1
        return
    }
    $S = @{
        Version      = '0.1.3'
        Distribution = 'nepocute'
        UpdateUrl    = 'https://raw.githubusercontent.com/NepoCute-example-org/agentkit/releases'
        VersionUrl   = 'https://raw.githubusercontent.com/NepoCute-example-org/agentkit/releases/v{version}'
        Colour       = $false
        Temp         = $null
        PathAdded    = $false
        OriginalPath = $env:Path
    }
    $S.UserAgent = "agentkit/$($S.Version) ($($S.Distribution))"
    $S.Colour = -not [Console]::IsErrorRedirected -and -not $env:NO_COLOR -and $Host.UI.SupportsVirtualTerminal
    Write-AkText "agentkit installer ($($S.Distribution) distribution)"
    $code = 0
    try {
        if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
            throw 'use install.sh on Linux and macOS'
        }
        if ($PSVersionTable.PSVersion.Major -lt 6) {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        }
        $platform = Get-AkTarget
        $S.Target = $platform.Target
        $S.Cpu = $platform.Cpu
        Read-AkInput $S
        $S.Temp = Join-Path ([IO.Path]::GetTempPath()) "agentkit-install-$(Get-AkRandom)"
        $null = New-Item -ItemType Directory -Path $S.Temp -ErrorAction Stop
        Read-AkManifest $S
        if (-not (Test-AkCurrent $S)) {
            Save-AkArchive $S
            Install-AkBinary $S
        }
        Remove-Item -LiteralPath $S.Temp -Recurse -Force -ErrorAction SilentlyContinue
        $S.Temp = $null
        Add-AkPath $S
        Find-AkOtherCopy $S
        Save-AkReceipt $S
    } catch {
        Write-AkLine 'x' $_.Exception.Message -Colour $S.Colour
        $code = 1
    } finally {
        if ($S.Temp) {
            Remove-Item -LiteralPath $S.Temp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    if ($code -ne 0) {
        Exit-AkInstall $code
        return
    }
    # The binary is installed: git and setup results never change the exit status (SU-20).
    Write-AkGit $S
    Invoke-AkSetup $S
    Exit-AkInstall 0
}

Install-Agentkit
