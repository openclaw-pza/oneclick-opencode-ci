# Windows cloud end-to-end: the freshly built CARD installer against the mock server, installing the REAL OpenCode v2.4.4.
# Runs on a disposable GitHub-hosted runner only. Usage: e2e.ps1 -Shape v1|native
param([string]$Shape = 'v1')
. "$PSScriptRoot\lib.ps1"
$ErrorActionPreference = 'Continue'
$ws = $env:GITHUB_WORKSPACE
$out = Join-Path $ws 'out'
New-Item -ItemType Directory -Force $out | Out-Null
$exe = Join-Path $ws 'deploy\jichuan\oneclick-installer\dist\jichuan-ai-setup.exe'
$samples = Join-Path $ws 'samples'
$home_ = $env:USERPROFILE
$accountName = ([string][char]0x6D4E) + [char]0x5DDD + 'AI-' + [char]0x8D26 + [char]0x53F7 + [char]0x4FE1 + [char]0x606F + '.txt'
$expectModel = if ($Shape -eq 'native') { 'kimi-k2.7-code' } else { 'glm-5.3' }
$sample = if ($Shape -eq 'native') { 'B_native_openai_kimi57.json' } else { 'A_v1_openai_glm54.json' }
$FAKE_KEY = 'sk-test-FAKEKEY-0123456789abcdef'

Section 'environment'
Fact 'os' ([Environment]::OSVersion.VersionString)
Fact 'caption' ((Get-CimInstance Win32_OperatingSystem).Caption)
Fact 'arch' $env:PROCESSOR_ARCHITECTURE
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Fact 'runner_is_admin' $isAdmin
Assert 'no OpenCode installed before the run' (-not (Get-UninstallRows)) ''
Assert 'installer exe was built' (Test-Path $exe) $exe
Fact 'installer_exe_size' (Get-Item $exe).Length

$mock = Start-NodeServer (Join-Path $ws 'mock\oneclick_mock.js') @('--port-file', "$out\mock.port", '--log', "$out\mock-requests.jsonl", '--shape', $Shape) "$out\mock.port"
$base = "http://127.0.0.1:$($mock.Port)"
Fact 'mock' $base

$instEnv = @{
  JC_INSTALLER_TEST_HOME = $home_; JC_INSTALLER_HEADLESS = '1'; JC_INSTALLER_PICKUP = '7K3MPQ2Z9XWV4RTY8BNC'
  JC_INSTALLER_API = $base; JC_INSTALLER_TEST_MIRROR = "$base/dl"
}

function Run-Installer([string]$tag) {
  Section "installer run $tag"
  $r = Invoke-Capture $exe '' "$out\installer-$tag" 900 $instEnv
  Write-Output $r.Out
  if ($r.Err) { Write-Output "STDERR: $($r.Err)" }
  Fact "installer_${tag}_exit" $r.ExitCode
  Fact "installer_${tag}_seconds" $r.Seconds
  $log = ($r.Out -split "`n" | Where-Object { $_ -like 'LOG *' } | Select-Object -First 1)
  if ($log) { $lp = $log.Substring(4).Trim(); if (Test-Path $lp) { Copy-Item $lp "$out\installer-$tag-own.log" } }
  $r
}

# ---------------------------------------------------------------- run 1
$r1 = Run-Installer 'run1'
Assert 'run1: silent install succeeded (exit 0)' ($r1.ExitCode -eq 0) "exit=$($r1.ExitCode)"
Assert 'run1: RESULT all steps ok' ($r1.Out -match 'RESULT claim=True .*env=True config=True rg=True install=True') ''
$dirFromInstaller = if ($r1.Out -match 'dir=([^\r\n]+)') { $Matches[1].Trim() } else { '' }
Fact 'install_dir_reported_by_installer' $dirFromInstaller

Section 'registry / install folder'
$rows = @(Get-UninstallRows)
$rows | Format-List | Out-String | Write-Output
$hkcu = @($rows | Where-Object { $_.Root -like 'HKCU:*' })
Assert 'one HKCU uninstall entry' ($hkcu.Count -eq 1) "count=$($hkcu.Count)"
Assert 'no HKLM uninstall entry' (@($rows | Where-Object { $_.Root -like 'HKLM:*' }).Count -eq 0) ''
Fact 'HKCU_InstallLocation_raw' ([string]$hkcu[0].InstallLocation)
Fact 'HKCU_DisplayIcon' ([string]$hkcu[0].DisplayIcon)
Fact 'HKCU_UninstallString' ([string]$hkcu[0].UninstallString)
if (-not [string]$hkcu[0].InstallLocation) { Write-Output 'FINDING  HKCU InstallLocation is EMPTY in OpenCode 2.4.4 (DESIGN assumed it is set); the folder is read from DisplayIcon/UninstallString' }
$loc = Get-OcDir
Fact 'install_folder_from_registry' $loc
$ocExe = if ($loc) { Join-Path $loc 'OpenCode.exe' } else { 'C:\no-such\OpenCode.exe' }
Assert 'registry-derived folder holds OpenCode.exe' ($loc -and (Test-Path $ocExe)) "loc=$loc"
Assert 'installer found the same folder as the registry says' ($dirFromInstaller -ieq $loc) "installer=$dirFromInstaller hkcu=$loc"
Assert 'folder is under LOCALAPPDATA\Programs (per user)' ($loc -like "$env:LOCALAPPDATA\Programs\*") $loc
Assert 'DisplayVersion is 2.4.4' ($hkcu.Count -ge 1 -and $hkcu[0].DisplayVersion -eq '2.4.4') ($hkcu | Out-String)
Assert 'resources\app-update.yml removed' (-not (Test-Path (Join-Path $loc 'resources\app-update.yml'))) ''
Fact 'resources_listing' ((Get-ChildItem (Join-Path $loc 'resources') -Name -ErrorAction SilentlyContinue) -join ', ')
$sig = Get-AuthenticodeSignature $ocExe
Fact 'OpenCode.exe signature status' $sig.Status
Fact 'OpenCode.exe signer' $sig.SignerCertificate.Subject
$cli = Find-Cli $loc
Fact 'bundled_cli' $cli
Assert 'bundled CLI exists' ([bool]$cli) ''

Section 'shortcuts'
$lnks = @(Get-OpenCodeShortcuts)
$lnks | Format-Table -AutoSize | Out-String -Width 300 | Write-Output
Assert 'an OpenCode shortcut exists' ($lnks.Count -ge 1) ''
Assert 'shortcut points at OpenCode.exe' (@($lnks | Where-Object { $_.Target -ieq $ocExe }).Count -ge 1) ($lnks | Out-String)

Section 'ripgrep'
$rg = Join-Path $home_ '.cache\opencode\bin\rg.exe'
Assert 'rg.exe placed in .cache\opencode\bin' (Test-Path $rg) $rg
if (Test-Path $rg) { $v = & $rg --version 2>&1 | Select-Object -First 1; Fact 'rg_version' $v; Assert 'rg.exe runs and is 15.2.0' ("$v" -match 'ripgrep 15\.2\.0') "$v" }

Section 'opencode.json and account file'
$cfgPath = Join-Path $home_ '.config\opencode\opencode.json'
Assert 'opencode.json exists' (Test-Path $cfgPath) $cfgPath
$bytes = [IO.File]::ReadAllBytes($cfgPath)
Assert 'opencode.json has no BOM' (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB)) ''
$cfg = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
$prov = if ($Shape -eq 'native') { $cfg.providers.jichuan } else { $cfg.provider.jichuan }
$settings = if ($Shape -eq 'native') { $prov.settings } else { $prov.options }
Assert 'provider baseURL ends with /v1' ($settings.baseURL -eq 'https://cn.jichuanai.com/v1') "$($settings.baseURL)"
Assert 'provider apiKey is the claimed key' ($settings.apiKey -eq $FAKE_KEY) ''
Assert 'model set' ($cfg.model -eq "jichuan/$expectModel") "$($cfg.model)"
Assert 'small_model set' ($cfg.small_model -eq "jichuan/$expectModel") "$($cfg.small_model)"
Assert 'disabled_providers contains opencode' (@($cfg.disabled_providers) -contains 'opencode') ''
Assert 'share disabled' ($cfg.share -eq 'disabled') ''
$acct = Join-Path ([Environment]::GetFolderPath('Desktop')) $accountName
Assert 'account file on the Desktop' (Test-Path $acct) $acct
if (Test-Path $acct) {
  $ab = [IO.File]::ReadAllBytes($acct)
  Assert 'account file is UTF-8 with BOM' ($ab.Length -ge 3 -and $ab[0] -eq 0xEF -and $ab[1] -eq 0xBB -and $ab[2] -eq 0xBF) ''
  $at = [Text.Encoding]::UTF8.GetString($ab)
  Assert 'account file holds the fake key and login' ($at.Contains($FAKE_KEY) -and $at.Contains('@oneclick-connect.invalid')) ''
}

Section 'reports seen by the mock server'
$reqs = Get-Content "$out\mock-requests.jsonl" | ForEach-Object { $_ | ConvertFrom-Json }
$stages = @($reqs | Where-Object { $_.path -like '*/report' } | ForEach-Object { "$($_.body.stage):$($_.body.ok):$($_.body.source)" })
Fact 'report_stages' ($stages -join ' | ')
Assert 'claim was called' (@($reqs | Where-Object { $_.path -like '*/claim' }).Count -ge 1) ''
Assert 'final report is done/ok' ($stages.Count -ge 1 -and $stages[-1] -like 'done:True*') ($stages -join ' | ')
Assert 'download reported from the mirror' (@($stages | Where-Object { $_ -like 'download:True:127.0.0.1*' }).Count -ge 1) ($stages -join ' | ')

# ---------------------------------------------------------------- run 2 (idempotence)
$cfgHash1 = Sha256 $cfgPath
$r2 = Run-Installer 'run2'
Assert 'run2: exit 0' ($r2.ExitCode -eq 0) "exit=$($r2.ExitCode)"
Assert 'run2: RESULT all steps ok' ($r2.Out -match 'RESULT claim=True .*env=True config=True rg=True install=True') ''
Assert 'run2: still one HKCU entry, same folder' ((@(Get-UninstallRows | Where-Object { $_.Root -like 'HKCU:*' }).Count -eq 1) -and ((Get-OcDir) -ieq $loc)) ''
Assert 'run2: app-update.yml removed again' (-not (Test-Path (Join-Path $loc 'resources\app-update.yml'))) ''
Assert 'run2: opencode.json unchanged' ((Sha256 $cfgPath) -eq $cfgHash1) ''
Assert 'run2: one account file only' (@(Get-ChildItem ([Environment]::GetFolderPath('Desktop')) -Filter '*.txt' | Where-Object { $_.Length -gt 0 -and $_.Name -like ($accountName.Substring(0, 8) + '*') }).Count -eq 1) ((Get-ChildItem ([Environment]::GetFolderPath('Desktop')) -Name) -join ',')
Assert 'run2: no duplicate OpenCode shortcuts' (@(Get-OpenCodeShortcuts).Count -le $lnks.Count) ''

# ---------------------------------------------------------------- CLI: effective configuration
Remove-RgFromPath
$env:OPENCODE_DISABLE_MODELS_FETCH = '1'
Section 'bundled CLI: effective configuration'
$v = Invoke-Capture $cli '--version' "$out\cli-version" 60
Fact 'cli_version' ($v.Out + $v.Err).Trim()
$c1 = Invoke-Capture $cli 'debug config --standalone' "$out\cli-debug-config" 120
Write-Output $c1.Out; if ($c1.Err) { Write-Output "STDERR: $($c1.Err)" }
Assert 'debug config ran' ($c1.ExitCode -eq 0) "exit=$($c1.ExitCode)"
Assert 'debug config shows the jichuan provider' ($c1.Out -match 'jichuan') ''
$flat = $c1.Out -replace '\s', ''
Assert 'effective config: provider opencode (Zen) is denied (disabled_providers took effect)' ($flat -match '"action":"provider.use","resource":"opencode","effect":"deny"') ''
Assert "effective config: default model is jichuan/$expectModel" ($flat -match ('"model":\{"providerID":"jichuan","model":"' + [regex]::Escape($expectModel) + '"\}')) ''
$c2 = Invoke-Capture $cli 'models --standalone' "$out\cli-models" 120
Write-Output $c2.Out; if ($c2.Err) { Write-Output "STDERR: $($c2.Err)" }
Assert 'models lists the jichuan model' ($c2.Out -match "jichuan/$([regex]::Escape($expectModel))") ''
Assert 'models lists no opencode/ (Zen) model' (-not ($c2.Out -match '(?m)^opencode/')) ''

# ---------------------------------------------------------------- CLI: request shape (installed config, endpoint overridden to the fake server)
Section 'request shape against the fake OpenAI-compatible server'
$cap1 = "$out\capture-chat"
$llm = Start-NodeServer (Join-Path $ws 'mock\fake_llm.js') @('--port-file', "$out\llm1.port", '--out', $cap1) "$out\llm1.port"
node (Join-Path $ws 'scripts\make_config.js') (Join-Path $samples $sample) "$out\overlay.json" "http://127.0.0.1:$($llm.Port)/v1" --overlay | Out-Null
$proj = Join-Path $env:RUNNER_TEMP 'proj1'; New-Item -ItemType Directory -Force $proj | Out-Null
$ch = Invoke-Capture $cli 'run --standalone --print-logs --auto "Reply with the single word OK."' "$out\cli-run-chat" 240 @{ OPENCODE_CONFIG = "$out\overlay.json" } $proj
Write-Output $ch.Out; Write-Output "STDERR(head): $(($ch.Err -split "`n" | Select-Object -First 40) -join "`n")"
Fact 'cli_run_exit' $ch.ExitCode
$sum = node (Join-Path $ws 'scripts\summarize_requests.js') $cap1 --expect-key $FAKE_KEY --expect-model $expectModel | Out-String
$sum | Set-Content "$out\capture-chat-summary.json" -Encoding UTF8
$sj = $sum | ConvertFrom-Json
Assert 'fake server received a chat completion' ($sj.chat.Count -ge 1) "count=$($sj.count)"
Assert 'request path is /v1/chat/completions' (@($sj.chat | Where-Object { $_.url -eq '/v1/chat/completions' }).Count -ge 1) ($sj.paths -join ',')
Assert 'every chat request carries the right key' (@($sj.chat | Where-Object { -not $_.authOk }).Count -eq 0) ($sj.chat | ForEach-Object { $_.auth })
Assert 'chat request model is the configured default' ($sj.models -contains $expectModel) ($sj.models -join ',')
Assert 'the only model used is the configured one' (@($sj.models | Where-Object { $_ -ne $expectModel }).Count -eq 0) ($sj.models -join ',')
Fact 'tools_offered' ($sj.toolNames -join ',')

# ---------------------------------------------------------------- the desktop app itself starts and keeps the config
Section 'desktop app launch'
$app = Start-Process $ocExe -PassThru
Start-Sleep -Seconds 25
$under = @(Get-ProcsUnder $loc)
$under | Select-Object ProcessId, Name, @{n = 'Cmd'; e = { if ($_.CommandLine.Length -gt 200) { $_.CommandLine.Substring(0, 200) } else { $_.CommandLine } } } | Format-Table -AutoSize | Out-String -Width 300 | Write-Output
Assert 'OpenCode.exe is running 25 s after launch' (@($under | Where-Object { $_.Name -eq 'OpenCode.exe' }).Count -ge 1) ''
Fact 'processes_under_install_dir' (($under | ForEach-Object { $_.Name }) -join ',')
Stop-ProcsUnder $loc

# ---------------------------------------------------------------- ripgrep pre-placed, github blocked
Section 'search tool with github.com blocked (rg pre-placed by the installer)'
Block-GitHub
$cap2 = "$out\capture-grep"
$llm2 = Start-NodeServer (Join-Path $ws 'mock\fake_llm.js') @('--port-file', "$out\llm2.port", '--out', $cap2, '--tool', 'grep', '--tool-pattern', 'needle-in-haystack') "$out\llm2.port"
node (Join-Path $ws 'scripts\make_config.js') (Join-Path $samples $sample) "$out\overlay2.json" "http://127.0.0.1:$($llm2.Port)/v1" --overlay | Out-Null
$proj2 = Join-Path $env:RUNNER_TEMP 'proj2'; New-Item -ItemType Directory -Force $proj2 | Out-Null
Set-Content -Path (Join-Path $proj2 'notes.txt') -Value "line one`nneedle-in-haystack is here`nline three"
$g = Invoke-Capture $cli 'run --standalone --print-logs --auto "Search for the needle."' "$out\cli-run-grep" 240 @{ OPENCODE_CONFIG = "$out\overlay2.json" } $proj2
Write-Output $g.Out; Write-Output "STDERR(head): $(($g.Err -split "`n" | Select-Object -First 60) -join "`n")"
$gs = node (Join-Path $ws 'scripts\summarize_requests.js') $cap2 | Out-String
$gs | Set-Content "$out\capture-grep-summary.json" -Encoding UTF8
$gj = $gs | ConvertFrom-Json
Fact 'grep_tool_results' (($gj.toolResults) -join ' || ')
Assert 'grep tool was offered to the model' ($gj.toolNames -contains 'grep') ($gj.toolNames -join ',')
Assert 'grep tool result contains the match (rg worked offline)' (@($gj.toolResults | Where-Object { $_ -match 'needle-in-haystack' }).Count -ge 1) (($gj.toolResults) -join ' || ')

Stop-Pid $mock.Pid; Stop-Pid $llm.Pid; Stop-Pid $llm2.Pid
Finish-Asserts
