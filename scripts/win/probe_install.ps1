# Short diagnostic: how does the official NSIS installer behave under /S (does it return, does it start the app, who is alive)?
. "$PSScriptRoot\lib.ps1"
$dl = Join-Path $env:RUNNER_TEMP 'dl'; New-Item -ItemType Directory -Force $dl | Out-Null
$setup = "$dl\opencode-desktop-win-x64.exe"
curl.exe -fL --retry 3 -sS -o $setup 'https://github.com/anomalyco/opencode/releases/download/v2.4.4/opencode-desktop-win-x64.exe'
Fact 'sha256' (Sha256 $setup)
Fact 'bytes' (Get-Item $setup).Length
$dir = "$env:LOCALAPPDATA\Programs\OpenCode"

function Snapshot([string]$tag) {
  $rows = @(Get-UninstallRows)
  $procs = @(Get-CimInstance Win32_Process | Where-Object { $_.Name -match 'OpenCode|opencode|setup|Uninstall' -or ($_.ExecutablePath -and $_.ExecutablePath.StartsWith($dir, 'OrdinalIgnoreCase')) })
  $files = if (Test-Path $dir) { @(Get-ChildItem $dir -Recurse -File -ErrorAction SilentlyContinue).Count } else { -1 }
  Write-Output ("[{0}] dirExists={1} files={2} hkcuRows={3} procs: {4}" -f $tag, (Test-Path $dir), $files, $rows.Count, (($procs | ForEach-Object { "$($_.Name)#$($_.ProcessId)<-$($_.ParentProcessId)" }) -join ' '))
}

Section 'run installer with /S (no redirects), poll every 10 s for up to 5 minutes'
Snapshot 'before'
$sw = [Diagnostics.Stopwatch]::StartNew()
$p = Start-Process $setup -ArgumentList '/S' -PassThru
$null = $p.Handle
while ($sw.Elapsed.TotalSeconds -lt 300 -and -not $p.HasExited) { Start-Sleep -Seconds 10; Snapshot ("t+{0}s" -f [int]$sw.Elapsed.TotalSeconds) }
Fact 'installer_exited' $p.HasExited
if ($p.HasExited) { Fact 'installer_exit_code' $p.ExitCode; Fact 'installer_seconds' ([int]$sw.Elapsed.TotalSeconds) }
Snapshot 'after-wait'
Start-Sleep -Seconds 20
Snapshot 'after+20s'
Section 'registry'
Get-UninstallRows | Format-List | Out-String | Write-Output
Section 'what is running under the install folder'
Get-ProcsUnder $dir | Select-Object ProcessId, ParentProcessId, Name | Format-Table | Out-String | Write-Output
Section 'recent installer-related errors in the event log'
Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = (Get-Date).AddMinutes(-15) } -MaxEvents 30 -ErrorAction SilentlyContinue | Where-Object { $_.ProviderName -match 'Application Error|Windows Error|MsiInstaller|\.NET' } | Select-Object TimeCreated, ProviderName, @{n = 'Msg'; e = { $_.Message.Substring(0, [Math]::Min(300, $_.Message.Length)) } } | Format-List | Out-String | Write-Output
if (-not $p.HasExited) { Stop-Pid $p.Id }
Stop-ProcsUnder $dir
