# M5 facts on a disposable Windows runner: what the REAL OpenCode v2.4.4 does on first run. No installer of ours involved.
. "$PSScriptRoot\lib.ps1"
$ErrorActionPreference = 'Continue'
$ws = $env:GITHUB_WORKSPACE
$out = Join-Path $ws 'out'
New-Item -ItemType Directory -Force $out | Out-Null
$dl = Join-Path $env:RUNNER_TEMP 'dl'; New-Item -ItemType Directory -Force $dl | Out-Null
$samples = Join-Path $ws 'samples'
$home_ = $env:USERPROFILE
$FAKE_KEY = 'sk-test-FAKEKEY-0123456789abcdef'
$OC = 'https://github.com/anomalyco/opencode/releases/download/v2.4.4/opencode-desktop-win-x64.exe'
$RG = 'https://github.com/BurntSushi/ripgrep/releases/download/15.2.0/ripgrep-15.2.0-x86_64-pc-windows-msvc.zip'
$OC_SHA = '7c04e403e888274099c99e2b6c7e92aa56e840be54d839f13f0931c5c5b94fbb'
$RG_SHA = '71b2fef860abe467217a538ff31de02f5258807c0129f771846f87bd029aafc5'

function Get-PeInfo([string]$path) {
  $fs = [IO.File]::OpenRead($path)
  try {
    $br = New-Object IO.BinaryReader($fs)
    $fs.Position = 0x3C; $pe = $br.ReadInt32()
    $fs.Position = $pe + 4; $machine = $br.ReadUInt16()
    $opt = $pe + 24
    $fs.Position = $opt + 40; $osMaj = $br.ReadUInt16(); $osMin = $br.ReadUInt16()
    $fs.Position = $opt + 48; $ssMaj = $br.ReadUInt16(); $ssMin = $br.ReadUInt16()
    [pscustomobject]@{ Machine = ('0x{0:X}' -f $machine); OsVersion = "$osMaj.$osMin"; SubsystemVersion = "$ssMaj.$ssMin" }
  } finally { $fs.Close() }
}

function Show-Sig([string]$label, [string]$path) {
  $s = Get-AuthenticodeSignature $path
  Fact "$label.signature_status" $s.Status
  Fact "$label.signer" $s.SignerCertificate.Subject
  Fact "$label.issuer" $s.SignerCertificate.Issuer
  Fact "$label.cert_not_after" $s.SignerCertificate.NotAfter
  Fact "$label.timestamped" ([bool]$s.TimeStamperCertificate)
}

function Search-Logs([string]$pattern) {
  $dirs = @("$env:APPDATA\ai.opencode.desktop", "$env:LOCALAPPDATA\ai.opencode.desktop", "$home_\.local\share\opencode", "$home_\.local\state\opencode", "$home_\.cache\opencode") | Where-Object { Test-Path $_ }
  foreach ($d in $dirs) {
    Get-ChildItem $d -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Length -lt 20MB -and $_.Extension -in '.log', '.txt', '.jsonl', '.json', '.yml' } | ForEach-Object {
      $f = $_.FullName
      Select-String -Path $f -Pattern $pattern -ErrorAction SilentlyContinue | Select-Object -First 8 | ForEach-Object { "  {0}:{1}: {2}" -f $f, $_.LineNumber, ($_.Line.Trim() -replace '(.{300}).*', '$1') }
    }
  }
}

function Try-Lowpriv-Install {
  Section 'M5-1b: install as a standard (non-admin) user'
  $u = 'ocstd'; $pw = 'Zq9#' + [Guid]::NewGuid().ToString('N').Substring(0, 14) + 'xK!'
  try {
    $sec = ConvertTo-SecureString $pw -AsPlainText -Force
    New-LocalUser -Name $u -Password $sec -PasswordNeverExpires -ErrorAction Stop | Out-Null
    Add-LocalGroupMember -Group 'Users' -Member $u -ErrorAction Stop
    Fact 'ocstd_in_Administrators' ((Get-LocalGroupMember -Group 'Administrators' -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "*\$u" }) -ne $null)
    New-Item -ItemType Directory -Force 'C:\ocstd' | Out-Null
    Copy-Item "$dl\opencode-desktop-win-x64.exe" 'C:\ocstd\setup.exe'
    icacls 'C:\ocstd' /grant 'Everyone:(OI)(CI)M' | Out-Null
    $cred = New-Object Management.Automation.PSCredential(".\$u", $sec)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = Start-Process 'C:\ocstd\setup.exe' -ArgumentList '/S' -Credential $cred -LoadUserProfile -UseNewEnvironment -WorkingDirectory 'C:\ocstd' -PassThru -ErrorAction Stop
    $null = $p.Handle
    $done = $p.WaitForExit(600000)
    Fact 'lowpriv_install_finished' $done
    Fact 'lowpriv_install_exit' $(if ($done) { $p.ExitCode } else { 'timeout' })
    Fact 'lowpriv_install_seconds' ([int]$sw.Elapsed.TotalSeconds)
    Start-Sleep -Seconds 15
    Write-Output '--- where did the standard-user install put files? ---'
    Fact 'C:\Users' ((Get-ChildItem 'C:\Users' -Directory -Force | ForEach-Object { $_.Name }) -join ', ')
    Get-ChildItem 'C:\Users' -Recurse -Depth 6 -Filter 'OpenCode.exe' -Force -ErrorAction SilentlyContinue | ForEach-Object { Write-Output "  found: $($_.FullName)" }
    Get-ChildItem 'C:\Users\ocstd\AppData\Local' -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object { Write-Output "  ocstd LocalAppData: $($_.Name)" }
    Get-ChildItem "$env:ProgramData" -Directory -Filter '*opencode*' -ErrorAction SilentlyContinue | ForEach-Object { Write-Output "  ProgramData: $($_.FullName)" }
    Get-ChildItem "$env:ProgramFiles", "${env:ProgramFiles(x86)}" -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*pencode*' } | ForEach-Object { Write-Output "  ProgramFiles: $($_.FullName)" }
    $cand = @(Get-ChildItem "C:\Users\$u\AppData\Local\Programs" -Directory -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName 'OpenCode.exe') })
    $dir = if ($cand.Count) { $cand[0].FullName } else { "C:\Users\$u\AppData\Local\Programs\none" }
    if (-not $cand.Count) { $hit = Get-ChildItem "C:\Users\$u" -Recurse -Depth 6 -Filter 'OpenCode.exe' -Force -ErrorAction SilentlyContinue | Select-Object -First 1; if ($hit) { $dir = $hit.DirectoryName; $cand = @($hit) } }
    Fact 'lowpriv_folder' $dir
    Assert 'standard user: OpenCode.exe installed in the user profile without admin' ($cand.Count -ge 1) $dir
    Assert 'standard user: nothing installed under Program Files' (-not (Test-Path "$env:ProgramFiles\OpenCode")) ''
    reg load 'HKU\ocstd' "C:\Users\$u\NTUSER.DAT" 2>&1 | Out-Null
    $k = Get-ChildItem 'Registry::HKEY_USERS\ocstd\Software\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue | Where-Object { (Get-ItemProperty $_.PSPath).DisplayName -like 'OpenCode*' }
    Fact 'lowpriv_hkcu_uninstall_key_present' ([bool]$k)
    if ($k) { Get-ItemProperty $k.PSPath | Select-Object DisplayName, DisplayVersion, InstallLocation, UninstallString | Format-List | Out-String | Write-Output }
    [gc]::Collect(); reg unload 'HKU\ocstd' 2>&1 | Out-Null
    Fact 'lowpriv_autostarted' (@(Get-ProcsUnder $dir).Count -gt 0)
    Stop-ProcsUnder $dir
  } catch { Write-Output "NOTE low-privilege test could not run: $($_.Exception.Message)"; Fact 'lowpriv_install_result' "not verified: $($_.Exception.Message)" }
}

# ================================================================ runner + downloads
Section 'runner'
Fact 'os' ([Environment]::OSVersion.VersionString)
Fact 'caption' ((Get-CimInstance Win32_OperatingSystem).Caption)
Fact 'arch' $env:PROCESSOR_ARCHITECTURE
Fact 'runner_is_admin' (([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))
Fact 'rg_on_runner_path_before' ((Get-Command rg.exe -ErrorAction SilentlyContinue).Source)

Section 'download official assets (sha256 vs DESIGN section 9)'
curl.exe -fL --retry 3 --retry-delay 5 -sS -o "$dl\opencode-desktop-win-x64.exe" $OC
curl.exe -fL --retry 3 --retry-delay 5 -sS -o "$dl\rg.zip" $RG
Fact 'opencode_installer_bytes' (Get-Item "$dl\opencode-desktop-win-x64.exe").Length
Assert 'OpenCode installer sha256 matches DESIGN' ((Sha256 "$dl\opencode-desktop-win-x64.exe") -eq $OC_SHA) (Sha256 "$dl\opencode-desktop-win-x64.exe")
Assert 'ripgrep zip sha256 matches binary.ts pin' ((Sha256 "$dl\rg.zip") -eq $RG_SHA) (Sha256 "$dl\rg.zip")
Section 'M5-1: installer signature and header'
Show-Sig 'installer' "$dl\opencode-desktop-win-x64.exe"
(Get-PeInfo "$dl\opencode-desktop-win-x64.exe") | Format-List | Out-String | Write-Output
$head = [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes("$dl\opencode-desktop-win-x64.exe")[0..4194303])
$m = [regex]::Match($head, 'requestedExecutionLevel[^/]{0,80}')
Fact 'installer_manifest_requestedExecutionLevel' $m.Value

Try-Lowpriv-Install

# ================================================================ admin silent install
Section 'M5-1: /S silent install (runner admin)'
Fact 'rows_before' (@(Get-UninstallRows).Count)
$sw = [Diagnostics.Stopwatch]::StartNew()
$p = Start-Process "$dl\opencode-desktop-win-x64.exe" -ArgumentList '/S' -PassThru -WindowStyle Hidden
$null = $p.Handle
$done = $p.WaitForExit(600000)
Fact 'silent_install_finished' $done
Fact 'silent_install_exit_code' $(if ($done) { $p.ExitCode } else { 'timeout' })
Fact 'silent_install_seconds' ([int]$sw.Elapsed.TotalSeconds)
Assert 'silent install exit code 0' ($done -and $p.ExitCode -eq 0) ''
Start-Sleep -Seconds 30
$rows = @(Get-UninstallRows)
$rows | Format-List | Out-String | Write-Output
$hk = @($rows | Where-Object { $_.Root -like 'HKCU:*' })
Assert 'HKCU uninstall entry exists' ($hk.Count -eq 1) "count=$($hk.Count)"
Assert 'no HKLM uninstall entry (per-user install)' (@($rows | Where-Object { $_.Root -like 'HKLM:*' }).Count -eq 0) ''
Fact 'HKCU_InstallLocation_raw' ([string]$hk[0].InstallLocation)
if (-not [string]$hk[0].InstallLocation) { Write-Output 'FINDING  HKCU InstallLocation is EMPTY in OpenCode 2.4.4 (DESIGN assumed it is set); the folder is read from DisplayIcon/UninstallString' }
$loc = Get-OcDir
Fact 'install_folder_from_registry' $loc
Fact 'HKCU_DisplayIcon' $hk[0].DisplayIcon
Fact 'HKCU_UninstallString' $hk[0].UninstallString
$ocExe = if ($loc) { Join-Path $loc 'OpenCode.exe' } else { 'C:\no-such\OpenCode.exe' }
Assert 'registry-derived folder holds OpenCode.exe' ($loc -and (Test-Path $ocExe)) "loc=$loc"
$icon = ([string]$hk[0].DisplayIcon).Trim('"') -replace ',\d+$', ''
Fact 'DisplayIcon_exe_equals_OpenCode_exe' ($icon -ieq $ocExe)
Fact 'folder_name_under_Programs' (Split-Path $loc -Leaf)
Assert 'folder is per-user under LOCALAPPDATA\Programs' ($loc -and $loc -like "$env:LOCALAPPDATA\Programs\*") $loc
if ($loc -and (Split-Path $loc -Leaf) -ne 'OpenCode') { Write-Output "FINDING  default install folder is Programs\$(Split-Path $loc -Leaf), not Programs\OpenCode as DESIGN/installer defaults assumed" }
$running = @(Get-ProcsUnder $loc)
Fact 'autostarted_after_silent_install(30s)' ($running.Count -gt 0)
$running | Select-Object ProcessId, Name | Format-Table | Out-String | Write-Output
Stop-ProcsUnder $loc
Fact 'install_dir_top_level' ((Get-ChildItem $loc -Name) -join ', ')
Fact 'resources_listing' ((Get-ChildItem (Join-Path $loc 'resources') -Name) -join ', ')
if (Test-Path "$loc\version") { Fact 'electron_version_file' (Get-Content "$loc\version" -Raw).Trim() }
Fact 'OpenCode.exe_FileVersion' (Get-Item $ocExe).VersionInfo.FileVersion
Fact 'OpenCode.exe_ProductVersion' (Get-Item $ocExe).VersionInfo.ProductVersion
Fact 'OpenCode.exe_pe_min_os' ((Get-PeInfo $ocExe).OsVersion)
Fact 'OpenCode.exe_pe_subsystem' ((Get-PeInfo $ocExe).SubsystemVersion)
Fact 'install_dir_size_MB' ([int]((Get-ChildItem $loc -Recurse -File | Measure-Object Length -Sum).Sum / 1MB))
Show-Sig 'OpenCode.exe' $ocExe
$cli = Find-Cli $loc
Fact 'bundled_cli' $cli
Show-Sig 'opencode-cli.exe' $cli
Assert 'app-update.yml present right after install' (Test-Path "$loc\resources\app-update.yml") ''
if (Test-Path "$loc\resources\app-update.yml") { Fact 'app-update.yml' ((Get-Content "$loc\resources\app-update.yml" -Raw) -replace "`r?`n", ' / ') }

Section 'M5-1: shortcut names'
$lnks = @(Get-OpenCodeShortcuts)
$lnks | Format-Table -AutoSize | Out-String -Width 300 | Write-Output
Fact 'shortcuts' (($lnks | ForEach-Object { $_.Path }) -join ' ; ')
Assert 'a shortcut named OpenCode.lnk exists' (@($lnks | Where-Object { $_.Name -eq 'OpenCode.lnk' }).Count -ge 1) ''
Fact 'protocol_handler_opencode' ((Get-ItemProperty 'HKCU:\Software\Classes\opencode\shell\open\command' -ErrorAction SilentlyContinue).'(default)')

# ================================================================ updater
Section 'M5-1: updater log with and without app-update.yml'
Remove-RgFromPath
$env:OPENCODE_DISABLE_MODELS_FETCH = '1'
$a1 = Start-Process $ocExe -PassThru
Start-Sleep -Seconds 30
Write-Output '--- log lines mentioning updater, app-update.yml PRESENT ---'
Search-Logs 'updater|app-update|auto.?update' | Select-Object -First 30
Stop-ProcsUnder $loc
Remove-Item "$loc\resources\app-update.yml" -Force
$a2 = Start-Process $ocExe -PassThru
Start-Sleep -Seconds 30
Write-Output '--- log lines mentioning updater, app-update.yml REMOVED ---'
$lines = @(Search-Logs 'updater|app-update|auto.?update')
$lines | Select-Object -First 30
Assert 'log says "auto updater disabled" after removing app-update.yml' (@($lines | Where-Object { $_ -match 'auto updater disabled' }).Count -ge 1) 'see log lines above'
Fact 'protocol_handler_opencode_after_first_launch' ((Get-ItemProperty 'HKCU:\Software\Classes\opencode\shell\open\command' -ErrorAction SilentlyContinue).'(default)')
Fact 'processes_while_app_runs' ((Get-ProcsUnder $loc | ForEach-Object { $_.Name }) -join ',')
Stop-ProcsUnder $loc

# ================================================================ configuration loading
Section 'M5-2: configuration loading with the bundled CLI (global opencode.json, all five samples)'
$cfgDir = Join-Path $home_ '.config\opencode'; New-Item -ItemType Directory -Force $cfgDir | Out-Null
$cfgFile = Join-Path $cfgDir 'opencode.json'
$v = Invoke-Capture $cli '--version' "$out\cli-version" 60
Fact 'cli_version' (($v.Out + $v.Err).Trim())
$pp = Invoke-Capture $cli 'debug paths' "$out\cli-paths" 60
Fact 'cli_debug_paths' (($pp.Out -replace "`r?`n", ' ; ').Trim())
$expect = @{ 'A_v1_openai_glm54.json' = 'jichuan/glm-5.3'; 'B_native_openai_kimi57.json' = 'jichuan/kimi-k2.7-code'; 'C_v1_openai_deepseek67_limits.json' = $null; 'D_v1_anthropic_example.json' = $null; 'E_native_anthropic_example.json' = $null }
New-Item -ItemType Directory -Force "$out\config-load" | Out-Null
foreach ($name in $expect.Keys) {
  $tag = $name.Substring(0, 1)
  node (Join-Path $ws 'scripts\make_config.js') (Join-Path $samples $name) $cfgFile '-' | Out-Null
  $c = Invoke-Capture $cli 'debug config --standalone' "$out\config-load\$tag-debug-config" 120
  $m2 = Invoke-Capture $cli 'models --standalone' "$out\config-load\$tag-models" 120
  Write-Output "---- sample $name : debug config exit=$($c.ExitCode) models exit=$($m2.ExitCode)"
  Write-Output (($c.Out -split "`n" | Select-Object -First 60) -join "`n")
  Write-Output (($m2.Out -split "`n" | Select-Object -First 40) -join "`n")
  if ($c.Err) { Write-Output "STDERR(head): $(($c.Err -split "`n" | Select-Object -First 15) -join "`n")" }
  Assert "sample ${tag}: debug config loads (exit 0)" ($c.ExitCode -eq 0) "exit=$($c.ExitCode)"
  Assert "sample ${tag}: models lists jichuan/ entries" ($m2.Out -match '(?m)^jichuan/') ''
  Assert "sample ${tag}: no opencode/ (Zen) entry listed" (-not ($m2.Out -match '(?m)^opencode/')) ''
  $flat = $c.Out -replace '\s', ''
  Assert "sample ${tag}: effective config denies provider opencode" ($flat -match '"action":"provider.use","resource":"opencode","effect":"deny"') ''
  Fact "sample_${tag}_default_model" ([regex]::Match($flat, '"model":\{"providerID":"[^"]*","model":"[^"]*"\}').Value)
  if ($expect[$name]) { Assert "sample ${tag}: expected default model listed" ($m2.Out -match [regex]::Escape($expect[$name])) '' }
}

# ================================================================ ripgrep from the official zip (pre-placed), request shapes
Section 'prepare rg.exe (official zip, as our installer would)'
Expand-Archive "$dl\rg.zip" -DestinationPath "$dl\rgx" -Force
$rgBin = Join-Path $home_ '.cache\opencode\bin'; New-Item -ItemType Directory -Force $rgBin | Out-Null
Copy-Item (Get-ChildItem "$dl\rgx" -Recurse -Filter rg.exe | Select-Object -First 1).FullName "$rgBin\rg.exe" -Force
Fact 'rg_version' ((& "$rgBin\rg.exe" --version | Select-Object -First 1))

Section 'M5-3: request shape (default model, tool round trip) per sample, global config pointed at the fake server'
function Capture-Shape([string]$sampleName) {
  $tag = $sampleName.Substring(0, 1)
  $cap = "$out\request-shape\$tag"
  $srv = Start-NodeServer (Join-Path $ws 'mock\fake_llm.js') @('--port-file', "$out\llm-$tag.port", '--out', $cap, '--tool', 'grep', '--tool-pattern', 'needle-in-haystack') "$out\llm-$tag.port"
  node (Join-Path $ws 'scripts\make_config.js') (Join-Path $samples $sampleName) $cfgFile "http://127.0.0.1:$($srv.Port)/v1" | Out-Null
  $proj = Join-Path $env:RUNNER_TEMP "proj-$tag"; New-Item -ItemType Directory -Force $proj | Out-Null
  Set-Content (Join-Path $proj 'notes.txt') "one`nneedle-in-haystack`nthree"
  $r = Invoke-Capture $cli 'run --standalone --print-logs --auto "Find the needle in this folder."' "$out\run-shape-$tag" 240 @{} $proj
  Write-Output "---- sample $tag run exit=$($r.ExitCode) timedout=$($r.TimedOut) seconds=$($r.Seconds)"
  Write-Output (($r.Err -split "`n" | Select-Object -First 25) -join "`n")
  $s = node (Join-Path $ws 'scripts\summarize_requests.js') $cap --expect-key $FAKE_KEY | Out-String
  $s | Set-Content "$out\request-shape\$tag-summary.json" -Encoding UTF8
  Write-Output $s
  Stop-Pid $srv.Pid
  $s | ConvertFrom-Json
}
New-Item -ItemType Directory -Force "$out\request-shape" | Out-Null
foreach ($n in 'A_v1_openai_glm54.json', 'B_native_openai_kimi57.json', 'C_v1_openai_deepseek67_limits.json') {
  $sj = Capture-Shape $n
  $tag = $n.Substring(0, 1)
  Assert "shape ${tag}: fake server got /v1/chat/completions" (@($sj.chat | Where-Object { $_.url -eq '/v1/chat/completions' }).Count -ge 1) ($sj.paths -join ',')
  Assert "shape ${tag}: bearer key sent" (@($sj.chat | Where-Object { $_.authOk }).Count -ge 1) ''
  Assert "shape ${tag}: grep result came back in a follow-up request" (@($sj.toolResults | Where-Object { $_ -match 'needle-in-haystack' }).Count -ge 1) (($sj.toolResults) -join ' || ')
}

Section 'M5-3b: desktop app + background service (non-standalone) against the fake server'
$srv = Start-NodeServer (Join-Path $ws 'mock\fake_llm.js') @('--port-file', "$out\llm-svc.port", '--out', "$out\request-shape\service-path") "$out\llm-svc.port"
node (Join-Path $ws 'scripts\make_config.js') (Join-Path $samples 'A_v1_openai_glm54.json') $cfgFile "http://127.0.0.1:$($srv.Port)/v1" | Out-Null
$a3 = Start-Process $ocExe -PassThru
Start-Sleep -Seconds 30
Fact 'service_processes' ((Get-ProcsUnder $loc | ForEach-Object { "$($_.Name)#$($_.ProcessId)" }) -join ',')
$proj = Join-Path $env:RUNNER_TEMP 'proj-svc'; New-Item -ItemType Directory -Force $proj | Out-Null
$r = Invoke-Capture $cli 'run --auto --print-logs "Reply OK."' "$out\run-service" 240 @{} $proj
Write-Output "run via background service exit=$($r.ExitCode) timedout=$($r.TimedOut)"; Write-Output $r.Out; Write-Output (($r.Err -split "`n" | Select-Object -First 25) -join "`n")
$s = node (Join-Path $ws 'scripts\summarize_requests.js') "$out\request-shape\service-path" | Out-String
$s | Set-Content "$out\request-shape\service-path-summary.json" -Encoding UTF8
Assert 'app/service path: fake server received the request' (($s | ConvertFrom-Json).chat.Count -ge 1) ''
Stop-ProcsUnder $loc
Stop-Pid $srv.Pid

# ================================================================ ripgrep with github.com blocked
Section 'M5-4: ripgrep with github.com blocked via hosts'
Block-GitHub
Fact 'github_resolves_to' ((Resolve-DnsName github.com -ErrorAction SilentlyContinue | Select-Object -First 1).IPAddress)
function Rg-Case([string]$label, [string]$pattern) {
  $cap = "$out\rg-$label"
  $srv = Start-NodeServer (Join-Path $ws 'mock\fake_llm.js') @('--port-file', "$out\llm-rg-$label.port", '--out', $cap, '--tool', 'grep', '--tool-pattern', $pattern) "$out\llm-rg-$label.port"
  node (Join-Path $ws 'scripts\make_config.js') (Join-Path $samples 'A_v1_openai_glm54.json') $cfgFile "http://127.0.0.1:$($srv.Port)/v1" | Out-Null
  $proj = Join-Path $env:RUNNER_TEMP "proj-rg-$label"; New-Item -ItemType Directory -Force $proj | Out-Null
  Set-Content (Join-Path $proj 'notes.txt') "one`nneedle-in-haystack`nthree"
  $r = Invoke-Capture $cli 'run --standalone --print-logs --auto "Find the needle."' "$out\run-rg-$label" 300 @{} $proj
  Write-Output "---- rg case $label exit=$($r.ExitCode) seconds=$($r.Seconds)"
  Write-Output (($r.Err -split "`n" | Select-Object -First 40) -join "`n")
  $s = node (Join-Path $ws 'scripts\summarize_requests.js') $cap | Out-String
  $s | Set-Content "$out\rg-$label-summary.json" -Encoding UTF8
  Stop-Pid $srv.Pid
  $s | ConvertFrom-Json
}
$withRg = Rg-Case 'present' 'needle-in-haystack'
Assert 'rg pre-placed + github blocked: grep tool finds the text' (@($withRg.toolResults | Where-Object { $_ -match 'needle-in-haystack' }).Count -ge 1) (($withRg.toolResults) -join ' || ')
Remove-Item "$rgBin\rg.exe" -Force
$noRg = Rg-Case 'absent' 'needle-in-haystack'
Fact 'rg_absent_tool_result' (($noRg.toolResults) -join ' || ')
Assert 'rg absent + github blocked: grep tool does NOT return the match (reverse case)' (@($noRg.toolResults | Where-Object { $_ -match 'needle-in-haystack' }).Count -eq 0) (($noRg.toolResults) -join ' || ')
Fact 'rg_cache_after_absent_case' ((Get-ChildItem $rgBin -Name -ErrorAction SilentlyContinue) -join ',')

Finish-Asserts
