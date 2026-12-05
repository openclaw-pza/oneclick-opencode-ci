# Shared helpers for the Windows workflows. ASCII only on purpose (Windows PowerShell 5.1 safe).
$script:Fails = New-Object System.Collections.ArrayList

function Assert([string]$name, $cond, [string]$detail = '') {
  if ($cond) { Write-Output "PASS  $name" } else { Write-Output "FAIL  $name  :: $detail"; [void]$script:Fails.Add($name) }
}
function Fact([string]$k, $v) { Write-Output ("FACT  {0} = {1}" -f $k, $v) }
function Section([string]$t) { Write-Output ""; Write-Output "==== $t ===="; }

function Start-NodeServer([string]$script, [string[]]$argList, [string]$portFile) {
  Remove-Item $portFile -ErrorAction SilentlyContinue
  $p = Start-Process node -ArgumentList (@($script) + $argList) -PassThru -WindowStyle Hidden
  for ($i = 0; $i -lt 100 -and -not (Test-Path $portFile); $i++) { Start-Sleep -Milliseconds 100 }
  [pscustomobject]@{ Pid = $p.Id; Port = [int](Get-Content $portFile) }
}

# Only ever stops a process by the PID we started or looked up under a known folder.
function Stop-Pid($id) { if ($id) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue } }

function Get-ProcsUnder([string]$dir) {
  if (-not $dir -or $dir.Length -lt 8) { return }   # an empty prefix would match EVERY process
  Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
    Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($dir, [StringComparison]::OrdinalIgnoreCase) }
}
function Stop-ProcsUnder([string]$dir) {
  if (-not $dir -or $dir.Length -lt 8) { Write-Output '  Stop-ProcsUnder: refusing an empty/short folder'; return }
  foreach ($p in (Get-ProcsUnder $dir)) { Write-Output ("  stopping pid {0} {1}" -f $p.ProcessId, $p.ExecutablePath); Stop-Pid $p.ProcessId }
}

# Runs a program, waits up to $timeoutSec, saves stdout/stderr to files, returns an object with ExitCode / TimedOut.
function Invoke-Capture([string]$exe, [string]$argLine, [string]$outPrefix, [int]$timeoutSec = 180, [hashtable]$envExtra = @{}, [string]$workDir = $null) {
  $saved = @{}
  foreach ($k in $envExtra.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $envExtra[$k]) }
  try {
    $sp = @{ FilePath = $exe; PassThru = $true; RedirectStandardOutput = "$outPrefix.out.txt"; RedirectStandardError = "$outPrefix.err.txt"; WindowStyle = 'Hidden' }
    if ($argLine) { $sp.ArgumentList = $argLine }
    if ($workDir) { $sp.WorkingDirectory = $workDir }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = Start-Process @sp
    $null = $p.Handle
    $timedOut = $false
    if (-not $p.WaitForExit($timeoutSec * 1000)) { $timedOut = $true; Stop-Pid $p.Id }
    $sw.Stop()
    [pscustomobject]@{ ExitCode = $(if ($timedOut) { -1 } else { $p.ExitCode }); TimedOut = $timedOut; Seconds = [int]$sw.Elapsed.TotalSeconds
      Out = (Get-Content "$outPrefix.out.txt" -Raw -ErrorAction SilentlyContinue); Err = (Get-Content "$outPrefix.err.txt" -Raw -ErrorAction SilentlyContinue) }
  } finally {
    foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
  }
}

function Get-UninstallRows {
  $roots = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
  foreach ($r in $roots) {
    if (-not (Test-Path $r)) { continue }
    foreach ($k in (Get-ChildItem $r -ErrorAction SilentlyContinue)) {
      $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
      if ($p.DisplayName -like 'OpenCode*') {
        [pscustomobject]@{ Root = $r; Key = $k.PSChildName; DisplayName = $p.DisplayName; DisplayVersion = $p.DisplayVersion; Publisher = $p.Publisher
          InstallLocation = $p.InstallLocation; DisplayIcon = $p.DisplayIcon; UninstallString = $p.UninstallString; QuietUninstallString = $p.QuietUninstallString }
      }
    }
  }
}

function Dir-Of([string]$v) {
  if (-not $v) { return $null }
  $v = $v.Trim()
  if ($v.StartsWith('"')) { $p = $v.Substring(1, $v.IndexOf('"', 1) - 1) } else { $p = $v -replace ',\s*-?\d+$', '' }
  Split-Path $p.Trim().Trim('"') -Parent
}

# OpenCode 2.4.4 leaves InstallLocation empty, so the folder comes from DisplayIcon / UninstallString (M5 finding).
function Get-OcDir {
  $r = @(Get-UninstallRows | Where-Object { $_.Root -like 'HKCU:*' }) | Select-Object -First 1
  if (-not $r) { return $null }
  foreach ($c in @($r.InstallLocation, (Dir-Of $r.DisplayIcon), (Dir-Of $r.UninstallString))) {
    if ($c) { $d = ([string]$c).Trim().Trim('"').TrimEnd('\'); if ($d -and (Test-Path (Join-Path $d 'OpenCode.exe'))) { return $d } }
  }
  return $null
}

function Get-OpenCodeShortcuts {
  $dirs = @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('CommonDesktopDirectory'), [Environment]::GetFolderPath('Programs'), [Environment]::GetFolderPath('CommonPrograms')) | Where-Object { $_ -and (Test-Path $_) }
  $sh = New-Object -ComObject WScript.Shell
  foreach ($d in $dirs) {
    foreach ($f in (Get-ChildItem $d -Recurse -Filter *.lnk -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*OpenCode*' })) {
      $l = $sh.CreateShortcut($f.FullName)
      [pscustomobject]@{ Path = $f.FullName; Name = $f.Name; Target = $l.TargetPath; Args = $l.Arguments }
    }
  }
}

function Find-Cli([string]$dir) {
  $c = Get-ChildItem $dir -Recurse -Filter 'opencode-cli*.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($c) { $c.FullName } else { $null }
}

# Windows PowerShell 5.1 safe sha256
function Sha256([string]$path) { (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToLower() }

function Remove-RgFromPath {
  # OpenCode looks for rg.exe on PATH before its own cache folder; make sure a runner copy cannot hide the result.
  $keep = @()
  foreach ($d in ($env:PATH -split ';')) {
    if ($d -and -not (Test-Path (Join-Path $d 'rg.exe'))) { $keep += $d } else { if ($d) { Write-Output "  PATH entry with rg.exe removed: $d" } }
  }
  $env:PATH = ($keep -join ';')
}

function Block-GitHub {
  $hosts = "$env:SystemRoot\System32\drivers\etc\hosts"
  $names = 'github.com', 'www.github.com', 'api.github.com', 'objects.githubusercontent.com', 'release-assets.githubusercontent.com', 'github-releases.githubusercontent.com', 'raw.githubusercontent.com'
  $lines = $names | ForEach-Object { "127.0.0.1 $_" }
  Add-Content -Path $hosts -Value $lines
  ipconfig /flushdns | Out-Null
}

function Finish-Asserts {
  Write-Output ""
  if ($script:Fails.Count -gt 0) { Write-Output ("{0} assertion(s) failed: {1}" -f $script:Fails.Count, ($script:Fails -join '; ')); exit 1 }
  Write-Output "ALL ASSERTIONS PASSED"
}
