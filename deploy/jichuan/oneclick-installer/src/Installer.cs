// The install steps. No questions are asked: domestic mirrors first, system proxy honoured.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Win32;

namespace JichuanInstaller
{
    enum StepState { Pending, Running, Done, Warn, Failed }

    // Why the key config was not applied; each gets its own advice on the finish screen.
    enum ConfigProblem { None, NoCode, CodeUsed, KeyUnusable, TooMany, ServerDown, Offline, WriteFailed }

    interface IUi
    {
        void Step(int index, StepState state, string detail);
        void Progress(int percent); // -1 = indeterminate
    }

#if !CARD
    class ClaudeConfig
    {
        public string BaseUrl;
        public string ApiKey;
        public string Model;
    }

    class InstallResult
    {
        public bool ConfigOk;
        public ConfigProblem Problem;
        public string ConfigNote;
        public bool ClaudeOk;
        public string ClaudeNote;
        public bool CcsOk;
        public string ShortcutPath;
        public string ClaudeExe;
    }
#endif

    // A failure whose message is already written for the customer.
    class InstallError : Exception
    {
        public InstallError(string message) : base(message) { }
    }

    // Every path the installer touches. Test mode (JC_INSTALLER_TEST_HOME) redirects all of them,
    // including the PATH and protocol registrations, so the installer can be exercised without
    // touching a real profile.
    class Env
    {
        public bool Test;
        public string Home;
        public string LocalAppData;
        public string Desktop;
        public string StartMenu;
        public string[] RedeemBases;
#if !CARD
        public string[] NpmRegistries;
        public string[] CcsMirrors;
        public bool SkipMsi;

        public string LocalBin { get { return Path.Combine(Home, ".local", "bin"); } }
        public string ClaudeExe { get { return Path.Combine(LocalBin, "claude.exe"); } }
        public string SettingsPath { get { return Path.Combine(Home, ".claude", "settings.json"); } }
        public string ClaudeJson { get { return Path.Combine(Home, ".claude.json"); } }
        public string WorkDir { get { return Path.Combine(Home, "济川AI工作区"); } }
#endif
        public string StateDir { get { return Path.Combine(LocalAppData, "JichuanAI"); } }

#if CARD
        static bool testMode;
        // Test scenarios must not wait out real back-off delays.
        public static int TestSleep(int ms) { return testMode ? 20 : ms; }
#endif
        public static string[] Split(string v, string[] fallback)
        {
            if (string.IsNullOrEmpty(v)) return fallback;
            return v.Split(new[] { ';' }, StringSplitOptions.RemoveEmptyEntries);
        }

        public static Env Load()
        {
            var e = new Env();
            string testHome = Environment.GetEnvironmentVariable("JC_INSTALLER_TEST_HOME");
            e.Test = !string.IsNullOrEmpty(testHome);
#if CARD
            testMode = e.Test;
#endif
            if (e.Test)
            {
                e.Home = testHome;
                e.LocalAppData = Path.Combine(testHome, "AppData", "Local");
                e.Desktop = Path.Combine(testHome, "Desktop");
                e.StartMenu = Path.Combine(testHome, "StartMenu");
#if !CARD
                e.SkipMsi = true;
#else
                // Test mode only: a scenario can point the desktop elsewhere (e.g. a OneDrive-style redirected folder).
                string td = Environment.GetEnvironmentVariable("JC_INSTALLER_TEST_DESKTOP");
                if (!string.IsNullOrEmpty(td)) e.Desktop = td;
#endif
            }
            else
            {
                e.Home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                e.LocalAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
                e.Desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                e.StartMenu = Environment.GetFolderPath(Environment.SpecialFolder.Programs);
            }
            string[] redeem = { "https://cn.jichuanai.com", "https://jc.jichuanai.com" };
            // Endpoint overrides are honoured in test mode only.
            e.RedeemBases = e.Test ? Split(Environment.GetEnvironmentVariable("JC_INSTALLER_API"), redeem) : redeem;
#if !CARD
            string[] npm = { "https://registry.npmmirror.com", "https://registry.npmjs.org" };
            string[] ccs = { "https://docs.jichuanai.com/downloads/ccswitch", "https://github.com/farion1231/cc-switch/releases/download" };
            e.NpmRegistries = e.Test ? Split(Environment.GetEnvironmentVariable("JC_INSTALLER_NPM"), npm) : npm;
            e.CcsMirrors = e.Test ? Split(Environment.GetEnvironmentVariable("JC_INSTALLER_CCS"), ccs) : ccs;
#endif
            return e;
        }
    }

    class Installer
    {
#if !CARD
        public const string CcsVersion = "v4.0.21";
        static readonly Dictionary<string, string> CcsSha = new Dictionary<string, string>
        {
            { "CC-Switch-v4.0.21-Windows.msi", "16e9904023720abba117dd16aa11d020aa7e9546ac08bb7c6eab610e78e95ab3" },
            { "CC-Switch-v4.0.21-Windows-arm64.msi", "6e595c26c3189eaf4f9b1a4352e0ba49178061e57f89da2b14cf03ab20da81c8" },
            { "CC-Switch-v4.0.21-Windows-Portable.zip", "6291de97f030e965fabd361418c349f5c0b390e46d55b5fa806cf967f5201a38" },
            { "CC-Switch-v4.0.21-Windows-arm64-Portable.zip", "3ebde12cc321e27bcf4e0783a419ea46900bb99cb69990b0c9768549b17d83b7" },
        };

        public const string ShortcutName = "Claude Code（济川）";
#endif
        const int KeepBackups = 2;

#if !CARD
        readonly Env env;
        readonly IUi ui;
        readonly string code;
        readonly string nonce = Guid.NewGuid().ToString("N");

        public Installer(Env env, IUi ui, string code)
        {
            this.env = env;
            this.ui = ui;
            this.code = code;
        }
#endif

        public static readonly Regex CodePattern = new Regex("^[0-9A-HJKMNP-TV-Z]{20}$");

        // Pickup code from our own file name, e.g. "济川AI一键安装_7K3M….exe" or "… (1).exe" after a re-download.
        public static string CodeFromFileName(string exePath)
        {
            string name = Path.GetFileNameWithoutExtension(exePath ?? "") ?? "";
            var m = Regex.Match(name, @"(?:^|[_\-\s])([0-9A-HJKMNP-TV-Za-hjkmnp-tv-z]{20})(?![0-9A-Za-z])");
            return m.Success ? m.Groups[1].Value.ToUpperInvariant() : null;
        }

        public static string NormalizeCode(string raw)
        {
            if (raw == null) return null;
            string c = Regex.Replace(raw, @"[\s\-]", "").ToUpperInvariant();
            return CodePattern.IsMatch(c) ? c : null;
        }

        public static string Friendly(Exception ex)
        {
            if (ex is InstallError) return ex.Message;
            var we = ex as System.Net.WebException;
            if (we != null)
            {
                if (we.Status == System.Net.WebExceptionStatus.Timeout) return "网络太慢，下载超时了";
                if (we.Status == System.Net.WebExceptionStatus.TrustFailure || we.Status == System.Net.WebExceptionStatus.SecureChannelFailure)
                    return "安全连接没建立起来（请检查电脑的日期时间是否正确，或暂时关掉安全软件）";
                return "连不上下载服务器";
            }
            int win32 = Marshal.GetHRForException(ex) & 0xFFFF;
#if CARD
            if (ex is IOException && (win32 == 112 || win32 == 39)) return "C 盘空间不够（需要约 1.5GB）";
#else
            if (ex is IOException && (win32 == 112 || win32 == 39)) return "C 盘空间不够（需要约 500MB）";
#endif
#if CARD
            if (ex is IOException && win32 == 32) return "文件被占用（请先关掉正在运行的 OpenCode）";
#else
            if (ex is IOException && win32 == 32) return "文件被占用（请先关掉正在运行的 Claude Code）";
#endif
            if (ex is UnauthorizedAccessException) return "没有写入权限（可能被安全软件拦住了）";
            if (ex is IOException && ex.Message.Contains("truncated")) return "下载到一半断了";
            return "出了点意外（详情在安装记录里）";
        }

#if !CARD
        public InstallResult Run()
        {
            var r = new InstallResult();
            r.ClaudeExe = env.ClaudeExe;
            Log.Write("installer start test=" + env.Test + " os=" + Environment.OSVersion.Version + " code=" + (code == null ? "none" : code.Substring(0, 4) + "…"));

            StepConfig(r);
            StepClaude(r);
            StepCcSwitch(r);
            StepShortcut(r);

            Log.Write("installer end config=" + r.ConfigOk + "/" + r.Problem + " claude=" + r.ClaudeOk + " ccs=" + r.CcsOk);
            return r;
        }

        // ---------------------------------------------------------------- step 0: key config
        // Marker that this PC already redeemed this exact code (a rerun after the first run consumed it).
        string RedeemMarker()
        {
            using (var h = SHA256.Create())
            {
                string hash = BitConverter.ToString(h.ComputeHash(Encoding.ASCII.GetBytes(code))).Replace("-", "").Substring(0, 16);
                return Path.Combine(env.StateDir, "redeemed-" + hash);
            }
        }

        static bool AcceptableBaseUrl(string url)
        {
            Uri u;
            if (!Uri.TryCreate(url, UriKind.Absolute, out u)) return false;
            return u.Scheme == "https" && (u.Host == "jichuanai.com" || u.Host.EndsWith(".jichuanai.com"));
        }

        void StepConfig(InstallResult r)
        {
            ui.Step(0, StepState.Running, "正在领取你的密钥配置…");
            ClaudeConfig cfg = null;
            ConfigProblem problem = ConfigProblem.None;
            if (code == null)
            {
                problem = ConfigProblem.NoCode;
            }
            else
            {
                foreach (var b in env.RedeemBases)
                {
                    try
                    {
                        string body = Net.PostJson(b.TrimEnd('/') + "/api/v1/installer/redeem",
                            "{\"code\":" + Json.Quote(code) + ",\"nonce\":" + Json.Quote(nonce) + "}", 30000);
                        var root = Json.ParseObject(body);
                        var data = root != null && root.ContainsKey("data") ? root["data"] as Dictionary<string, object> : null;
                        object u, k, m;
                        if (data == null || !data.TryGetValue("base_url", out u) || !data.TryGetValue("api_key", out k) || !data.TryGetValue("model", out m)
                            || !(u is string) || !(k is string) || !(m is string) || ((string)k).Length == 0 || ((string)m).Length == 0
                            || !AcceptableBaseUrl((string)u))
                        {
                            Log.Write("redeem " + b + ": unexpected body");
                            problem = ConfigProblem.ServerDown;
                            continue;
                        }
                        cfg = new ClaudeConfig { BaseUrl = (string)u, ApiKey = (string)k, Model = (string)m };
                        Log.Write("redeemed via " + b);
                        break;
                    }
                    catch (HttpFailure hf)
                    {
                        Log.Write("redeem " + b + " -> " + hf.Status);
                        // Only our own "code not found" counts as used/expired; a bare nginx 404 tries the next host.
                        if (hf.Status == 404 && hf.Body.Contains("Code not found")) { problem = ConfigProblem.CodeUsed; break; }
                        if (hf.Status == 400 && hf.Body.Contains("not active")) { problem = ConfigProblem.KeyUnusable; break; }
                        if (hf.Status == 429) { problem = ConfigProblem.TooMany; break; }
                        problem = ConfigProblem.ServerDown;
                    }
                    catch (Exception ex)
                    {
                        Log.Write("redeem " + b + " failed: " + ex.Message);
                        problem = ConfigProblem.Offline;
                    }
                }
            }

            if (cfg != null)
            {
                try
                {
                    WriteClaudeSettings(cfg);
                    try
                    {
                        Directory.CreateDirectory(env.StateDir);
                        File.WriteAllText(RedeemMarker(), DateTime.Now.ToString("o"));
                    }
                    catch (Exception ex) { Log.Write("marker: " + ex.Message); }
                    r.ConfigOk = true;
                    r.ConfigNote = "已配好，模型 " + cfg.Model;
                    ui.Step(0, StepState.Done, r.ConfigNote);
                }
                catch (Exception ex)
                {
                    Log.Write("write settings failed: " + ex);
                    r.Problem = ConfigProblem.WriteFailed;
                    r.ConfigNote = "密钥配置写不进去：" + Friendly(ex);
                    ui.Step(0, StepState.Failed, r.ConfigNote);
                }
            }
            else if (problem == ConfigProblem.CodeUsed && File.Exists(RedeemMarker()) && AlreadyConfigured())
            {
                // This PC redeemed this very code on an earlier run; that config is the one the customer chose.
                r.ConfigOk = true;
                r.ConfigNote = "之前已经配好，沿用";
                ui.Step(0, StepState.Done, r.ConfigNote);
            }
            else
            {
                r.Problem = problem;
                r.ConfigNote = ProblemText(problem);
                ui.Step(0, StepState.Warn, r.ConfigNote);
            }
            try { MarkOnboardingDone(); }
            catch (Exception ex) { Log.Write("claude.json left untouched: " + ex.Message); }
        }

        public static string ProblemText(ConfigProblem p)
        {
            switch (p)
            {
                case ConfigProblem.NoCode: return "没有提取码，密钥没配上";
                case ConfigProblem.CodeUsed: return "提取码已经用过或过期了（10 分钟内有效、只能用一次）";
                case ConfigProblem.KeyUnusable: return "这把密钥已停用、到期或额度用完了";
                case ConfigProblem.TooMany: return "操作太频繁了";
                case ConfigProblem.ServerDown: return "济川AI服务器暂时没响应";
                case ConfigProblem.Offline: return "连不上济川AI服务器";
                default: return "密钥没配上";
            }
        }

        bool AlreadyConfigured()
        {
            try
            {
                if (!File.Exists(env.SettingsPath)) return false;
                var root = Json.ParseObject(File.ReadAllText(env.SettingsPath, Encoding.UTF8));
                var envMap = root == null || !root.ContainsKey("env") ? null : root["env"] as Dictionary<string, object>;
                if (envMap == null) return false;
                object url, token;
                envMap.TryGetValue("ANTHROPIC_BASE_URL", out url);
                envMap.TryGetValue("ANTHROPIC_AUTH_TOKEN", out token);
                return url is string && AcceptableBaseUrl((string)url) && token is string && ((string)token).Length > 0;
            }
            catch { return false; }
        }
#endif

        // Keep a copy of the file before we change it, but only the newest few: settings.json copies hold a key.
        internal static void Backup(string path)
        {
            if (!File.Exists(path)) return;
            string bak = path + "._orig_" + DateTime.Now.ToString("yyyyMMdd-HHmmss-fff");
            File.Copy(path, bak, true);
            Log.Write("backup " + Path.GetFileName(path) + " -> " + Path.GetFileName(bak));
            try
            {
                var old = Directory.GetFiles(Path.GetDirectoryName(path), Path.GetFileName(path) + "._orig_*")
                    .OrderByDescending(f => f, StringComparer.Ordinal).Skip(KeepBackups);
                foreach (var f in old) File.Delete(f);
            }
            catch (Exception ex) { Log.Write("prune backups: " + ex.Message); }
        }

        // replaceIfBroken=false: an unreadable file is left alone (it may be mid-write by a running Claude Code).
        internal static Dictionary<string, object> ReadObjectOrNew(string path, bool replaceIfBroken)
        {
            if (!File.Exists(path)) return new Dictionary<string, object>();
            string text = File.ReadAllText(path, Encoding.UTF8);
            if (text.Trim().Length == 0) return new Dictionary<string, object>();
            try
            {
                var obj = Json.ParseObject(text);
                if (obj != null) return obj;
            }
            catch (Exception ex) { Log.Write("unparseable " + Path.GetFileName(path) + ": " + ex.Message); }
            if (!replaceIfBroken) throw new InvalidDataException(Path.GetFileName(path) + " unreadable");
            return new Dictionary<string, object>(); // broken settings file: the backup keeps the original
        }

        internal static void WriteAtomic(string path, string text)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path));
            string tmp = path + ".jctmp";
            File.WriteAllText(tmp, text, new UTF8Encoding(false)); // no BOM: Node's JSON.parse rejects it
            if (File.Exists(path)) File.Replace(tmp, path, null);
            else File.Move(tmp, path);
        }

#if !CARD
        // Same env block as the console's CC Switch import (ccswitchImport.ts, app=claude), merged into
        // whatever settings the user already has.
        void WriteClaudeSettings(ClaudeConfig cfg)
        {
            var root = ReadObjectOrNew(env.SettingsPath, true);
            Backup(env.SettingsPath);
            var envMap = root.ContainsKey("env") ? root["env"] as Dictionary<string, object> : null;
            if (envMap == null) envMap = new Dictionary<string, object>();
            envMap.Remove("ANTHROPIC_API_KEY"); // would win over AUTH_TOKEN and trigger an approval prompt
            envMap["ANTHROPIC_BASE_URL"] = cfg.BaseUrl.TrimEnd('/');
            envMap["ANTHROPIC_AUTH_TOKEN"] = cfg.ApiKey;
            foreach (var k in new[] { "ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL",
                                      "ANTHROPIC_DEFAULT_HAIKU_MODEL", "ANTHROPIC_DEFAULT_FABLE_MODEL", "ANTHROPIC_SMALL_FAST_MODEL" })
                envMap[k] = cfg.Model;
            // Telemetry / update hosts are unreachable from most Chinese networks and slow down start-up.
            // This also turns off Claude Code's auto-update: rerun the installer to update.
            envMap["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1";
            root["env"] = envMap;
            WriteAtomic(env.SettingsPath, Json.Pretty(root));
            Log.Write("settings.json written (model " + cfg.Model + ")");
        }

        // Skip the first-run theme / login screens and pre-trust the work folder.
        void MarkOnboardingDone()
        {
            var root = ReadObjectOrNew(env.ClaudeJson, false);
            bool changed = false;
            object done;
            if (!root.TryGetValue("hasCompletedOnboarding", out done) || !(done is bool) || !(bool)done)
            {
                root["hasCompletedOnboarding"] = true;
                changed = true;
            }
            var projects = root.ContainsKey("projects") ? root["projects"] as Dictionary<string, object> : null;
            if (projects == null) { projects = new Dictionary<string, object>(); root["projects"] = projects; changed = true; }
            foreach (var key in new[] { env.WorkDir.Replace('\\', '/'), env.WorkDir })
            {
                var p = projects.ContainsKey(key) ? projects[key] as Dictionary<string, object> : null;
                if (p == null) { p = new Dictionary<string, object>(); projects[key] = p; changed = true; }
                object trusted;
                if (!p.TryGetValue("hasTrustDialogAccepted", out trusted) || !(trusted is bool) || !(bool)trusted)
                {
                    p["hasTrustDialogAccepted"] = true;
                    changed = true;
                }
            }
            if (!changed) return;
            Backup(env.ClaudeJson);
            WriteAtomic(env.ClaudeJson, Json.Pretty(root));
            Log.Write(".claude.json onboarding/trust written");
        }
#endif

        // ---------------------------------------------------------------- step 1: claude.exe
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool IsWow64Process2(IntPtr process, out ushort processMachine, out ushort nativeMachine);

        public static bool IsArm64()
        {
            try
            {
                ushort pm, nm;
                if (IsWow64Process2(Process.GetCurrentProcess().Handle, out pm, out nm)) return nm == 0xAA64;
            }
            catch { }
            return Environment.GetEnvironmentVariable("PROCESSOR_ARCHITECTURE") == "ARM64"
                || Environment.GetEnvironmentVariable("PROCESSOR_ARCHITEW6432") == "ARM64";
        }

#if !CARD
        void StepClaude(InstallResult r)
        {
            ui.Step(1, StepState.Running, "正在检查…");
            if (File.Exists(env.ClaudeExe) && Signature.IsSignedBy(env.ClaudeExe, "Anthropic, PBC"))
            {
                r.ClaudeOk = true;
                r.ClaudeNote = "已经装过，跳过";
                ui.Step(1, StepState.Done, r.ClaudeNote);
                AddToUserPath(env.LocalBin);
                return;
            }

            string pkg = IsArm64() ? "claude-code-win32-arm64" : "claude-code-win32-x64";
            string lastError = "下载失败";
            foreach (var reg in env.NpmRegistries)
            {
                string tgz = Path.Combine(Path.GetTempPath(), "jc_claude_" + Guid.NewGuid().ToString("N") + ".tgz");
                string exe = tgz + ".exe";
                try
                {
                    string baseUrl = reg.TrimEnd('/');
                    var tags = Json.ParseObject(Net.GetString(baseUrl + "/-/package/@anthropic-ai/claude-code/dist-tags", 20000));
                    string version = (tags.ContainsKey("stable") ? tags["stable"] : tags["latest"]) as string;
                    var meta = Json.ParseObject(Net.GetString(baseUrl + "/@anthropic-ai/" + pkg + "/" + version, 20000));
                    var dist = meta["dist"] as Dictionary<string, object>;
                    string tarball = dist["tarball"] as string;
                    string integrity = dist["integrity"] as string;
                    if (string.IsNullOrEmpty(integrity) || !integrity.StartsWith("sha512-"))
                        throw new InstallError("下载源没有给出校验值");
                    Log.Write("claude " + version + " " + pkg + " from " + baseUrl);

                    ui.Step(1, StepState.Running, "正在下载 Claude Code " + version + "（约 130MB）…");
                    Net.Download(tarball, tgz, delegate(long done, long total)
                    {
                        if (total > 0) ui.Progress((int)(done * 100 / total));
                        ui.Step(1, StepState.Running, "正在下载 Claude Code " + version + "  " + (done >> 20) + " / " + (total > 0 ? (total >> 20).ToString() : "?") + " MB");
                    });
                    ui.Progress(-1);
                    ui.Step(1, StepState.Running, "正在校验文件…");
                    if (Hash.Sha512Base64(tgz) != integrity.Substring(7)) throw new InstallError("下载的文件不完整或被改过");
                    if (!TarGz.ExtractEntry(tgz, "package/claude.exe", exe)) throw new InstallError("安装包里没有 claude.exe");
                    if (!Signature.IsSignedBy(exe, "Anthropic, PBC")) throw new InstallError("文件的数字签名不是 Anthropic 官方的");

                    Directory.CreateDirectory(env.LocalBin);
                    if (File.Exists(env.ClaudeExe))
                    {
                        // A running claude.exe cannot be overwritten but can be renamed out of the way.
                        string old = env.ClaudeExe + ".old";
                        try { if (File.Exists(old)) File.Delete(old); } catch { }
                        File.Move(env.ClaudeExe, old);
                    }
                    File.Move(exe, env.ClaudeExe);
                    AddToUserPath(env.LocalBin);
                    r.ClaudeOk = true;
                    r.ClaudeNote = "已安装 " + version;
                    ui.Step(1, StepState.Done, r.ClaudeNote);
                    return;
                }
                catch (Exception ex)
                {
                    lastError = Friendly(ex);
                    Log.Write("claude via " + reg + " failed: " + ex);
                    ui.Progress(-1);
                    ui.Step(1, StepState.Running, "这个下载地址没成功，换一个再试…");
                }
                finally
                {
                    TryDelete(tgz);
                    TryDelete(exe);
                }
            }
            r.ClaudeNote = "没装上：" + lastError;
            ui.Step(1, StepState.Failed, r.ClaudeNote);
        }
#endif

        internal static void TryDelete(string path)
        {
            try { if (File.Exists(path)) File.Delete(path); } catch { }
        }

#if !CARD
        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint msg, UIntPtr wParam, string lParam, uint flags, uint timeout, out UIntPtr result);

        void AddToUserPath(string dir)
        {
            if (env.Test)
            {
                File.AppendAllText(Path.Combine(env.Home, "user-path-additions.txt"), dir + "\r\n");
                return;
            }
            try
            {
                using (var key = Registry.CurrentUser.CreateSubKey("Environment"))
                {
                    var current = key.GetValue("Path", "", RegistryValueOptions.DoNotExpandEnvironmentNames) as string ?? "";
                    var kind = current.Length == 0 ? RegistryValueKind.ExpandString : key.GetValueKind("Path");
                    foreach (var part in current.Split(';'))
                    {
                        if (string.Equals(Environment.ExpandEnvironmentVariables(part.Trim()).TrimEnd('\\'), dir.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase))
                            return;
                    }
                    string next = current.Length == 0 ? dir : dir + ";" + current;
                    key.SetValue("Path", next, kind == RegistryValueKind.String ? RegistryValueKind.String : RegistryValueKind.ExpandString);
                }
                UIntPtr res;
                SendMessageTimeout((IntPtr)0xffff, 0x001A, UIntPtr.Zero, "Environment", 0x0002, 3000, out res);
                Log.Write("user PATH += " + dir);
            }
            catch (Exception ex) { Log.Write("PATH update failed: " + ex.Message); }
        }
#endif

#if !CARD
        // ---------------------------------------------------------------- step 2: CC Switch
        string CcsInstalledExe()
        {
            var candidates = new List<string>
            {
                Path.Combine(env.LocalAppData, "Programs", "CC Switch", "cc-switch.exe")
            };
            if (!env.Test)
            {
                candidates.Add(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "CC Switch", "cc-switch.exe"));
                foreach (var hive in new[] { Registry.CurrentUser, Registry.LocalMachine })
                {
                    foreach (var sub in new[] { @"Software\Microsoft\Windows\CurrentVersion\Uninstall", @"Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall" })
                    {
                        try
                        {
                            using (var k = hive.OpenSubKey(sub))
                            {
                                if (k == null) continue;
                                foreach (var name in k.GetSubKeyNames())
                                {
                                    using (var app = k.OpenSubKey(name))
                                    {
                                        if (app != null && (app.GetValue("DisplayName") as string) == "CC Switch") return "registered";
                                    }
                                }
                            }
                        }
                        catch { }
                    }
                }
            }
            foreach (var c in candidates) if (File.Exists(c)) return c;
            return null;
        }

        string FetchVerified(string fileName, string ext)
        {
            string sha = CcsSha[fileName];
            foreach (var m in env.CcsMirrors)
            {
                string dest = Path.Combine(Path.GetTempPath(), "jc_ccs_" + Guid.NewGuid().ToString("N") + ext);
                try
                {
                    Net.Download(m.TrimEnd('/') + "/" + CcsVersion + "/" + fileName, dest, delegate(long done, long total)
                    {
                        if (total > 0) ui.Progress((int)(done * 100 / total));
                    });
                    ui.Progress(-1);
                    if (Hash.Sha256Hex(dest) != sha) throw new InstallError("文件校验不通过");
                    return dest;
                }
                catch (Exception ex)
                {
                    Log.Write("ccs " + fileName + " via " + m + " failed: " + ex.Message);
                    ui.Progress(-1);
                    TryDelete(dest);
                }
            }
            return null;
        }

        // The MSI registers ccswitch:// (per-user WiX template); the portable build only does so in debug builds,
        // so register it ourselves the same way, or the console's「导入 CC Switch」would not open it.
        void RegisterCcsProtocol(string exe)
        {
            if (env.Test)
            {
                File.AppendAllText(Path.Combine(env.Home, "protocol-registrations.txt"), "ccswitch -> " + exe + "\r\n");
                return;
            }
            try
            {
                using (var existing = Registry.CurrentUser.OpenSubKey(@"Software\Classes\ccswitch\shell\open\command"))
                {
                    if (existing != null && !string.IsNullOrEmpty(existing.GetValue("") as string)) return;
                }
                using (var k = Registry.CurrentUser.CreateSubKey(@"Software\Classes\ccswitch"))
                {
                    k.SetValue("", "URL:com.ccswitch.desktop protocol");
                    k.SetValue("URL Protocol", "");
                    using (var icon = k.CreateSubKey("DefaultIcon")) icon.SetValue("", "\"" + exe + "\",0");
                    using (var cmd = k.CreateSubKey(@"shell\open\command")) cmd.SetValue("", "\"" + exe + "\" \"%1\"");
                }
                Log.Write("ccswitch:// registered for portable build");
            }
            catch (Exception ex) { Log.Write("ccswitch protocol: " + ex.Message); }
        }

        void StepCcSwitch(InstallResult r)
        {
            ui.Step(2, StepState.Running, "正在检查…");
            if (CcsInstalledExe() != null)
            {
                r.CcsOk = true;
                ui.Step(2, StepState.Done, "已经装过，跳过");
                return;
            }
            bool arm = IsArm64();
            string msiName = "CC-Switch-" + CcsVersion + "-Windows" + (arm ? "-arm64" : "") + ".msi";
            string zipName = "CC-Switch-" + CcsVersion + "-Windows" + (arm ? "-arm64" : "") + "-Portable.zip";

            ui.Step(2, StepState.Running, "正在下载 CC Switch（约 18MB）…");
            string msi = FetchVerified(msiName, ".msi");
            if (msi != null)
            {
                try
                {
                    if (env.SkipMsi)
                    {
                        Log.Write("test mode: msiexec skipped for " + msiName);
                        r.CcsOk = true;
                    }
                    else
                    {
                        ui.Step(2, StepState.Running, "正在安装 CC Switch…");
                        // Per-user MSI (cc-switch wix/per-user-main.wxs): no admin rights needed.
                        var p = Process.Start(new ProcessStartInfo("msiexec.exe", "/i \"" + msi + "\" /qn /norestart") { UseShellExecute = false, CreateNoWindow = true });
                        if (p.WaitForExit(300000) && (p.ExitCode == 0 || p.ExitCode == 3010)) r.CcsOk = true;
                        else Log.Write("msiexec exit " + (p.HasExited ? p.ExitCode.ToString() : "timeout"));
                    }
                }
                catch (Exception ex) { Log.Write("msiexec failed: " + ex.Message); }
                finally { TryDelete(msi); }
            }

            if (!r.CcsOk)
            {
                ui.Step(2, StepState.Running, "换成免安装版…");
                string zip = FetchVerified(zipName, ".zip");
                if (zip != null)
                {
                    try
                    {
                        string dest = Path.Combine(env.LocalAppData, "Programs", "CC Switch");
                        if (Directory.Exists(dest)) Directory.Delete(dest, true);
                        Directory.CreateDirectory(dest);
                        ZipFile.ExtractToDirectory(zip, dest);
                        // Without portable.ini the app keeps its data in %USERPROFILE%\.cc-switch, like the MSI build.
                        TryDelete(Path.Combine(dest, "portable.ini"));
                        string exe = Path.Combine(dest, "cc-switch.exe");
                        if (!File.Exists(exe)) throw new InstallError("免安装包里没有 cc-switch.exe");
                        Shortcut.Create(Path.Combine(env.StartMenu, "CC Switch.lnk"), exe, "", dest, exe);
                        RegisterCcsProtocol(exe);
                        r.CcsOk = true;
                    }
                    catch (Exception ex) { Log.Write("ccs portable failed: " + ex.Message); }
                    finally { TryDelete(zip); }
                }
            }

            if (r.CcsOk) ui.Step(2, StepState.Done, "已安装 " + CcsVersion);
            else ui.Step(2, StepState.Warn, "没装上（不影响使用，以后换模型时再装）");
        }

        // ---------------------------------------------------------------- step 3: shortcut
        void StepShortcut(InstallResult r)
        {
            ui.Step(3, StepState.Running, "正在创建…");
            if (!r.ClaudeOk)
            {
                ui.Step(3, StepState.Failed, "Claude Code 没装上，先不建图标");
                return;
            }
            try
            {
                Directory.CreateDirectory(env.WorkDir);
                string readme = Path.Combine(env.WorkDir, "先看我.txt");
                if (!File.Exists(readme))
                {
                    File.WriteAllText(readme,
                        "这是 Claude Code 的工作文件夹。\r\n\r\n" +
                        "双击桌面上的「" + ShortcutName + "」，Claude Code 就在这个文件夹里干活：\r\n" +
                        "让它写的文件、改的代码都在这里。\r\n\r\n" +
                        "想换个文件夹：在那个文件夹的地址栏里输入 cmd 回车，再输入 claude 回车。\r\n\r\n" +
                        "想升级 Claude Code：回到济川AI网站「API 密钥」页，重新点「一键安装」下载运行一次。\r\n",
                        new UTF8Encoding(true));
                }
                string cmd = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "cmd.exe");
                // cmd /k keeps the window open after Claude exits, so an error message stays readable.
                string args = "/k title Claude Code（济川） & \"" + env.ClaudeExe + "\"";
                string lnk = Path.Combine(env.Desktop, ShortcutName + ".lnk");
                Shortcut.Create(lnk, cmd, args, env.WorkDir, env.ClaudeExe);
                try { Shortcut.Create(Path.Combine(env.StartMenu, ShortcutName + ".lnk"), cmd, args, env.WorkDir, env.ClaudeExe); }
                catch (Exception ex) { Log.Write("start menu shortcut failed: " + ex.Message); }
                r.ShortcutPath = lnk;
                ui.Step(3, StepState.Done, "桌面上的「" + ShortcutName + "」");
            }
            catch (Exception ex)
            {
                Log.Write("shortcut failed: " + ex);
                ui.Step(3, StepState.Failed, "图标没建好：" + Friendly(ex));
            }
        }
#endif
    }

    // IShellLinkW directly: WScript.Shell goes through the ANSI code page and cannot save a
    // shortcut whose name contains Chinese on a non-Chinese Windows locale.
    static class Shortcut
    {
        [ComImport, Guid("00021401-0000-0000-C000-000000000046")]
        class ShellLink { }

        [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("000214F9-0000-0000-C000-000000000046")]
        interface IShellLinkW
        {
            void GetPath([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszFile, int cch, IntPtr pfd, uint fFlags);
            void GetIDList(out IntPtr ppidl);
            void SetIDList(IntPtr pidl);
            void GetDescription([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszName, int cch);
            void SetDescription([MarshalAs(UnmanagedType.LPWStr)] string pszName);
            void GetWorkingDirectory([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszDir, int cch);
            void SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string pszDir);
            void GetArguments([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszArgs, int cch);
            void SetArguments([MarshalAs(UnmanagedType.LPWStr)] string pszArgs);
            void GetHotkey(out short pwHotkey);
            void SetHotkey(short wHotkey);
            void GetShowCmd(out int piShowCmd);
            void SetShowCmd(int iShowCmd);
            void GetIconLocation([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszIconPath, int cch, out int piIcon);
            void SetIconLocation([MarshalAs(UnmanagedType.LPWStr)] string pszIconPath, int iIcon);
            void SetRelativePath([MarshalAs(UnmanagedType.LPWStr)] string pszPathRel, uint dwReserved);
            void Resolve(IntPtr hwnd, uint fFlags);
            void SetPath([MarshalAs(UnmanagedType.LPWStr)] string pszFile);
        }

#if CARD
        public static void Create(string lnkPath, string target, string args, string workDir, string icon, string description = "济川AI")
#else
        public static void Create(string lnkPath, string target, string args, string workDir, string icon, string description = "济川AI · Claude Code")
#endif
        {
            Directory.CreateDirectory(Path.GetDirectoryName(lnkPath));
            var link = (IShellLinkW)new ShellLink();
            try
            {
                link.SetPath(target);
                link.SetArguments(args ?? "");
                link.SetWorkingDirectory(workDir);
                link.SetIconLocation(icon, 0);
                link.SetDescription(description);
                ((System.Runtime.InteropServices.ComTypes.IPersistFile)link).Save(lnkPath, true);
            }
            finally { Marshal.FinalReleaseComObject(link); }
        }
    }
}
